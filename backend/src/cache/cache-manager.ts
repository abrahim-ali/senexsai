/**
 * Central multi-level Cache Manager.
 *
 *  L1: bounded in-process Map with TTL + jitter (public/low-sensitivity data only)
 *  L2: Redis (shared across all API instances), versioned keys, tags, metrics
 *
 * Protections built-in:
 *  - Stampede   → single-flight coalescing + distributed lock on rebuild
 *  - Penetration→ negative caching (MISS sentinel with short TTL)
 *  - Avalanche  → random TTL jitter on every write
 *  - Poisoning  → strict key segment validation (cache-keys.ts) + no client-controlled company ids
 *  - Size caps  → per-value byte limit; oversized values are not cached
 *  - Safe serialization → JSON only, prototype-pollution guarded (__proto__ rejected)
 */
import { config } from '../config';
import { logger } from '../observability/logger';
import { getRedis } from './redis';
import { singleFlight } from './locks';

const MISS = Symbol('cache-miss');
type Entry = { v: unknown; exp: number };

// ---------------------------- L1 store --------------------------------------
class L1 {
  private map = new Map<string, Entry>();
  private bytes = 0;
  get(key: string): Entry | undefined {
    const e = this.map.get(key);
    if (!e) return undefined;
    if (e.exp < Date.now()) {
      this.delete(key);
      return undefined;
    }
    return e;
  }
  set(key: string, value: unknown, ttlMs: number, approxBytes: number): void {
    if (this.map.size >= config.CACHE_L1_MAX_ENTRIES) this.evictOne();
    this.delete(key);
    this.map.set(key, { v: value, exp: Date.now() + ttlMs });
    this.bytes += approxBytes;
  }
  delete(key: string): void {
    const e = this.map.get(key);
    if (e) {
      this.bytes -= estimateSize(e.v);
      this.map.delete(key);
    }
  }
  clear(): void {
    this.map.clear();
    this.bytes = 0;
  }
  private evictOne(): void {
    // simple FIFO-ish eviction of the oldest insertion + expired sweep opportunity
    const first = this.map.keys().next();
    if (!first.done) this.delete(first.value);
  }
  get size(): number {
    return this.map.size;
  }
}

function estimateSize(v: unknown): number {
  try {
    return JSON.stringify(v)?.length ?? 0;
  } catch {
    return 1024;
  }
}

function serialize(value: unknown): string | null {
  try {
    return JSON.stringify(value);
  } catch {
    return null;
  }
}
function deserialize(raw: string): unknown | typeof MISS {
  if (raw === '__NEG__') return MISS;
  try {
    const parsed = JSON.parse(raw, (_k, val) => {
      if (val && typeof val === 'object' && '__proto__' in val) {
        throw new Error('prototype pollution attempt in cache payload');
      }
      return val;
    });
    return parsed;
  } catch (err) {
    logger.warn({ err }, 'cache deserialize failed — treating as miss');
    return MISS;
  }
}

function jitteredTtl(ttlSeconds: number): number {
  const j = config.CACHE_JITTER_RATIO;
  const factor = 1 + (Math.random() * 2 - 1) * j;
  return Math.max(1, Math.round(ttlSeconds * factor));
}

// ---------------------------- Metrics ---------------------------------------
export interface CacheMetrics {
  l1Hits: number;
  l2Hits: number;
  misses: number;
  negativeHits: number;
  sets: number;
  invalidations: number;
  errors: number;
  oversizedSkips: number;
  rebuildLockWaits: number;
}
const metrics: CacheMetrics = {
  l1Hits: 0,
  l2Hits: 0,
  misses: 0,
  negativeHits: 0,
  sets: 0,
  invalidations: 0,
  errors: 0,
  oversizedSkips: 0,
  rebuildLockWaits: 0,
};

// ------------------------- Version counters ---------------------------------
const verLocalCache = new Map<string, { v: number; exp: number }>();
const VER_TTL_MS = 5_000;

async function getVersion(nsKey: string): Promise<number> {
  const hit = verLocalCache.get(nsKey);
  if (hit && hit.exp > Date.now()) return hit.v;
  let v = 1;
  try {
    const raw = await getRedis().get(nsKey);
    if (raw) v = Number.parseInt(raw, 10) || 1;
  } catch (err) {
    metrics.errors++;
    logger.debug({ err }, 'redis unavailable for version read; using local default');
  }
  verLocalCache.set(nsKey, { v, exp: Date.now() + VER_TTL_MS });
  return v;
}

