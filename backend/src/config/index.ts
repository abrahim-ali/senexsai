/**
 * Central, validated configuration (Zod). Fail-fast on boot if env is invalid.
 * No secrets are hardcoded anywhere — everything comes from the environment.
 */
import { z } from 'zod';

const bool = (def: boolean) =>
  z
    .enum(['true', 'false', '1', '0'])
    .default(def ? 'true' : 'false')
    .transform((v) => v === 'true' || v === '1');

const int = (min: number, max: number) =>
  z.coerce.number().int().min(min).max(max);

const EnvSchema = z.object({
  NODE_ENV: z.enum(['development', 'test', 'production']).default('development'),
  PORT: int(1, 65535).default(3000),
  HOST: z.string().default('0.0.0.0'),
  INSTANCE_ID: z.string().min(1).default('api-1'),
  LOG_LEVEL: z.enum(['fatal', 'error', 'warn', 'info', 'debug', 'trace', 'silent']).default('info'),

  // ---- PostgreSQL -------------------------------------------------------
  DATABASE_URL: z.string().url(),
  DB_POOL_MAX: int(1, 1000).default(20),
  DB_POOL_IDLE_MS: int(1000, 600_000).default(30_000),
  DB_STATEMENT_TIMEOUT_MS: int(100, 120_000).default(10_000),
  DB_QUERY_TIMEOUT_MS: int(100, 120_000).default(8_000),
  // Optional read replica (used ONLY for explicitly routed analytics queries)
  READ_REPLICA_URL: z.string().url().optional(),
  READ_REPLICA_ENABLED: bool(false),

  // PgBouncer transaction-mode pooler (recommended in production)
  USE_PGBOUNCER: bool(false),

  // ---- Redis ------------------------------------------------------------
  REDIS_URL: z.string().default('redis://127.0.0.1:6379'),
  // For Redis Cluster mode provide comma-separated node list instead
  REDIS_CLUSTER_NODES: z.string().optional(),
  REDIS_MAX_MEMORY_POLICY_EXPECTED: z.string().default('allkeys-lru'),

  // ---- Auth / JWT --------------------------------------------------------
  JWT_ISSUER: z.string().default('abudhiab-api'),
  JWT_AUDIENCE: z.string().default('abudhiab-apps'),
  JWT_ACCESS_TTL_SECONDS: int(60, 3600).default(900), // 15 min access tokens
  JWT_REFRESH_TTL_SECONDS: int(3600, 90 * 86400).default(30 * 86400), // 30 days
  // HS256 secret for dev; production MUST use asymmetric keys via JWKS or a KMS-managed secret
  JWT_SECRET: z.string().min(32).default('dev_only_change_me_dev_only_change_me_32chars!'),

  // Argon2id parameters (OWASP-aligned)
  ARGON2_MEMORY_COST: int(1024, 1_048_576).default(19456), // 19 MiB
  ARGON2_TIME_COST: int(1, 20).default(2),
  ARGON2_PARALLELISM: int(1, 16).default(1),

  // Lockout policy
  LOGIN_MAX_FAILURES: int(3, 20).default(5),
  LOGIN_LOCK_MINUTES: int(1, 1440).default(15),

  // ---- Rate limiting (distributed, Redis-backed) -------------------------
  RATE_LIMIT_MAX: int(1, 1_000_000).default(300),
  RATE_LIMIT_WINDOW_MS: int(1000, 86_400_000).default(60_000),
  AUTH_RATE_LIMIT_MAX: int(1, 1000).default(10), // per IP per window on auth endpoints

  // ---- Cache -------------------------------------------------------------
  CACHE_L1_MAX_ENTRIES: int(0, 1_000_000).default(5000),
  CACHE_L1_DEFAULT_TTL_MS: int(100, 600_000).default(15_000),
  CACHE_L2_DEFAULT_TTL_S: int(1, 86_400).default(300),
  CACHE_VALUE_MAX_BYTES: int(1024, 4_000_000).default(512_000), // 512 KiB cap per value
  CACHE_JITTER_RATIO: z.coerce.number().min(0).max(0.5).default(0.15),
  CACHE_NEGATIVE_TTL_S: int(1, 300).default(20), // cache-penetration protection

  // ---- CORS / edge ---------------------------------------------------------
  CORS_ORIGINS: z.string().default('http://localhost:5173,http://localhost:3000'),
  TRUST_PROXY: bool(true),
  BODY_LIMIT_BYTES: int(1024, 50_000_000).default(1_048_576), // 1 MiB default payload cap

  // ---- Queues / workers -----------------------------------------------------
  WORKER_CONCURRENCY: int(1, 500).default(10),
  QUEUE_MAX_ATTEMPTS: int(1, 20).default(5),
  OUTBOX_POLL_INTERVAL_MS: int(200, 60_000).default(1000),

  // ---- Shutdown ----------------------------------------------------------------
  GRACEFUL_SHUTDOWN_TIMEOUT_MS: int(1000, 120_000).default(15_000),
});

export type AppConfig = z.infer<typeof EnvSchema>;

let cached: AppConfig | undefined;

export function loadConfig(): AppConfig {
  if (cached) return cached;
  const parsed = EnvSchema.safeParse(process.env);
  if (!parsed.success) {
    // Never dump values — only issue paths (some may contain secrets in URLs)
    const issues = parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`);
    throw new Error(`Invalid environment configuration:\n${issues.join('\n')}`);
  }
  const cfg = parsed.data;
  if (cfg.NODE_ENV === 'production') {
    if (cfg.JWT_SECRET.startsWith('dev_only')) {
      throw new Error('Refusing to boot: JWT_SECRET must be set to a strong secret in production');
    }
    if (cfg.DATABASE_URL.includes('dev_only_password')) {
      throw new Error('Refusing to boot: default dev database password detected in production');
    }
  }
  cached = cfg;
  return cfg;
}

export const config = loadConfig();
