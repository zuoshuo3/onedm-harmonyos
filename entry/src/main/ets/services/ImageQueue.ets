/**
 * 内置图片查看器的图片队列（r344 新增，与 PlayerQueue 同构）。
 * 入口页（首页 / 文件页）在 NavStore.push('ImageViewer', …) 之前把队列
 * 写进这个模块级持有者，查看器 aboutToAppear 时按 filePath 在队列里认领自己的位置
 * （认领不到就退化为单条队列）。每次打开都整表覆盖，旧队列不会串到下一次打开。
 */
export interface ImageQueueItem {
  filePath: string;
  fileName: string;
}

export class ImageQueue {
  private static items: ImageQueueItem[] = [];

  /** 整表覆盖（入口页每次打开查看器前调用） */
  static set(items: ImageQueueItem[]): void {
    ImageQueue.items = items.slice();
  }

  /** 当前队列（查看器只读，不要修改返回的数组） */
  static get(): ImageQueueItem[] {
    return ImageQueue.items;
  }
}
