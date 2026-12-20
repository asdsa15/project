import fs from 'node:fs';
import { chatCompletion } from '../dist/lib/llm.js';
const b64 = fs.readFileSync('.tmp/vision-probe.png').toString('base64');
const res = await chatCompletion([
  { role: 'user', content: [ { type: 'text', text: 'What exact text is in this image? Reply with the text only.' }, { type: 'image_url', image_url: { url: 'data:image/png;base64,' + b64 } } ] }
], { maxTokens: 60, timeoutMs: 60000 });
console.log('REPLY:', res.content);
console.log('USAGE:', JSON.stringify(res.usage));

