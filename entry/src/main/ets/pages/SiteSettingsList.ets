/**
 * 按站点设置列表页（原创实现）
 * 对应原 1DM 的 WebsiteSettingsListActivity：列出所有有单独设置的站点，
 * 点进去改（广告拦截/桌面模式/JavaScript/自定义 UA），或删除恢复全局。
 */
import promptAction from '@ohos.promptAction';
import { SiteSettingsStore, SiteSettings } from '../services/SiteSettingsStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';

@Component
export struct SiteSettingsList {
  @State sites: SiteSettings[] = [];
  @State editing: SiteSettings | null = null;
  @State showEdit: boolean = false;
  @State editUa: string = '';
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.sites = SiteSettingsStore.getInstance().getAll();
  }




  build(): void {
    Stack() {
      Column() {
      List({ scroller: PageScrollers.siteSettings }) {
        // r424：栏高占位 + 说明行改作 List 首部条目（HomeTab r422
        // 同式）——滚动时说明行随列表滑走、条目钻到宿主标题栏下成为
        // 渐变模糊的作用面（r423 根列形态实测无此效）。本页 List 无
        // 横向 padding（条目自带 margin），说明行自有 padding 原样保留
        ListItem() {
          Column().width('100%').height(this.topInsetVp + 56)
        }
        ListItem() {
          Text('每个网站可以单独设广告拦截、桌面模式、JavaScript、UA，没设过的站走全局设置。').fontSize(13).fontColor(Theme.muted()).padding({ left: 16, right: 16, top: 12, bottom: 8 })
        }
        ForEach(this.sites, (s: SiteSettings) => {
          ListItem() {
            Column() {
              Text(s.domain).fontSize(16).fontColor(Theme.text())
              Text(this.describe(s)).fontSize(12).fontColor(Theme.muted())
              Row({ space: 8 }) {
                Button('编辑').padding({ left: 18, right: 18 }).onClick(() => {
                  this.editing = s;
                  this.editUa = s.userAgent;
                  this.showEdit = true;
                }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        Button('删除').padding({ left: 18, right: 18 }).onClick(async () => {
                  await SiteSettingsStore.getInstance().remove(s.domain);
                  await this.reload();
                }).systemMaterial(Theme.material())
              }
            }.padding(12).width('100%')
            .backgroundColor(Theme.surface())
            .borderRadius(8)
            .margin({ left: 16, right: 16, bottom: 8 })
          }
        })
      }.layoutWeight(1).width('100%')

      if (this.sites.length === 0) {
        Text('暂无站点单独设置。在浏览器里打开一个站，点“本站设置”添加。').fontSize(14).fontColor(Theme.muted()).padding(16)
      }
    }.padding({ bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())

    // 编辑弹窗（15 项三态 + 自定义 UA，对应原 1DM 的 50 项站点设置里可移植的部分）
    // r290：原「取消」按钮已删；本浮层不是 CustomDialog，改 Stack 底层点外侧取消
    //（回调与原按钮一致：showEdit = false，不保存），卡片是上层兄弟节点不误触
    if (this.showEdit && this.editing) {
      Stack() {
        Column().width('100%').height('100%').backgroundColor('rgba(0,0,0,0.22)')
          .onClick(() => {
            this.showEdit = false;
          })
        Column() {
          Text(this.editing.domain).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          Text('（开/关/跟随全局 三选一，用按钮切换）').fontSize(12).fontColor(Theme.muted())
          Scroll() {
            Column() {
              this.triRow('广告拦截', this.editing.adblock, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.adblock = v;
                }
              })
              this.triRow('桌面模式', this.editing.desktopMode, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.desktopMode = v;
                }
              })
              this.triRow('JavaScript', this.editing.javascript, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.javascript = v;
                }
              })
              this.triRow('弹窗拦截', this.editing.popupBlock, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.popupBlock = v;
                }
              })
              this.triRow('捕获音视频（嗅探）', this.editing.captureAudioVideo, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.captureAudioVideo = v;
                }
              })
              this.triRow('屏蔽整个网站', this.editing.blockWebsite, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.blockWebsite = v;
                }
              })
              this.triRow('强制允许缩放', this.editing.forceZoom, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.forceZoom = v;
                }
              })
              this.triRow('强制允许文本选择复制', this.editing.forceTextSelection, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.forceTextSelection = v;
                }
              })
              this.triRow('强制允许右键菜单', this.editing.forceContextMenu, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.forceContextMenu = v;
                }
              })
              this.triRow('省流量', this.editing.saveData, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.saveData = v;
                }
              })
              this.triRow('忽略 SSL 错误（鸿蒙不支持，仅记录）', this.editing.ignoreSslErrors, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.ignoreSslErrors = v;
                }
              })
              this.triRow('发送 Do Not Track', this.editing.doNotTrack, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.doNotTrack = v;
                }
              })
              this.triRow('移除识别头（Referer 等）', this.editing.removeIdentifyingHeaders, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.removeIdentifyingHeaders = v;
                }
              })
              this.triRow('第三方 Cookie', this.editing.thirdPartyCookies, (v: boolean | null) => {
                if (this.editing) {
                  this.editing.thirdPartyCookies = v;
                }
              })
              Text('自定义 UA（空 = 跟随全局）').fontSize(15).fontColor(Theme.text())
              TextInput({ placeholder: '如 Mozilla/5.0 …', text: this.editUa })
                .onChange((v: string) => {
                  this.editUa = v;
                })
            }.alignItems(HorizontalAlign.Start)
          }.layoutWeight(1)
          Row({ space: 8 }) {
            Button('保存').padding({ left: 18, right: 18 }).height(40).fontSize(15)
              .backgroundColor('rgba(128, 128, 128, 0.18)').fontColor($r('sys.color.font_primary')).borderRadius(20)
              .onClick(async () => {
              if (this.editing) {
                this.editing.userAgent = this.editUa.trim();
                await SiteSettingsStore.getInstance().set(this.editing.domain, this.editing);
              }
              this.showEdit = false;
              await this.reload();
              promptAction.showToast({ message: '已保存' });
            }).systemMaterial(Theme.material())
          }
        }.padding(16).backgroundColor(Theme.glass())
      .border({ width: 0.8, color: Theme.glassBorder() })
      .shadow({ radius: 32, color: 'rgba(0, 0, 0, 0.22)', offsetY: 12 })
      .borderRadius(12).clip(true).width('85%').height('85%').systemMaterial(Theme.material())
      }.width('100%').height('100%')
    }
    }.width('100%').height('100%')
  }

  /** 一行“三态”设置：标签 + 跟随全局/开/关 切换按钮 */
  @Builder
  triRow(label: string, value: boolean | null, onChange: (v: boolean | null) => void) {
    Row() {
      Text(label).fontSize(15).fontColor(Theme.text()).layoutWeight(1)
      Button(this.triText(value)).padding({ left: 18, right: 18 }).height(32).fontSize(13)
        .backgroundColor('rgba(128, 128, 128, 0.18)').fontColor($r('sys.color.font_primary')).borderRadius(20)
        .onClick(() => {
        onChange(SiteSettingsList.nextTri(value));
      }).systemMaterial(Theme.material())
    }.padding({ top: 4, bottom: 4 })
  }

  private describe(s: SiteSettings): string {
    const parts: string[] = [];
    parts.push(`广告拦截：${this.triText(s.adblock)}`);
    parts.push(`桌面模式：${this.triText(s.desktopMode)}`);
    parts.push(`JS：${this.triText(s.javascript)}`);
    if (s.userAgent.length > 0) {
      parts.push('自定义 UA');
    }
    if (s.blockWebsite === true) {
      parts.push('已屏蔽本站');
    }
    if (s.captureAudioVideo === false) {
      parts.push('本站不嗅探');
    }
    if (s.popupBlock === true) {
      parts.push('拦截弹窗');
    }
    return parts.join(' · ');
  }

  private triText(v: boolean | null): string {
    if (v === null) {
      return '跟随全局';
    }
    return v ? '开' : '关';
  }

  private static nextTri(v: boolean | null): boolean | null {
    if (v === null) {
      return true;
    }
    if (v === true) {
      return false;
    }
    return null;
  }
}
