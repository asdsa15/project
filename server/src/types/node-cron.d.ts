// node-cron v3 未内置类型声明，官方推荐安装 @types/node-cron。
// 这里提供最小声明，避免为一次定时任务引入额外依赖。
declare module 'node-cron' {
  export interface ScheduledTask {
    start(): void;
    stop(): void;
  }

  export function schedule(
    expression: string,
    func: () => void,
    options?: { scheduled?: boolean; timezone?: string },
  ): ScheduledTask;

  const cron: {
    schedule: typeof schedule;
  };
  export default cron;
}
