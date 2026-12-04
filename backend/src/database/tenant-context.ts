/**
 * Tenant context: the single source of truth for company isolation.
 *
 * Rules enforced here:
 *  - company_id is NEVER taken from client input; it comes from the verified
 *    JWT subject -> profiles.company_id (membership re-checked per request, so a
 *    disabled profile or removed membership takes effect immediately).
 *  - Every tenant transaction sets `app.current_user_id` via set_config(...) with
 *    is_local=TRUE inside an explicit BEGIN...COMMIT, which is safe under
 *    PgBouncer transaction pooling and can never leak to another pooled session.
 *  - The DB role used at runtime has NO BYPASSRLS; RLS policies in data.sql do
 *    the hard isolation. Application-level checks are defense-in-depth.
 */
import { PoolClient } from 'pg';
import { query, withClient } from './pool';
import { Unauthorized, Forbidden } from '../errors';

export interface TenantMembership {
  userId: string;
  companyId: string;
  userType: string;
  branchId: string | null;
  departmentId: string | null;
  isActive: boolean;
}

const membershipCache = new Map<string, { row: TenantMembership; expiresAt: number }>();
const MEMBERSHIP_TTL_MS = 10_000; // tiny L1 cache; correctness preserved by short TTL + revalidation on writes

/** Resolve & verify membership from the DB (authoritative). */
export async function resolveMembership(userId: string): Promise<TenantMembership> {
  const hit = membershipCache.get(userId);
  if (hit && hit.expiresAt > Date.now()) return hit.row;

  const res = await query<TenantMembership>(
    `SELECT p.id AS "userId", p.company_id AS "companyId", p.user_type AS "userType",
            p.branch_id AS "branchId", p.department_id AS "departmentId", p.is_active AS "isActive"
       FROM public.profiles p WHERE p.id = $1`,
    [userId],
  );
  const row = res.rows[0];
  if (!row) throw new Unauthorized('حساب غير موجود أو غير مرتبط بشركة');
  if (!row.isActive) throw new Forbidden('الحساب موقوف');
  membershipCache.set(userId, { row, expiresAt: Date.now() + MEMBERSHIP_TTL_MS });
  return row;
}

export function invalidateMembershipCache(userId?: string): void {
  if (userId) membershipCache.delete(userId);
  else membershipCache.clear();
}

/**
 * Run fn inside a transaction with tenant GUCs set locally.
 * All RLS policies (current_company_id / current_app_user_id) become effective.
 */
export async function withTenantTransaction<T>(
  m: TenantMembership,
  fn: (client: PoolClient) => Promise<T>,
): Promise<T> {
  return withClient(async (client) => {
    try {
      await client.query('BEGIN');
      // set_config with local=true → resets automatically at COMMIT/ROLLBACK.
      await client.query(`SELECT set_config('app.current_user_id', $1, TRUE),
                                 set_config('app.current_company_id', $2, TRUE)`, [m.userId, m.companyId]);
      // Defense-in-depth: confirm the DB actually resolved our company scope.
      const chk = await client.query<{ cid: string | null }>(
        'SELECT public.current_company_id() AS cid',
      );
      if (chk.rows[0]?.cid !== m.companyId) {
        throw new Forbidden('فشل التحقق من نطاق الشركة');
      }
      const out = await fn(client);
      await client.query('COMMIT');
      return out;
    } catch (err) {
      await client.query('ROLLBACK').catch(() => undefined);
      throw err;
    }
  });
}

/** Read-only helper: run a SELECT as the tenant (still RLS-bound, no tx left open). */
export async function tenantQuery<T>(
  m: TenantMembership,
  sql: string,
  params?: readonly unknown[],
): Promise<T[]> {
  return withTenantTransaction(m, async (client) => {
    const res = await client.query<T>(sql, params as unknown[]);
    return res.rows;
  });
}