/** Bump namespace version ⇒ every previously written key becomes unreachable instantly. */
export async function bumpVersion(companyId: string, domain: string): Promise<void> {
  const nsKey = `ver:tenant:${companyId}:${domain}`;
  try {
    const v = await getRedis().incr(nsKey);
    verLocalCache.set(nsKey, { v, exp: Date.now() + VER_TTL_MS });
    metrics.invalidations++;
  } catch (err) {
    metrics.errors++;
    logger.error({ err, companyId, domain }, 'cache version bump failed (TTL remains safety net)');
  }
}

// ----------------------------- Core ops --------------------------------------
const l1 = new L1();

export async function cacheGet<T>(fullKey: string): Promise<T | undefined> {
  const e = l1.get(fullKey);
  if (e) {
    metrics.l1Hits++;
    return e.v as T;
  }
  try {
    const raw = await getRedis().get(fullKey);
    if (raw === null) {
      metrics.misses++;
      return undefined;
    }
    const val = deserialize(raw);
    if (val === MISS) {
      metrics.negativeHits++;
      // Negative entries stay in L2 only (short TTL) — do NOT promote to L1 long-term
      return undefined;
    }
    metrics.l2Hits++;
    l1.set(fullKey, val, config.CACHE_L1_DEFAULT_TTL_MS, estimateSize(val));
    return val as T;
  } catch (err) {
    metrics.errors++;
    logger.warn({ err }, 'L2 get failed — degrading to origin');
    metrics.misses++;
    return undefined;
  }
}

export async function cacheSet<T>(fullKey: string, value: T, ttlSeconds: number): Promise<void> {
  const json = serialize(value);
  if (json === null) return; // unserializable → skip silently
  if (json.length > config.CACHE_VALUE_MAX_BYTES) {
    metrics.oversizedSkips++;
    return; // never cache oversized values
  }
  metrics.sets++;
  const ttl = jitteredTtl(ttlSeconds);
  l1.set(fullKey, value, Math.min(ttl * 1000, config.CACHE_L1_DEFAULT_TTL_MS), json.length);
  try {
    await getRedis().set(fullKey, json, 'EX', ttl);
  } catch (err) {
    metrics.errors++;
    logger.warn({ err }, 'L2 set failed — continuing without shared cache');
  }
}

export async function cacheDelete(...fullKeys: string[]): Promise<void> {
  for (const k of fullKeys) l1.delete(k);
  try {
    if (fullKeys.length) await getRedis().unlink(...fullKeys);
    metrics.invalidations++;
  } catch (err) {
    metrics.errors++;
    logger.warn({ err }, 'L2 delete failed');
  }
}

/**
 * Pattern deletion WITHOUT blocking Redis: SCAN cursor (COUNT-bounded) + UNLINK.
 * Used for tag-based invalidation fallback. Never use KEYS.
 */
export async function cacheDeleteByPattern(pattern: string, opts?: { count?: number }): Promise<number> {
  const redis = getRedis();
  let cursor = '0';
  let deleted = 0;
  const batch: string[] = [];
  do {
    let res: [string, string[]];
    try {
      res = (await redis.scan(cursor, 'MATCH', pattern, 'COUNT', opts?.count ?? 200)) as [string, string[]];
    } catch (err) {
      metrics.errors++;
      logger.warn({ err }, 'scan failed during pattern delete');
      break;
    }
    const [next, keys] = res;
    cursor = next;
    for (const k of keys) {
      batch.push(k);
      l1.delete(k);
      if (batch.length >= 200) {
        await redis.unlink(...batch).catch(() => undefined);
        deleted += batch.length;
        batch.length = 0;
        await sleepBetween();
      }
    }
  } while (cursor !== '0');
  if (batch.length) {
    await redis.unlink(...batch).catch(() => undefined);
    deleted += batch.length;
  }
  metrics.invalidations++;
  return deleted;
}

function sleepBetween(): Promise<void> {
  return new Promise((r) => setTimeout(r, 5)); // yield so we never hog Redis
}

/**
 * getOrSet with stampede protection:
 *  1. check cache
 *  2. single-flight within instance
 *  3. distributed lock around origin fetch (one DB rebuild cluster-wide)
 *  4. negative-cache misses (penetration protection)
 */
