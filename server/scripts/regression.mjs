import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
const dir = mkdtempSync(join(tmpdir(),'lifeos-test-'));
const key = randomUUID();
Object.assign(process.env,{DB_PATH:join(dir,'test.db'),LIFEOS_ADMIN_KEY:key,LOG_LEVEL:'error'});
const {buildApp,bootstrapAdmin} = await import('../dist/app.js');
const {getDb,closeDb,nowIso} = await import('../dist/db/index.js');
const {advance} = await import('../dist/routes/actions.js');
const {withQuota,getWindowTokensUsed,meteredCompletion} = await import('../dist/lib/quota.js');
const app = await buildApp();
bootstrapAdmin();
const db = getDb();
const owner = db.prepare('SELECT id FROM members').get().id;
async function call(url,payload,method=payload?'POST':'GET',expected=200) {
  const r = await app.inject({method,url,headers:{'x-api-key':key},payload});
  assert.equal(r.statusCode,expected,r.body.slice(0,180));
  return url.includes('format=csv') ? r.body : r.json();
}
try {
  const ts = nowIso();
  const insert = db.prepare("INSERT INTO transactions(id,owner_id,amount,type,occurred_at,created_at,updated_at) VALUES(?,?,1,'expense',?,?,?)");
  let n=0;
  for (const total of [600,2000,2111]) {
    db.transaction(()=>{while(n<total) insert.run(String(++n),owner,ts,ts,ts);})();
    let offset=0;
    const rows=[];
    do {
      const p = await call('/api/transactions?limit=2000&offset='+offset);
      rows.push(...p.rows);
      offset=p.next_offset;
    } while(offset!=null);
    assert.equal(rows.length,total);
    assert.equal(new Set(rows.map(r=>r.id)).size,total);
    assert.equal((await call('/api/export?format=json')).data.transactions.length,total);
    assert.equal((await call('/api/export?format=csv&resource=transactions')).trim().split('\n').length,total+1);
    console.log('PASS list / JSON / CSV', total);
  }
  assert.equal(advance('2024-02-29','yearly'),'2025-02-28');
  assert.equal(advance('2024-01-31','monthly'),'2024-02-29');
  await call('/api/subscriptions',{id:'s',name:'sub',amount:5,billing_cycle:'monthly',next_billing_date:'2026-01-31'},'PUT',201);
  await call('/api/wishlist',{id:'w',title:'wish',current_price:7},'PUT',201);
  const action={type:'transaction',amount:'28',tx_type:'expense',category:'food',occurred_at:'2026-12-18'};
  db.prepare("INSERT INTO ai_messages(id,owner_id,conversation_id,role,content,created_at,updated_at) VALUES('m',?,'c','assistant',?,?,?)")
    .run(owner,':::action '+JSON.stringify(action)+' :::',ts,ts);
  const url='/api/actions/commit';
  const ai={kind:'ai',id:'m',conversation:'c',action};
  for (const bad of [{amount:0},{occurred_at:'2026-02-30'}])
    await call(url,{...ai,action:{...action,...bad}},'POST',400);
  await call(url,{...ai,conversation:'wrong'},'POST',400);
  for (const b of [ai,{kind:'renew',id:'s',date:'2026-01-31'},{kind:'buy',id:'w'}]) {
    const results=await Promise.all([call(url,b),call(url,b)]);
    assert.equal(results.filter(r=>r.repeated).length,1);
    assert.equal(results[0].id,results[1].id);
  }
  assert.equal(db.prepare('SELECT COUNT(*) n FROM transactions').get().n,2114);
  assert.equal(db.prepare('SELECT next_billing_date d FROM subscriptions').get().d,'2026-02-28');
  assert.equal(db.prepare('SELECT status FROM wishlist_items').get().status,'bought');
  assert.equal(db.prepare('SELECT occurred_at FROM transactions WHERE amount=28').get().occurred_at.slice(0,10),'2026-12-18');
  console.log('PASS duplicate AI / renew / buy, dates, amount, conversation');
  const opts={method:'GET',url:'/api/transactions?limit=5',headers:{'x-api-key':key}};
  const first=await app.inject(opts);
  assert.ok(first.headers.etag);
  const cached=await app.inject({...opts,headers:{...opts.headers,'if-none-match':first.headers.etag}});
  assert.equal(cached.statusCode,304);
  assert.equal(cached.body,'');
  await call('/api/member-settings',{notify_prefs_json:'{"todos":true}',quiet_hours:'22:00-08:00'},'PUT',201);
  assert.equal((await call('/api/member-settings')).rows[0].quiet_hours,'22:00-08:00');
  await withQuota(owner,async()=>{
    await assert.rejects(withQuota(owner,async()=>0),e=>e.statusCode===429);
  });
  const {env}=await import('../dist/config.js');
  Object.assign(env,{LLM_BASE_URL:'https://local.invalid',LLM_API_KEY:'test',LLM_MODEL:'local'});
  const realFetch=globalThis.fetch;
  globalThis.fetch=async()=>new Response(JSON.stringify({choices:[{message:{content:'test'}}],
    usage:{prompt_tokens:20,completion_tokens:10,total_tokens:30}}));
  try {
    const before=getWindowTokensUsed(owner);
    await meteredCompletion(owner,'test',[{role:'user',content:'test'}]);
    assert.equal(getWindowTokensUsed(owner),before+30);
    await call('/api/ai/chat',{message:'hello',stream:false});
    assert.equal(getWindowTokensUsed(owner),before+60);
    env.AI_WINDOW_TOKEN_LIMIT=1;
    await call('/api/ai/chat',{message:'hello',stream:false},'POST',429);
  } finally { globalThis.fetch=realFetch; }
  console.log('PASS HTTP 304, reminders, quota, concurrent requests, chat metering');
  const {hashKey}=await import('../dist/auth/index.js');
  const otherKey=randomUUID();
  db.prepare("INSERT INTO members(id,name,api_key_hash,role,joined_at,created_at,updated_at) VALUES('other','Other',?,'member',?,?,?)")
    .run(hashKey(otherKey),ts,ts,ts);
  await call('/api/medications',{id:'med',person_name:'Test',med_name:'Test',schedule_time:'08:00, 20:00'},'PUT',201);
  await call('/api/medications',{id:'med',taken_slots_json:'{"08:00":"2026-12-20"}'},'PUT');
  const other = (method,url,payload)=>app.inject({method,url,payload,headers:{'x-api-key':otherKey}});
  assert.equal((await other('GET','/api/medications')).json().rows.length,1);
  assert.equal((await other('PUT','/api/medications',{id:'med',last_taken_date:'2026-12-20'})).statusCode,403);
  assert.equal((await other('DELETE','/api/medications/med')).statusCode,403);
  assert.equal((await other('GET','/api/transactions')).json().rows.length,0);
  await call('/api/shopping',{id:'cart',title:'Milk'},'PUT',201);
  await call('/api/shopping',{id:'cart',claimed_by:'Me'},'PUT');
  assert.equal((await other('PUT','/api/shopping',{id:'cart',claimed_by:'other'})).statusCode,409);
  console.log('PASS ownership, medication writes, shopping conflicts');
} finally {
  await app.close();
  closeDb();
  rmSync(dir,{recursive:true,force:true});
}
