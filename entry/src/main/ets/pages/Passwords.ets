/**
 * 密码管理页（原创实现）
 * 对应原 1DM 的密码管理器：列出浏览器保存过的网站密码（只显示站点和账号，不显示密码原文），
 * 可删除某条。密码本身 AES 加密存着，删了就找不回来。
 */
import promptAction from '@ohos.promptAction';
import { PasswordStore, SavedPassword } from '../services/PasswordStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';

@Component
export struct Passwords {
  @State entries: SavedPassword[] = [];

  aboutToAppear(): void {
    this.reload();
  }

  private reload(): void {
    this.entries = PasswordStore.getInstance().getAllEntries();
  }




  build(): void {
    Column() {

      Text('浏览器保存的网站账号。密码 AES 加密存储，这里不显示原文；打开对应网站时自动填。')
        .fontSize(13).fontColor(Theme.muted()).padding({ left: 16, right: 16, bottom: 8 })

      if (this.entries.length === 0) {
        Text('还没有保存的密码。在浏览器里登录网站时，点“保存密码”就会出现在这里。')
          .fontSize(14).fontColor(Theme.muted()).padding(16)
      } else {
        List() {
          ForEach(this.entries, (e: SavedPassword) => {
            ListItem() {
              Row() {
                Column() {
                  Text(e.host).fontSize(15).fontColor(Theme.text())
                  Text(e.username.length > 0 ? e.username : '（无账号名）').fontSize(13).fontColor(Theme.muted())
                }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                  await PasswordStore.getInstance().deletePassword(e.host, e.username);
                  this.reload();
                  promptAction.showToast({ message: '已删除' });
                }).systemMaterial(Theme.material())
              }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
            }
          })
        }.layoutWeight(1).width('100%').padding({ left: 16, right: 16 })
      }
    }.padding({ bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
