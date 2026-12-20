/**
 * 共享事件强提醒通道（方案 4.2 规范 4）：
 * 仅用于全家共享事件（油价上调、订阅/证件临期、定时任务失败告警）。
 * 严禁发送任何成员私有内容（待办/作息/收集箱等）。
 *
 * 自动适配企业微信（qyapi.weixin.qq.com）与飞书（open.feishu.cn）机器人 Webhook。
 */
import { env } from '../config.js';

export async function sendSharedWebhook(title: string, markdownBody: string): Promise<boolean> {
  const url = env.SHARED_WEBHOOK_URL?.trim();
  if (!url) return false;

  const isFeishu = url.includes('feishu.cn') || url.includes('larksuite.com');
  const payload = isFeishu
    ? {
        msg_type: 'text',
        content: { text: `【LifeOS】${title}\n${markdownBody}` },
      }
    : {
        msgtype: 'markdown',
        markdown: { content: `### 【LifeOS】${title}\n${markdownBody}` },
      };

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 10_000);
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
      signal: controller.signal,
    });
    return res.ok;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
}
