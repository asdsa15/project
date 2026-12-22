/**
 * 行程可见性规则（唯一事实来源）：sync 列表/单条读取、AI 上下文聚合、上传图片对象校验共用。
 *
 * 规则：
 *  - visibility 为空 / 'family'（v1.7 之前的历史行、以及默认家庭共享行）→ 家庭历史可见，所有成员可读；
 *  - 'self' → 仅 owner_id 对应的成员本人可见（管理员也不是特权读者）；
 *  - 其它未知取值 → fail-closed，仅 owner_id 本人可见。
 *  - 额外兜底：owner_id 为空的历史家庭行在 visibility 缺失时天然归入家庭可见（由第一条分支覆盖）。
 */
export type TripAccessFields = {
  visibility?: unknown;
  owner_id?: unknown;
};

function clean(value: unknown): string {
  return typeof value === 'string' ? value.trim() : value === null || value === undefined ? '' : String(value).trim();
}

/** 纯函数：判断成员能否读取/看到该行程。 */
export function isTripVisibleToMember(memberId: string, trip: TripAccessFields): boolean {
  const visibility = clean(trip.visibility);
  const owner = clean(trip.owner_id);
  if (visibility === '' || visibility === 'family') return true;
  return owner !== '' && owner === memberId;
}

/**
 * SQL 谓词（与 isTripVisibleToMember 等价）：
 *   COALESCE(visibility, '') IN ('', 'family') OR owner_id = ?
 * 注意：对 visibility 为 'self' 且 owner_id 为空的行，两边均判为不可见（fail-closed）。
 */
export function tripVisibilityWhere(memberId: string, alias = ''): { sql: string; params: [string] } {
  const p = alias ? `${alias}.` : '';
  return {
    sql: `(COALESCE(${p}visibility, '') IN ('', 'family') OR ${p}owner_id = ?)`,
    params: [memberId],
  };
}

/** 子表（同行成员 / 旅行回忆等以 trip_id 关联的表）跟随父行程可见性。 */
export function tripChildVisibilityWhere(memberId: string, tripIdColumn = 'trip_id', tripTable = 'trips'): { sql: string; params: [string] } {
  const inner = tripVisibilityWhere(memberId, '__t');
  return {
    sql: `${tripIdColumn} IN (SELECT __t.id FROM ${tripTable} __t WHERE ${inner.sql})`,
    params: inner.params,
  };
}

/** 合法可见性取值（写入校验 / 资源枚举共用）。 */
export const TRIP_VISIBILITY_VALUES = ['family', 'self'] as const;
