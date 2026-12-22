/**
 * AI 操作提案的 function calling 工具定义与调用 → 协议对象映射。
 *
 * - 6 个工具分别对应 transaction / todo / wishlist / shopping / pantry / recipe，只负责「提议」，
 *   真正的落库必须由用户在前端确认后走 /api/actions/commit；
 * - 参数约束对齐 lib/resources.ts 中 transactions / todos / wishlist_items / shopping_items
 *   / pantry_items / recipes 的 required / enums（RESOURCES.required：transaction = amount,type,occurred_at；
 *   todo/wishlist/shopping/pantry/recipe = title 或 name），协议里 transaction 的 type 字段名为 tx_type；
 * - 运行时不反向依赖 citations.ts（只 import type），避免循环初始化。
 */
import type { ActionType } from './citations.js';
import type { LlmToolCall } from './llm.js';

export const MAX_ACTIONS_PER_MESSAGE = 8;

export type ActionToolName =
  | 'propose_transaction'
  | 'propose_todo'
  | 'propose_wishlist'
  | 'propose_shopping_item'
  | 'propose_pantry_item'
  | 'propose_recipe'
  | 'propose_handoff'
  | 'propose_homework'
  | 'propose_shift_exception'
  | 'propose_reimbursement'
  | 'propose_memory';

type ToolDef = {
  name: ActionToolName;
  actionType: ActionType;
  description: string;
  parameters: Record<string, unknown>;
  /** v1.8 新增的 5 个提案工具（handoff / homework / shift_exception / reimbursement / memory） */
  v18?: boolean;
};

/** v1.8 新增提案工具对应的动作类型（供路由/测试过滤） */
export const V18_ACTION_TYPES: readonly ActionType[] = ['handoff', 'homework', 'shift_exception', 'reimbursement', 'memory'];

/** 与 ai-data.ts 的 FINANCE_CATEGORIES 保持一致（该常量未导出，这里内联并注明来源） */
const FINANCE_CATEGORY_HINT = '餐饮/交通/购物/娱乐/居住/医疗/教育/人情/其他';

