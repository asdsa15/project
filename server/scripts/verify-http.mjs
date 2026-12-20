// 校验层回归测试：直接打真实 HTTP 端点，验证错误消息可读且状态码正确。
const BASE = 'http://127.0.0.1:3000';
const KEY = 'dev-local-key-4f9a2c7e1b8d3a5f6c0e9d2b7a4f1c8e';

const results = [];
function check(name, cond, detail) {
  results.push({ name, ok: !!cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + detail}`);
}

async function call(method, path, body) {
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: { 'X-API-Key': KEY, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* 非 JSON 响应 */ }
  return { status: res.status, json, text };
}

const uuid = () => crypto.randomUUID();

// 1. 非法枚举：必须 400，且消息里要点名合法取值
{
  const r = await call('PUT', '/api/goals', { id: uuid(), title: 'x', goal_type: 'count', target_value: 1 });
  check('非法 goal_type → 400', r.status === 400, `got ${r.status}`);
  check('消息点名合法取值', /finance/.test(r.text) && /milestone/.test(r.text), r.text);
  check('错误码为 invalid 而非 conflict', r.json?.error === 'invalid' || r.json?.error === 'bad_request', r.text);
}

// 2. 缺必填字段：必须 400 且指出缺哪个
{
  const r = await call('PUT', '/api/goals', { id: uuid(), goal_type: 'sleep', target_value: 8 });
  check('缺 title → 400', r.status === 400, `got ${r.status}`);
  check('指出缺 title', /title/.test(r.text), r.text);
}

// 3. 非法 transactions.type（中文值）
{
  const r = await call('PUT', '/api/transactions', { id: uuid(), amount: 10, type: '支出' });
  check('非法 type(中文) → 400', r.status === 400, `got ${r.status}`);
  check('消息含 expense', /expense/.test(r.text), r.text);
}

// 4. 真正唯一冲突 → 409（source_key 重复）
{
  const sk = 'oil-test-' + Date.now();
  const a = await call('PUT', '/api/todos', { id: uuid(), title: '油价待办A', source_type: 'auto_oil', source_key: sk });
  check('自动待办A 插入成功', a.status === 201, `got ${a.status} ${a.text}`);
  const b = await call('PUT', '/api/todos', { id: uuid(), title: '油价待办B', source_type: 'auto_oil', source_key: sk });
  check('同 source_key → 409', b.status === 409, `got ${b.status} ${b.text}`);
}

// 5. 合法写入正常
{
  const r = await call('PUT', '/api/goals', {
    id: uuid(), title: '跑完半马', goal_type: 'milestone', target_value: 21.1, unit: 'km',
  });
  check('合法 goal 插入 → 201', r.status === 201, `got ${r.status} ${r.text}`);
}

// 6. 资源目录暴露约束
{
  const r = await call('GET', '/api');
  const goals = r.json?.resources?.find((x) => x.path === 'goals');
  check('目录含 goals.required', Array.isArray(goals?.required) && goals.required.includes('title'), JSON.stringify(goals?.required));
  check('目录含 goals.enums.goal_type', Array.isArray(goals?.enums?.goal_type) && goals.enums.goal_type.includes('finance'), JSON.stringify(goals?.enums));
}

// 7. 只读资源
{
  const r = await call('PUT', '/api/briefings', { id: uuid(), weather_tip: 'x' });
  check('简报写入被拒', r.status === 404 || r.status === 405, `got ${r.status}`);
}

// 8. 越权隔离：普通成员看不到 admin 的私有数据（需要成员 Key，跳过；只验无 Key 被拒）
{
  const res = await fetch(`${BASE}/api/me`);
  check('无 Key → 401', res.status === 401, `got ${res.status}`);
}

const failed = results.filter((r) => !r.ok);
console.log(`\n总计 ${results.length} 项，通过 ${results.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
