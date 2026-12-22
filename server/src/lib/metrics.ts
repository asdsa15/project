/**
 * 进程内 Prometheus 指标（v1.6 §13.4 V7，可选可观测性；默认常驻内存，不联网）
 * ---------------------------------------------------------------------------
 * - 计数器 / 仪表 / 直方图；标签只允许路由模板、方法、状态码等低基数字段；
 *   绝不使用原始 URL / 查询串 / 请求体 / 令牌（未知路由统一记为 `unmatched`）。
 * - `GET /metrics` 输出 Prometheus 文本格式（text/plain; version=0.0.4）。
 * - 内存有界：标签组合上限（超出后归入 overflow 标签值），避免恶意路径打爆内存。
 */

const MAX_SERIES_PER_METRIC = 500;

export type Labels = Record<string, string | number>;

interface Series {
  labels: Record<string, string>;
  value: number;
}

interface HistogramSeries {
  labels: Record<string, string>;
  buckets: number[];
  sum: number;
  count: number;
}

const DEFAULT_BUCKETS_MS = [10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000];

function normalizeLabels(labels: Labels | undefined): Record<string, string> {
  const out: Record<string, string> = {};
  if (!labels) return out;
  for (const k of Object.keys(labels).sort()) {
    const key = k.replace(/[^a-zA-Z0-9_]/g, '_');
    let val = String(labels[k] ?? '');
    if (val.length > 120) val = `${val.slice(0, 117)}…`;
    out[key] = val;
  }
  return out;
}

function labelsKey(labels: Record<string, string>): string {
  return Object.keys(labels)
    .sort()
    .map((k) => `${k}=${labels[k]}`)
    .join('\u0001');
}

function escLabelValue(v: string): string {
  return v.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n');
}

function formatLabels(labels: Record<string, string>, extra?: Record<string, string>): string {
  const merged = { ...labels, ...(extra ?? {}) };
  const keys = Object.keys(merged).sort();
  if (keys.length === 0) return '';
  return `{${keys.map((k) => `${k}="${escLabelValue(merged[k] ?? '')}"`).join(',')}}`;
}

function metricName(name: string): string {
  return name.replace(/[^a-zA-Z0-9_:]/g, '_');
}

export class MetricsRegistry {
  private readonly counters = new Map<string, { help: string; series: Map<string, Series> }>();
  private readonly gauges = new Map<string, { help: string; series: Map<string, Series> }>();
  private readonly histograms = new Map<
    string,
    { help: string; buckets: number[]; series: Map<string, HistogramSeries> }
  >();

  inc(name: string, labels?: Labels, value = 1): void {
    const n = metricName(name);
    const entry = this.counters.get(n) ?? { help: `${n} counter`, series: new Map<string, Series>() };
    const l = normalizeLabels(labels);
    const k = labelsKey(l);
    const cur = entry.series.get(k);
    if (!cur && entry.series.size >= MAX_SERIES_PER_METRIC) {
      const overflowKey = labelsKey({ overflow: '1' });
      const ov = entry.series.get(overflowKey) ?? { labels: { overflow: '1' }, value: 0 };
      ov.value += value;
      entry.series.set(overflowKey, ov);
    } else if (cur) {
      cur.value += value;
    } else {
      entry.series.set(k, { labels: l, value });
    }
    this.counters.set(n, entry);
  }

  setGauge(name: string, labels: Labels | undefined, value: number): void {
    if (!Number.isFinite(value)) return;
    const n = metricName(name);
    const entry = this.gauges.get(n) ?? { help: `${n} gauge`, series: new Map<string, Series>() };
    const l = normalizeLabels(labels);
    const k = labelsKey(l);
    if (!entry.series.has(k) && entry.series.size >= MAX_SERIES_PER_METRIC) return;
    entry.series.set(k, { labels: l, value });
    this.gauges.set(n, entry);
  }

  observe(name: string, labels: Labels | undefined, value: number, buckets: number[] = DEFAULT_BUCKETS_MS): void {
    if (!Number.isFinite(value)) return;
    const n = metricName(name);
    const entry = this.histograms.get(n) ?? {
      help: `${n} histogram`,
      buckets: [...buckets].sort((a, b) => a - b),
      series: new Map<string, HistogramSeries>(),
    };
    const l = normalizeLabels(labels);
    const k = labelsKey(l);
    let s = entry.series.get(k);
    if (!s && entry.series.size >= MAX_SERIES_PER_METRIC) {
      const overflowKey = labelsKey({ overflow: '1' });
      s = entry.series.get(overflowKey);
      if (!s) {
        s = { labels: { overflow: '1' }, buckets: new Array(entry.buckets.length + 1).fill(0), sum: 0, count: 0 };
        entry.series.set(overflowKey, s);
      }
    } else if (!s) {
      s = { labels: l, buckets: new Array(entry.buckets.length + 1).fill(0), sum: 0, count: 0 };
      entry.series.set(k, s);
    }
    for (let i = 0; i < entry.buckets.length; i++) {
      if (value <= entry.buckets[i]!) s.buckets[i] = (s.buckets[i] ?? 0) + 1;
    }
    s.buckets[entry.buckets.length] = (s.buckets[entry.buckets.length] ?? 0) + 1; // +Inf
    s.sum += value;
    s.count += 1;
    this.histograms.set(n, entry);
  }

