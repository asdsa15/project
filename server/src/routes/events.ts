/**
 * LifeOS v1.9 §4.2 · Fastify SSE 实时推送 `GET /api/events/stream`
 *
 * 鉴权：沿用 app.ts 的全局 onRequest authenticate（X-API-Key 头部；SSE 客户端用 http 流式请求带头部即可）。
 *     本路由不额外解析 ?key= / ?token=，也不绕过鉴权。
 *
 * 设计：
 *  - 每个已连接客户端按 `req.member.id` 归组到内存 Map<memberId, Set<SseClient>>；连接关闭即清理并清心跳定时器。
 *  - 订阅 event-bus（onEvent）→ 自动转发：
 *      * event.memberIds === undefined → 广播给全部在线成员（如 family_message：family_messages 全家可见）；
 *      * event.memberIds 为数组 → 只推给列出的成员（task_handoff 仅 owner+assignee；permission_bump 仅受影响成员）。
 *  - 帧格式：
 *      event: <type>\n
 *      data: {"type","resourceType","resourceId","version", ...白名单元数据}\n\n
 *    只推类型与资源版本/ID/序号等元数据（seq/action/linked_status/resource/status 等），
 *    **绝不推送消息正文、图片 URL、标题、金额、备注、mentions 列表等敏感内容**。
 *  - 心跳：每 SSE_HEARTBEAT_MS（默认 25000ms，可用环境变量 LIFEOS_SSE_HEARTBEAT_MS 覆盖，测试用短间隔）写 `: ping\n\n`。
 *  - 导出 `emitSseToMembers(type, memberIds, data)` 供事件总线之外的直接推送 / 测试；
 *    导出 `forwardEventToSse(event)`、`getSseStats()`、`closeAllSseConnections()` 供检查脚本使用。
 *
 * 限制：订阅表与事件总线均为单进程内存态；多实例部署需外部 pub/sub（当前 LifeOS 为单进程 SQLite 服务）。
 */
import type { FastifyInstance } from 'fastify';
import type { ServerResponse } from 'node:http';
import { getDb } from '../db/index.js';
import { installEventHooks, onEvent, type LifeOsEvent } from '../lib/event-bus.js';
import { ensureAutomationRuleSubscriptions } from '../lib/rules.js';

type SseClient = {
  id: string;
  memberId: string;
  res: ServerResponse;
  heartbeat: NodeJS.Timeout;
  connectedAt: number;
  lastWriteAt: number;
};

let clientSeq = 0;
/** memberId → 该成员当前所有 SSE 连接 */
const clientsByMember = new Map<string, Set<SseClient>>();
let busSubscribed = false;

function heartbeatMs(): number {
  const raw = Number(process.env.LIFEOS_SSE_HEARTBEAT_MS);
  // 允许测试用短间隔；下限 20ms 防止误配置为 0 造成忙循环
  if (Number.isFinite(raw) && raw >= 20) return Math.floor(raw);
  return 25_000;
}

/** SSE data 白名单字段（元数据，均不含正文）：只从 event.payload 里挑这些标量字段。 */
const FORWARDED_PAYLOAD_KEYS = [
  'seq',
  'action',
  'linked_entity_type',
  'linked_entity_id',
  'linked_status',
  'resource',
  'status',
  'handoff_status',
] as const;

/** 事件 → SSE data（只含类型/资源 ID/版本/白名单元数据）。 */
export function sseDataOf(event: LifeOsEvent): Record<string, unknown> {
  const data: Record<string, unknown> = { type: event.type };
  if (event.resourceType !== undefined) data.resourceType = event.resourceType;
  if (event.resourceId !== undefined) data.resourceId = event.resourceId;
  if (event.version !== undefined) data.version = event.version;
  const payload = event.payload ?? {};
  for (const key of FORWARDED_PAYLOAD_KEYS) {
    const v = payload[key];
    if (v === undefined) continue;
    if (v === null || typeof v === 'string' || typeof v === 'number' || typeof v === 'boolean') data[key] = v;
  }
  return data;
}

function frame(type: string, data: Record<string, unknown>): string {
  return `event: ${type}\ndata: ${JSON.stringify(data)}\n\n`;
}

function isWritable(res: ServerResponse): boolean {
  return !res.writableEnded && !res.destroyed;
}

function writeToClient(client: SseClient, chunk: string): boolean {
  if (!isWritable(client.res)) {
    removeClient(client);
    return false;
  }
  try {
    client.res.write(chunk);
    client.lastWriteAt = Date.now();
    return true;
  } catch {
    removeClient(client);
    return false;
  }
}

function removeClient(client: SseClient): void {
  clearInterval(client.heartbeat);
  const set = clientsByMember.get(client.memberId);
  if (set) {
    set.delete(client);
    if (set.size === 0) clientsByMember.delete(client.memberId);
  }
  try {
    if (!client.res.writableEnded) client.res.end();
  } catch {
    /* 连接可能已被对端重置，忽略 */
  }
}

