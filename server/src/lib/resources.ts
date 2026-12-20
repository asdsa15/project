/**
 * 资源注册表：定义每张业务表的可见性、同步行为与可写字段。
 *
 * 可见性五种：
 *  - 'shared'                  全家共享，全员可读写
 *  - 'private'                 各自私有，按 owner_id 隔离
 *  - 'hybrid'                  私有表，但 owner_id 为空的行表示"共享事件生成"（如自动油价待办），全家可见
 *  - 'owner_write_family_read' 本人可读写，家人只读可见（如课表 courses）
 *  - 'server'                  服务器生成，客户端只读（简报）
 */

export type Visibility = 'shared' | 'private' | 'hybrid' | 'owner_write_family_read' | 'server';

export type ResourceDef = {
  /** URL 路径名 */
  path: string;
  /** SQLite 表名 */
  table: string;
  visibility: Visibility;
  /** 是否允许客户端写入 */
  writable: boolean;
  /** 业务字段白名单（不含 id/created_at/updated_at/deleted_at，这些由服务端维护） */
  fields: readonly string[];
  /** 主键字段：daily_metrics 用复合主键 */
  pk?: readonly string[];
  /** 排序字段 */
  orderBy?: string;
  /**
   * 插入时必填的业务字段（对应 SQLite 的 NOT NULL 且无默认值）。
   * 提前声明能让客户端在本地就拦住错误，而不是等服务端 400。
   */
  required?: readonly string[];
  /** 枚举字段的合法取值（对应 SQLite CHECK 约束） */
  enums?: Readonly<Record<string, readonly string[]>>;
};

const AUDIT = ['id', 'created_at', 'updated_at', 'deleted_at'] as const;

/** 该资源是否真的有一列名为 id（daily_metrics 用复合主键，没有 id 列） */
export function hasIdColumn(def: ResourceDef): boolean {
  return !def.pk || def.pk.includes('id');
}

/** 该资源用于定位单行的主键列 */
export function pkColumns(def: ResourceDef): readonly string[] {
  return def.pk ?? ['id'];
}

/** 把 URL 路径里的 id 解析成复合主键值数组（复合主键用 | 分隔） */
export function parsePkValue(def: ResourceDef, id: string): unknown[] {
  const pkCols = pkColumns(def);
  if (pkCols.length > 1) {
    const parts = id.split('|');
    if (parts.length !== pkCols.length) {
      throw new Error(`复合主键需用 | 分隔 ${pkCols.length} 段：${pkCols.join('|')}`);
    }
    return parts;
  }
  return [id];
}

