/**
 * 域名→App 映射管理页（原创实现）
 * 对应原 1DM 的 UrlToAppMappingActivity：增删改域名到 App 的映射，
 * 导入/导出（每行“域名 映射”）、重置内置默认。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import { UrlAppMappingStore, UrlAppMapping } from '../services/UrlAppMappingStore';
import { Theme } from '../services/Theme';
import { MediaHelper } from '../services/MediaHelper';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';

@Component
export struct UrlAppMappingPage {
  @State mappings: UrlAppMapping[] = [];
  @State domainInput: string = '';
  @State mappingInput: string = '';
  @State importText: string = '';
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.mappings = UrlAppMappingStore.getInstance().getAll();
  }




  /** r424：说明行本体（原 build 内联行抽出）。inList=true 作 List 首部
   * 条目时去掉自有横向 padding（List padding 承担），余逐项不变 */
  @Builder
  private urlMappingDescRow(inList: boolean) {
    Text('浏览器遇到匹配的域名时，提示用对应 App 打开。映射值是应用包名，可多个，用逗号分隔。')
      .fontSize(13).fontColor(Theme.muted()).padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 })
  }

  /** r424：新增映射表单卡本体（原 build 内联卡抽出，代码逐项不变）；
   * 本页只作 List 首部条目用（列表恒在，无根列形态） */
  @Builder
  private urlMappingFormCard() {
    Column() {
      Text('新增映射').fontSize(15).fontColor(Theme.text())
      TextInput({ placeholder: '域名，如 *.youtube.com 或 example.com', text: this.domainInput })
        .onChange((v: string) => {
          this.domainInput = v;
        })
      TextInput({ placeholder: '应用包名，如 com.google.android.youtube', text: this.mappingInput })
        .onChange((v: string) => {
          this.mappingInput = v;
        })
      Button('添加 / 更新').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
        const ok: boolean = await UrlAppMappingStore.getInstance().set(this.domainInput, this.mappingInput);
        if (ok) {
          this.domainInput = '';
          this.mappingInput = '';
          await this.reload();
          promptAction.showToast({ message: '已保存' });
        } else {
          promptAction.showToast({ message: '域名或包名不对（域名栏不能填 intent）' });
        }
      }).systemMaterial(Theme.material())
    }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
  }

  build(): void {
    Column() {
      // 列表
      List({ scroller: PageScrollers.urlAppMapping }) {
        // r424：栏高占位 + 说明行 + 新增表单卡作 List 首部条目
        // （HomeTab r422 同式）——滚动时头部随列表滑走、条目钻到宿主
        // 标题栏下成为渐变模糊的作用面（r423 根列形态实测无此效）
        ListItem() {
          Column().width('100%').height(this.topInsetVp + 56)
        }
        ListItem() {
          this.urlMappingDescRow(true)
        }
        ListItem() {
          this.urlMappingFormCard()
        }
        ForEach(this.mappings, (m: UrlAppMapping) => {
          ListItem() {
            Column() {
              Text(m.domain).fontSize(15).fontColor(Theme.text())
              Text(m.mapping).fontSize(13).fontColor(Theme.muted()).maxLines(1)
              Row({ space: 8 }) {
                Button('编辑').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                  this.domainInput = m.domain;
                  this.mappingInput = m.mapping;
                }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                  await UrlAppMappingStore.getInstance().remove(m.domain);
                  await this.reload();
                }).systemMaterial(Theme.material())
              }.padding({ top: 4 })
            }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
          }
        })
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16, top: 8 })

      // 导入导出
      Column() {
        Row({ space: 8 }) {
          Button('导出').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
            try {
              const ctx = getContext(this) as common.UIAbilityContext;
              const text: string = UrlAppMappingStore.getInstance().exportText();
              const path: string = MediaHelper.writeTextFile(ctx, 'url_app_mapping.txt', text);
              promptAction.showToast({ message: `已导出到 ${path}` });
            } catch (e) {
              promptAction.showToast({ message: `导出失败: ${(e as Error).message}` });
            }
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
          Button('重置内置默认').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
            await UrlAppMappingStore.getInstance().resetToDefaults();
            await this.reload();
            promptAction.showToast({ message: '已恢复内置默认映射' });
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
        TextInput({ placeholder: '粘贴导入文本（每行“域名 映射”）', text: this.importText })
          .height(64)
          .onChange((v: string) => {
            this.importText = v;
          })
        Button('导入').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
          const n: number = await UrlAppMappingStore.getInstance().importText(this.importText);
          this.importText = '';
          await this.reload();
          promptAction.showToast({ message: `导入了 ${n} 条映射` });
        }).systemMaterial(Theme.material())
      }.padding(12)
    }.padding({ bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