/**
 * 直接向指定成员（memberIds 省略/undefined = 全部在线成员；[] = 无人）推送一帧 SSE。
 * 返回实际写入的连接数。
 */
export function emitSseToMembers(
  type: string,
  memberIds: string[] | undefined,
  data: Record<string, unknown>,
): number {
  const payload = { ...data, type };
  const chunk = frame(type, payload);
  let targets: SseClient[] = [];
  if (memberIds === undefined) {
    for (const set of clientsByMember.values()) targets.push(...set);
  } else {
    const wanted = new Set(memberIds);
    for (const [memberId, set] of clientsByMember) {
      if (wanted.has(memberId)) targets.push(...set);
    }
  }
  let sent = 0;
  for (const client of targets) {
    if (writeToClient(client, chunk)) sent += 1;
  }
  return sent;
}

/** event-bus 监听器：把领域事件（提交后派发）转为 SSE 帧。返回写入的连接数。 */
export function forwardEventToSse(event: LifeOsEvent): number {
  if (clientsByMember.size === 0) return 0;
  return emitSseToMembers(event.type, event.memberIds, sseDataOf(event));
}

/** 测试/诊断：当前 SSE 连接统计。 */
export function getSseStats(): { connections: number; members: number; byMember: Record<string, number> } {
  let connections = 0;
  const byMember: Record<string, number> = {};
  for (const [memberId, set] of clientsByMember) {
    byMember[memberId] = set.size;
    connections += set.size;
  }
  return { connections, members: clientsByMember.size, byMember };
}

/** 测试/关闭：断开全部 SSE 连接并清理定时器（路由仍可接受新连接）。 */
export function closeAllSseConnections(): number {
  const all: SseClient[] = [];
  for (const set of clientsByMember.values()) all.push(...set);
  for (const c of all) removeClient(c);
  return all.length;
}

/** 保证 event-bus 的 SSE 转发监听只注册一次（模块级单例）。 */
export function ensureSseBusSubscription(): void {
  if (busSubscribed) return;
  busSubscribed = true;
  onEvent((event) => {
    forwardEventToSse(event);
  });
}

export async function registerEventRoutes(app: FastifyInstance): Promise<void> {
  // 事件只在 SQLite 事务提交成功后派发：安装事务包装 + 订阅自动化规则 + 订阅 SSE 转发
  installEventHooks(getDb());
  ensureAutomationRuleSubscriptions();
  ensureSseBusSubscription();

  app.get('/api/events/stream', async (req, reply) => {
    const memberId = req.member.id;
    // 在 hijack 前取出 Fastify 已设置的响应头（如 @fastify/cors 的 access-control-allow-origin），一并写回原始响应
    const preHeaders = reply.getHeaders();
    reply.hijack();
    const res = reply.raw;
    const headers: Record<string, string> = {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
      'X-Accel-Buffering': 'no',
    };
    for (const [k, v] of Object.entries(preHeaders)) {
      if (v === undefined) continue;
      const lower = k.toLowerCase();
      if (lower === 'content-type' || lower === 'content-length' || lower === 'cache-control' || lower === 'connection') continue;
      headers[k] = Array.isArray(v) ? v.join(', ') : String(v);
    }
    res.writeHead(200, headers);
    // 立即发送响应头与一条注释帧，客户端可尽快确认连接已建立
    res.flushHeaders?.();
    try {
      res.write('retry: 3000\n: connected\n\n');
    } catch {
      /* 忽略：连接可能瞬间断开 */
    }

    clientSeq += 1;
    const client: SseClient = {
      id: `sse-${clientSeq}`,
      memberId,
      res,
      heartbeat: setInterval(() => {
        if (!isWritable(res)) {
          removeClient(client);
          return;
        }
        try {
          res.write(': ping\n\n');
          client.lastWriteAt = Date.now();
        } catch {
          removeClient(client);
        }
      }, heartbeatMs()),
      connectedAt: Date.now(),
      lastWriteAt: Date.now(),
    };
    client.heartbeat.unref?.();
    let set = clientsByMember.get(memberId);
    if (!set) {
      set = new Set<SseClient>();
      clientsByMember.set(memberId, set);
    }
    set.add(client);

    const cleanup = (): void => {
      clearInterval(client.heartbeat);
      const current = clientsByMember.get(memberId);
      if (current) {
        current.delete(client);
        if (current.size === 0) clientsByMember.delete(memberId);
      }
    };
    req.raw.once('close', cleanup);
    res.once('close', cleanup);
    res.once('error', cleanup);
    // hijack 后由原始响应接管，不再 return 业务数据
    return reply;
  });
}
