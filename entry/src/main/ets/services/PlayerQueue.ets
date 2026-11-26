/**
 * 内置播放器的播放队列（r296 新增）。
 * 入口页（首页 / 文件页 / 任务详情）在 NavStore.push('VideoPlayer', …) 之前把队列
 * 写进这个模块级持有者，播放器 aboutToAppear 时按 filePath 在队列里认领自己的位置
 * （认领不到就退化为单条队列）。每次打开都整表覆盖，旧队列不会串到下一次打开。
 */
export interface PlayerQueueItem {
  filePath: string;
  fileName: string;
}

export class PlayerQueue {
  private static items: PlayerQueueItem[] = [];

  /** 整表覆盖（入口页每次打开播放器前调用） */
  static set(items: PlayerQueueItem[]): void {
    PlayerQueue.items = items.slice();
  }

  /** 当前队列（播放器只读，不要修改返回的数组） */
  static get(): PlayerQueueItem[] {
    return PlayerQueue.items;
  }
}
