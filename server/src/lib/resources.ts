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

import type BetterSqlite3 from 'better-sqlite3';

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
      'dedup_hash', 'confirm_status', 'note', 'split_json', 'kind', 'counterparty',
      'category_source', 'related_txn_no', 'is_shared', 'occurred_at',
    ],
    orderBy: 'occurred_at DESC',
    required: ['amount', 'type', 'occurred_at'],
    enums: {
      type: ['expense', 'income'],
      source: ['manual', 'auto_notification', 'recurring', 'import'],
      confirm_status: ['pending', 'confirmed'],
      kind: ['payment', 'transfer', 'red_packet', 'refund', 'auto_debit'],
    },
  },
  {
    path: 'messages',
    table: 'family_messages',
    visibility: 'shared',
    writable: true,
    // v1.9 §4.3 C4：reply_to_id / mentions_json / linked_entity_type / linked_entity_id 随行读写。
    // 其中 linked_entity_* 为服务端托管字段：sync.ts 的 upsertMessage 会忽略客户端在
    // push 里传入的值，只允许 POST /api/family/chat/messages/:id/convert 写入。
    fields: [
      'owner_id', 'author_name', 'content', 'image_url', 'is_pinned', 'seq', 'pinned_by', 'pinned_at', 'edited_at',
      'reply_to_id', 'mentions_json', 'linked_entity_type', 'linked_entity_id',
    ],
    // v1.7：稳定时间线（置顶不参与排序）
    orderBy: 'created_at ASC, id ASC',
    required: ['content'],
  },
  {
    path: 'subscriptions',
    table: 'subscriptions',
    visibility: 'shared',
    writable: true,
    fields: ['name', 'amount', 'billing_cycle', 'next_billing_date', 'remind_days_before', 'is_active',
      'category', 'trial_end_date', 'auto_renew', 'notes'],
    orderBy: 'next_billing_date ASC',
    required: ['name', 'amount', 'billing_cycle', 'next_billing_date'],
    enums: { billing_cycle: ['monthly', 'quarterly', 'yearly', 'weekly'] },
  },
  {
    path: 'assets',
    table: 'assets',
    visibility: 'shared',
    writable: true,
    fields: ['name', 'purchase_price', 'purchase_date', 'useful_life_months', 'salvage_value', 'status', 'depreciation_method', 'warranty_expiry', 'warranty_remind_days', 'warranty_notes'],
    orderBy: 'purchase_date DESC',
    required: ['name', 'purchase_price', 'purchase_date'],
    enums: {
      status: ['active', 'retired', 'sold'],
      depreciation_method: ['straight_line', 'double_declining', 'sum_of_years'],
    },
  },
  {
    path: 'trips',
    table: 'trips',
    visibility: 'shared',
    writable: true,
    fields: ['city_name', 'province', 'country', 'lat', 'lng', 'start_date', 'end_date', 'notes', 'photo_urls_json',
      // v1.7 共享分人展示：owner_id/visibility/rev/companion_ids_json
      'owner_id', 'visibility', 'rev', 'companion_ids_json',
      // v2.0 足迹多状态与交通方式
      'visit_type', 'transport_mode'],
    orderBy: 'start_date DESC',
    required: ['city_name', 'start_date'],
    enums: {
      visibility: ['family', 'self'],
      visit_type: ['residence', 'work', 'travel', 'business', 'transit', 'pass'],
      transport_mode: ['plane', 'train', 'car', 'other'],
    },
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
    enums: { source_type: ['manual', 'auto_oil', 'auto_sub', 'auto_cert', 'auto_bill'] },
  },
  {
    path: 'metrics',
    table: 'daily_metrics',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'metric_date', 'sleep_start', 'sleep_end',
      'sleep_duration_min', 'screen_time_min', 'top_apps_json', 'source',
      // v1.6 手环/健康接入（C）：步数、静息心率、睡眠评分/时长、来源与采集时间（均可空，不补零）
      'steps', 'resting_hr', 'sleep_score', 'sleep_minutes', 'source_device', 'recorded_at',
    ],
    pk: ['owner_id', 'metric_date'],
    orderBy: 'metric_date DESC',
    required: ['metric_date'],
    enums: { source: ['auto', 'manual', 'screenshot_ai', 'huawei_health', 'health_connect', 'csv_import'] },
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
    fields: ['owner_id', 'content', 'source', 'kind', 'image_url', 'url', 'processed_at', 'organize_status'],
    orderBy: 'created_at DESC',
    required: ['content'],
    enums: {
      source: ['share', 'manual'],
      kind: ['text', 'link', 'image_ref'],
      organize_status: ['pending', 'processing', 'done'],
    },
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
    fields: ['owner_id', 'name', 'exam_date', 'review_plan_json', 'node_type', 'notes'],
    orderBy: 'exam_date ASC',
    required: ['name', 'exam_date'],
  },
  {
    path: 'budgets',
    table: 'budgets',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'month', 'category', 'amount', 'period_type', 'period_start', 'period_end'],
    orderBy: 'month DESC, category ASC',
    required: ['month', 'category', 'amount'],
    enums: { period_type: ['month', 'week', 'semester'] },
  },
  {
    path: 'member-settings',
    table: 'member_settings',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'theme', 'font_scale', 'tab_order_json', 'notify_prefs_json',
      'quiet_hours', 'weather_city', 'weather_province', 'weather_district', 'interest_tags_json', 'scene_mode', 'term_start_date',
      'persona_json', 'human_json', 'ai_caps_json', 'home_json', 'music_bg_json',
    ],
    pk: ['owner_id'],
    orderBy: 'updated_at DESC',
    enums: { scene_mode: ['standard', 'student', 'elder', 'work', 'shift', 'family', 'personal'] },
  },
  {
    path: 'wishlist',
    table: 'wishlist_items',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'title', 'url', 'platform', 'current_price',
      'target_price', 'price_history_json', 'status', 'last_checked_at',
      'barcode', 'price_source', 'product_url', 'image_url',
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
    fields: ['owner_id', 'person_name', 'med_name', 'dosage', 'schedule_time', 'last_taken_date', 'taken_slots_json', 'notes', 'is_active',
      // v1.6 余药 / 续方提醒（专用打卡日志表 medication_logs 不在此资源内，由 /api/medication-insights 提供）
      'stock_qty', 'stock_unit', 'dose_per_take', 'refill_remind_days', 'refill_remind'],
    orderBy: 'schedule_time ASC',
    required: ['person_name', 'med_name', 'schedule_time'],
  },
  {
    path: 'packages',
    table: 'packages',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'title', 'carrier', 'tracking_no', 'status', 'notes', 'phone_tail', 'pickup_code', 'pickup_station'],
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
    fields: ['owner_id', 'name', 'qty', 'min_qty', 'category', 'expiry_date', 'location', 'note'],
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
  // ---- 1.6 A 记账准确性：支付事件收件箱（私有；写入走专用 /api/payment-events 路由）----
  {
    path: 'payment-events',
    table: 'payment_events',
    visibility: 'private',
    writable: false,
    fields: [
      'owner_id', 'kind', 'direction', 'status', 'amount_cents', 'needs_amount', 'exclude_from_ledger',
      'channel', 'source', 'package_name', 'merchant', 'counterparty', 'note', 'transaction_no',
      'related_txn_no', 'dedup_hash', 'rule_version', 'raw_text', 'occurred_at', 'resolved_at', 'linked_txn_id',
    ],
    orderBy: 'occurred_at DESC',
    enums: {
      kind: ['payment', 'transfer', 'red_packet', 'refund', 'auto_debit', 'internal_move'],
      direction: ['expense', 'income', 'refund', 'unknown'],
      status: ['pending', 'recorded', 'resolved', 'ignored'],
    },
  },
  // ---- v1.7 家庭共享分人展示与新增功能 ----
  {
    path: 'homework',
    table: 'homework',
    visibility: 'hybrid',
    writable: true,
    fields: [
      'owner_id', 'course_id', 'title', 'description', 'due_date', 'due_time', 'submit_status',
      'resource_url', 'attachment_url', 'submitted_at', 'grade',
    ],
    orderBy: 'created_at ASC',
    required: ['title'],
    enums: { submit_status: ['pending', 'submitted', 'graded'] },
  },
  {
    path: 'shift-templates',
    table: 'shift_templates',
    visibility: 'private',
    writable: true,
    fields: [
      'owner_id', 'name', 'start_time', 'end_time', 'cross_day', 'start_date', 'cycle_days', 'color', 'notes', 'is_active',
    ],
    orderBy: 'created_at ASC',
    required: ['name', 'start_time', 'end_time'],
  },
  {
    path: 'shift-exceptions',
    table: 'shift_exceptions',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'template_id', 'date', 'kind', 'override_start', 'override_end', 'note'],
    orderBy: 'date ASC, created_at ASC',
    required: ['template_id', 'date'],
    enums: { kind: ['swap', 'cancel', 'override'] },
  },
  {
    path: 'task-handoffs',
    table: 'task_handoffs',
    visibility: 'shared',
    writable: false,
    fields: [
      'owner_id', 'assignee_id', 'title', 'source_type', 'source_id', 'due_date', 'note', 'status',
      'version', 'accepted_by', 'receipt_no', 'responded_at',
    ],
    orderBy: 'created_at DESC',
    enums: { status: ['offered', 'accepted', 'declined', 'withdrawn', 'completed'] },
  },
  {
    path: 'trip-participants',
    table: 'trip_participants',
    visibility: 'shared', // 实际可见性跟随父行程（见 sync.ts tripScopeClause）
    writable: true,
    fields: ['trip_id', 'member_id', 'status', 'hidden', 'updated_by'],
    pk: ['trip_id', 'member_id'],
    orderBy: 'created_at ASC',
    required: ['trip_id', 'member_id'],
    enums: { status: ['confirmed', 'declined'] },
  },
  {
    path: 'social-insurance',
    table: 'social_insurance_records',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'year_month', 'item', 'base_amount', 'personal_amount', 'company_amount', 'notes'],
    orderBy: 'year_month DESC, item ASC',
    required: ['year_month', 'item'],
  },
  {
    path: 'campus-cards',
    table: 'campus_cards',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'name', 'card_type', 'balance', 'warn_threshold', 'due_date', 'notes'],
    orderBy: 'created_at DESC',
    required: ['name'],
    enums: { card_type: ['meal', 'water', 'electric', 'library', 'other'] },
  },
  {
    path: 'rental-contracts',
    table: 'rental_contracts',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'title', 'address', 'landlord', 'start_date', 'end_date', 'rent_amount', 'deposit_amount',
      'deposit_status', 'remind_days_before', 'notes'],
    orderBy: 'end_date ASC',
    required: ['title'],
    enums: { deposit_status: ['paid', 'pending', 'refunded'] },
  },
  {
    path: 'loans',
    table: 'loans',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'name', 'loan_type', 'repayment_method', 'principal', 'annual_rate', 'term_months',
      'start_date', 'monthly_payment', 'remaining_principal', 'remind_day', 'notes'],
    orderBy: 'created_at DESC',
    required: ['name'],
    enums: {
      loan_type: ['mortgage', 'car', 'consumer', 'other'],
      repayment_method: ['equal_installment', 'equal_principal'],
    },
  },
  {
    path: 'vehicles',
    table: 'vehicles',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'name', 'plate_no', 'purchase_date', 'insurance_expiry', 'inspection_expiry', 'etc_expiry',
      'maintenance_next_km', 'maintenance_next_date', 'current_km', 'violations_notes', 'notes'],
    orderBy: 'created_at DESC',
    required: ['name'],
  },
  {
    path: 'insurance-policies',
    table: 'insurance_policies',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'name', 'insured_person', 'policy_type', 'annual_premium', 'expiry_date', 'renew_remind_days', 'notes'],
    orderBy: 'expiry_date ASC',
    required: ['name'],
  },
  {
    path: 'gift-records',
    table: 'gift_records',
    visibility: 'private',
    writable: true,
    fields: ['owner_id', 'direction', 'counterparty', 'event_type', 'amount', 'occurred_at', 'return_status', 'remind_date', 'notes'],
    orderBy: 'occurred_at DESC',
    required: ['counterparty', 'occurred_at'],
    enums: {
      direction: ['in', 'out'],
      return_status: ['none', 'pending', 'done'],
    },
  },
  {
    path: 'trip-memories',
    table: 'trip_memories',
    visibility: 'shared', // 实际可见性跟随父行程（见 sync.ts tripScopeClause）
    writable: true,
    fields: ['trip_id', 'owner_id', 'content', 'image_url'],
    orderBy: 'created_at ASC',
    required: ['trip_id'],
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

/* ------------------------------------------------------------------ */
/* v1.9 §4.3 C4：家庭聊天消息的扩展字段规范化与读取时修饰              */
/* ------------------------------------------------------------------ */

/** 服务端托管、不允许客户端经 /api/sync push 直接改写的 family_messages 字段 */
export const FAMILY_MESSAGE_SERVER_MANAGED_FIELDS = ['linked_entity_type', 'linked_entity_id'] as const;

/**
 * 规范化 mentions：接受字符串数组或 JSON 数组字符串，返回去重后的 JSON 数组字符串（无提及时为 '[]'）。
 * 非法输入抛 Error，由 sync.ts 转成 HttpError(400, 'invalid_mentions')。
 */
export function normalizeMentionsJson(value: unknown): string {
  if (value === undefined || value === null || value === '') return '[]';
  let list: unknown = value;
  if (typeof value === 'string') {
    try {
      list = JSON.parse(value);
    } catch {
      throw new Error('mentions_json 不是合法的 JSON 数组');
    }
  }
  if (!Array.isArray(list)) throw new Error('mentions 必须是字符串数组（成员 id 列表）');
  const out: string[] = [];
  for (const item of list) {
    if (typeof item !== 'string') throw new Error('mentions 必须是字符串数组（成员 id 列表）');
    const t = item.trim();
    if (!t) continue;
    if (t.length > 128) throw new Error('mention 单项过长（最多 128 字符）');
    if (!out.includes(t)) out.push(t);
    if (out.length >= 50) break;
  }
  return JSON.stringify(out);
}

/** 读取时把 mentions_json 解析成字符串数组；脏数据安全降级为 []。 */
export function parseMentionsJson(raw: unknown): string[] {
  if (Array.isArray(raw)) return raw.filter((m): m is string => typeof m === 'string');
  if (typeof raw === 'string' && raw.length > 0) {
    try {
      const parsed: unknown = JSON.parse(raw);
      if (Array.isArray(parsed)) return parsed.filter((m): m is string => typeof m === 'string');
    } catch {
      /* ignore */
    }
  }
  return [];
}

/**
 * 解析消息所关联实体的实时状态（供 linked_status 字段使用）。
 * 返回值：handoff → offered/accepted/declined/withdrawn/completed；
 *         todo → open/completed；shopping → open/done；ledger → pending/recorded；
 *         pickup_card → open/accepted/picked_up/closed/withdrawn/expired（卡片不设软删）；
 *         关联实体不存在或已软删 → 'unavailable'；未知类型 → null。
 */
export function resolveLinkedStatus(db: BetterSqlite3.Database, linkedType: string, linkedId: string): string | null {
  try {
    if (linkedType === 'pickup_card') {
      // 代取卡的“实时状态”只由卡片行决定：聊天里只保存引用，打开时重新取。
      // 表可能尚未建立（旧库/未启用代取）→ 视为不可用，不抛错。
      const row = db.prepare('SELECT status FROM pickup_cards WHERE id = ?').get(linkedId) as
        | { status: string }
        | undefined;
      if (!row) return 'unavailable';
      return row.status;
    }
    if (linkedType === 'handoff' || linkedType === 'task_handoff') {
      const row = db.prepare('SELECT status, deleted_at FROM task_handoffs WHERE id = ?').get(linkedId) as
        | { status: string; deleted_at: string | null }
        | undefined;
      if (!row || row.deleted_at) return 'unavailable';
      return row.status;
    }
    if (linkedType === 'todo') {
      const row = db.prepare('SELECT is_completed, deleted_at FROM todos WHERE id = ?').get(linkedId) as
        | { is_completed: number; deleted_at: string | null }
        | undefined;
      if (!row || row.deleted_at) return 'unavailable';
      return row.is_completed ? 'completed' : 'open';
    }
    if (linkedType === 'shopping' || linkedType === 'shopping_item') {
      const row = db.prepare('SELECT is_done, deleted_at FROM shopping_items WHERE id = ?').get(linkedId) as
        | { is_done: number; deleted_at: string | null }
        | undefined;
      if (!row || row.deleted_at) return 'unavailable';
      return row.is_done ? 'done' : 'open';
    }
    if (linkedType === 'ledger' || linkedType === 'transaction') {
      const row = db.prepare('SELECT confirm_status, deleted_at FROM transactions WHERE id = ?').get(linkedId) as
        | { confirm_status: string; deleted_at: string | null }
        | undefined;
      if (!row || row.deleted_at) return 'unavailable';
      return row.confirm_status === 'pending' ? 'pending' : 'recorded';
    }
  } catch {
    return 'unavailable';
  }
  return null;
}

/**
 * 给 family_messages 行补充客户端友好的修饰字段（不修改数据库原值）：
 *  - mentions: string[]（由 mentions_json 解析）
 *  - reply_to: null | { id, unavailable:false, owner_id, author_name, content, image_url, seq, created_at }
 *              | { id, unavailable:true, text:'原消息不可用' }
 *    （被引用消息已软删/不存在/不可见时一律给占位，不泄露原正文）
 *  - reply_unavailable: boolean（= reply_to?.unavailable ?? false）
 *  - linked_status: string | null（实时 join 关联实体状态，见 resolveLinkedStatus；
 *    对私有实体 todo/ledger，仅该实体 owner 或 admin 能看到真实状态，其他成员只看到 'linked'）
 */
export function decorateFamilyMessageRow(
  db: BetterSqlite3.Database,
  row: Record<string, unknown>,
  viewer: { id?: string; role?: string } | null,
): Record<string, unknown> {
  const out: Record<string, unknown> = { ...row };
  out['mentions'] = parseMentionsJson(out['mentions_json']);

  const replyToId = typeof out['reply_to_id'] === 'string' && out['reply_to_id'].length > 0 ? out['reply_to_id'] : null;
  if (!replyToId) {
    out['reply_to'] = null;
    out['reply_unavailable'] = false;
  } else {
    let target:
      | {
          id: string;
          owner_id: string;
          author_name: string;
          content: string;
          image_url: string | null;
          seq: number | null;
          deleted_at: string | null;
          created_at: string;
        }
      | undefined;
    try {
      target = db
        .prepare(
          'SELECT id, owner_id, author_name, content, image_url, seq, deleted_at, created_at FROM family_messages WHERE id = ?',
        )
        .get(replyToId) as typeof target;
    } catch {
      target = undefined;
    }
    // family_messages 为全家可见（无按人可见性规则）；已删除或不存在 → 占位
    if (!target || target.deleted_at) {
      out['reply_to'] = { id: replyToId, unavailable: true, text: '原消息不可用' };
      out['reply_unavailable'] = true;
    } else {
      out['reply_to'] = {
        id: target.id,
        unavailable: false,
        owner_id: target.owner_id,
        author_name: target.author_name,
        content: target.content,
        image_url: target.image_url ?? null,
        seq: target.seq ?? null,
        created_at: target.created_at,
      };
      out['reply_unavailable'] = false;
    }
  }

  const linkedType = typeof out['linked_entity_type'] === 'string' ? out['linked_entity_type'] : null;
  const linkedId = typeof out['linked_entity_id'] === 'string' ? out['linked_entity_id'] : null;
  if (linkedType && linkedId) {
    const status = resolveLinkedStatus(db, linkedType, linkedId);
    // 私有实体（待办/账本）的实时状态只给 owner 或 admin，其他成员只看到 'linked'
    const isPrivateTarget = linkedType === 'todo' || linkedType === 'todo_item' || linkedType === 'ledger' || linkedType === 'transaction';
    if (status !== null && isPrivateTarget && viewer && viewer.role !== 'admin') {
      const table = linkedType === 'todo' ? 'todos' : 'transactions';
      let ownerId: string | null = null;
      try {
        const own = db.prepare(`SELECT owner_id FROM ${table} WHERE id = ?`).get(linkedId) as { owner_id: string } | undefined;
        ownerId = own?.owner_id ?? null;
      } catch {
        ownerId = null;
      }
      out['linked_status'] = viewer.id && ownerId && viewer.id === ownerId ? status : 'linked';
    } else {
      out['linked_status'] = status;
    }
  } else {
    out['linked_status'] = null;
  }
  return out;
}

/** 批量修饰（listRows 用） */
export function decorateFamilyMessageRows(
  db: BetterSqlite3.Database,
  rows: Record<string, unknown>[],
  viewer: { id?: string; role?: string } | null,
): Record<string, unknown>[] {
  return rows.map((r) => decorateFamilyMessageRow(db, r, viewer));
}