export const RESOURCES: readonly ResourceDef[] = [
  {
    path: 'briefings',
    table: 'daily_briefings',
    visibility: 'server',
    writable: false,
    fields: [
      'owner_id', 'brief_date', 'city', 'province', 'district', 'topics_json',
      'oil_price_json', 'ai_deals_json', 'news_summary_json', 'topic_focus_json', 'weather_tip', 'weather_meta_json', 'status',
    ],
    orderBy: 'brief_date DESC',
  },
  {
    path: 'transactions',
    table: 'transactions',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'amount', 'type', 'category', 'trip_id', 'source',
      'dedup_hash', 'confirm_status', 'note', 'split_json', 'occurred_at',
    ],
    orderBy: 'occurred_at DESC',
    required: ['amount', 'type', 'occurred_at'],
    enums: {
      type: ['expense', 'income'],
      source: ['manual', 'auto_notification', 'recurring', 'import'],
      confirm_status: ['pending', 'confirmed'],
    },
  },
  {
    path: 'messages',
    table: 'family_messages',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'author_name', 'content', 'image_url', 'is_pinned'],
    orderBy: 'is_pinned DESC, created_at DESC',
    required: ['content'],
  },
  {
    path: 'subscriptions',
    table: 'subscriptions',
    visibility: 'shared',
    writable: true,
    fields: ['name', 'amount', 'billing_cycle', 'next_billing_date', 'remind_days_before', 'is_active'],
    orderBy: 'next_billing_date ASC',
    required: ['name', 'amount', 'billing_cycle', 'next_billing_date'],
    enums: { billing_cycle: ['monthly', 'quarterly', 'yearly', 'weekly'] },
  },
  {
    path: 'assets',
    table: 'assets',
    visibility: 'shared',
    writable: true,
    fields: ['name', 'purchase_price', 'purchase_date', 'useful_life_months', 'salvage_value', 'status'],
    orderBy: 'purchase_date DESC',
    required: ['name', 'purchase_price', 'purchase_date'],
    enums: { status: ['active', 'retired', 'sold'] },
  },
  {
    path: 'trips',
    table: 'trips',
    visibility: 'shared',
    writable: true,
    fields: ['city_name', 'province', 'country', 'lat', 'lng', 'start_date', 'end_date', 'notes', 'photo_urls_json'],
    orderBy: 'start_date DESC',
    required: ['city_name', 'start_date'],
  },
  {
    path: 'certificates',
    table: 'certificates',
    visibility: 'shared',
    writable: true,
    fields: ['name', 'cert_type', 'expiry_date', 'remind_days_before', 'notes'],
    orderBy: 'expiry_date ASC',
    required: ['name', 'expiry_date'],
  },
  {
    path: 'goals',
    table: 'goals',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'title', 'goal_type', 'target_value', 'current_value', 'unit', 'deadline', 'status'],
    orderBy: 'created_at DESC',
    required: ['title', 'goal_type', 'target_value'],
    enums: {
      goal_type: ['finance', 'sleep', 'screen', 'milestone'],
      status: ['active', 'done', 'archived'],
    },
  },
  {
    path: 'todos',
    table: 'todos',
    visibility: 'hybrid',
    writable: true,
    fields: [
      'owner_id', 'title', 'goal_id', 'course_id', 'assignee_id', 'source_type', 'source_key',
      'is_top_focus', 'due_date', 'is_completed',
    ],
    orderBy: 'is_completed ASC, created_at DESC',
    required: ['title'],
    enums: { source_type: ['manual', 'auto_oil', 'auto_sub', 'auto_cert'] },
  },
  {
    path: 'metrics',
    table: 'daily_metrics',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'metric_date', 'sleep_start', 'sleep_end',
      'sleep_duration_min', 'screen_time_min', 'top_apps_json', 'source',
    ],
    pk: ['owner_id', 'metric_date'],
    orderBy: 'metric_date DESC',
    required: ['metric_date'],
    enums: { source: ['auto', 'manual'] },
  },
  {
    path: 'reports',
    table: 'weekly_reports',
    visibility: 'private',
    writable: false,
    fields: ['owner_id', 'week_start_date', 'summary_markdown'],
    orderBy: 'week_start_date DESC',
  },
  {
    path: 'inbox',
    table: 'inbox',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'content', 'source', 'kind', 'image_url', 'url', 'processed_at'],
    orderBy: 'created_at DESC',
    required: ['content'],
    enums: { source: ['share', 'manual'], kind: ['text', 'link', 'image_ref'] },
  },
  {
    path: 'courses',
    table: 'courses',
    visibility: 'owner_write_family_read',
    writable: true,
    fields: [
      'owner_id', 'name', 'teacher', 'location', 'weekday',
      'start_period', 'end_period', 'start_week', 'end_week', 'parity', 'color',
    ],
    orderBy: 'weekday ASC, start_period ASC',
    required: ['name', 'weekday', 'start_period', 'end_period'],
    enums: { parity: ['all', 'odd', 'even'] },
  },
  {
    path: 'exams',
    table: 'exams',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'name', 'exam_date', 'review_plan_json', 'notes'],
    orderBy: 'exam_date ASC',
    required: ['name', 'exam_date'],
  },
  {
    path: 'budgets',
    table: 'budgets',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'month', 'category', 'amount'],
    orderBy: 'month DESC, category ASC',
    required: ['month', 'category', 'amount'],
  },
  {
    path: 'member-settings',
    table: 'member_settings',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'theme', 'font_scale', 'tab_order_json', 'notify_prefs_json',
      'quiet_hours', 'weather_city', 'weather_province', 'weather_district', 'interest_tags_json', 'scene_mode', 'term_start_date',
    ],
    pk: ['owner_id'],
    orderBy: 'updated_at DESC',
    enums: { scene_mode: ['standard', 'student', 'elder'] },
  },
  {
    path: 'wishlist',
    table: 'wishlist_items',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'title', 'url', 'platform', 'current_price',
      'target_price', 'price_history_json', 'status', 'last_checked_at',
    ],
    orderBy: 'created_at DESC',
    required: ['title'],
    enums: { status: ['watching', 'bought', 'dropped'] },
  },
  {
    path: 'events',
    table: 'family_events',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'title', 'event_date', 'lunar_flag', 'repeat_yearly', 'category', 'notes'],
    orderBy: 'event_date ASC',
    required: ['title', 'event_date'],
  },
  {
    path: 'shopping',
    table: 'shopping_items',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'title', 'qty', 'added_by', 'claimed_by', 'is_done', 'source_recipe_id', 'from_pantry'],
    orderBy: 'is_done ASC, created_at DESC',
    required: ['title'],
  },
  {
    path: 'chores',
    table: 'chores',
    visibility: 'shared',
    writable: true,
    fields: ['title', 'rotation_json', 'week_anchor', 'notes'],
    orderBy: 'created_at ASC',
    required: ['title', 'rotation_json', 'week_anchor'],
  },
  {
    path: 'grades',
    table: 'grades',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'course_name', 'score', 'credit', 'semester'],
    orderBy: 'semester DESC, created_at DESC',
    required: ['course_name', 'score', 'credit'],
  },
  {
    path: 'medications',
    table: 'medications',
    visibility: 'owner_write_family_read',
    writable: true,
    fields: ['owner_id', 'person_name', 'med_name', 'dosage', 'schedule_time', 'last_taken_date', 'taken_slots_json', 'notes', 'is_active'],
    orderBy: 'schedule_time ASC',
    required: ['person_name', 'med_name', 'schedule_time'],
  },
  {
    path: 'packages',
    table: 'packages',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'title', 'carrier', 'tracking_no', 'status', 'notes'],
    orderBy: 'created_at DESC',
    required: ['title', 'tracking_no'],
    enums: { status: ['in_transit', 'pickup', 'delivered'] },
  },
  // ---- 1.4.9 家庭厨房（全部 shared：全家可见、可读写；owner_id 仅作记录人留痕）----
  {
    path: 'pantry-items',
    table: 'pantry_items',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'name', 'qty', 'category', 'expiry_date', 'location', 'note'],
    orderBy: 'created_at DESC',
    required: ['name'],
  },
  {
    path: 'recipes',
    table: 'recipes',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'name', 'category', 'ingredients_json', 'steps', 'notes', 'is_favorite'],
    orderBy: 'created_at DESC',
    required: ['name'],
  },
  {
    path: 'meal-plans',
    table: 'meal_plans',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'plan_date', 'meal_type', 'title', 'recipe_id', 'notes'],
    orderBy: 'plan_date ASC',
    required: ['plan_date', 'meal_type', 'title'],
    enums: { meal_type: ['breakfast', 'lunch', 'dinner'] },
  },
  {
    path: 'ingredient-aliases',
    table: 'ingredient_aliases',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'alias', 'canonical'],
    orderBy: 'created_at ASC',
    required: ['alias', 'canonical'],
  },
  // ---- 1.5.1 记账与协作（周期记账 / 家庭相册 / 专注记录）----
  {
    path: 'recurring-rules',
    table: 'recurring_rules',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'name', 'amount', 'type', 'category', 'note',
      'day_of_month', 'start_date', 'end_date', 'is_active',
    ],
    orderBy: 'day_of_month ASC',
    required: ['name', 'amount', 'type', 'day_of_month', 'start_date'],
    enums: { type: ['expense', 'income'] },
  },
  {
    path: 'family-photos',
    table: 'family_photos',
    visibility: 'shared',
    writable: true,
    fields: ['owner_id', 'caption', 'photo_url', 'taken_at'],
    orderBy: 'taken_at DESC, created_at DESC',
    required: ['photo_url'],
  },
  {
    path: 'focus-sessions',
    table: 'focus_sessions',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'task', 'started_at', 'ended_at', 'duration_sec', 'note'],
    orderBy: 'started_at DESC',
    required: ['started_at'],
  },
] as const;