  reset(): void {
    this.counters.clear();
    this.gauges.clear();
    this.histograms.clear();
  }

  /**
   * 管理员诊断用只读快照（进程内窗口，自进程启动/上次 reset 起的累计值）。
   * 只返回标签 / 计数 / 分桶直方图副本，不含原始 URL 或请求内容。
   */
  snapshot(): MetricsSnapshot {
    const copySeries = (m: Map<string, Series>): MetricSample[] =>
      [...m.values()].map((s) => ({ labels: { ...s.labels }, value: s.value }));
    const counters: Record<string, MetricSample[]> = {};
    for (const [name, entry] of this.counters) counters[name] = copySeries(entry.series);
    const gauges: Record<string, MetricSample[]> = {};
    for (const [name, entry] of this.gauges) gauges[name] = copySeries(entry.series);
    const histograms: Record<string, HistogramSample[]> = {};
    for (const [name, entry] of this.histograms) {
      histograms[name] = [...entry.series.values()].map((s) => ({
        labels: { ...s.labels },
        count: s.count,
        sum: s.sum,
        buckets: [...s.buckets],
        bounds: [...entry.buckets],
      }));
    }
    return { taken_at: new Date().toISOString(), counters, gauges, histograms };
  }

  render(): string {
    const lines: string[] = [];
    for (const [name, entry] of [...this.counters.entries()].sort(([a], [b]) => (a < b ? -1 : 1))) {
      lines.push(`# HELP ${name} ${entry.help}`);
      lines.push(`# TYPE ${name} counter`);
      for (const s of entry.series.values()) {
        lines.push(`${name}${formatLabels(s.labels)} ${s.value}`);
      }
    }
    for (const [name, entry] of [...this.gauges.entries()].sort(([a], [b]) => (a < b ? -1 : 1))) {
      lines.push(`# HELP ${name} ${entry.help}`);
      lines.push(`# TYPE ${name} gauge`);
      for (const s of entry.series.values()) {
        lines.push(`${name}${formatLabels(s.labels)} ${s.value}`);
      }
    }
    for (const [name, entry] of [...this.histograms.entries()].sort(([a], [b]) => (a < b ? -1 : 1))) {
      lines.push(`# HELP ${name} ${entry.help}`);
      lines.push(`# TYPE ${name} histogram`);
      for (const s of entry.series.values()) {
        let cumulative = 0;
        for (let i = 0; i < entry.buckets.length; i++) {
          cumulative = s.buckets[i] ?? 0;
          lines.push(`${name}_bucket${formatLabels(s.labels, { le: String(entry.buckets[i]) })} ${cumulative}`);
        }
        lines.push(`${name}_bucket${formatLabels(s.labels, { le: '+Inf' })} ${s.count}`);
        lines.push(`${name}_sum${formatLabels(s.labels)} ${s.sum}`);
        lines.push(`${name}_count${formatLabels(s.labels)} ${s.count}`);
      }
    }
    return `${lines.join('\n')}\n`;
  }
}

export type MetricSample = { labels: Record<string, string>; value: number };

export type HistogramSample = {
  labels: Record<string, string>;
  count: number;
  sum: number;
  /** 累计分桶计数，最后一项为 +Inf */
  buckets: number[];
  /** 分桶上界（毫秒），与 buckets 前 N 项对应 */
  bounds: number[];
};

export type MetricsSnapshot = {
  taken_at: string;
  counters: Record<string, MetricSample[]>;
  gauges: Record<string, MetricSample[]>;
  histograms: Record<string, HistogramSample[]>;
};

/**
 * 由累计直方图分桶近似分位数（分桶内按均匀分布线性插值）。
 * 例：histogramQuantileMs(sample, 0.95) → 近似 p95（毫秒）。无样本返回 null。
 */
export function histogramQuantileMs(sample: Pick<HistogramSample, 'count' | 'buckets' | 'bounds'>, q: number): number | null {
  if (!Number.isFinite(sample.count) || sample.count <= 0) return null;
  const rank = Math.min(sample.count, Math.max(1, Math.ceil(q * sample.count)));
  const finiteCount = sample.buckets[sample.bounds.length - 1] ?? 0;
  let prevBound = 0;
  let prevCum = 0;
  for (let i = 0; i < sample.bounds.length; i++) {
    const bound = sample.bounds[i]!;
    const cum = sample.buckets[i] ?? 0;
    if (cum >= rank) {
      const inBucket = cum - prevCum;
      const frac = inBucket > 0 ? (rank - prevCum) / inBucket : 0;
      return Math.round((prevBound + (bound - prevBound) * frac) * 10) / 10;
    }
    prevBound = bound;
    prevCum = cum;
  }
  // 落在 +Inf 桶：以最大有限桶上界估计（不虚报更大数值）
  if (finiteCount < rank) return Math.round(prevBound * 10) / 10;
  return Math.round(prevBound * 10) / 10;
}

/** 进程级默认指标注册表（app.ts 写入；/metrics 渲染） */
export const metrics = new MetricsRegistry();
