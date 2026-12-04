/**
 * PostgreSQL connection pools.
 *
 * - writerPool: primary DB for all transactional work (auth, financial ops, writes)
 * - replicaPool: OPTIONAL read replica used ONLY by explicitly-routed analytics
 *   queries via `readQuery()`. Never used inside tenant transactions that require
 *   read-your-writes consistency.
 *
 * In production the URLs point at PgBouncer (transaction pooling mode).
 * Because PgBouncer transaction mode does not support session-level SET reuse,
 * every request sets tenant GUCs inside an explicit transaction (see tenant-context.ts).
 */
import { Pool, PoolClient, QueryResult, QueryResultRow, types } from 'pg';
import { config } from '../config';
import { logger } from '../observability/logger';
import { ServiceUnavailable } from '../errors';

// ---- Safe type parsers (never silently lose precision on money/uuid) --------
types.setTypeParser(20, (v) => (v === null ? null : Number.parseInt(v, 10))); // int8 -> number (ids are small counters)
types.setTypeParser(1700, (v) => (v === null ? null : v)); // numeric -> string; parsed at schema boundary by Zod

export interface DbHealth {
  ok: boolean;
  latencyMs?: number;
  error?: string;
}

let writerPool: Pool | undefined;
let replicaPool: Pool | undefined;
let slowCount = 0;

const SLOW_QUERY_MS = 500;

function mkPool(url: string, max: number): Pool {
  const pool = new Pool({
    connectionString: url,
    max,
    idleTimeoutMillis: config.DB_POOL_IDLE_MS,
    connectionTimeoutMillis: 5_000,
    application_name: `abudhiab-${config.INSTANCE_ID}`,
    statement_timeout: config.DB_STATEMENT_TIMEOUT_MS,
    query_timeout: config.DB_QUERY_TIMEOUT_MS,
    // SSL is mandatory unless explicitly local dev
    ssl: url.includes('localhost') || url.includes('127.0.0.1') ? undefined : { rejectUnauthorized: true },
  });
  pool.on('error', (err) => logger.error({ err }, 'Unexpected PG pool error'));
  return pool;
}

export function getWriterPool(): Pool {
  if (!writerPool) writerPool = mkPool(config.DATABASE_URL, config.DB_POOL_MAX);
  return writerPool;
}

export function getReplicaPool(): Pool | undefined {
  if (!config.READ_REPLICA_ENABLED || !config.READ_REPLICA_URL) return undefined;
  if (!replicaPool) replicaPool = mkPool(config.READ_REPLICA_URL, Math.max(2, Math.floor(config.DB_POOL_MAX / 2)));
  return replicaPool;
}

/** Route a query to the replica when safe; fall back to writer transparently. */
export async function readQuery<T extends QueryResultRow = QueryResultRow>(
  text: string,
  params?: readonly unknown[],
): Promise<QueryResult<T>> {
  const start = performance.now();
  const pool = getReplicaPool() ?? getWriterPool();
  try {
    const res = await pool.query<T>(text, params as unknown[]);
    logSlow(text, start);
    return res;
  } catch (err) {
    logger.warn({ err }, 'Read replica query failed — falling back to primary');
    const res = await getWriterPool().query<T>(text, params as unknown[]);
    logSlow(text, start);
    return res;
  }
}

/** Consistent-read query (always primary). Use for auth/finance/freshness-critical reads. */
export async function query<T extends QueryResultRow = QueryResultRow>(
  text: string,
  params?: readonly unknown[],
): Promise<QueryResult<T>> {
  const start = performance.now();
  try {
    const res = await getWriterPool().query<T>(text, params as unknown[]);
    logSlow(text, start);
    return res;
  } catch (err) {
    logger.error({ err, msg: 'query failed' }, 'database error');
    throw err;
  }
}

function logSlow(text: string, start: number): void {
  const ms = performance.now() - start;
  if (ms >= SLOW_QUERY_MS) {
    slowCount += 1;
    logger.warn({ durationMs: Math.round(ms), sql: text.slice(0, 400) }, 'slow query');
  }
}

export async function withClient<T>(fn: (client: PoolClient) => Promise<T>): Promise<T> {
  const pool = getWriterPool();
  const client = await pool.connect().catch((err) => {
    throw new ServiceUnavailable('قاعدة البيانات مشغولة حالياً، أعد المحاولة', err);
  });
  try {
    return await fn(client);
  } finally {
    client.release();
  }
}

export function poolStats() {
  const p = writerPool;
  return {
    total: p?.totalCount ?? 0,
    idle: p?.idleCount ?? 0,
    waiting: p?.waitingCount ?? 0,
    slowQueries: slowCount,
  };
}

export async function dbHealth(): Promise<DbHealth> {
  try {
    const start = performance.now();
    await getWriterPool().query('SELECT 1');
    return { ok: true, latencyMs: Math.round(performance.now() - start) };
  } catch (err) {
    return { ok: false, error: (err as Error).message };
  }
}

export async function closePools(): Promise<void> {
  const closers: Promise<unknown>[] = [writerPool?.end() ?? Promise.resolve()];
  if (replicaPool) closers.push(replicaPool.end());
  await Promise.allSettled(closers);
  writerPool = undefined;
  replicaPool = undefined;
}
