/**
 * LifeOS 2.6.x · 家庭代取状态卡路由（/api/pickup-cards）
 *
 * 入口：
 *   POST /api/pickup-cards/preview     货主预览（只返回脱敏后的可共享字段与可选包裹状态）
 *   POST /api/pickup-cards             货主从本人包裹创建共享代取卡
 *   GET  /api/pickup-cards             列表（货主/接手人/待接手的 open 卡）
 *   GET  /api/pickup-cards/active?package_id=…  货主按当前包裹查活动代取卡（有卡直达，无卡再创建）
 *   GET  /api/pickup-cards/:id         详情（按卡号读取最新状态；进入详情把当前查看者的提醒标为已看）
 *   POST /api/pickup-cards/:id/share       货主把卡片引用发到家庭群（幂等；只带引用与允许的脱敏摘要；
 *                                          创建成功而聊天发送失败后，只重发同一引用即可）
 *   POST /api/pickup-cards/:id/accept      接手（首个成功，其余 409 + 最新安全卡）
 *   POST /api/pickup-cards/:id/feedback    接手人反馈“我已取”
 *   POST /api/pickup-cards/:id/urge        货主催办（每阶段一次，幂等）
 *   POST /api/pickup-cards/:id/withdraw    货主撤回
 *   POST /api/pickup-cards/:id/self-pickup 货主改为自取
 *   POST /api/pickup-cards/:id/confirm     货主确认取件
 *   POST /api/pickup-cards/:id/close       货主显式结束
 *
 * 所有写动作请求体：{ expected_version: number }（严格白名单；不接收任何包裹凭证字段）。
 * 身份来自全局 onRequest 鉴权钩子写入的 req.member；本模块不信任任何 body 里的 owner_id / member_id。
 */
import type { FastifyInstance, FastifyReply } from 'fastify';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { publishAfterCommit, familyMessageEvent } from '../lib/event-bus.js';
import { decorateFamilyMessageRow } from '../lib/resources.js';
import {
  acceptPickupCard,
  buildPickupCardView,
  canViewPickupCard,
  closePickupCard,
  confirmPickupCard,
  ensurePickupCardsSchema,
  expirePickupCards,
  getPickupCardRow,
  isActivePickupStatus,
  markPickupCardPickedUp,
  markPickupRemindersSeen,
  normalizePickupDeadline,
  reconcilePickupCards,
  sanitizePickupNote,
  sanitizePickupStation,
  sanitizePickupTitle,
  sharePickupCardToFamilyChat,
  switchPickupCardToSelf,
  urgePickupCard,
  withdrawPickupCard,
  PICKUP_CARD_STATUSES,
  type PickupCardActionResult,
  type PickupCardRow,
} from '../lib/pickup-cards.js';

type Db = ReturnType<typeof getDb>;

interface PackageLite {
  id: string;
  title: string;
  status: 'in_transit' | 'pickup' | 'delivered';
  pickup_station: string | null;
}

const CardFields = {
  title: z.string().max(200).optional().nullable(),
  station: z.string().max(200).optional().nullable(),
  note: z.string().max(500).optional().nullable(),
  pickup_by: z.string().trim().max(64).optional().nullable(),
};

const PreviewBody = z
  .object({
    package_id: z.string().trim().min(1, 'package_id 不能为空').max(128),
    ...CardFields,
  })
  .strict();

const CreateBody = z
  .object({
    package_id: z.string().trim().min(1, 'package_id 不能为空').max(128),
    title: z.string().max(200).optional().nullable(),
    station: z.string().max(200).optional().nullable(),
    note: z.string().max(500).optional().nullable(),
    pickup_by: z.string().trim().min(10, 'pickup_by 必须是合法日期时间').max(64),
    family_message_id: z.string().trim().min(1).max(128).optional().nullable(),
  })
  .strict();

const ActionBody = z
  .object({
    expected_version: z
      .number({ required_error: 'expected_version 不能为空', invalid_type_error: 'expected_version 必须为整数' })
      .int('expected_version 必须为整数')
      .positive('expected_version 必须为正整数'),
  })
  .strict();

