/**
 * Redis clients (L2 cache + queues coordination).
 *
 * Supports:
 *  - single instance via REDIS_URL
 *  - Redis Cluster via REDIS_CLUSTER_NODES (comma separated host:port list)
 *
 * A dedicated connection is used for pub/sub & blocking commands so the main
 * command connection is never starved. ioredis provides automatic reconnection
 * with exponential backoff + jitter out of the box.
 */
import Redis, { Cluster } from 'ioredis';
import { config } from '../config';
import { logger } from '../observability/logger';

export type RedisLike = Redis | Cluster;

let main: RedisLike | undefined;
let subscriber: RedisLike | undefined;
let publisher: RedisLike | undefined;

const commonOpts = {
  maxRetriesPerRequest: 2,
  enableOfflineQueue: false, // fail fast when Redis down → callers degrade gracefully
  retryStrategy: (times: number) => Math.min(1000 * 2 ** times, 30_000) + Math.random() * 200,
  lazyConnect: false,
} as const;

function mkClient(): RedisLike {
  if (config.REDIS_CLUSTER_NODES) {
    const nodes = config.REDIS_CLUSTER_NODES.split(',').map((s) => {
      const [host, port] = s.trim().split(':');
      return { host: host ?? '127.0.0.1', port: Number(port ?? 6379) };
    });
    const cluster = new Cluster(nodes, {
      ...commonOpts,
      scaleReads: 'slave', // read from replicas where safe for cache workload
    });
    cluster.on('error', (e) => logger.error({ err: e }, 'redis cluster error'));
    return cluster;
  }
  const r = new Redis(config.REDIS_URL, {
    ...commonOpts,
    connectTimeout: 3000,
    commandTimeout: 2000,
  });
  r.on('error', (e) => logger.error({ err: e }, 'redis error'));
  return r;
}

export function getRedis(): RedisLike {
  if (!main) main = mkClient();
  return main;
}

/** Dedicated connection for SUBSCRIBE (pub/sub not supported on Cluster in ioredis <5 patterns; we use key-space channel names per instance too). */
export function getRedisSubscriber(): RedisLike {
  if (!subscriber) subscriber = mkClient();
  return subscriber;
}

export function getRedisPublisher(): RedisLike {
  if (!publisher) publisher = mkClient();
  return publisher;
}

export async function redisHealth(): Promise<{ ok: boolean; latencyMs?: number; error?: string }> {
  try {
    const start = performance.now();
    await getRedis().ping();
    return { ok: true, latencyMs: Math.round(performance.now() - start) };
  } catch (err) {
    return { ok: false, error: (err as Error).message };
  }
}

export async function closeRedis(): Promise<void> {
  await Promise.allSettled([main?.quit(), subscriber?.disconnect(), publisher?.quit()]);
  main = undefined;
  subscriber = undefined;
  publisher = undefined;
}
