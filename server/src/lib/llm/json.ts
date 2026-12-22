/** 从模型输出中容错提取 JSON 对象（兼容 ```json ... ``` 包裹） */
export function extractJsonObject<T = Record<string, unknown>>(raw: string): T {
  const trimmed = raw.trim();
  const fenced = trimmed.match(/```(?:json)?\s*([\s\S]*?)```/i);
  const candidate = fenced ? fenced[1]!.trim() : trimmed;
  const start = candidate.indexOf('{');
  const end = candidate.lastIndexOf('}');
  if (start === -1 || end === -1 || end <= start) {
    throw new Error('模型输出中未找到有效 JSON 对象');
  }
  return JSON.parse(candidate.slice(start, end + 1)) as T;
}