const ActiveQuery = z
  .object({
    package_id: z.string().trim().min(1, 'package_id 不能为空').max(128),
  })
  .strict();

/** 分享接口不接收任何字段：引用、摘要都只从已脱敏的卡片行派生。 */
const ShareBody = z.object({}).strict();

const ListQuery = z
  .object({
    status: z.enum(PICKUP_CARD_STATUSES).optional(),
    role: z.enum(['all', 'owner', 'assignee', 'open']).default('all'),
    limit: z.coerce.number().int().min(1).max(200).default(100),
  })
  .strict();

function sendInvalid(reply: FastifyReply, error: z.ZodError, code = 'invalid_body'): FastifyReply {
  const message =
    error.issues.map((i) => `${i.path.join('.') || 'body'}: ${i.message}`).join('; ') || '请求不合法';
  return reply.code(400).send({ error: code, message });
}

function findOwnedPackage(db: Db, ownerId: string, packageId: string): PackageLite | undefined {
  return db
    .prepare(
      `SELECT id, title, status, pickup_station
         FROM packages
        WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
    )
    .get(packageId, ownerId) as PackageLite | undefined;
}

function findActiveCardForPackage(db: Db, ownerId: string, packageId: string): PickupCardRow | undefined {
  return db
    .prepare(
      `SELECT * FROM pickup_cards
        WHERE owner_id = ? AND package_id = ? AND status IN ('open','accepted','picked_up')
        ORDER BY created_at DESC, id DESC LIMIT 1`,
    )
    .get(ownerId, packageId) as PickupCardRow | undefined;
}

/** 预览默认截止时间：北京时间“次日 20:00”。 */
function suggestedPickupDeadline(now: Date): string {
  const sh = new Date(now.getTime() + 8 * 3600_000);
  return new Date(
    Date.UTC(sh.getUTCFullYear(), sh.getUTCMonth(), sh.getUTCDate() + 1, 12, 0, 0, 0),
  ).toISOString();
}

interface CardFieldInput {
  title?: string | null;
  station?: string | null;
  note?: string | null;
  pickup_by?: string | null;
}

type BuiltCardFields =
  | {
      ok: true;
      title: string;
      station: string | null;
      note: string | null;
      pickup_by: string;
      redacted: { title: boolean; station: boolean; note: boolean };
    }
  | { ok: false; message: string };

/** 把包裹 + 货主选择投影成仅含安全字段的共享卡内容；原始标题/驿站/备注不进入结果。 */
function buildCardFields(pkg: PackageLite, input: CardFieldInput, now: Date): BuiltCardFields {
  const rawTitle = input.title && input.title.trim() ? input.title : pkg.title;
  const title = sanitizePickupTitle(rawTitle);

  const rawStation = input.station === undefined ? pkg.pickup_station : input.station;
  const station = sanitizePickupStation(rawStation ?? null);

  const note =
    input.note === undefined || input.note === null
      ? { value: null, redacted: false }
      : sanitizePickupNote(input.note);

  const deadlineRaw =
    input.pickup_by && input.pickup_by.trim() ? input.pickup_by : suggestedPickupDeadline(now);
  const pickupBy = normalizePickupDeadline(deadlineRaw);
  if (!pickupBy) {
    return {
      ok: false,
      message: 'pickup_by 必须是合法日期时间（YYYY-MM-DD、YYYY-MM-DD HH:mm 或带时区的 ISO8601）',
    };
  }

  return {
    ok: true,
    title: title.value,
    station: station.value,
    note: note.value,
    pickup_by: pickupBy,
    redacted: {
      title: title.redacted,
      station: station.redacted,
      note: note.redacted === true,
    },
  };
}

function reminderPayload(row: PickupCardRow, reminder: NonNullable<Extract<PickupCardActionResult, { ok: true }>['reminder']>) {
  return {
    ...reminder,
    pending:
      isActivePickupStatus(row.status) &&
      row.status === reminder.stage &&
      reminder.cancelled_at === null &&
      reminder.seen_at === null,
  };
}

type ActionFn = (
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
) => PickupCardActionResult;

function registerAction(app: FastifyInstance, path: string, action: ActionFn): void {
  app.post(path, async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const id = String((req.params as { id?: string }).id ?? '');
    const parsed = ActionBody.safeParse(req.body ?? {});
    if (!parsed.success) return sendInvalid(reply, parsed.error);

    const db = getDb();
    ensurePickupCardsSchema(db);
    const result = action(db, id, member.id, parsed.data.expected_version);
    if (!result.ok) {
      const payload: Record<string, unknown> = { error: result.error, message: result.message };
      // 冲突/最新结果只投影为安全视图；非参与者拿不到 owner_context / 提醒 / 可操作位。
      if (result.card) {
        payload['card'] = buildPickupCardView(db, result.card, member.id, { conflictSafe: true });
      }
      return reply.code(result.status).send(payload);
    }
    const payload: Record<string, unknown> = {
      card: buildPickupCardView(db, result.card, member.id),
    };
    if (result.reminder) payload['reminder'] = reminderPayload(result.card, result.reminder);
    if (result.deduped !== undefined) payload['deduped'] = result.deduped;
    return reply.code(200).send(payload);
  });
}

export function registerPickupCardsRoutes(app: FastifyInstance): void {
  // 注册即建表，保证后续物流联动 helper 调用前表已存在。
  ensurePickupCardsSchema(getDb());

  // 1) 货主预览：只读，返回脱敏后的可共享字段（不含取件码/完整单号/手机号/原始备注）。
  app.post('/api/pickup-cards/preview', async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const parsed = PreviewBody.safeParse(req.body ?? {});
    if (!parsed.success) return sendInvalid(reply, parsed.error);

    const db = getDb();
    ensurePickupCardsSchema(db);
    reconcilePickupCards(db);
    const pkg = findOwnedPackage(db, member.id, parsed.data.package_id);
    if (!pkg) return reply.code(404).send({ error: 'not_found', message: '包裹不存在或不属于当前成员' });

    const now = new Date();
    const fields = buildCardFields(pkg, parsed.data, now);
    if (!fields.ok) return reply.code(400).send({ error: 'invalid_body', message: fields.message });
    const active = findActiveCardForPackage(db, member.id, pkg.id);
    return {
      package_id: pkg.id,
      package_status: pkg.status,
      title: fields.title,
      station: fields.station,
      note: fields.note,
      pickup_by: fields.pickup_by,
      redacted: fields.redacted,
      suggested_pickup_by: suggestedPickupDeadline(now),
      can_create: pkg.status !== 'delivered' && !active,
      active_card: active ? { id: active.id, status: active.status, version: active.version } : null,
      server_time: now.toISOString(),
    };
  });

  // 2) 货主从本人包裹创建共享代取卡（仅写入脱敏字段）。
  app.post('/api/pickup-cards', async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const parsed = CreateBody.safeParse(req.body ?? {});
    if (!parsed.success) return sendInvalid(reply, parsed.error);
    const body = parsed.data;

    const db = getDb();
    ensurePickupCardsSchema(db);
    reconcilePickupCards(db);
    const pkg = findOwnedPackage(db, member.id, body.package_id);
    if (!pkg) return reply.code(404).send({ error: 'not_found', message: '包裹不存在或不属于当前成员' });
    if (pkg.status === 'delivered') {
      return reply.code(409).send({ error: 'package_delivered', message: '包裹已签收，无需再发起代取' });
    }

    const now = new Date();
    const fields = buildCardFields(pkg, body, now);
    if (!fields.ok) return reply.code(400).send({ error: 'invalid_body', message: fields.message });

    let familyMessageId: string | null = null;
    if (body.family_message_id && body.family_message_id.trim()) {
      const msg = db
        .prepare('SELECT id, owner_id, deleted_at FROM family_messages WHERE id = ?')
        .get(body.family_message_id.trim()) as
        | { id: string; owner_id: string; deleted_at: string | null }
        | undefined;
      if (!msg || msg.deleted_at) {
        return reply.code(404).send({ error: 'not_found', message: '关联消息不存在或已删除' });
      }
      if (msg.owner_id !== member.id) {
        return reply.code(403).send({ error: 'forbidden', message: '只能关联本人发送的消息' });
      }
      familyMessageId = msg.id;
    }

    const id = randomUUID();
    const ts = now.toISOString();
    const result = db
      .transaction(():
        | { conflict: PickupCardRow }
        | { card: PickupCardRow } => {
        const existing = findActiveCardForPackage(db, member.id, pkg.id);
        if (existing) return { conflict: existing };
        try {
          db.prepare(
            `INSERT INTO pickup_cards
               (id, owner_id, package_id, title, station, pickup_by, note, status, version,
                logistics_state, owner_check_required, family_message_id, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, 'open', 1, ?, 0, ?, ?, ?)`,
          ).run(
            id,
            member.id,
            pkg.id,
            fields.title,
            fields.station,
            fields.pickup_by,
            fields.note,
            pkg.status,
            familyMessageId,
            ts,
            ts,
          );
        } catch (err) {
          const code = (err as { code?: string }).code ?? '';
          if (code.startsWith('SQLITE_CONSTRAINT')) {
            const raced = findActiveCardForPackage(db, member.id, pkg.id);
            if (raced) return { conflict: raced };
          }
          throw err;
        }
        if (familyMessageId) {
          // 旧流程带过来的消息：只把它变成同一张卡的“聊天引用”（指针 + 时间戳），不复制/不改写正文。
          // 新流程不再携带 family_message_id；页面默认走 POST /share 只发引用。
          db.prepare(
            `UPDATE family_messages
                SET linked_entity_type = 'pickup_card', linked_entity_id = ?, updated_at = ?
              WHERE id = ? AND deleted_at IS NULL`,
          ).run(id, ts, familyMessageId);
          const msgRow = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(familyMessageId) as
            | Record<string, unknown>
            | undefined;
          if (msgRow) {
            publishAfterCommit(
              db,
              familyMessageEvent(msgRow, 'linked_update', {
                linked_entity_type: 'pickup_card',
                linked_entity_id: id,
                linked_status: 'open',
              }),
            );
          }
        }
        return { card: getPickupCardRow(db, id) as PickupCardRow };
      })
      .immediate();

    if ('conflict' in result) {
      return reply.code(409).send({
        error: 'active_card_exists',
        message: '该包裹已有进行中的代取卡',
        card: buildPickupCardView(db, result.conflict, member.id),
      });
    }
    return reply.code(201).send({ card: buildPickupCardView(db, result.card, member.id) });
  });

  // 3) 列表：货主 / 当前接手人 / open 阶段待接手的家庭成员都能看到；其他阶段仅货主与接手人。
  app.get('/api/pickup-cards', async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const parsed = ListQuery.safeParse(req.query ?? {});
    if (!parsed.success) return sendInvalid(reply, parsed.error, 'invalid_query');
    const { status, role, limit } = parsed.data;

    const db = getDb();
    ensurePickupCardsSchema(db);
    reconcilePickupCards(db);

    const where: string[] = [];
    const params: Array<string | number> = [];
    if (role === 'owner') {
      where.push('c.owner_id = ?');
      params.push(member.id);
    } else if (role === 'assignee') {
      where.push('c.assignee_id = ?');
      params.push(member.id);
    } else if (role === 'open') {
      where.push("c.status = 'open' AND c.owner_id <> ?");
      params.push(member.id);
    } else {
      where.push(
        "(c.owner_id = ? OR c.assignee_id = ? OR (c.status = 'open' AND c.owner_id <> ?))",
      );
      params.push(member.id, member.id, member.id);
    }
    if (status) {
      where.push('c.status = ?');
      params.push(status);
    }
    params.push(limit);

    const rows = db
      .prepare(
        `SELECT c.* FROM pickup_cards c
          WHERE ${where.join(' AND ')}
          ORDER BY CASE WHEN c.status IN ('open','accepted','picked_up') THEN 0 ELSE 1 END,
                   c.updated_at DESC, c.id DESC
          LIMIT ?`,
      )
      .all(...params) as PickupCardRow[];

    return {
      cards: rows.map((row) => buildPickupCardView(db, row, member.id)),
      server_time: new Date().toISOString(),
    };
  });

  // 3.1) 按当前包裹查货主的活动代取卡：有卡直达，无卡再创建（客户端“请家人代取”入口用）。
  app.get('/api/pickup-cards/active', async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const parsed = ActiveQuery.safeParse(req.query ?? {});
    if (!parsed.success) return sendInvalid(reply, parsed.error, 'invalid_query');

    const db = getDb();
    ensurePickupCardsSchema(db);
    reconcilePickupCards(db);
    const pkg = findOwnedPackage(db, member.id, parsed.data.package_id);
    if (!pkg) return reply.code(404).send({ error: 'not_found', message: '包裹不存在或不属于当前成员' });

    const active = findActiveCardForPackage(db, member.id, pkg.id);
    return {
      card: active ? buildPickupCardView(db, active, member.id) : null,
      package_status: pkg.status,
      server_time: new Date().toISOString(),
    };
  });

  // 4) 详情：按卡号读取最新状态；不复制可编辑正文，无权限成员一律 403（不泄露卡片是否存在）。
  app.get('/api/pickup-cards/:id', async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const id = String((req.params as { id?: string }).id ?? '');
    const db = getDb();
    ensurePickupCardsSchema(db);
    reconcilePickupCards(db);

    const row = getPickupCardRow(db, id);
    if (!row) return reply.code(404).send({ error: 'not_found', message: '代取卡不存在' });
    if (!canViewPickupCard(row, member.id)) {
      return reply.code(403).send({ error: 'forbidden', message: '只有货主、接手人或待接手成员可以查看' });
    }

    // 进入详情 = 已看：只标记当前查看者应看的当前阶段提醒。
    const seenIds = markPickupRemindersSeen(db, row, member.id);
    const fresh = getPickupCardRow(db, id) ?? row;
    return {
      card: buildPickupCardView(db, fresh, member.id),
      seen_reminder_ids: seenIds,
      server_time: new Date().toISOString(),
    };
  });

  // 5) 动作
  registerAction(app, '/api/pickup-cards/:id/accept', acceptPickupCard);
  registerAction(app, '/api/pickup-cards/:id/feedback', markPickupCardPickedUp);
  registerAction(app, '/api/pickup-cards/:id/urge', urgePickupCard);
  registerAction(app, '/api/pickup-cards/:id/withdraw', withdrawPickupCard);
  registerAction(app, '/api/pickup-cards/:id/self-pickup', switchPickupCardToSelf);
  registerAction(app, '/api/pickup-cards/:id/confirm', confirmPickupCard);
  registerAction(app, '/api/pickup-cards/:id/close', closePickupCard);

  // 6) 发到家庭群：只发卡片引用 + 允许的脱敏摘要；幂等。
  //    卡片已创建但聊天发送失败（网络/超时）时，客户端只重调本接口重发同一引用，不重建卡片。
  app.post('/api/pickup-cards/:id/share', async (req, reply) => {
    const member = req.member;
    if (!member) return reply.code(401).send({ error: 'unauthorized', message: '缺少成员身份' });
    const parsed = ShareBody.safeParse(req.body ?? {});
    if (!parsed.success) return sendInvalid(reply, parsed.error);
    const id = String((req.params as { id?: string }).id ?? '');
    const db = getDb();
    const result = sharePickupCardToFamilyChat(db, id, member.id);
    if (!result.ok) {
      return reply.code(result.status).send({
        error: result.error ?? 'invalid_transition',
        message: result.message ?? '无法发到家庭群',
        ...(result.card ? { card: buildPickupCardView(db, result.card, member.id) } : {}),
      });
    }
    const card = getPickupCardRow(db, id) as PickupCardRow;
    return reply.code(result.status).send({
      card: buildPickupCardView(db, card, member.id),
      message: decorateFamilyMessageRow(db, result.family_message ?? {}, member),
      created: result.created === true,
    });
  });
}

// 便于验收脚本/后续定时任务直接触发过期对账（路由内部已按需调用）。
export { expirePickupCards };