export function findResource(path: string): ResourceDef | undefined {
  return RESOURCES.find((r) => r.path === path);
}

/** 允许出现在 API 响应/请求体中的字段（业务字段 + 审计字段，无 id 列的表剔除 id） */
export function allColumns(def: ResourceDef): string[] {
  const audit = hasIdColumn(def) ? AUDIT : AUDIT.filter((c) => c !== 'id');
  return [...def.fields, ...audit];
}

/**
 * 插入/更新前本地校验：必填字段不能缺，枚举字段必须在允许值内。
 * 让客户端拿到可读的 400，而不是 SQLite 的 CHECK constraint failed。
 *
 * @param opts.requireAll 更新时为 false —— 必填字段已存在于库中，不要求客户端重复传。
 */
export function validateInput(
  def: ResourceDef,
  input: Record<string, unknown>,
  opts: { requireAll?: boolean } = {},
): string[] {
  const problems: string[] = [];
  const requireAll = opts.requireAll ?? true;

  if (requireAll) {
    for (const field of def.required ?? []) {
      const v = input[field];
      if (v === undefined || v === null || v === '') {
        problems.push(`缺少必填字段 ${field}`);
      }
    }
  }

  for (const [field, allowed] of Object.entries(def.enums ?? {})) {
    const v = input[field];
    if (v === undefined || v === null) continue;
    if (typeof v !== 'string' || !allowed.includes(v)) {
      problems.push(`${field} 必须是 ${allowed.join(' / ')} 之一，收到 ${JSON.stringify(v)}`);
    }
  }

  return problems;
}
