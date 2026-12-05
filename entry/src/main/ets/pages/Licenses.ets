/**
 * 开源许可页（r465 新增）
 * 本应用内置的开源组件声明：aria2（下载引擎，GPL-2.0-or-later）与
 * FFmpeg 7.1.1（媒体转封装，LGPL 裁剪静态构建）。公开发布/分发前需有此页
 * 满足许可的署名与源码提供义务；自用无影响。
 * 挂载方式与 About/Logs 同款：HdsNavigation 目标页，标题栏由宿主提供、
 * 返回走导航栈原生返回（侧滑），本页不带返回按钮。
 */
import { Theme } from '../services/Theme';
import { PageScrollers } from '../services/PageScrollers';
import { Immersive } from '../services/Immersive';

@Component
export struct Licenses {
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  build(): void {
    Column() {
      Scroll(PageScrollers.licenses) {
        Column() {
          // 栏高占位（topInsetVp + 56，同 About：宿主标题栏渐变模糊、内容从 y=0 铺起）
          Column().width('100%').height(this.topInsetVp + 56)
          Text('本应用使用了以下开源组件，特此声明并致谢。').fontSize(14).fontColor(Theme.text())

          Text('aria2').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('下载引擎：多连接分段下载与断点续传。').fontSize(14).fontColor(Theme.text())
          Text('许可：GNU 通用公共许可证 v2 或更高版本（GPL-2.0-or-later）').fontSize(14).fontColor(Theme.text())
          Text('官网：aria2.github.io').fontSize(14).fontColor(Theme.muted())
          Text('源码：github.com/aria2/aria2').fontSize(14).fontColor(Theme.muted())

          Text('FFmpeg 7.1.1').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('媒体处理：HLS 等下载完成后转封装为 MP4。').fontSize(14).fontColor(Theme.text())
          Text('许可：GNU 宽通用公共许可证（LGPL）；本应用使用 LGPL 裁剪版静态构建。').fontSize(14).fontColor(Theme.text())
          Text('官网：ffmpeg.org').fontSize(14).fontColor(Theme.muted())
          Text('源码：github.com/FFmpeg/FFmpeg').fontSize(14).fontColor(Theme.muted())

          Text('源码获取').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('如需本应用所用上述开源组件的对应源码（包括本应用的修改与构建脚本），请联系开发者索取。').fontSize(14).fontColor(Theme.text())
        }.padding(16).alignItems(HorizontalAlign.Start).width('100%')
      }.layoutWeight(1).width('100%')
    }.padding({ bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
