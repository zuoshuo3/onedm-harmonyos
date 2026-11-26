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

@Component
export struct UrlAppMappingPage {
  @State mappings: UrlAppMapping[] = [];
  @State domainInput: string = '';
  @State mappingInput: string = '';
  @State importText: string = '';

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.mappings = UrlAppMappingStore.getInstance().getAll();
  }




  build(): void {
    Column() {

      Text('浏览器遇到匹配的域名时，提示用对应 App 打开。映射值是应用包名，可多个，用逗号分隔。')
        .fontSize(13).fontColor(Theme.muted()).padding({ left: 16, right: 16, bottom: 8 })

      // 新增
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

      // 列表
      List() {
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
