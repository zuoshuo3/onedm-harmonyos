/**
 * r1049 解析进度（用户定：所有嗅探弹窗统一显示，未开始隐藏、
 * 开始才显示；新建下载弹窗显示在原文件名输入框位置）。
 * 全局一份：解析链路写阶段/已抓张数，弹窗每秒读 text() 刷新。
 */
export class ParseProgress {
  private static stage: string = '';
  private static count: number = 0;
  private static startedAt: number = 0;

  static begin(stage: string): void {
    ParseProgress.stage = stage;
    ParseProgress.count = 0;
    ParseProgress.startedAt = Date.now();
  }

  static update(stage: string, count: number): void {
    if (ParseProgress.startedAt === 0) {
      ParseProgress.startedAt = Date.now();
    }
    if (stage.length > 0) {
      ParseProgress.stage = stage;
    }
    if (count > ParseProgress.count) {
      ParseProgress.count = count;
    }
  }

  static clear(): void {
    ParseProgress.stage = '';
    ParseProgress.count = 0;
    ParseProgress.startedAt = 0;
  }

  static active(): boolean {
    return ParseProgress.startedAt > 0;
  }

  /** 阶段 · 已抓 N 张 · 已等 Xs（无张数时不显示张数段） */
  static text(): string {
    if (ParseProgress.startedAt === 0) {
      return '';
    }
    const sec: number = Math.floor((Date.now() - ParseProgress.startedAt) / 1000);
    let s: string = ParseProgress.stage.length > 0 ?
      ParseProgress.stage : '解析中';
    if (ParseProgress.count > 0) {
      s += ` · 已抓 ${ParseProgress.count} 张`;
    }
    s += ` · 已等 ${sec} 秒`;
    return s;
  }
}
