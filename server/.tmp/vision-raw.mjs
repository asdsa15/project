import fs from 'node:fs';
import { env } from '../dist/config.js';
const b64 = fs.readFileSync('.tmp/vision-probe.png').toString('base64');
const url = env.LLM_BASE_URL.replace(/\/+$/, '') + '/chat/completions';
const body = { model: env.LLM_MODEL, max_tokens: 600, stream: false, messages: [ { role: 'user', content: [ { type: 'text', text: 'What exact text is in this image? Reply with the text only.' }, { type: 'image_url', image_url: { url: 'data:image/png;base64,' + b64 } } ] } ] };
const r = await fetch(url, { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + env.LLM_API_KEY }, body: JSON.stringify(body) });
const txt = await r.text();
console.log('STATUS', r.status);
console.log(txt.slice(0, 1500));