export async function cacheGetOrSet<T>(
  fullKey: string,
  loader: () => Promise<T | null | undefined>,
  opts: { ttlSeconds: number; negativeTtlSeconds?: number; sharedRebuild?: boolean },
): Promise<T | undefined> {
  const hit = await cacheGet<T>(fullKey);
  if (hit !== undefined) return hit;

  return singleFlight(fullKey, async () => {
    // Re-check after entering flight (another waiter may have filled it)
    const again = await cacheGet<T>(fullKey);
    if (again !== undefined) return again;

    let value: T | null | undefined;
    if (opts.sharedRebuild) {
      const lockKey = `rebuild:${fullKey.slice(-120)}`;
      const locked = await acquireRebuildLock(lockKey);
      if (!locked) {
        metrics.rebuildLockWaits++;
        // brief wait then serve from cache or origin directly
        await sleepBetween();
        const later = await cacheGet<T>(fullKey);
        if (later !== undefined) return later;
      }
      try {
        value = await loader();
      } finally {
        if (locked) await releaseRebuildLock(lockKey);
      }
    } else {
      value = await loader();
    }

    if (value === null || value === undefined) {
      // negative caching
      const negTtl = opts.negativeTtlSeconds ?? config.CACHE_NEGATIVE_TTL_S;
      try {
        await getRedis().set(fullKey, '__NEG__', 'EX', jitteredTtl(negTtl));
      } catch {
        /* ignore */
      }
      return undefined;
    }
    await cacheSet(fullKey, value, opts.ttlSeconds);
    return value;
  });
}

async function acquireRebuildLock(key: string): Promise<boolean> {
  try {
    const ok = await getRedis().set(`lock:${key}`, '1', 'PX', 8000, 'NX');
    return ok === 'OK';
  } catch {
    return true; // Redis down → allow origin fetch (degrade, don't block)
  }
}
async function releaseRebuildLock(key: string): Promise<void> {
  try {
    await getRedis().del(`lock:${key}`);
  } catch {
    /* ignore */
  }
}

// ------------------------------ Tags ----------------------------------------
// Tag → set of member keys stored in Redis SETs. Invalidating a tag deletes members.
// Keys include hash tags {} so tag sets live on same slot where cluster is used.

export async function tagAdd(tagName: string, key: string, ttlSeconds: number): Promise<void> {
  const tagKey = `tag:${tagName}`;
  try {
    const redis = getRedis();
    await redis.sadd(tagKey, key);
    await redis.expire(tagKey, Math.max(ttlSeconds, 60) + 3600);
  } catch (err) {
    metrics.errors++;
    logger.debug({ err }, 'tag add failed');
  }
}

export async function invalidateTag(tagName: string): Promise<void> {
  const tagKey = `tag:${tagName}`;
  try {
    const redis = getRedis();
    const members = await redis.smembers(tagKey);
    if (members.length) {
      for (const m of members) l1.delete(m);
      await redis.unlink(...members);
    }
    await redis.del(tagKey);
    metrics.invalidations++;
  } catch (err) {
    metrics.errors++;
    logger.warn({ err, tagName }, 'tag invalidation failed — relying on TTL/version bump');
  }
}

// --------------------------- Warming / metrics -------------------------------
export async function warm(keysAndLoaders: Array<{ key: string; loader: () => Promise<unknown>; ttl: number }>): Promise<number> {
  let n = 0;
  for (const item of keysAndLoaders) {
    try {
      const v = await item.loader();
      if (v !== null && v !== undefined) {
        await cacheSet(item.key, v, item.ttl);
        n++;
      }
    } catch (err) {
      logger.warn({ err }, 'warm failed for one key');
    }
  }
  logger.info({ warmed: n }, 'cache warming pass complete');
  return n;
}

export function cacheMetrics(): CacheMetrics & {
  l1Size: number;
  hitRate: number;
} {
  const total = metrics.l1Hits + metrics.l2Hits + metrics.misses;
  return {
    ...metrics,
    l1Size: l1.size,
    hitRate: total === 0 ? 0 : (metrics.l1Hits + metrics.l2Hits) / total,
  };
}

export function resetCacheForTests(): void {
  l1.clear();
  verLocalCache.clear();
}