const TOOL_DEFS: readonly ToolDef[] = [
  {
    name: 'propose_transaction',
    actionType: 'transaction',
    description: '提议记一笔账（收入或支出）。只生成待用户确认的提案，不会直接保存；只有用户明确要求记账时才调用。',
    parameters: {
      type: 'object',
      properties: {
        amount: { type: 'number', exclusiveMinimum: 0, description: '金额（元），必须大于 0，最多两位小数' },
        tx_type: { type: 'string', enum: ['expense', 'income'], description: 'expense 支出 / income 收入' },
        category: {
          type: 'string',
          description: `分类，优先使用 LifeOS 既有分类：${FINANCE_CATEGORY_HINT}`,
        },
        occurred_at: { type: 'string', description: '发生日期，格式 YYYY-MM-DD（相对日期先换算成具体日期）' },
        note: { type: 'string', maxLength: 2000, description: '备注（可省略）' },
      },
      required: ['amount', 'tx_type', 'occurred_at'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_todo',
    actionType: 'todo',
    description: '提议添加一条待办。只生成待用户确认的提案，不会直接保存；只有用户明确要求添加待办时才调用。',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 500, description: '待办标题（必填）' },
        due_date: {
          type: ['string', 'null'],
          description: '截止日期 YYYY-MM-DD；没有截止日期或用户未提及则填 null',
        },
      },
      required: ['title'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_wishlist',
    actionType: 'wishlist',
    description: '提议添加一条心愿单。只生成待用户确认的提案，不会直接保存；只有用户明确要求加心愿单时才调用。',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 200, description: '心愿物品名称（必填）' },
        current_price: {
          type: ['number', 'null'],
          exclusiveMinimum: 0,
          description: '当前价格（元），大于 0；不知道则填 null 或省略',
        },
        target_price: {
          type: ['number', 'null'],
          exclusiveMinimum: 0,
          description: '目标价格（元），大于 0；不知道则填 null 或省略',
        },
      },
      required: ['title'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_shopping_item',
    actionType: 'shopping',
    description: '提议把一件商品加入家庭共享的购物清单。只生成待用户确认的提案，不会直接保存；只有用户明确要求加入购物清单/买某物时才调用。',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 200, description: '要买的物品名称（必填）' },
        qty: {
          anyOf: [
            { type: 'string', maxLength: 30 },
            { type: 'number', exclusiveMinimum: 0, maximum: 30 },
            { type: 'null' },
          ],
          description: '数量或规格，如 "2箱"、"500g×2"（字符串最多 30 字），或 1–30 的数字；没有就省略或填 null',
        },
      },
      required: ['title'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_pantry_item',
    actionType: 'pantry',
    description: '提议把一样食材加入家庭共享的冰箱库存。只生成待用户确认的提案，不会直接保存；只有用户明确要求记录库存/食材放进冰箱/买了什么菜时才调用。',
    parameters: {
      type: 'object',
      properties: {
        name: { type: 'string', maxLength: 100, description: '食材名称（必填，≤100 字）' },
        qty: {
          anyOf: [{ type: 'string', maxLength: 30 }, { type: 'number' }, { type: 'null' }],
          description: '数量或规格，如 "2个"、"500g"（字符串最多 30 字）；没有就省略或填 null',
        },
        category: {
          type: ['string', 'null'],
          maxLength: 20,
          description: '分类，优先取 蔬菜/肉蛋/乳品/主食/调料/水果/冷冻/其他 之一',
        },
        expiry_date: {
          type: ['string', 'null'],
          description: '到期日 YYYY-MM-DD；没有或用户未提及则填 null',
        },
        location: {
          type: ['string', 'null'],
          maxLength: 20,
          description: '存放位置，如 冷藏/冷冻/常温/橱柜；没有则填 null',
        },
      },
      required: ['name'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_recipe',
    actionType: 'recipe',
    description: '提议添加一道菜谱到家庭共享的菜谱库。只生成待用户确认的提案，不会直接保存；只有用户明确要求记录/保存一道菜谱或做法时才调用。',
    parameters: {
      type: 'object',
      properties: {
        name: { type: 'string', maxLength: 100, description: '菜名（必填，≤100 字）' },
        category: {
          type: ['string', 'null'],
          maxLength: 20,
          description: '菜谱分类，如 家常菜/汤羹/主食/凉菜/甜品 等；没有则填 null',
        },
        ingredients: {
          type: 'array',
          maxItems: 30,
          description: '食材列表（最多 30 条），每项 name 必填，qty 可省略或为 null',
          items: {
            type: 'object',
            properties: {
              name: { type: 'string', maxLength: 60, description: '食材名称' },
              qty: {
                type: ['string', 'number', 'null'],
                description: '用量，如 "2个"、"500g"；没有则填 null 或省略',
              },
            },
            required: ['name'],
            additionalProperties: false,
          },
        },
        steps: {
          type: ['string', 'null'],
          maxLength: 4000,
          description: '做法步骤，多行文本，一行一步（最多 4000 字）',
        },
      },
      required: ['name'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_handoff',
    actionType: 'handoff',
    v18: true,
    description:
      '提议把一项任务交接给某位家人（生成待确认提案，不会直接创建交接；用户明确要求「交接/转交给某人/让某人接手」时才调用）。',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 200, description: '要交接的任务/事项（必填）' },
        assignee_name_or_id: { type: 'string', maxLength: 100, description: '接手人的姓名或成员 id（必填，须是现有家庭成员）' },
        due_date: { type: ['string', 'null'], description: '期望完成日期 YYYY-MM-DD；没有则填 null' },
        note: { type: ['string', 'null'], maxLength: 2000, description: '交接说明（可省略）' },
      },
      required: ['title', 'assignee_name_or_id'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_homework',
    actionType: 'homework',
    v18: true,
    description: '提议登记一项作业（生成待确认提案，不会直接保存；用户明确要求记录作业/截止时间时才调用）。',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 200, description: '作业标题（必填）' },
        course_name: { type: ['string', 'null'], maxLength: 100, description: '课程名称（可省略）' },
        description: { type: ['string', 'null'], maxLength: 2000, description: '作业要求/说明（可省略）' },
        due_date: { type: ['string', 'null'], description: '截止日期 YYYY-MM-DD；没有则填 null' },
        due_time: { type: ['string', 'null'], description: '截止时间 HH:mm；没有则填 null' },
      },
      required: ['title'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_shift_exception',
    actionType: 'shift_exception',
    v18: true,
    description:
      '提议为本人某一天的班次登记一次例外（换班/取消/自定义时间）；只生成待确认提案。用户明确提到自己某天调班/请假/换班/改上班时间时才调用。',
    parameters: {
      type: 'object',
      properties: {
        date: { type: 'string', description: '例外发生的日期 YYYY-MM-DD（必填）' },
        kind: { type: 'string', enum: ['swap', 'cancel', 'override'], description: 'swap 换班 / cancel 取消 / override 自定义时间' },
        override_start: { type: ['string', 'null'], description: 'override 时的开始时间 HH:mm；其他情况填 null' },
        override_end: { type: ['string', 'null'], description: 'override 时的结束时间 HH:mm；其他情况填 null' },
        note: { type: ['string', 'null'], maxLength: 500, description: '备注（可省略）' },
      },
      required: ['date', 'kind'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_reimbursement',
    actionType: 'reimbursement',
    v18: true,
    description: '提议记录一笔待报销/待收款（生成待确认提案，不会直接保存；用户明确提到垫付/报销/待收款时才调用）。',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', maxLength: 200, description: '报销事项（必填）' },
        counterparty: { type: ['string', 'null'], maxLength: 100, description: '付款方/对方，如公司/学校/某人（可省略）' },
        amount: { type: 'number', exclusiveMinimum: 0, description: '预计可报销/待收金额（元，大于 0）' },
        due_date: { type: ['string', 'null'], description: '期望到账/截止日期 YYYY-MM-DD；没有则填 null' },
        note: { type: ['string', 'null'], maxLength: 1000, description: '备注（可省略）' },
      },
      required: ['title', 'amount'],
      additionalProperties: false,
    },
  },
  {
    name: 'propose_memory',
    actionType: 'memory',
    v18: true,
    description:
      '提议记住一条关于用户的长期偏好/习惯/事实（生成待确认提案，用户确认后才写入记忆；只有用户明确说「记住…/以后都…/我的…是…」时才调用）。',
    parameters: {
      type: 'object',
      properties: {
        content: { type: 'string', maxLength: 200, description: '要记住的内容，一句完整、自包含的话（必填，≤200 字）' },
        category: {
          type: ['string', 'null'],
          maxLength: 20,
          description: '分类：preference 偏好 / routine 习惯 / fact 事实 / goal 目标；不确定可省略',
        },
      },
      required: ['content'],
      additionalProperties: false,
    },
  },
];

/**
 * 生成 function calling 工具 schema；传 allowed 时只暴露被允许的动作类型。
 * 返回 OpenAI tools 形态（可直接塞进 /chat/completions 的 body.tools）。
 */
export function buildToolSchemas(
  allowed?: ActionType[],
): Array<{ type: 'function'; function: { name: string; description: string; parameters: Record<string, unknown> } }> {
  const allow = allowed ? new Set<ActionType>(allowed) : null;
  // 兼容 v1.7 及以前：不传 allowed 时只暴露旧的 6 个工具；v1.8 的 5 个新提案工具由
  // buildV18ToolSchemas 追加（或传 allowed 时按动作类型过滤后一并暴露）。
  return TOOL_DEFS.filter((def) => (allow ? allow.has(def.actionType) : !def.v18)).map((def) => ({
    type: 'function' as const,
    function: {
      name: def.name,
      description: def.description,
      parameters: def.parameters,
    },
  }));
}

/** v1.8 新增的 5 个提案工具（handoff / homework / shift_exception / reimbursement / memory） */
export function buildV18ToolSchemas(
  allowed?: ActionType[],
): Array<{ type: 'function'; function: { name: string; description: string; parameters: Record<string, unknown> } }> {
  const allow = allowed ? new Set<ActionType>(allowed) : null;
  return TOOL_DEFS.filter((def) => def.v18 && (!allow || allow.has(def.actionType))).map((def) => ({
    type: 'function' as const,
    function: {
      name: def.name,
      description: def.description,
      parameters: def.parameters,
    },
  }));
}

const TOOL_TO_ACTION_TYPE: Readonly<Record<string, ActionType>> = {
  propose_transaction: 'transaction',
  propose_todo: 'todo',
  propose_wishlist: 'wishlist',
  propose_shopping_item: 'shopping',
  propose_pantry_item: 'pantry',
  propose_recipe: 'recipe',
  propose_handoff: 'handoff',
  propose_homework: 'homework',
  propose_shift_exception: 'shift_exception',
  propose_reimbursement: 'reimbursement',
  propose_memory: 'memory',
};

function toolBlock(call: LlmToolCall): string {
  const name = typeof call?.name === 'string' ? call.name : String(call?.name ?? '');
  const args = typeof call?.arguments === 'string' ? call.arguments : '';
  return `:::tool ${name} ${args}:::`;
}

/**
 * 把模型的工具调用映射成动作协议原始对象 `{type, ...args}`。
 * - 未知工具名 → rejected(unknown_tool)
 * - arguments 不是合法 JSON 对象（含 null/数组/标量）→ rejected(invalid_json)
 * - 不做金额/日期归一，交给 finalizeAssistantText 统一处理。
 */
export function toolCallsToRawActions(calls: LlmToolCall[]): {
  raws: unknown[];
  rejected: Array<{ reason: string; block: string }>;
} {
  const raws: unknown[] = [];
  const rejected: Array<{ reason: string; block: string }> = [];
  for (const call of Array.isArray(calls) ? calls : []) {
    const block = toolBlock(call);
    const name = typeof call?.name === 'string' ? call.name : '';
    if (!Object.prototype.hasOwnProperty.call(TOOL_TO_ACTION_TYPE, name)) {
      rejected.push({ reason: 'unknown_tool', block });
      continue;
    }
    let parsed: unknown;
    try {
      parsed = JSON.parse(typeof call.arguments === 'string' ? call.arguments.trim() : '');
    } catch {
      rejected.push({ reason: 'invalid_json', block });
      continue;
    }
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      rejected.push({ reason: 'invalid_json', block });
      continue;
    }
    // type 放在最后，防止模型参数里伪造 type 覆盖工具对应的动作类型
    raws.push({ ...(parsed as Record<string, unknown>), type: TOOL_TO_ACTION_TYPE[name] });
  }
  return { raws, rejected };
}
