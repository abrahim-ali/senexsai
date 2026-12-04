/**
 * Cache key factory — MANDATORY tenant scoping.
 *
 * Every tenant-scoped key embeds company_id derived ONLY from verified identity
 * (never from client input). Keys are versioned so an entire cache namespace can
 * be invalidated atomically by bumping a version counter (no KEYS/SCAN sweep on
 * the hot path).
 *
 * Layout:
 *   v{ver}:tenant:{company}:{domain}:{...parts}      → tenant data
 *   public:{domain}:{...parts}                        → reference data (countries…)
 *   ver:tenant:{company}:{domain}                     → per-namespace version counters
 */
import { createHash } from 'node:crypto';

export function hashObject(obj: unknown): string {
  return createHash('sha256').update(stableStringify(obj)).digest('hex').slice(0, 16);
}

/** Deterministic JSON stringify (sorted keys) so equal filters ⇒ equal hashes. */
export function stableStringify(value: unknown): string {
  if (value === null || typeof value !== 'object') return JSON.stringify(value) ?? 'null';
  if (Array.isArray(value)) return `[${value.map(stableStringify).join(',')}]`;
  const entries = Object.keys(value as Record<string, unknown>)
    .sort()
    .map((k) => `${JSON.stringify(k)}:${stableStringify((value as Record<string, unknown>)[k])}`);
  return `{${entries.join(',')}}`;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SEG_RE = /^[a-z0-9_:.\-]+$/i;

function assertSafeSegment(s: string, what: string): string {
  if (!SEG_RE.test(s)) throw new Error(`unsafe cache segment for ${what}`);
  return s;
}
function assertUuid(s: string, what: string): string {
  if (!UUID_RE.test(s)) throw new Error(`invalid uuid in cache key: ${what}`);
  return s;
}

export const CacheKeys = {
  /** Version-counter key for a tenant namespace (bump to invalidate whole ns). */
  version: (companyId: string, domain: string) =>
    `ver:tenant:${assertUuid(companyId, 'company')}:${assertSafeSegment(domain, 'domain')}`,

  employeesList: (companyId: string, filter: unknown, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:employees:${hashObject(filter)}`,

  shipmentsList: (companyId: string, filter: unknown, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:shipments:${hashObject(filter)}`,

  shipmentDetail: (companyId: string, id: string, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:shipment:${assertUuid(id, 'id')}`,

  trackingPublic: (trackingNumber: string) =>
    `public:tracking:${assertSafeSegment(trackingNumber, 'tracking')}`,

  permissions: (companyId: string, userId: string) =>
    `v1:tenant:${assertUuid(companyId, 'company')}:permissions:${assertUuid(userId, 'user')}`,

  settings: (companyId: string, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:settings`,

  dashboardStats: (companyId: string, userId: string, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:dashboard:${assertUuid(userId, 'user')}`,

  merchantsList: (companyId: string, filter: unknown, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:merchants:${hashObject(filter)}`,

  branchesList: (companyId: string, ver: number) =>
    `v${ver}:tenant:${assertUuid(companyId, 'company')}:branches`,

  referenceData: (domain: string) => `public:ref:${assertSafeSegment(domain, 'domain')}`,

  jwks: () => 'public:jwks',

  // Security-sensitive namespaces — NEVER cached without user scope:
  refreshTokenLookup: (tokenHash: string) => `sec:refresh:${tokenHash}`, // short TTL, hash only
};

export type TenantDomain =
  | 'employees'
  | 'shipments'
  | 'merchants'
  | 'settings'
  | 'permissions'
  | 'branches'
  | 'dashboard'
  | 'attendance'
  | 'payroll'
  | 'finance';
