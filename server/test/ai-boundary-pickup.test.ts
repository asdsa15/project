import test from 'node:test';
import assert from 'node:assert/strict';
import {
  checkOutboundBoundary,
  scrubPickupCredentialsForModel,
} from '../src/lib/ai-boundary.js';

test('取件凭证边界：六类前缀与口语分隔符全部剥离/拦截', () => {
  const samples = [
    ['菜鸟驿站取件密码：A1-9527，到了告诉我', 'A1-9527'],
    ['快递柜取货号: 883311', '883311'],
    ['请凭 取件码为：66-2-1708 到东门取件', '66-2-1708'],
    ['提货号为 X123456', 'X123456'],
    ['取件码是 9-3-2077', '9-3-2077'],
    ['取货码叫B2048', 'B2048'],
    ['取件凭证 - K8899', 'K8899'],
    ['验证码：5219', '5219'],
  ] as const;
  for (const [text, secret] of samples) {
    const { cleaned, strippedCount } = scrubPickupCredentialsForModel(text);
    assert.ok(strippedCount >= 1, `应剥离: ${text}`);
    assert.equal(cleaned.includes(secret), false, `仍含凭证: ${cleaned}`);
    assert.ok(cleaned.includes('[取件凭证已本地保留]'));
    const checked = checkOutboundBoundary(text, { checkPickupCode: true });
    assert.equal(checked.blocked, true, `应拦截: ${text}`);
    assert.ok(checked.matchedCategories.includes('pickup_credential'));
  }
});

test('取件凭证边界：普通询问不含凭证不误拦，多次检测不受 lastIndex 影响', () => {
  for (let i = 0; i < 3; i += 1) {
    const result = checkOutboundBoundary('我的快递取件码是什么？', { checkPickupCode: true });
    assert.equal(result.blocked, false);
  }
  assert.equal(
    scrubPickupCredentialsForModel('取件码是什么？正常消息').strippedCount,
    0,
  );
});
