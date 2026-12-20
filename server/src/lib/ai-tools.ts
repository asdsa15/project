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
  | 'propose_recipe';

type ToolDef = {
  name: ActionToolName;
  actionType: ActionType;
  description: string;
  parameters: Record<string, unknown>;
};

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
];

/**
 * 生成 function calling 工具 schema；传 allowed 时只暴露被允许的动作类型。
 * 返回 OpenAI tools 形态（可直接塞进 /chat/completions 的 body.tools）。
 */
export function buildToolSchemas(
  allowed?: ActionType[],
): Array<{ type: 'function'; function: { name: string; description: string; parameters: Record<string, unknown> } }> {
  const allow = allowed ? new Set<ActionType>(allowed) : null;
  return TOOL_DEFS.filter((def) => !allow || allow.has(def.actionType)).map((def) => ({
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
