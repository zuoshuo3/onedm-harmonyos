/**
 * 文本查看器（原创实现）
 * 对应原 1DM 的 TextViewerActivity：查看下载好的文本文件（.txt/.srt/.vtt/.log/.md/.json 等），
 * 全文搜索（匹配计数、高亮、上一个/下一个）、6 档字号、换行开关、另存为 .html。
 * 从下载列表点“查看”进来，参数 filePath（完整路径）。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { Theme } from '../services/Theme';
import { MediaHelper } from '../services/MediaHelper';
import { Immersive } from '../services/Immersive';

/** 一段文本：是否匹配搜索词 */
interface TextSeg {
  text: string;
  match: boolean;
}

const FONT_SIZES: number[] = [10, 14, 18, 22, 26, 30];

@Component
export struct TextViewer {
  /** 宿主传入的文件路径（r288 A6：原 router 参数 filePath；页眉是文件名+另存为的
   * 复合形态，宿主隐藏原生标题栏、页眉保持原样，返回走导航栈） */
  @Prop filePathParam: string = '';
  @State filePath: string = '';
  @State fileName: string = '';
  @State content: string = '';
  @State loading: boolean = true;
  @State query: string = '';
  @State fontSizeIdx: number = 1;
  @State wrap: boolean = true;
  /** 当前定位到的匹配序号（0 起） */
  @State currentMatch: number = 0;

  aboutToAppear(): void {
    this.filePath = this.filePathParam;
    this.fileName = this.filePath.split('/').pop() ?? '';
    this.loadFile();
  }

  private loadFile(): void {
    if (this.filePath.length === 0) {
      this.content = '未指定文件';
      this.loading = false;
      return;
    }
    try {
      const file: fs.File = fs.openSync(this.filePath, fs.OpenMode.READ_ONLY);
      try {
        const stat: fs.Stat = fs.statSync(this.filePath);
        // 只读前 512KB，太大不全读
        const len: number = Math.min(stat.size, 512 * 1024);
        const buf: ArrayBuffer = new ArrayBuffer(len);
        fs.readSync(file.fd, buf, { offset: 0, length: len });
        this.content = new util.TextDecoder().decodeToString(new Uint8Array(buf));
        if (stat.size > len) {
          this.content += '\n\n……（文件太大，只显示前 512KB）';
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      this.content = `读文件失败: ${(e as Error).message}`;
    }
    this.loading = false;
  }

  /** 匹配总数（不区分大小写） */
  private matchCount(): number {
    const q: string = this.query.trim();
    if (q.length === 0) {
      return 0;
    }
    const lower: string = this.content.toLowerCase();
    const needle: string = q.toLowerCase();
    let count = 0;
    let idx: number = lower.indexOf(needle);
    while (idx >= 0) {
      count++;
      idx = lower.indexOf(needle, idx + needle.length);
    }
    return count;
  }

  /** 把一段文本按搜索词切成普通/匹配两段式（不区分大小写） */
  private segmentsOf(text: string): TextSeg[] {
    const q: string = this.query.trim();
    const segs: TextSeg[] = [];
    if (q.length === 0) {
      segs.push({ text: text, match: false });
      return segs;
    }
    const lower: string = text.toLowerCase();
    const needle: string = q.toLowerCase();
    let pos = 0;
    let idx: number = lower.indexOf(needle);
    while (idx >= 0) {
      if (idx > pos) {
        segs.push({ text: text.substring(pos, idx), match: false });
      }
      segs.push({ text: text.substring(idx, idx + needle.length), match: true });
      pos = idx + needle.length;
      idx = lower.indexOf(needle, pos);
    }
    if (pos < text.length) {
      segs.push({ text: text.substring(pos), match: false });
    }
    return segs;
  }

  /** 带搜索高亮的文本行 */
  @Builder
  highlightedLine(line: string, fontSize: number) {
    Text() {
      ForEach(this.segmentsOf(line), (seg: TextSeg) => {
        Span(seg.text)
          .fontSize(fontSize)
          .fontColor(seg.match ? '#D93025' : Theme.text())
          .fontWeight(seg.match ? FontWeight.Bold : FontWeight.Normal)
      })
    }
  }

  private fontSize(): number {
    return FONT_SIZES[this.fontSizeIdx];
  }

  private saveAsHtml(): void {
    const base: string = this.fileName.replace(/\.[^.]+$/, '');
    const safe: string = base.length > 0 ? base : `text_${Date.now()}`;
    const html: string = `<!DOCTYPE html>\n<html><head><meta charset="utf-8"><title>${safe}</title></head><body><pre>${this.content}</pre></body></html>`;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const path: string = MediaHelper.writeTextFile(ctx, `${safe}.html`, html);
      promptAction.showToast({ message: `已另存为 ${path}` });
    } catch (e) {
      promptAction.showToast({ message: `保存失败: ${(e as Error).message}` });
    }
  }




  build(): void {
    Column() {
      Row() {
        Text(this.fileName).fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1).maxLines(1)
        Button('另存为').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          this.saveAsHtml();
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}.padding({ left: 16, right: 16, top: 12, bottom: 12 }).width('100%')

      // 搜索 + 匹配计数 + 上一个/下一个
      Row({ space: 8 }) {
        TextInput({ placeholder: '全文搜索', text: this.query })
          .layoutWeight(1)
          .onChange((v: string) => {
            this.query = v;
            this.currentMatch = 0;
          })
        Text(this.query.trim().length > 0 ? `${this.matchCount()} 处` : '')
          .fontSize(12).fontColor(Theme.muted())
        Button('上一个').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          const n: number = this.matchCount();
          if (n > 0) {
            this.currentMatch = (this.currentMatch - 1 + n) % n;
          }
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        Button('下一个').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          const n: number = this.matchCount();
          if (n > 0) {
            this.currentMatch = (this.currentMatch + 1) % n;
          }
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}.padding({ left: 16, right: 16, bottom: 8 })

      Row({ space: 8 }) {
        Text(`字号 ${this.fontSize()}sp`).fontSize(14).fontColor(Theme.text())
        Button('A-').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          if (this.fontSizeIdx > 0) {
            this.fontSizeIdx--;
          }
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        Button('A+').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          if (this.fontSizeIdx < FONT_SIZES.length - 1) {
            this.fontSizeIdx++;
          }
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        Blank()
        Button(this.wrap ? '换行：开' : '换行：关').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          this.wrap = !this.wrap;
        }).systemMaterial(Theme.material())
      }.padding({ left: 16, right: 16, bottom: 8 })

      if (this.loading) {
        Text('加载中…').fontSize(14).fontColor(Theme.muted()).padding(16)
      } else if (this.wrap) {
        Scroll() {
          this.highlightedLine(this.content, this.fontSize())
        }.layoutWeight(1).width('100%').padding(16)
      } else {
        // 不换行：每行单独一行，外层竖向滚、内层横向滚看长行
        Scroll() {
          Scroll() {
            Column() {
              ForEach(this.content.split('\n'), (line: string) => {
                this.highlightedLine(line, this.fontSize())
              })
            }.alignItems(HorizontalAlign.Start)
          }.scrollable(ScrollDirection.Horizontal)
        }.layoutWeight(1).width('100%').padding(16)
      }
    }.padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
