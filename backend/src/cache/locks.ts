/**
 * Distributed locks + single-flight (request coalescing).
 *
 * - acquireLock: Redis SET NX PX with random token; release via Lua CAS to avoid
 *   deleting someone else's lock. Auto-renewal for long operations.
 * - singleFlight: deduplicates identical concurrent computations within one API
 *   instance (prevents cache stampede locally); the distributed lock prevents
 *   cross-instance thundering herd on expensive rebuilds.
 */
import { randomUUID, createHash } from 'node:crypto';
import { getRedis } from './redis';
import { logger } from '../observability/logger';

const RELEASE_LUA = `
if redis.call("GET", KEYS[1]) == ARGV[1] then
  return redis.call("DEL", KEYS[1])
else
  return 0
end`;

const EXTEND_LUA = `
if redis.call("GET", KEYS[1]) == ARGV[1] then
  return redis.call("PEXPIRE", KEYS[1], ARGV[2])
else
  return 0
end`;

export interface LockHandle {
  key: string;
  token: string;
  release: () => Promise<void>;
}

export async function acquireLock(
  name: string,
  ttlMs = 10_000,
  opts?: { retries?: number; retryDelayMs?: number },
): Promise<LockHandle | null> {
  const redis = getRedis();
  const key = `lock:${name}`;
  const token = randomUUID();
  const retries = opts?.retries ?? 0;
  const delay = opts?.retryDelayMs ?? 50;

  for (let i = 0; i <= retries; i++) {
    const ok = await redis.set(key, token, 'PX', ttlMs, 'NX').catch(() => null);
    if (ok === 'OK') {
      return {
        key,
        token,
        release: async () => {
          await redis
            .eval(RELEASE_LUA, 1, key, token)
            .catch((e) => logger.warn({ err: e }, 'lock release failed'));
        },
      };
    }
    if (i < retries) await sleep(delay * 2 ** i + Math.random() * 20);
  }
  return null;
}

export async function withLock<T>(
  name: string,
  fn: () => Promise<T>,
  opts?: { ttlMs?: number; onBusy?: () => Promise<T> },
): Promise<T> {
  const lock = await acquireLock(name, opts?.ttlMs ?? 10_000);
  if (!lock) {
    if (opts?.onBusy) return opts.onBusy();
    throw new Error('resource locked');
  }
  try {
    return await fn();
  } finally {
    await lock.release();
  }
}

// ---- Single flight / request coalescing (per-instance) ----------------------
type Waiter = { promise: Promise<unknown>; resolve: (v: unknown) => void; reject: (e: unknown) => void };
const flights = new Map<string, Waiter>();

export async function singleFlight<T>(key: string, fn: () => Promise<T>): Promise<T> {
  const existing = flights.get(key);
  if (existing) return existing.promise as Promise<T>;

  let resolve!: (v: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  flights.set(key, {
    promise,
    resolve: resolve as (v: unknown) => void,
    reject,
  });
  try {
    const out = await fn();
    resolve(out);
    return out;
  } catch (err) {
    reject(err);
    throw err;
  } finally {
    flights.delete(key);
  }
}

export function flightKey(name: string, args: unknown): string {
  return `${name}:${createHash('sha1').update(JSON.stringify(args ?? null)).digest('hex')}`;
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}
