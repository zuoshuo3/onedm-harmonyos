/**
 * 任务相关弹窗（r254 布局改版新增，从 DownloadList 抽出，首页与任务详情页共用）。
 * 真 CustomDialog，材质挂 Controller 上。
 * r312：新增分享解析两弹窗（粘贴链接 → 解析结果列表），样式照 NewDownloadDialog。
 * r313：抖音解析改为弹窗内挂隐藏 Web 把分享页跑起来再读 DOM（纯 HTTP 已拿不到数据，
 * 见 ShareParser 文件头）；小红书 / YouTube 仍走原来的 HTTP 路径，未动。
 * r314：抖音提取加诊断日志（统一前缀 ShareParseWeb）+ 性能条目旁路探针——r313 真机
 * 在 25 秒超时口失败、日志里没有任何提取内部信息，本版先补可见性：每轮轮询的
 * video 地址 / 标题 / 图片数 / 文档长度 / 正文开头都落日志，另探资源加载记录里的
 * 疑似视频文件地址，video 没给直链时探针命中也可直接当视频地址收下。
 * r315：r314 真机日志坐实提取 Web 25 秒全程停在 about:blank（htmlLen 恒 39、目标页
 * pageEnd 从未出现、也无 webError）——目标 loadUrl 根本没生效。根因在加载时序：
 * 旧写法每次提取新建控制器、Web 靠 webActive 条件挂载、且在 onControllerAttached
 * 里同步 loadUrl，与声明式初始 src(about:blank) 的加载相撞被吞。改对齐 BrowserLite
 * 里真机验证过的 NavWebFetcher 时序：Web 在弹窗内常驻挂载、控制器只建一个长期持有，
 * onControllerAttached 只登记 + 设 UA、不发导航；目标导航由提取入口在控制器就绪后
 * 按需 loadUrl（同 fetchText 的发法）。另加安全网：第 3 轮轮询时当前地址仍是
 * about:blank 就重发一次导航（只重发一次，落日志 ShareParseWeb reload issued）。
 * r316：r315 真机证明导航已修好（目标页 pageEnd 到达、htmlLen 涨到 63165），但抖音
 * 给普通安卓 WebView UA 发的是「抱歉出错了 请尝试在抖音内观看」的墙页（无 video、
 * 无图），且页面试图跳起 App 时报 ERR_UNKNOWN_URL_SCHEME(-302) 被当主文档错误直接
 * 收尾。本版两处改动：① 提取 Web 的 UA 换成微信安卓 UA——抖音分享链本就是为微信内
 * 打开设计的，iesdouyin 对 MicroMessenger UA 发的应是带真 <video> 的可播放页（假设，
 * 待真机验证，start 日志带 ua=wechat 标记本实验）；② onErrorReceive 遇 -302
 * （WebNetErrorList.ERR_UNKNOWN_URL_SCHEME）不再收尾，只落一行日志、轮询继续，
 * 其余主文档错误行为不变。
 * r317：r316 真机证明微信 UA 有效（墙页消失、真页面与作品标题都拿到），但视频作品被
 * 误判成图文——微信页里 <video> 要点封面后才创建，轮询全程 hv=0，而「无 video +
 * 跑满 3 秒 + 有大图」的图文判定抢先把视频封面图（68.7KB webp）收下了。本版三改：
 * ① 按 Web 当前地址认页面类型（/share/video/ = 视频、/share/note/ = 图文），视频页
 * 永不走图文收尾，只能等视频地址或 25 秒超时失败；② 视频页内容已加载却连续两轮
 * 没 video 元素时，模拟点一次封面/播放钮唤醒播放器（每次提取至多一次）；③ 结果
 * 弹窗点「下载」/「全部下载」成功后自动关闭（用户问为什么点完下载窗口还在）。
 * r318：r317 真机——视频链全程跑通（playwm 地址提取到、mp4 下完 7.47MB 登记进
 * 相册）；图文链失败，两个实证原因：① 图文页加载约 6.6 秒后自己跳起 App
 * （pageEnd 落到 snssdk1128://aweme/detail/...，click_wap_note_auto_open），
 * 主文档被带走、页面变回 about:blank，剩下 18 秒全是空轮询直到超时；② 页面还
 * 活着时 imgs 恒为 1——图集其余图是懒加载，只躺在 DOM 的 data-src 里、从没真
 * 加载，naturalWidth 门槛永远过不了。本版三改：① 提取 Web 加 onOverrideUrlLoading，
 * 非 http(s) 导航一律拦下（about: 放行），页面不会再被 App 跳转带走；② 轮询脚本
 * 新增 imgsAll——扫所有 img 的 currentSrc/src/data-src/data-original/srcset 首址，
 * 按抖音 CDN 域名过滤、排除 avatar、去重保序，不设 naturalWidth 门槛；图文收尾
 * 改为 imgsAll 连续两轮不变（稳定）才收下它，imgsAll 为空时回退老规则；③ 视频
 * 地址组装处（ShareParser.douyinVideoResultFromWeb）把 playwm 换成 play 取无水印版。
 * r338：撤 r336 的 SDK 探针（真机定案主站在隐藏 Web 里不加载应用与签名 SDK，
 * 此路不通，脚本 / 阶段函数 / 状态字段全删）；图文收尾新增 cleanapi 换图——
 * 2026-11-25 外部验证定案一条零签名通道：原生 HTTP GET douyin.com 的
 * /aweme/v1/web/aweme/detail/（只带 aweme_id + aid=6383，请求头 Origin 为
 * open.douyin.com、桌面 UA，无签名无 cookie）可回 status_code=0 的
 * aweme_detail，images[].url_list[0] 是干净全尺寸地址（模板
 * tplv-dy-aweme-images，实测 2160x2880 对 DOM 水印版 1308x1744），且 detail
 * 图对象 id 与 DOM 赢家逐一同序对应。图文收尾后、交付前发这一枪：按对象 id
 * 匹配（对不上按序位兜底）把赢家地址换成 url_list[0]，恰落一行 cleanapi
 * 日志；该通道不稳定（风控时 403），任何失败静默回退 DOM 水印地址、照旧交付。
 */
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import http from '@ohos.net.http';
import webview from '@ohos.web.webview';
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import { WebNetErrorList } from '@ohos.web.netErrorList';
import { Theme } from '../services/Theme';
import { ShareParseResult, ShareCandidate, DouyinWebData, ShareParser, ShareCaptionTrack } from '../services/ShareParser';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { MediaHelper } from '../services/MediaHelper';
import { logInfo, logWarn } from '../utils/Logger';
import { buildFtpUri, sanitizeFileName } from '../utils/UrlUtils';

/**
 * r316：抖音 Web 提取用的微信安卓 UA（仅提取 Web 用，应用默认 UA / BrowserLite 不动）。
 * r313 起用的是普通安卓移动 UA，r315 真机被抖音发了「请在抖音内观看」的墙页；
 * 分享链本为微信内打开设计，换 MicroMessenger UA 试拿可播放页（假设，待验证）。
 */
const DOUYIN_WEB_UA: string =
  'Mozilla/5.0 (Linux; Android 14; SGT-AL00 Build/HUAWEISGT-AL00; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/116.0.0.0 Mobile Safari/537.36 MicroMessenger/8.0.49.2600(0x28003133) WeChat/arm64 Weixin NetType/WIFI Language/zh_CN ABI/arm64';
/** r313：抖音 Web 提取失败（超时 / 只有 blob 地址 / 页面加载出错）统一给用户的提示 */
const DOUYIN_WEB_FAIL_MESSAGE: string = '抖音解析失败：页面未给出视频地址，可在浏览器打开该链接后用抓取下载';
/**
 * r338：cleanapi 详情请求用的桌面 Chrome UA（与 ShareParser 的 DESKTOP_UA
 * 同串；r336 探针阶段曾借它加载主站，探针已撤、常量留给 cleanapi 用）。
 */
const DOUYIN_DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
/**
 * r313：抖音页面轮询脚本——读第一个 video 的地址、og 标题、描述和大图列表，拼成 JSON 返回。
 * runJavaScript 的字符串结果会被 ArkWeb 再包一层引号，调用方按 BrowserLite 的老办法解包。
 * r314：多带三个诊断 / 旁路字段——perf 是性能条目里第一个疑似视频文件的资源地址
 * （域名带 douyinvod，或带 .mp4 且域名带 snssdk / douyin），htmlLen 是文档 HTML
 * 长度，bodyHint 是正文开头 60 字（认验证页、拦截页用）。
 * r318：再多带 imgsAll——DOM 全量图集（扫所有 img 的 currentSrc / src /
 * data-src / data-original / srcset 首址，脚本侧已按抖音 CDN 域名过滤、排除
 * avatar、去重保序），懒加载还没真加载的图靠它才能收齐；imgs 字段原样保留。
 * r319：imgsAll 改按「照片」归组——同一 img 的全部候选地址（srcset 每一项、
 * data-src、data-original、src、currentSrc）先过滤，再以去掉查询串与 ~tplv-
 * 模板后缀的地址为键归组，每组只留最佳变体：优先不带 dy-shrink 的，其次
 * dy-shrink 宽度数字最大的，平局取先遇到的；赢家保留完整原地址（签名不动）。
 * r320：imgsAll 收集时整元素跳过「已加载且 naturalWidth<500」的小图——已加载
 * 又小的一定是页面装饰（logo / 图标 / 角标，r319 真机混进一张 180×72 的抖音
 * logo JPEG、还被命名成 .png）；图集照片要么还没加载（naturalWidth=0，靠
 * data-src 等候选地址照收）、要么加载了也是大图，不受这条门影响。
 * r325：imgsAll 再整元素跳过「被链到其他作品的链接包裹」的 img——用户纠正
 * 「时至今日」那篇作品其实只有 1 张图，我们收的第 2 张是作者另一作品的封面：
 * 分享页下半部会渲染作者其他作品 / 推荐作品的封面，与正片同仓库（tos-cn-i-
 * 0813c000-ce），r324 的仓库分组分不开。脚本从 location.href 抠当前作品 id，
 * 逐 img 往上找最近的 <a> 祖先（至多 8 层），其 href 能抠出作品 id（share/
 * note|video、/detail/、group_id 三种式样依次试）且与当前 id 不同才跳过；
 * href 抠不出 id、或页面地址抠不出当前 id 时整条规则不生效。跳过数经 owSkip
 * 字段回传，收尾时落一行 other-work skip 日志——残余风险：若真机页面把其他
 * 作品封面做成可点 div 而非 <a>，本规则不会触发（skip 恒 0 而多图仍出现），
 * 靠这行日志的有无定性，本版不臆造其他结构规则。
 * r326（诊断版，行为不变）：轮询脚本多带 fps——每个 imgsAll 赢家对应 img 元素
 * 的结构指纹（祖先链 5 层「标签.首个类名」/ getBoundingClientRect 整数 /
 * naturalWidth×naturalHeight，每条截断 110 字、至多 8 条）。赢家→元素映射在
 * 脚本侧用 pElem 与 pBest 同步维护（建组与两次换赢家时都记下贡献元素）。图文
 * 两种收尾（双稳 / 15 秒最佳快照）在 settle 前落一行 ShareParseWeb domfp——
 * r325 真机证明异作品封面不是 <a> 包裹（skip 行未现），且与正片同仓库、地址
 * 形态也像，下一刀的结构判据要先有这份真机 DOM 证据，本版只取证不过滤。
 * （r326 未单独交付，与 r327 一并出。）
 * r327：① 结构过滤——imgsAll 组装完后按赢家元素再筛一轮：第一个赢家元素定
 * 基准（其祖父容器 + 页面 rect 宽高），其余赢家须「与基准同祖父容器」或
 * 「宽高都与基准差 ≤15%」才保留（基准宽或高为 0 时只认容器）；正片是同一
 * 轮播的一组幻灯片、或文章里同尺寸的一组图，异作品封面在推荐区、容器与
 * 尺寸都不同。丢弃数经 structDrop 回传，收尾落一行 struct drop 日志（恒落，
 * 含 0——先看清规则在真机上的实际行为再收紧）。② 优先干净版——同一元素
 * 的候选先分水印（tplv-dy-water / -water-v）与干净两组：只要有干净候选，
 * 水印候选整个不参与挑选（签名地址改不得、403 已验，只能用页面另行签好
 * 的干净变体）；全是水印时照旧。
 * r328：脚本数据成员资格过滤——r327 真机 domfp 定案：正片与异作品封面是
 * 同一条 related 轨道里相邻的两个格子（同祖先链、同尺寸 163×217），容器 /
 * 尺寸判据原理上分不开。改用页面自带数据：当前作品的图片在初始文档的
 * <script> 数据（SSR / 注水 JSON）里有完整地址，异作品封面是页面跑起来
 * 后客户端调接口渲染的，其地址不在任何 <script> 文本里。脚本每轮把全部
 * <script> 文本（上限 300 万字）先解转义（\/ 与 \u002f 归一为 /），再用
 * CDN 地址式样抠出图片对象 id 集合；imgsAll 赢家逐个抠自身对象 id，不在
 * 集合里的丢弃（scriptDrop 回传，scriptIds 回传集合大小）。守卫：集合
 * 非空且至少一个赢家命中才启用过滤——最坏情况与 r327 行为完全一致，
 * 不会把正片误删。集合大小与丢弃数收尾落一行 scriptids 日志。
 */
const DOUYIN_POLL_SCRIPT: string = `(function(){var v='';var hv=0;var vs=document.querySelectorAll('video');` +
  `for(var i=0;i<vs.length;i++){hv=1;var s='';try{s=vs[i].currentSrc||vs[i].src||'';}catch(e){}` +
  `if(!s){var ss=vs[i].querySelectorAll('source');for(var j=0;j<ss.length;j++){` +
  `try{s=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}if(s)break;}}` +
  `if(s){v=s;break;}}` +
  `var title='';var og=document.querySelector('meta[property="og:title"]');` +
  `if(og){title=og.getAttribute('content')||'';}if(!title){title=document.title||'';}` +
  `var desc='';var dm=document.querySelector('meta[name="description"]');` +
  `if(dm){desc=dm.getAttribute('content')||'';}` +
  `var imgs=[];var is=document.querySelectorAll('img');` +
  `for(var k=0;k<is.length;k++){var im=is[k];try{if(im.naturalWidth>=500){` +
  `var u=im.currentSrc||im.src||'';if(u){imgs.push(u);}}}catch(e){}}` +
  `var imgsAll=[];var cdns=['byteimg','snssdk','douyinpic','bytecdn'];` +
  `var pOrder=[];var pBest={};var pElem={};` +
  `var curId='';try{var cm=location.href.match(/(?:share\\/)?(?:note|video)\\/(\\d{10,})/);if(cm){curId=cm[1];}}catch(e){}` +
  `var owSkip=0;` +
  `for(var m=0;m<is.length;m++){var im2=is[m];` +
  `try{if(im2.naturalWidth>0&&im2.naturalWidth<500){continue;}}catch(e){}` +
  `if(curId){var owHit=false;var anc=im2.parentElement;var lv=0;` +
  `while(anc&&lv<8){lv++;` +
  `if(anc.tagName==='A'){var hr='';try{hr=anc.getAttribute('href')||'';}catch(e){}` +
  `if(hr){var wid='';var mm=hr.match(/share\\/(?:note|video)\\/(\\d{10,})/);if(mm){wid=mm[1];}` +
  `if(!wid){mm=hr.match(/\\/detail\\/(\\d{10,})/);if(mm){wid=mm[1];}}` +
  `if(!wid){mm=hr.match(/[?&]group_id=(\\d{10,})/);if(mm){wid=mm[1];}}` +
  `if(wid&&wid!==curId){owHit=true;}}` +
  `break;}` +
  `anc=anc.parentElement;}` +
  `if(owHit){owSkip++;continue;}}` +
  `var cand=[];` +
  `try{var sset=im2.getAttribute('srcset');if(sset){var parts=sset.split(',');` +
  `for(var pi=0;pi<parts.length;pi++){var tok=parts[pi].trim().split(' ')[0];if(tok){cand.push(tok);}}}}catch(e){}` +
  `try{var a2=im2.getAttribute('data-src');if(a2){cand.push(a2);}}catch(e){}` +
  `try{var a3=im2.getAttribute('data-original');if(a3){cand.push(a3);}}catch(e){}` +
  `try{var a1=im2.getAttribute('src');if(a1){cand.push(a1);}}catch(e){}` +
  `try{if(im2.currentSrc){cand.push(im2.currentSrc);}}catch(e){}` +
  `var hasClean=false;for(var cj=0;cj<cand.length;cj++){var cl=cand[cj].toLowerCase();` +
  `if(cl.indexOf('tplv-dy-water')<0&&cl.indexOf('-water-v')<0){hasClean=true;break;}}` +
  `for(var n=0;n<cand.length;n++){var uu=cand[n];if(uu.indexOf('//')===0){uu='https:'+uu;}` +
  `if(uu.indexOf('http')!==0){continue;}var low=uu.toLowerCase();if(low.indexOf('avatar')>=0){continue;}` +
  `if(hasClean&&(low.indexOf('tplv-dy-water')>=0||low.indexOf('-water-v')>=0)){continue;}` +
  `var okh=false;for(var h=0;h<cdns.length;h++){if(low.indexOf(cdns[h])>=0){okh=true;break;}}` +
  `if(!okh){continue;}` +
  `var key=uu.split('?')[0];var ti=key.indexOf('~');if(ti>=0){key=key.substring(0,ti);}` +
  `var shr=low.indexOf('dy-shrink')>=0;var wid=0;` +
  `if(shr){var si=low.indexOf('dy-shrink:');if(si>=0){var wn='';var ci=si+10;` +
  `while(ci<low.length&&low.charAt(ci)>='0'&&low.charAt(ci)<='9'){wn+=low.charAt(ci);ci++;}` +
  `if(wn){wid=parseInt(wn,10);}}}` +
  `var cur=pBest[key];` +
  `if(!cur){pBest[key]={u:uu,s:shr,w:wid};pOrder.push(key);pElem[key]=im2;}` +
  `else if(cur.s&&!shr){cur.u=uu;cur.s=false;cur.w=wid;pElem[key]=im2;}` +
  `else if(cur.s&&shr&&wid>cur.w){cur.u=uu;cur.w=wid;pElem[key]=im2;}}}` +
  `for(var oi=0;oi<pOrder.length;oi++){imgsAll.push(pBest[pOrder[oi]].u);}` +
  `var fps=[];` +
  `var fpOne=function(el){var path='';var anc=null;try{anc=el.parentElement;}catch(e){}` +
  `var lv2=0;while(anc&&lv2<5){lv2++;var tg='';try{tg=(anc.tagName||'').toLowerCase();}catch(e){}` +
  `var ct='';try{var cn=anc.className;if(cn!==null&&cn!==undefined){if(typeof cn!=='string'){cn=cn.toString();}` +
  `var toks=(''+cn).split(/\\s+/);for(var txi=0;txi<toks.length;txi++){if(toks[txi]){ct=toks[txi];break;}}}}catch(e){}` +
  `if(ct){ct=ct.toLowerCase().replace(/[^a-z0-9-]/g,'').substring(0,12);}` +
  `path+=(path?'/':'')+tg+(ct?('.'+ct):'');try{anc=anc.parentElement;}catch(e){anc=null;}}` +
  `var rr='';try{var gr=el.getBoundingClientRect();rr='|r'+Math.round(gr.top)+','+Math.round(gr.left)+','+Math.round(gr.width)+','+Math.round(gr.height);}catch(e){}` +
  `var nn='';try{nn='|n'+(el.naturalWidth||0)+'x'+(el.naturalHeight||0);}catch(e){}` +
  `var fs=path+rr+nn;if(fs.length>110){fs=fs.substring(0,110);}return fs;};` +
  `for(var fi=0;fi<pOrder.length&&fi<8;fi++){var fstr='';try{fstr=fpOne(pElem[pOrder[fi]]);}catch(e){}fps.push(fstr);}` +
  `var structDrop=0;` +
  `if(pOrder.length>1){var gpList=[];var gpUid=0;` +
  `var gpKeyOf=function(el){var gp=null;try{gp=el.parentElement?el.parentElement.parentElement:null;}catch(e){}` +
  `if(!gp){gpUid++;return 'u'+gpUid;}` +
  `for(var gi=0;gi<gpList.length;gi++){if(gpList[gi]===gp){return gi;}}` +
  `gpList.push(gp);return gpList.length-1;};` +
  `var rectOf=function(el){var w=0;var h=0;try{var r9=el.getBoundingClientRect();w=Math.round(r9.width);h=Math.round(r9.height);}catch(e){}return [w,h];};` +
  `var refEl=pElem[pOrder[0]];var g0=gpKeyOf(refEl);var r0=rectOf(refEl);var w0=r0[0];var h0=r0[1];` +
  `var keptAll=[];var keptFps=[];` +
  `for(var si2=0;si2<pOrder.length;si2++){var el2=pElem[pOrder[si2]];var keep=false;` +
  `if(si2===0){keep=true;}else if(gpKeyOf(el2)===g0){keep=true;}` +
  `else if(w0>0&&h0>0){var rs=rectOf(el2);if(Math.abs(rs[0]-w0)<=0.15*w0&&Math.abs(rs[1]-h0)<=0.15*h0){keep=true;}}` +
  `if(keep){keptAll.push(imgsAll[si2]);if(si2<fps.length){keptFps.push(fps[si2]);}}else{structDrop++;}}` +
  `imgsAll=keptAll;fps=keptFps;}` +
  `var BS=String.fromCharCode(92);` +
  `var idSet={};var scriptIds=0;` +
  `try{var scs=document.scripts;var sAll='';` +
  `for(var sci=0;sci<scs.length&&sAll.length<3000000;sci++){var st='';try{st=scs[sci].textContent||'';}catch(e){}` +
  `if(st){if(sAll.length+st.length>3000000){st=st.substring(0,3000000-sAll.length);}sAll+=st;}}` +
  `if(sAll){sAll=sAll.split(BS+'/').join('/').split(BS+'u002f').join('/').split(BS+'u002F').join('/').split(BS+'U002f').join('/').split(BS+'U002F').join('/');` +
  `var idRe=/(?:douyinpic|douyincdn|byteimg|snssdk)[^\\/\\s"']*\\/(?:obj\\/)?[^\\/~?"'\\s]+\\/([A-Za-z0-9_-]{16,})(?:[~?"']|$)/g;var sm=null;` +
  `while((sm=idRe.exec(sAll))!==null){if(!idSet[sm[1]]){idSet[sm[1]]=1;scriptIds++;}}}}catch(e){}` +
  `var oidOf=function(u){var mm=null;try{mm=u.match(/(?:douyinpic|douyincdn|byteimg|snssdk)[^\\/]*\\/(?:obj\\/)?[^\\/~?"']+\\/([A-Za-z0-9_-]{16,})(?:[~?"']|$)/);}catch(e){}return mm?mm[1]:'';};` +
  `var scriptDrop=0;` +
  `if(scriptIds>0&&imgsAll.length>0){var oids=[];var anyIn=false;` +
  `for(var wi=0;wi<imgsAll.length;wi++){var oid=oidOf(imgsAll[wi]);oids.push(oid);if(oid&&idSet[oid]){anyIn=true;}}` +
  `if(anyIn){var fAll=[];var fFps=[];` +
  `for(var wj=0;wj<imgsAll.length;wj++){if(oids[wj]&&idSet[oids[wj]]){fAll.push(imgsAll[wj]);if(wj<fps.length){fFps.push(fps[wj]);}}else{scriptDrop++;}}` +
  `imgsAll=fAll;fps=fFps;}}` +
  `var perf='';try{var es=performance.getEntriesByType('resource');` +
  `for(var q=0;q<es.length;q++){var nm=es[q].name||'';var host='';` +
  `try{host=new URL(nm).hostname;}catch(e){}` +
  `if(host.indexOf('douyinvod')>=0||(nm.indexOf('.mp4')>=0&&(host.indexOf('snssdk')>=0||host.indexOf('douyin')>=0))){perf=nm;break;}}}catch(e){}` +
  `var htmlLen=-1;try{htmlLen=document.documentElement.outerHTML.length;}catch(e){}` +
  `var bodyHint='';try{if(document.body&&document.body.innerText){bodyHint=document.body.innerText.substring(0,60);}}catch(e){}` +
  `return JSON.stringify({v:v,hv:hv,title:title,desc:desc,imgs:imgs,imgsAll:imgsAll,perf:perf,htmlLen:htmlLen,bodyHint:bodyHint,owSkip:owSkip,fps:fps,structDrop:structDrop,scriptDrop:scriptDrop,scriptIds:scriptIds});})()`;

/**
 * r317：唤醒播放器的一次性模拟点击脚本（只在视频页、内容已加载、连续两轮无 video
 * 元素时发一次）。有 video 就直接 play()；没有就找 class/id 带 play 的可见元素，
 * 找不到退而点最大的 img（封面），再退而点 body；事件按 pointerdown → mousedown
 * → mouseup → click 的顺序带冒泡派发，最后再调元素自身的 click()。
 */
const DOUYIN_TAP_SCRIPT: string = `(function(){try{` +
  `var vs=document.querySelectorAll('video');` +
  `if(vs.length>0){try{var pr=vs[0].play();if(pr&&pr.catch){pr.catch(function(){});}}catch(e){}return 'played';}` +
  `var target=null;var all=document.querySelectorAll('*');` +
  `for(var i=0;i<all.length;i++){var el=all[i];var tag='';` +
  `try{tag=((el.className&&el.className.toString)?el.className.toString():'')+' '+(el.id||'');}catch(e){}` +
  `if(tag.toLowerCase().indexOf('play')>=0){var r0=el.getBoundingClientRect();` +
  `if(r0.width>0&&r0.height>0){target=el;break;}}}` +
  `if(!target){var imgs=document.querySelectorAll('img');var best=0;` +
  `for(var j=0;j<imgs.length;j++){var r1=imgs[j].getBoundingClientRect();var area=r1.width*r1.height;` +
  `if(area>best){best=area;target=imgs[j];}}}` +
  `if(!target){target=document.body;}if(!target){return 'none';}` +
  `var r=target.getBoundingClientRect();var cx=r.left+r.width/2;var cy=r.top+r.height/2;` +
  `var opts={bubbles:true,cancelable:true,clientX:cx,clientY:cy,view:window};` +
  `try{target.dispatchEvent(new PointerEvent('pointerdown',opts));}catch(e){}` +
  `try{target.dispatchEvent(new MouseEvent('mousedown',opts));}catch(e){}` +
  `try{target.dispatchEvent(new MouseEvent('mouseup',opts));}catch(e){}` +
  `try{target.dispatchEvent(new MouseEvent('click',opts));}catch(e){}` +
  `try{target.click();}catch(e){}` +
  `return 'tapped';}catch(e){return 'err';}})()`;

/** r314 诊断日志：长字符串截断，保证单行日志紧凑 */
function spTrunc(s: string, n: number): string {
  return s.length > n ? `${s.substring(0, n)}...` : s;
}

/** r318：两个地址数组是否逐项相同（DOM 全量图集的稳定性判定用） */
function spSameUrls(a: string[], b: string[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i: number = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

/** r314 诊断日志：从最终分享地址里抠作品 id（抠不到给 '-'），只用于日志 */
function spDouyinId(url: string): string {
  const markers: string[] = ['/video/', '/note/'];
  for (const m of markers) {
    const idx: number = url.indexOf(m);
    if (idx < 0) {
      continue;
    }
    let id: string = '';
    for (let i: number = idx + m.length; i < url.length; i++) {
      const ch: string = url.charAt(i);
      if (ch >= '0' && ch <= '9') {
        id += ch;
      } else {
        break;
      }
    }
    if (id.length >= 6) {
      return id;
    }
  }
  return '-';
}

/** r325：从轮询脚本返回的 JSON 里抠其他作品跳过数（脚本自有字段 owSkip，抠不到给 0） */
function spOwSkip(payload: string): number {
  const marker: string = '"owSkip":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/**
 * r326 诊断：从轮询脚本返回的 JSON 里抠结构指纹数组（脚本自有字段 fps，抠不到给空数组）。
 * 指纹字符集是脚本侧消毒过的（标签 / 类名只剩 [a-z0-9-] 与 / . , | x -），不会含引号
 * 与反斜杠，这里仍按带转义的 JSON 字符串逐个扫，扫坏就停、已抠出的照用。
 */
function spFps(payload: string): string[] {
  const out: string[] = [];
  const marker: string = '"fps":[';
  let idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return out;
  }
  idx += marker.length;
  while (idx < payload.length) {
    const ch: string = payload.charAt(idx);
    if (ch === ']') {
      break;
    }
    if (ch === '"') {
      let s: string = '';
      idx++;
      while (idx < payload.length) {
        const c: string = payload.charAt(idx);
        if (c === '\\' && idx + 1 < payload.length) {
          s += payload.charAt(idx + 1);
          idx += 2;
          continue;
        }
        if (c === '"') {
          idx++;
          break;
        }
        s += c;
        idx++;
      }
      out.push(s);
    } else {
      idx++;
    }
  }
  return out;
}

/**
 * r332：数一组结构指纹里已真加载（natural 宽高都 > 0）的赢家个数。
 * 指纹格式（r326）：祖先链|r<top>,<left>,<w>,<h>|n<natW>x<natH>，natural 段以
 * '|n' 起头；抠不出 natural 段的条目按未加载计（宁可多等一轮，15 秒阀门兜底）。
 * 数据与 domfp 同源（轮询脚本读的同一批 natural 尺寸），不另开抓取。
 */
function spLoadedCount(fps: string[]): number {
  let n: number = 0;
  for (const fp of fps) {
    const idx: number = fp.lastIndexOf('|n');
    if (idx < 0) {
      continue;
    }
    let i: number = idx + 2;
    let w: string = '';
    while (i < fp.length && fp.charAt(i) >= '0' && fp.charAt(i) <= '9') {
      w += fp.charAt(i);
      i++;
    }
    if (i >= fp.length || fp.charAt(i) !== 'x') {
      continue;
    }
    i++;
    let h: string = '';
    while (i < fp.length && fp.charAt(i) >= '0' && fp.charAt(i) <= '9') {
      h += fp.charAt(i);
      i++;
    }
    if (w.length > 0 && h.length > 0 && parseInt(w, 10) > 0 && parseInt(h, 10) > 0) {
      n++;
    }
  }
  return n;
}

/** r327：从轮询脚本返回的 JSON 里抠结构过滤丢弃数（脚本自有字段 structDrop，抠不到给 0） */
function spStructDrop(payload: string): number {
  const marker: string = '"structDrop":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/** r328：从轮询脚本返回的 JSON 里抠脚本数据过滤丢弃数（脚本自有字段 scriptDrop，抠不到给 0） */
function spScriptDrop(payload: string): number {
  const marker: string = '"scriptDrop":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/** r328：从轮询脚本返回的 JSON 里抠脚本图片 id 集合大小（脚本自有字段 scriptIds，抠不到给 0） */
function spScriptIds(payload: string): number {
  const marker: string = '"scriptIds":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/** r314 诊断日志：正文提示压成一行（换行换空格，免得日志断行） */
function spOneLine(s: string): string {
  return s.split('\n').join(' ').split('\r').join(' ');
}

/**
 * 从分享页最终地址里抠作品 id（/share/slides|note|video/<id>，≥6 位数字），
 * 抠不到给空串。r336 为 SDK 探针引入，r338 探针撤除后留给 cleanapi 换图用。
 */
function spSharePageId(url: string): string {
  const markers: string[] = ['/share/slides/', '/share/note/', '/share/video/'];
  for (const m of markers) {
    const idx: number = url.indexOf(m);
    if (idx < 0) {
      continue;
    }
    let id: string = '';
    for (let i: number = idx + m.length; i < url.length; i++) {
      const ch: string = url.charAt(i);
      if (ch >= '0' && ch <= '9') {
        id += ch;
      } else {
        break;
      }
    }
    if (id.length >= 6) {
      return id;
    }
  }
  return '';
}

/** JSON 值 → 对象（与 ShareParser 的 recOf 同口径，ShareParser 的是其文件私有、本文件自带一份） */
function spRecOf(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

/** JSON 值 → 数组（同 ShareParser 的 arrOf 口径） */
function spArrOf(v: Object | undefined): Object[] | null {
  if (!Array.isArray(v)) {
    return null;
  }
  return v as Object[];
}

/** r340：字幕行文案：展示名 · 语言代码（自动生成的后缀「自动」） */
function spCaptionLabel(t: ShareCaptionTrack): string {
  let s: string = `${t.displayName} · ${t.languageCode}`;
  if (t.isAsr) {
    s += ' · 自动';
  }
  return s;
}

function spPad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

function spPad3(n: number): string {
  return n < 10 ? `00${n}` : (n < 100 ? `0${n}` : `${n}`);
}

/** r340：毫秒 → SRT 时间戳 HH:MM:SS,mmm */
function spSrtTimestamp(ms: number): string {
  let t: number = ms < 0 ? 0 : Math.floor(ms);
  const mmm: number = t % 1000;
  t = Math.floor(t / 1000);
  const ss: number = t % 60;
  t = Math.floor(t / 60);
  const mm: number = t % 60;
  const hh: number = Math.floor(t / 60);
  return `${spPad2(hh)}:${spPad2(mm)}:${spPad2(ss)},${spPad3(mmm)}`;
}

/**
 * r340：YouTube 字幕 json3 → SRT（纯函数）。events 逐条取 tStartMs /
 * dDurationMs（缺失默认 2000）与 segs[].utf8 拼接文本；无 segs 或文本为空的
 * 条目跳过（json3 头部常有只有窗口定义的空事件）。返回空串 = 没有可用条目。
 * 本地已用真轨道实测（TED iG9CE55wbtY 英文字幕 json3）：427 条、时间戳单调不减。
 */
function spJson3ToSrt(jsonText: string): string {
  const root: Record<string, Object> | null = spRecOf(JSON.parse(jsonText) as Object);
  if (!root) {
    return '';
  }
  const events: Object[] | null = spArrOf(root['events']);
  if (!events) {
    return '';
  }
  let out: string = '';
  let idx: number = 0;
  for (const node of events) {
    const ev: Record<string, Object> | null = spRecOf(node);
    if (!ev) {
      continue;
    }
    const segs: Object[] | null = spArrOf(ev['segs']);
    if (!segs) {
      continue;
    }
    let text: string = '';
    for (const sn of segs) {
      const seg: Record<string, Object> | null = spRecOf(sn);
      if (seg && typeof seg['utf8'] === 'string') {
        text += seg['utf8'] as string;
      }
    }
    text = text.trim();
    if (text.length === 0) {
      continue;
    }
    const start: number = typeof ev['tStartMs'] === 'number' ? ev['tStartMs'] as number : 0;
    const dur: number = typeof ev['dDurationMs'] === 'number' ? ev['dDurationMs'] as number : 2000;
    idx++;
    out += `${idx}\n${spSrtTimestamp(start)} --> ${spSrtTimestamp(start + dur)}\n${text}\n\n`;
  }
  return out;
}

/**
 * r338：从抖音图片地址里抠对象 id——路径里 tos-cn-i-<仓库段> 之后一段，
 * 到 ~ / . / / / ? / # 为止（赢家水印地址与 detail 干净地址同口径）。
 * 抠不到给空串（调用方走序位兜底）。
 */
function spCleanObjectId(url: string): string {
  const marker: string = 'tos-cn-i-';
  const mi: number = url.indexOf(marker);
  if (mi < 0) {
    return '';
  }
  const slash: number = url.indexOf('/', mi + marker.length);
  if (slash < 0) {
    return '';
  }
  let id: string = '';
  for (let i: number = slash + 1; i < url.length; i++) {
    const ch: string = url.charAt(i);
    if (ch === '~' || ch === '.' || ch === '/' || ch === '?' || ch === '#') {
      break;
    }
    id += ch;
  }
  return id;
}

/** r398：从 video / bit_rate 记录里取 play_addr.url_list 第一条 http 地址，没有给空串 */
function spLivePlayUrl(rec: Record<string, Object>): string {
  const pa: Record<string, Object> | null = spRecOf(rec['play_addr']);
  if (pa === null) {
    return '';
  }
  const list: Object[] | null = spArrOf(pa['url_list']);
  if (list === null) {
    return '';
  }
  for (const entry of list) {
    if (typeof entry === 'string' && (entry as string).startsWith('http')) {
      return entry as string;
    }
  }
  return '';
}

/** r338：cleanapi 换图结果（urls 是换好的全量地址，sub 是实际换掉的张数） */
class CleanApiOutcome {
  urls: string[] = [];
  sub: number = 0;
  /** r398：与 winners 平行的实况视频地址（命中的 detail 图是实况照片才非空，其余恒空串） */
  liveUrls: string[] = [];
  /** r399：detail 图数多于 DOM 赢家时按 detail 顺序构建的全量图地址（url_list 首条），否则为空 */
  fullUrls: string[] = [];
  /** r399：与 fullUrls 平行的实况视频地址 */
  fullLiveUrls: string[] = [];
  /** detail JSON 的 status_code，读不到为 -1 */
  code: number = -1;
  /** detail images 张数（status_code=0 且 images 是数组时才记），否则 -1 */
  imgs: number = -1;
  /** 成功口径：status_code=0 且 images 非空（HTTP 200 由调用方另判） */
  ok: boolean = false;
}

/**
 * r338：把 detail JSON 的干净地址换给 DOM 赢家（纯逻辑，不发请求）。
 * 成功口径不满足时 urls 原样、sub=0。匹配先按对象 id（detail 图的 url_list
 * 任一条含该 id 即认），对不上再按同序位兜底；候选须是 http 地址且不带
 * dy-water 才换。外部已用真 detail.json 夹具验证过（含乱序与负例）。
 */
function spCleanApiApply(winners: string[], root: Object | null): CleanApiOutcome {
  const out: CleanApiOutcome = new CleanApiOutcome();
  out.urls = winners.slice();
  out.liveUrls = [];
  for (let i: number = 0; i < winners.length; i++) {
    out.liveUrls.push('');
  }
  if (root === null) {
    return out;
  }
  const rec: Record<string, Object> | null = spRecOf(root);
  if (rec === null) {
    return out;
  }
  const sc: Object | undefined = rec['status_code'];
  if (typeof sc === 'number') {
    out.code = sc as number;
  }
  if (out.code !== 0) {
    return out;
  }
  const detail: Record<string, Object> | null = spRecOf(rec['aweme_detail']);
  if (detail === null) {
    return out;
  }
  const images: Object[] | null = spArrOf(detail['images']);
  if (images === null) {
    return out;
  }
  out.imgs = images.length;
  if (images.length === 0) {
    return out;
  }
  out.ok = true;
  const candFirst: string[] = [];
  const candIds: string[][] = [];
  const candLive: string[] = [];
  for (const imgObj of images) {
    const img: Record<string, Object> | null = spRecOf(imgObj);
    const list: Object[] | null = img !== null ? spArrOf(img['url_list']) : null;
    let first: string = '';
    const ids: string[] = [];
    if (list !== null) {
      for (const entry of list) {
        if (typeof entry === 'string') {
          const u: string = entry as string;
          if (first.length === 0) {
            first = u;
          }
          const oid: string = spCleanObjectId(u);
          if (oid.length > 0) {
            ids.push(oid);
          }
        }
      }
    }
    candFirst.push(first);
    candIds.push(ids);
    // r398：实况照片的视频地址——video.play_addr 首条 http，取不到再退 bit_rate[0].play_addr
    let live: string = '';
    const video: Record<string, Object> | null = img !== null ? spRecOf(img['video']) : null;
    if (video !== null) {
      live = spLivePlayUrl(video);
      if (live.length === 0) {
        const brs: Object[] | null = spArrOf(video['bit_rate']);
        if (brs !== null && brs.length > 0) {
          const br0: Record<string, Object> | null = spRecOf(brs[0]);
          if (br0 !== null) {
            live = spLivePlayUrl(br0);
          }
        }
      }
    }
    candLive.push(live);
  }
  // r399：detail 图比 DOM 赢家多（分享页只渲染首图滑页、其余图没进 DOM 赢家时）——
  // 按 detail 顺序备一份全量候选（url_list 首条为图、实况地址平行），调用方据此
  // 整体替换候选列表；张数不占优时保持空、走逐张换图的老口径。
  if (images.length > winners.length) {
    for (let j: number = 0; j < candFirst.length; j++) {
      if (candFirst[j].startsWith('http')) {
        out.fullUrls.push(candFirst[j]);
        out.fullLiveUrls.push(candLive[j]);
      }
    }
  }
  for (let i: number = 0; i < winners.length; i++) {
    const wid: string = spCleanObjectId(winners[i]);
    let cand: string = '';
    let matchJ: number = -1;
    if (wid.length > 0) {
      for (let j: number = 0; j < candIds.length; j++) {
        if (candIds[j].indexOf(wid) >= 0) {
          cand = candFirst[j];
          matchJ = j;
          break;
        }
      }
    }
    if (cand.length === 0 && i < candFirst.length) {
      cand = candFirst[i];
      matchJ = i;
    }
    // r398：命中图是实况照片时，把它的视频地址平行记下（与换图是否生效无关）
    if (matchJ >= 0 && matchJ < candLive.length) {
      out.liveUrls[i] = candLive[matchJ];
    }
    if (cand.startsWith('http') && cand.indexOf('dy-water') < 0 && cand !== winners[i]) {
      out.urls[i] = cand;
      out.sub++;
    }
  }
  return out;
}

/**
 * r399：把模板文件名（如「作品名_1.jpg」）尾部的序号换成 idx，得到同系列的
 * 第 idx 个文件名；尾部不是「_数字」时直接在扩展名前补 _idx。全量替换候选时
 * 给超出 DOM 赢家数的新候选起名用（基名与扩展名都沿用赢家口径）。
 */
function spFullListFileName(template: string, idx: number): string {
  const dot: number = template.lastIndexOf('.');
  const ext: string = dot >= 0 ? template.substring(dot + 1) : 'jpg';
  let stem: string = dot >= 0 ? template.substring(0, dot) : template;
  const us: number = stem.lastIndexOf('_');
  if (us >= 0) {
    const tail: string = stem.substring(us + 1);
    let allDigits: boolean = tail.length > 0;
    for (let k: number = 0; k < tail.length; k++) {
      const ch: string = tail.charAt(k);
      if (ch < '0' || ch > '9') {
        allDigits = false;
        break;
      }
    }
    if (allDigits) {
      stem = stem.substring(0, us);
    }
  }
  return `${stem}_${idx}.${ext}`;
}

/**
 * r399pre2：实况展开——cleanapi 定稿后的候选里，带 liveVideoUrl 的图片候选
 * 拆成两行：静图行（清掉 liveVideoUrl、标 isLive，标签仍是「图片 N」）紧跟
 * 一行视频候选（kind='video'、标签「视频 N」、文件名同主名换 .mp4、平台与
 * Referer 沿用静图行、标 isLive），让用户在结果弹窗里分开选下哪个；无实况
 * 地址的候选原样透传，整体无实况时输出与输入等价。序号按 kind==='image'
 * 的出现顺序计，与既有「图片 N」编号一致。展开后图片候选的 liveVideoUrl
 * 恒为空，HomeTab 的 r398 自动连带派发不会再被弹窗路径触发。
 */
function spExpandLiveCandidates(candidates: ShareCandidate[]): ShareCandidate[] {
  const out: ShareCandidate[] = [];
  let imageNo: number = 0;
  for (const c of candidates) {
    if (c.kind === 'image') {
      imageNo++;
    }
    if (c.liveVideoUrl.length === 0) {
      out.push(c);
      continue;
    }
    const liveUrl: string = c.liveVideoUrl;
    c.liveVideoUrl = '';
    c.isLive = true;
    out.push(c);
    const v: ShareCandidate = new ShareCandidate();
    v.kind = 'video';
    v.url = liveUrl;
    v.label = `视频 ${imageNo}`;
    const dot: number = c.fileName.lastIndexOf('.');
    const stem: string = dot > 0 ? c.fileName.substring(0, dot) : c.fileName;
    v.fileName = `${stem}.mp4`;
    v.platform = c.platform;
    v.referer = c.referer;
    v.liveVideoUrl = '';
    v.isLive = true;
    out.push(v);
  }
  return out;
}

/**
 * 新建下载编辑器。mode='url' 为普通链接，mode='m3u8' 为 M3U8 链接
 * （M3U8 模式下建任务时传 isHls=true，走现有 HLS 流程；其余逻辑与普通链接相同）。
 * r339：mode='ftp' 为 FTP 下载——多用户名/密码两栏，确认时用 buildFtpUri 把凭据
 * 嵌进地址再走普通任务通道（引擎内的 aria2 原生支持 ftp://；桥接层没有单独的
 * 凭据通道，只能嵌地址，任务详情等展示处用 maskUrlPassword 脱敏）。
 * r434：呈现改底部页（调用方 Controller 改 alignment=Bottom + width 100%，
 * 照 + 号底页 openAddSheet 的选项口径），「开始下载」从行内钮改住底页底部
 * 的材质栏（MaterialBarHost，与多选条共用宿主；钮透明底透栏材质——原行内
 * 钮只挂 systemMaterial + 平灰填充，在内容区材质不渲染、只剩灰）。栏在本
 * Column 布局流的末尾（非自由浮层），键盘弹起时弹窗整体避让（Controller
 * 的 keyboardAvoidMode 默认 DEFAULT），栏随底页底边一起上移、不被 IME 盖。
 * r436：材质栏在弹窗里点按即崩（r435 真机：三张新建页点「开始下载」、
 * 解析页点「解析」都 APP_CRASH；同形态宿主在页面里正常）——整套
 * MaterialBarHost 从弹窗撤除，「开始下载」改回布局流末尾的普通钮，走内
 * 容区玻璃配方（与结果弹窗行内钮同款）。底页呈现与不透明卡面底保留。
 * r439：按用户决定退回居中弹窗——呈现由调用方 Controller 恢复 Center
 * （见 HomeTab），本弹窗撤 r435 的根不透明卡面底（居中弹窗窗口自带卡
 * 面）；玻璃钮、字段与提交逻辑不变。
 */
@CustomDialog
export struct NewDownloadDialog {
  controller?: CustomDialogController;
  url: string = '';
  fileName: string = '';
  mode: string = 'url';
  onConfirm: (url: string, fileName: string) => void = () => {};
  onDismiss: () => void = () => {};
  @State localUrl: string = '';
  @State localFileName: string = '';
  /** r339：FTP 模式的用户名/密码（其余模式不用） */
  @State localUser: string = '';
  @State localPass: string = '';

  aboutToAppear(): void {
    this.localUrl = this.url;
    this.localFileName = this.fileName;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  /** r434：「开始下载」的提交逻辑（原行内钮 onClick 原样搬入，FTP 拼址
   * 校验与 onConfirm 回调不变） */
  private confirmStart(): void {
    if (this.mode === 'ftp') {
      const uri: string = buildFtpUri(this.localUrl, this.localUser, this.localPass);
      if (uri.length === 0) {
        promptAction.showToast({ message: '请输入有效的 ftp:// 地址（需包含文件名）' });
        return;
      }
      this.onConfirm(uri, this.localFileName);
      return;
    }
    this.onConfirm(this.localUrl, this.localFileName);
  }

  build() {
    Column({ space: 8 }) {
      Text(this.mode === 'm3u8' ? '新建 M3U8 下载' : (this.mode === 'ftp' ? '新建 FTP 下载' : '新建下载')).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
      TextInput({ placeholder: this.mode === 'm3u8' ? 'M3U8 链接' : (this.mode === 'ftp' ? 'ftp://服务器/路径/文件' : '下载链接'), text: this.localUrl }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
        .height(40)
        .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5')
        .borderRadius(20)
        .placeholderColor('#8E8E93')
        .fontColor($r('sys.color.font_primary'))
        .onChange((v: string) => {
          this.localUrl = v;
        })
      if (this.mode === 'ftp') {
        TextInput({ placeholder: '用户名（可空 = 匿名）', text: this.localUser }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
          .height(40)
          .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5')
          .borderRadius(20)
          .placeholderColor('#8E8E93')
          .fontColor($r('sys.color.font_primary'))
          .onChange((v: string) => {
            this.localUser = v;
          })
        TextInput({ placeholder: '密码（可空）', text: this.localPass }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
          .height(40)
          .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5')
          .borderRadius(20)
          .placeholderColor('#8E8E93')
          .fontColor($r('sys.color.font_primary'))
          .type(InputType.Password)
          .onChange((v: string) => {
            this.localPass = v;
          })
      }
      TextInput({ placeholder: '文件名（空 = 自动）', text: this.localFileName }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
        .height(40)
        .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5')
        .borderRadius(20)
        .placeholderColor('#8E8E93')
        .fontColor($r('sys.color.font_primary'))
        .onChange((v: string) => {
          this.localFileName = v;
        })
      // r436：「开始下载」改回布局流末尾的普通钮（撤 r434 的材质栏，
      // 见结构体头注），走内容区玻璃配方（与结果弹窗行内钮同款：
      // systemMaterial + glass + BlurStyle.Thin + 描边）；全宽、高 56、
      // 圆角 28，提交走 confirmStart 原样。r439 起居中弹窗内原样保留。
      // r290：「取消」按钮已按用户要求删除，取消走点弹窗外/侧滑（autoCancel 默认开）
      Button('开始下载')
        .border({ width: 1, color: Theme.controlBorder() })
        .systemMaterial(Theme.material())
        .width('100%').height(56).borderRadius(28)
        .fontSize(15)
        .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin)
        .fontColor($r('sys.color.font_primary'))
        .onClick(() => {
          this.confirmStart();
        })
    }
    .padding(16)
    .width('100%')
    // r439：撤 r435 的根不透明卡面底——那是为底页材质透入蓝污点铺的，
    // 退回居中弹窗后窗口自带卡面，不再需要（解析弹窗同处理）。
  }
}

/**
 * r312：分享链接解析输入弹窗（抖音 / 小红书 / YouTube）。
 * 样式照 NewDownloadDialog：标题 + 圆角输入框 + 玻璃动作钮，无取消钮（点外侧/侧滑关）。
 * r434：与 NewDownloadDialog 同步改底部页（调用方 Controller 改
 * alignment=Bottom + width 100%），「解析」改住底页底部材质栏
 * （MaterialBarHost 共用宿主，钮透明底透栏材质），输入框留在正文区。
 * r436：同 NewDownloadDialog——材质栏在弹窗里点按即崩，整套撤除，
 * 「解析」改回布局流内的普通钮（内容区玻璃配方）；r435 的页底锚定
 * （根 Column height('100%') + 栏前 Blank）保留，钮仍落页底。追改：
 * 表单组（标题 + 输入框）上下各加一个 Blank，在钮上方区域垂直居中，
 * 不再贴顶（隐藏提取 Web 的位置/尺寸/层级不动）。
 * r437：用户纠正——标题不居中、回顶部原位（标题前 Blank 撤除），只
 * 输入框居中（标题下方与钮上方各一 Blank 夹输入框）。追改 2：弹窗出现时
 * 读剪贴板，含 http(s) 链接的整段文案自动预填输入框（只预填不解析，
 * 读法与 HomeTab.checkClipboard 同路，见 prefillFromClipboard）。
 * r439：按用户决定退回居中弹窗的紧凑形态——撤 r435 起的整页式结构
 * （根 height('100%')、钮前 Blank 页底锚定、r437 的输入框居中 Blank、
 * 根不透明卡面底），标题 + 输入框 + 行内玻璃钮依次排回紧凑列；呈现由
 * 调用方 Controller 恢复 Center。剪贴板预填与常驻隐藏 Web 不动。
 * onParse 返回 true 表示解析成功——弹窗自关，调用方在 onDismiss 里接棒打开结果弹窗；
 * 返回 false 表示失败（错误 toast 由调用方弹），弹窗保持打开、忙碌态复位，让用户改链接重试。
 * r313：抖音走隐藏 Web 提取——弹窗出现时把 extractDouyinViaWeb 通过 registerWebExtractor
 * 交给调用方；调用方分流到抖音时先跟跳短链，再调这个提取函数，弹窗内挂一个看不见的
 * Web（真尺寸、透明、不接手势——1x1 小尺寸下 ArkWeb 渲染器起不来，BrowserLite r238 教训）
 * 把分享页跑起来，轮询 DOM 读 video / img 地址，成功后照旧走 onParse 的成功通道。
 * r315：Web 改常驻挂载 + 单控制器长期持有，加载时序对齐 NavWebFetcher（见文件头）。
 */
@CustomDialog
export struct ShareParseDialog {
  controller?: CustomDialogController;
  onParse: (text: string) => Promise<boolean> = async (text: string): Promise<boolean> => false;
  /** r313：弹窗把自己的 Web 提取函数注册给调用方（入参是跟跳后的最终分享地址） */
  registerWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  onDismiss: () => void = () => {};
  @State localText: string = '';
  @State parsing: boolean = false;
  /** r313：抖音提取中才为 true（r315 起 Web 常驻挂载，此标志只表提取状态） */
  @State webActive: boolean = false;
  /**
   * r315：控制器只建一个、弹窗生命周期内长期持有（对齐 NavWebFetcher 的常驻控制器）；
   * 不再每次提取换新——换控制器 + 条件挂载正是 r313/r314 导航被吞的时序组合。
   */
  private webController: webview.WebviewController = new webview.WebviewController();
  /** r315：控制器已挂载（onControllerAttached 已回） */
  private webAttached: boolean = false;
  /** r315：本次提取的目标分享地址（提取入口存下，导航与安全网重发都用它） */
  private webTargetUrl: string = '';
  /** r315：本次提取的目标导航是否已发出 */
  private webLoadIssued: boolean = false;
  /** r315：安全网是否已重发过一次导航（最多重发一次） */
  private webReloadIssued: boolean = false;
  /** r316：本次提取是否已落过一行 scheme 跳转忽略日志（-302 可能连发，只记第一次） */
  private webSchemeJumpLogged: boolean = false;
  /**
   * r317：页面类型（按 Web 当前地址认：/share/video/ → video、/share/note/ → note、
   * 其余 http 地址 → unknown）。视频页永不走图文收尾——r316 真机上微信页的播放器
   * 要点封面才建 <video>，封面图被图文判定抢先收下，视频作品误下成封面 webp。
   */
  private webPageType: string = 'unknown';
  /** r317：pageType 是否已落过日志（只记第一次从 http 地址认出的类型） */
  private webPageTypeLogged: boolean = false;
  /** r317：视频页内容已加载、却连续无 video 元素的轮数（满 2 轮模拟点一次） */
  private webNoVideoStreak: number = 0;
  /** r317：本次提取是否已模拟点击过（至多一次） */
  private webTapIssued: boolean = false;
  /** r318：本次提取是否已落过一行导航拦截日志（只记第一次被拦的 scheme） */
  private webNavBlockedLogged: boolean = false;
  /** r318：上一轮轮询读到的 DOM 全量图集（与本轮逐项比，判图集是否已稳定） */
  private webPrevImgsAll: string[] = [];
  /** r318：本次提取是否已落过一行 imgsAll 首图日志（只记第一次非空） */
  private webImgsAllFirstLogged: boolean = false;
  /** r319：上一轮轮询读到的文档 HTML 长度（与图集一起判稳定——页面还在长就不算稳） */
  private webPrevHtmlLen: number = -999;
  /** r319：本次提取见过的最大 imgsAll 快照（15 秒还没稳住时用它兜底收尾） */
  private webBestImgsAll: string[] = [];
  /** r326：与 webBestImgsAll 同轮捕获的赢家结构指纹（最佳快照收尾时 domfp 用它，与赢家同源） */
  private webBestFps: string[] = [];
  /** r327：本次提取见过的最大结构过滤丢弃数（脚本每轮回传本轮口径，取最大，收尾时落一行） */
  private webStructDropMax: number = 0;
  /** r328：本次提取见过的最大脚本数据过滤丢弃数（脚本每轮回传本轮口径，取最大，收尾时落一行） */
  private webScriptDropMax: number = 0;
  /** r328：最后一轮轮询的脚本图片 id 集合大小（双稳收尾时 scriptids 日志的 n 用它） */
  private webScriptIdsLast: number = 0;
  /** r328：与 webBestImgsAll 同轮捕获的脚本数据过滤丢弃数（最佳快照收尾时 scriptids 用它） */
  private webBestScriptDrop: number = 0;
  /** r328：与 webBestImgsAll 同轮捕获的脚本图片 id 集合大小（最佳快照收尾时 scriptids 用它） */
  private webBestScriptIds: number = 0;
  /** r319：本次收尾是否走了最佳快照兜底（settle 日志在这种情况下加 best=1 标记） */
  private webSettleBest: boolean = false;
  /** r332：图文收尾时给 settle 行带的 loaded 备注（' loaded=<已加载数>/<ia 数>'，非图文收尾为空） */
  private webSettleLoadedNote: string = '';
  /** r325：本次提取见过的最大「其他作品跳过」数（脚本每轮回传本轮扫描口径，取最大当全程数，收尾时落一行） */
  private webOtherWorkSkip: number = 0;
  /** r338：本次提取最后一次 http pageEnd 的地址（收尾时抠作品 id 给 cleanapi 用，提取入口清空） */
  private webLastPageEndUrl: string = '';
  /** r338：本次提取是否已跑过 cleanapi 换图（每次提取至多一次） */
  private webCleanApiDone: boolean = false;
  private webResolve: ((r: ShareParseResult) => void) | null = null;
  private webReject: ((e: Error) => void) | null = null;
  private webSettled: boolean = true;
  private webStartAt: number = 0;
  private pollTimer: number = -1;
  private deadlineTimer: number = -1;
  /** r314 诊断：本次提取已完成的轮询次数（只数解出数据的轮） */
  private pollCount: number = 0;

  aboutToAppear(): void {
    this.registerWebExtractor((url: string): Promise<ShareParseResult> => this.extractDouyinViaWeb(url));
    this.prefillFromClipboard();
  }

  /** r436 追改 2：弹窗出现时读系统剪贴板——内容非空且含 http(s) 链接时，
   * 把整段文案预填进输入框（解析器本就能从整段分享文案里抠链接，输入框
   * 占位文案也明示可粘整段），只预填、不自动解析。读法与 HomeTab 的
   * checkClipboard 同一路（@ohos.pasteboard：getSystemPasteboard()
   * .getData() → getPrimaryText()）。输入已有内容（打开时与异步读回时各
   * 查一次）、剪贴板空 / 无链接 / 读失败都静默跳过，不弹 toast。 */
  private prefillFromClipboard(): void {
    if (this.localText.length > 0) {
      return;
    }
    try {
      pasteboard.getSystemPasteboard().getData().then((data: pasteboard.PasteData) => {
        if (this.localText.length > 0) {
          return;
        }
        const text: string = data.getPrimaryText();
        if (text.trim().length === 0) {
          return;
        }
        if (text.indexOf('http://') < 0 && text.indexOf('https://') < 0) {
          return;
        }
        this.localText = text;
        logInfo('ShareParseDialog 已从剪贴板预填分享文案');
      }).catch(() => {
        // 读不到剪贴板就忽略
      });
    } catch (e) {
      // 忽略
    }
  }

  aboutToDisappear(): void {
    // 解析中被点外侧关掉：先把提取收尾（静默拒绝，调用方不弹 toast），再走原 onDismiss
    if (!this.webSettled) {
      this.settleDouyinWeb(null, new Error(''), 'dialog-closed');
    }
    this.onDismiss();
  }

  /**
   * r313：抖音 Web 提取入口。让隐藏 Web 加载分享页，800ms 一轮询 DOM，
   * 25 秒超时；成功 resolve 结果、失败 reject 带提示文案的 Error，都经 settleDouyinWeb 收尾。
   * r315：入口只登记目标并调 tryStartDouyinLoad 发导航——控制器早在弹窗打开时就已
   * 挂载就绪（常驻 Web），这里发 loadUrl 与 NavWebFetcher.fetchText 的发法一致：
   * 在 attach 回调之外、对已完成初始空白页加载的控制器按需导航。
   */
  private extractDouyinViaWeb(url: string): Promise<ShareParseResult> {
    return new Promise<ShareParseResult>((resolve: (r: ShareParseResult) => void,
      reject: (e: Error) => void) => {
      this.webSettled = false;
      this.webResolve = resolve;
      this.webReject = reject;
      this.webStartAt = Date.now();
      this.webTargetUrl = url;
      this.webLoadIssued = false;
      this.webReloadIssued = false;
      this.webSchemeJumpLogged = false;
      this.webPageType = 'unknown';
      this.webPageTypeLogged = false;
      this.webNoVideoStreak = 0;
      this.webTapIssued = false;
      this.webNavBlockedLogged = false;
      this.webPrevImgsAll = [];
      this.webImgsAllFirstLogged = false;
      this.webPrevHtmlLen = -999;
      this.webBestImgsAll = [];
      this.webBestFps = [];
      this.webStructDropMax = 0;
      this.webScriptDropMax = 0;
      this.webScriptIdsLast = 0;
      this.webBestScriptDrop = 0;
      this.webBestScriptIds = 0;
      this.webSettleBest = false;
      this.webSettleLoadedNote = '';
      this.webOtherWorkSkip = 0;
      this.webLastPageEndUrl = '';
      this.webCleanApiDone = false;
      this.webActive = true;
      this.pollCount = 0;
      logInfo(`ShareParseWeb start url=${url} id=${spDouyinId(url)} ua=wechat`);
      this.tryStartDouyinLoad();
      this.pollTimer = setInterval(() => {
        this.pollDouyinWeb();
      }, 800);
      this.deadlineTimer = setTimeout(() => {
        this.settleDouyinWeb(null, new Error(DOUYIN_WEB_FAIL_MESSAGE), 'timeout');
      }, 25000);
    });
  }

  /**
   * r315：发出目标导航（只发一次）。控制器还没挂上时先等——onControllerAttached
   * 里会再调本函数补发；正常路径下弹窗打开在先、提取在后，走到这里控制器已就绪，
   * 与 NavWebFetcher 一样是在 attach 之后按需 loadUrl，不与初始 about:blank 相撞。
   */
  private tryStartDouyinLoad(): void {
    if (this.webSettled || this.webLoadIssued || this.webTargetUrl.length === 0) {
      return;
    }
    if (!this.webAttached) {
      return;
    }
    this.webLoadIssued = true;
    try {
      this.webController.loadUrl(this.webTargetUrl);
    } catch (e) {
      logWarn(`抖音解析 Web 加载失败: ${(e as Error).message}`);
    }
  }

  /**
   * r320：图文收尾时把最终赢家地址落一行备查（总数 + 前 3 个，各截断 100 字）——
   * r319 真机曾有页面装饰图混进图集，靠这行能直接看出赢家是谁。
   */
  private logWinners(candidates: ShareCandidate[]): void {
    let line: string = `ShareParseWeb winners n=${candidates.length}`;
    for (let i = 0; i < candidates.length && i < 3; i++) {
      line += ` u${i + 1}=${spTrunc(candidates[i].url, 100)}`;
    }
    logInfo(line);
  }

  /**
   * r326 诊断：图文收尾时把赢家 img 元素的结构指纹落一行（祖先链 / 页面位置尺寸 /
   * 天然尺寸，与 imgsAll 同序）——异作品封面与正片同仓库、地址形态也像，只能靠它
   * 在真机 DOM 里找结构差异。本版只取证，不据此过滤、不改任何收尾判定。
   */
  private logDomFp(fps: string[], n: number): void {
    let line: string = `ShareParseWeb domfp n=${n}`;
    for (let i = 0; i < fps.length; i++) {
      line += ` [${i + 1}]${fps[i]}`;
    }
    logInfo(line);
  }

  /**
   * 提取收尾（只生效一次）：停轮询与超时、停加载、提取状态复位（Web 常驻不卸），再兑现承诺。
   * r314：reason 标明收尾原因（success-video / success-images / timeout /
   * web-error / dialog-closed），连同耗时和轮询次数一起落一条诊断日志。
   */
  private settleDouyinWeb(result: ShareParseResult | null, error: Error | null, reason: string): void {
    if (this.webSettled) {
      return;
    }
    this.webSettled = true;
    const elapsed: number = this.webStartAt > 0 ? Date.now() - this.webStartAt : 0;
    logInfo(`ShareParseWeb settle reason=${reason} elapsed=${elapsed}ms polls=${this.pollCount}` +
      `${this.webSettleBest ? ' best=1' : ''}${this.webSettleLoadedNote}`);
    // r325：本次提取有图被「其他作品链接」规则跳过时，在收尾处落一行最终计数
    // （每轮口径取最大后的全程数，只落一次；恒 0 不落——真机上多图仍出现而这行
    // 缺席，就说明封面不是 <a> 包裹、本规则没触发）
    if (this.webOtherWorkSkip > 0) {
      logInfo(`ShareParseWeb other-work skip n=${this.webOtherWorkSkip}`);
    }
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.deadlineTimer >= 0) {
      clearTimeout(this.deadlineTimer);
      this.deadlineTimer = -1;
    }
    const res: ((r: ShareParseResult) => void) | null = this.webResolve;
    const rej: ((e: Error) => void) | null = this.webReject;
    this.webResolve = null;
    this.webReject = null;
    // 交付动作收成一处——停加载、提取状态复位、兑现承诺。cleanapi 换图要赶在
    // 交付前改结果时先扣住这一步（承诺不兑现，弹窗就关不了——与 r334 的交付
    // 扣留同一机制），换图收尾或放弃后才执行；不走换图时与旧版逐步一致。
    const deliver = (): void => {
      try {
        this.webController.stop();
      } catch (e) {
        // 控制器没挂上时调用会抛，忽略
      }
      this.webActive = false;
      if (result !== null && res !== null) {
        res(result);
      } else if (rej !== null) {
        rej(error !== null ? error : new Error(DOUYIN_WEB_FAIL_MESSAGE));
      }
    };
    // r338：图文收尾成功且抠得到作品 id 时，先走 cleanapi 换图再交付（只换结果
    // 里的图片地址，视频不经这里）；抠不到 id 落一行 skipped 立即交付；失败
    // 收尾（超时 / 出错 / 弹窗关闭）不进换图、照旧立即交付。
    if (reason === 'success-images' && result !== null && !this.webCleanApiDone) {
      const workId: string = this.cleanApiWorkId();
      if (workId.length === 0) {
        logInfo('ShareParse cleanapi skipped reason=no-id');
        deliver();
        return;
      }
      this.webCleanApiDone = true;
      this.runCleanApi(workId, result, deliver);
      return;
    }
    deliver();
  }

  /** r338：本次提取的作品 id——先从最后一次 pageEnd 地址抠，抠不到再兜底读 Web 当前地址 */
  private cleanApiWorkId(): string {
    const fromEnd: string = spSharePageId(this.webLastPageEndUrl);
    if (fromEnd.length > 0) {
      return fromEnd;
    }
    try {
      return spSharePageId(this.webController.getUrl());
    } catch (e) {
      return '';
    }
  }

  /**
   * r338：cleanapi 换图——原生 HTTP 发一枪零签名 detail 请求（Origin 为
   * open.douyin.com + 桌面 UA、无签名无 cookie，连接 / 读取超时各 8 秒），
   * 成功（HTTP 200 + status_code=0 + images 非空）就把结果候选的图片地址
   * 按 spCleanApiApply 的口径换成干净版；任何失败原样交付。恰落一行
   * cleanapi 日志，请求对象用完即销毁，交付至多等这一枪的超时。
   */
  private async runCleanApi(id: string, result: ShareParseResult, deliver: () => void): Promise<void> {
    const winners: string[] = [];
    for (const c of result.candidates) {
      winners.push(c.url);
    }
    let statusText: string = 'err';
    let codeText: string = '-';
    let imgsText: string = '-';
    let subText: string = '-';
    let liveText: string = '-';
    let fullText: string = '0';
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: { 'Origin': 'https://open.douyin.com', 'User-Agent': DOUYIN_DESKTOP_UA },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 8000
      };
      const response: http.HttpResponse = await request.request(
        `https://www.douyin.com/aweme/v1/web/aweme/detail/?aweme_id=${id}&aid=6383`, options);
      statusText = `${response.responseCode}`;
      const body: string = typeof response.result === 'string' ? response.result as string : '';
      let root: Object | null = null;
      try {
        root = JSON.parse(body) as Object;
      } catch (e) {
        root = null;
      }
      const outcome: CleanApiOutcome = spCleanApiApply(winners, root);
      if (outcome.code >= 0) {
        codeText = `${outcome.code}`;
      }
      if (outcome.imgs >= 0) {
        imgsText = `${outcome.imgs}`;
      }
      let applied: number = 0;
      let liveCount: number = 0;
      if (response.responseCode === 200 && outcome.ok) {
        if (outcome.fullUrls.length > 0 && result.candidates.length > 0) {
          // r399：detail 图数多于 DOM 赢家——候选整体换成 detail 全量（按 detail
          // 顺序）。与赢家重合的前段沿用赢家的标签/文件名（detail 首图即 DOM 首图，
          // 同一对象），超出部分以首个赢家为模板补齐；平台/Referer 亦沿用赢家口径。
          const rebuilt: ShareCandidate[] = [];
          const tpl: ShareCandidate = result.candidates[0];
          for (let j: number = 0; j < outcome.fullUrls.length; j++) {
            let c: ShareCandidate;
            if (j < result.candidates.length) {
              c = result.candidates[j];
            } else {
              c = new ShareCandidate();
              c.kind = tpl.kind;
              c.label = `图片 ${j + 1}`;
              c.fileName = spFullListFileName(tpl.fileName, j + 1);
              c.platform = tpl.platform;
              c.referer = tpl.referer;
            }
            c.url = outcome.fullUrls[j];
            c.liveVideoUrl = outcome.fullLiveUrls[j] ?? '';
            if (c.liveVideoUrl.length > 0) {
              liveCount++;
            }
            rebuilt.push(c);
          }
          result.candidates = rebuilt;
          fullText = `${rebuilt.length}`;
        } else {
          for (let i: number = 0; i < result.candidates.length; i++) {
            result.candidates[i].url = outcome.urls[i];
            // r398：实况视频地址平行落到候选（无实况时为空串，不影响原有流程）
            result.candidates[i].liveVideoUrl = outcome.liveUrls[i] ?? '';
            if (result.candidates[i].liveVideoUrl.length > 0) {
              liveCount++;
            }
          }
        }
        applied = outcome.sub;
      }
      subText = `${applied}/${winners.length}`;
      liveText = `${liveCount}`;
    } catch (e) {
      statusText = `err:${spTrunc(spOneLine((e as Error).message), 60)}`;
      codeText = '-';
      imgsText = '-';
      subText = '-';
      liveText = '-';
    } finally {
      request.destroy();
    }
    logInfo(`ShareParse cleanapi status=${statusText} code=${codeText} imgs=${imgsText} sub=${subText} live=${liveText} full=${fullText}`);
    // r399pre2：定稿后统一展开实况（换图分支与全量分支都经此处），静图与
    // 视频拆成独立候选行供用户在弹窗里分开选；无实况时原样透传。
    result.candidates = spExpandLiveCandidates(result.candidates);
    deliver();
  }

  /** 一轮 DOM 轮询：video 给了 http 直链就成功；没 video 元素且大图齐了、页面跑满 3 秒按图文成功 */
  private pollDouyinWeb(): void {
    if (this.webSettled || !this.webActive) {
      return;
    }
    try {
      this.webController.runJavaScript(DOUYIN_POLL_SCRIPT).then((raw: string) => {
        if (this.webSettled) {
          return;
        }
        // 与 BrowserLite collectDomVideoSources 同一套解包：字符串结果会被再包一层引号
        let payload: string = (raw ?? '').trim();
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        if (payload.length === 0) {
          return;
        }
        const data: DouyinWebData | null = ShareParser.parseDouyinWebData(payload);
        if (data === null) {
          return;
        }
        // r314 诊断：每轮解出数据就落一行——地址、探针、标题、图数、文档长度、正文开头
        this.pollCount++;
        const hint: string = spTrunc(spOneLine(data.bodyHint), 60);
        logInfo(`ShareParseWeb poll#${this.pollCount} t=${Date.now() - this.webStartAt}ms ` +
          `v=${data.video.length > 0 ? spTrunc(data.video, 120) : '-'} hv=${data.hasVideo ? 1 : 0} ` +
          `perf=${data.perf.length > 0 ? spTrunc(data.perf, 120) : '-'} ` +
          `title=${data.title.length > 0 ? spTrunc(data.title, 40) : '-'} imgs=${data.images.length} ` +
          `ia=${data.imagesAll.length} htmlLen=${data.htmlLen} body=${hint.length > 0 ? hint : '-'}`);
        // r325：脚本回传的其他作品跳过数是本轮扫描口径，取全程最大，收尾时统一落一行
        const owSkipNow: number = spOwSkip(payload);
        if (owSkipNow > this.webOtherWorkSkip) {
          this.webOtherWorkSkip = owSkipNow;
        }
        // r326 诊断：本轮赢家元素的结构指纹（与本轮 imgsAll 同序），收尾落 domfp 时取用
        const fpsNow: string[] = spFps(payload);
        // r327：脚本回传的结构过滤丢弃数是本轮口径，取全程最大，收尾时统一落一行
        const structDropNow: number = spStructDrop(payload);
        if (structDropNow > this.webStructDropMax) {
          this.webStructDropMax = structDropNow;
        }
        // r328：脚本数据过滤的本轮口径——丢弃数取全程最大、集合大小记最后一轮；
        // 最佳快照捕获时再与图集同轮各存一份（见下方快照块）
        const scriptDropNow: number = spScriptDrop(payload);
        if (scriptDropNow > this.webScriptDropMax) {
          this.webScriptDropMax = scriptDropNow;
        }
        const scriptIdsNow: number = spScriptIds(payload);
        this.webScriptIdsLast = scriptIdsNow;
        // r318：DOM 全量图集第一次非空时落一行首图地址备查；并先算好本轮图集
        // 是否与上一轮逐项相同（稳定判定，收尾分支用），上一轮的记录在处理末尾更新。
        // r319：稳定判定还要算上页面本身——图集两轮不变但 htmlLen 还在涨，说明
        // 渲染没完、后面的图还没进 DOM（r318 真机首试就这样只收到 1 张），不算稳；
        // 同时把见过的最大图集存成最佳快照，给 15 秒安全阀兜底用。
        if (data.imagesAll.length > 0 && !this.webImgsAllFirstLogged) {
          this.webImgsAllFirstLogged = true;
          logInfo(`ShareParseWeb imgsAll first=${spTrunc(data.imagesAll[0], 120)}`);
        }
        if (data.imagesAll.length > this.webBestImgsAll.length) {
          this.webBestImgsAll = data.imagesAll.slice();
          // r326：指纹与最佳快照同轮一起存，15 秒兜底收尾时 domfp 才和赢家对得上
          this.webBestFps = fpsNow.slice();
          // r328：脚本数据过滤口径与最佳快照同轮一起存，兜底收尾的 scriptids 才对得上
          this.webBestScriptDrop = scriptDropNow;
          this.webBestScriptIds = scriptIdsNow;
        }
        // r332：赢家全 loaded 才算稳——slides 是渐进渲染，第一轮 ia 才爬到 1 时，
        // 列表会在一个平台期里「列表 + htmlLen 连续两轮不变」被误收尾（r331 真机
        // 21:33:42 那轮 winners n=1、赢家 domfp 为 n0x0，图根本没加载完；第二轮
        // 页面已热才出全 5 张）。任一赢家 natural 为 0、或指纹缺失对不齐，都不算
        // 稳、继续轮询；15 秒最佳快照阀门保持原口径兜底。
        const loadedNow: number = spLoadedCount(fpsNow);
        const imgsAllLoaded: boolean = data.imagesAll.length > 0 &&
          fpsNow.length >= data.imagesAll.length && loadedNow >= data.imagesAll.length;
        const imgsAllStable: boolean = data.imagesAll.length > 0 &&
          spSameUrls(data.imagesAll, this.webPrevImgsAll) &&
          data.htmlLen === this.webPrevHtmlLen && imgsAllLoaded;
        // r317：pageEnd 可能迟到（r316 真机上内容先于最终 pageEnd 可读），轮询里
        // 再用 getUrl 补认一次页面类型——当前地址一落到 /share/video|note/ 就更新。
        try {
          const curUrl: string = this.webController.getUrl();
          let t: string = '';
          if (curUrl.indexOf('/share/video/') >= 0) {
            t = 'video';
          } else if (curUrl.indexOf('/share/note/') >= 0) {
            t = 'note';
          }
          if (t.length > 0 && t !== this.webPageType) {
            this.webPageType = t;
            if (!this.webPageTypeLogged) {
              this.webPageTypeLogged = true;
              logInfo(`ShareParseWeb pageType=${this.webPageType}`);
            }
          }
        } catch (e) {
          // 读不到当前地址就沿用 pageEnd 认的类型
        }
        // r315 安全网：第 3 轮（约 2.4 秒）时当前地址仍是 about:blank，说明目标导航
        // 被吞了——重发一次（最多一次），落日志备查；导航已在途/已到达则不打扰。
        if (this.pollCount === 3 && !this.webReloadIssued) {
          let cur: string = 'unknown';
          try {
            cur = this.webController.getUrl();
          } catch (e) {
            // 读不到当前地址就不重发
          }
          if (cur === '' || cur === 'about:blank') {
            this.webReloadIssued = true;
            logInfo('ShareParseWeb reload issued');
            try {
              this.webController.loadUrl(this.webTargetUrl);
            } catch (e) {
              logWarn(`抖音解析 Web 重发加载失败: ${(e as Error).message}`);
            }
          }
        }
        const vResult: ShareParseResult | null = ShareParser.douyinVideoResultFromWeb(data);
        if (vResult !== null) {
          logWarn(`抖音页面解析成功: ${vResult.title}`);
          this.settleDouyinWeb(vResult, null, 'success-video');
          return;
        }
        // r314 旁路：video 没给直链（空或 blob）但性能条目里探到疑似视频文件，
        // 直接把探针地址当视频地址收下（组装仍走 douyinVideoResultFromWeb 同一条路）
        if (data.perf.startsWith('http')) {
          logInfo(`ShareParseWeb perf accepted url=${spTrunc(data.perf, 120)}`);
          const perfData: DouyinWebData = new DouyinWebData();
          perfData.video = data.perf;
          perfData.hasVideo = data.hasVideo;
          perfData.title = data.title;
          perfData.desc = data.desc;
          perfData.images = data.images;
          const pResult: ShareParseResult | null = ShareParser.douyinVideoResultFromWeb(perfData);
          if (pResult !== null) {
            logWarn(`抖音页面解析成功(性能条目): ${pResult.title}`);
            this.settleDouyinWeb(pResult, null, 'success-video');
            return;
          }
        }
        // r317：视频页内容已加载（文档够大或标题已出）却连续两轮没 video 元素——
        // 微信页的播放器要点封面才建 <video>，模拟点一次唤醒它（每次提取至多一次），
        // 点完继续轮询，等它建元素或发出媒体请求被 perf 探针捞到。
        if (this.webPageType === 'video' && !this.webTapIssued) {
          if (!data.hasVideo && (data.htmlLen > 10000 || data.title.length > 0)) {
            this.webNoVideoStreak++;
            if (this.webNoVideoStreak >= 2) {
              this.webTapIssued = true;
              logInfo('ShareParseWeb tap simulated');
              try {
                this.webController.runJavaScript(DOUYIN_TAP_SCRIPT).catch(() => {
                  // 点不到也没关系，继续轮询等超时口径
                });
              } catch (e) {
                // 控制器异常时忽略，后续轮询照常
              }
            }
          } else {
            this.webNoVideoStreak = 0;
          }
        }
        // r319 安全阀：15 秒还没等到「图集 + 页面双稳」，但手里已有见过的最大
        // 图集——用最佳快照收尾，不再干等到 25 秒超时（真一张都没有的仍走超时
        // 失败）。只走图文路（note / unknown、无 video 元素），视频路不经这里。
        if (!data.hasVideo && this.webPageType !== 'video' &&
          Date.now() - this.webStartAt >= 15000 && this.webBestImgsAll.length > 0) {
          const bestData: DouyinWebData = new DouyinWebData();
          bestData.title = data.title;
          bestData.desc = data.desc;
          bestData.images = this.webBestImgsAll;
          const bResult: ShareParseResult | null = ShareParser.douyinImageResultFromWeb(bestData);
          if (bResult !== null) {
            this.webSettleBest = true;
            logWarn(`抖音页面解析成功(图文): ${bResult.title}，共 ${bResult.candidates.length} 张`);
            this.logWinners(bResult.candidates);
            this.logDomFp(this.webBestFps, this.webBestImgsAll.length);
            logInfo(`ShareParseWeb struct drop n=${this.webStructDropMax} kept=${bResult.candidates.length}`);
            logInfo(`ShareParseWeb scriptids n=${this.webBestScriptIds} drop=${this.webBestScriptDrop}`);
            this.webSettleLoadedNote = ` loaded=${spLoadedCount(this.webBestFps)}/${this.webBestImgsAll.length}`;
            this.settleDouyinWeb(bResult, null, 'success-images');
            return;
          }
        }
        // video 只有 blob 地址、或页面有 video 元素还没给地址：都继续等，超时再统一失败。
        // r317：图文收尾只许 note / unknown 页走——视频页的大图只是封面，收下就是误判，
        // 视频页宁可等到 25 秒超时失败，也不许在这里 settle 成图文。
        if (!data.hasVideo && Date.now() - this.webStartAt >= 3000 && this.webPageType !== 'video') {
          if (data.imagesAll.length > 0) {
            // r318：DOM 里有全量图集时以它为准——懒加载可能还在往 DOM 里补图，
            // 须连续两轮逐项不变（稳定）才用 imgsAll 收尾；还没稳定本轮不收尾，
            // 也不回退老规则（老规则只认已真加载的大图，会先把首图误收走）。
            if (imgsAllStable) {
              const allData: DouyinWebData = new DouyinWebData();
              allData.title = data.title;
              allData.desc = data.desc;
              allData.images = data.imagesAll;
              const aResult: ShareParseResult | null = ShareParser.douyinImageResultFromWeb(allData);
              if (aResult !== null) {
                logWarn(`抖音页面解析成功(图文): ${aResult.title}，共 ${aResult.candidates.length} 张`);
                this.logWinners(aResult.candidates);
                this.logDomFp(fpsNow, data.imagesAll.length);
                logInfo(`ShareParseWeb struct drop n=${this.webStructDropMax} kept=${aResult.candidates.length}`);
                logInfo(`ShareParseWeb scriptids n=${this.webScriptIdsLast} drop=${this.webScriptDropMax}`);
                this.webSettleLoadedNote = ` loaded=${loadedNow}/${data.imagesAll.length}`;
                this.settleDouyinWeb(aResult, null, 'success-images');
              }
            }
          } else {
            const iResult: ShareParseResult | null = ShareParser.douyinImageResultFromWeb(data);
            if (iResult !== null) {
              logWarn(`抖音页面解析成功(图文): ${iResult.title}，共 ${iResult.candidates.length} 张`);
              this.settleDouyinWeb(iResult, null, 'success-images');
            }
          }
        }
        // r318：记住本轮全量图集，下一轮比稳定性用（收尾已发生时不会再有下一轮）
        // r319：连本轮 htmlLen 一起记，下一轮双稳判定用
        this.webPrevImgsAll = data.imagesAll.slice();
        this.webPrevHtmlLen = data.htmlLen;
      }).catch(() => {
        // 页面还没跑起来时读不到，下一轮再试
      });
    } catch (e) {
      // 控制器没挂上时调用会抛，等下一轮
    }
  }

  build() {
    Stack() {
      // r313 隐藏提取 Web：铺满弹窗内容区（真尺寸，渲染器能初始化）、透明、不拦截触摸，
      // 用户看不见它。r315：常驻挂载（不再按 webActive 条件进出组件树），声明式只给
      // about:blank；onControllerAttached 只登记就绪 + 设 UA，绝不在此发导航——目标
      // 导航由 extractDouyinViaWeb 在控制器就绪后按需 loadUrl（NavWebFetcher 时序）。
      // r342：改 position 绝对定位 + 固定 360×720vp——百分比宽高会把内容定尺的
      // 弹窗撑到近全屏（用户：「弹出页面太大了」）；脱离 Stack 尺寸测量后弹窗按
      // 下方表单 Column 定尺，Web 仍保留接近全屏的视口，页面渲染/懒加载与
      // 提取门控的预期不变（百分比会塌到弹窗小尺寸，故不能用百分比）。
      Web({ src: 'about:blank', controller: this.webController })
        .position({ x: 0, y: 0 })
        .width(360)
        .height(720)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .databaseAccess(true)
        .fileAccess(false)
        .mediaPlayGestureAccess(false)
        .onControllerAttached(() => {
          this.webAttached = true;
          try {
            this.webController.setCustomUserAgent(DOUYIN_WEB_UA);
          } catch (e) {
            logWarn(`抖音解析 Web 设置 UA 失败: ${(e as Error).message}`);
          }
          // 提取若先于挂载登记了目标，这里补发（正常路径下提取在挂载之后，不走这支）
          this.tryStartDouyinLoad();
        })
        .onOverrideUrlLoading((request: WebResourceRequest) => {
          // r318：图文页会自己跳起 App（r317 真机 pageEnd 落到 snssdk1128://aweme/
          // detail/...，click_wap_note_auto_open），主文档被带走后页面变回
          // about:blank、提取必超时。非 http(s) 导航一律拦下（返回 true 即中止
          // 本次加载，页面留在原地）；about: 是组件自身的初始空白页，放行。
          // 每次提取只落一行拦截日志。
          let url: string = '';
          try {
            url = request.getRequestUrl();
          } catch (e) {
            return false;
          }
          if (url.startsWith('http://') || url.startsWith('https://') || url.startsWith('about:')) {
            return false;
          }
          if (!this.webNavBlockedLogged) {
            this.webNavBlockedLogged = true;
            const colon: number = url.indexOf(':');
            logInfo(`ShareParseWeb nav blocked scheme=${colon > 0 ? url.substring(0, colon) : '-'}`);
          }
          return true;
        })
        .onPageEnd((event: OnPageEndEvent) => {
          logInfo(`ShareParseWeb pageEnd url=${event.url}`);
          // r338：记住最后一次 http 落点地址，收尾时抠作品 id 给 cleanapi 用
          if (event.url.startsWith('http')) {
            this.webLastPageEndUrl = event.url;
          }
          // r317：按落点地址认页面类型（跟跳终点才是 /share/video|note/ 的真地址）；
          // 只认 http 地址，about:blank 不算。类型随后续 pageEnd 更新，日志只记第一次。
          if (event.url.startsWith('http')) {
            if (event.url.indexOf('/share/video/') >= 0) {
              this.webPageType = 'video';
            } else if (event.url.indexOf('/share/note/') >= 0) {
              this.webPageType = 'note';
            } else {
              this.webPageType = 'unknown';
            }
            if (!this.webPageTypeLogged) {
              this.webPageTypeLogged = true;
              logInfo(`ShareParseWeb pageType=${this.webPageType}`);
            }
          }
          this.pollDouyinWeb();
        })
        .onErrorReceive((event: OnErrorReceiveEvent) => {
          try {
            if (event.request.isMainFrame()) {
              const errCode: number = event.error.getErrorCode();
              const errInfo: string = event.error.getErrorInfo();
              // r316：页面跳起抖音 App 的未知 scheme（snssdk1128:// 等）不是加载失败——
              // 分享页本身可能已加载完（r315 真机 pageEnd 在该错误后到达），忽略并继续
              // 轮询，只记第一次；其余主文档错误仍按原路收尾。
              if (errCode === WebNetErrorList.ERR_UNKNOWN_URL_SCHEME) {
                if (!this.webSchemeJumpLogged) {
                  this.webSchemeJumpLogged = true;
                  logInfo(`ShareParseWeb scheme jump ignored code=${errCode}`);
                }
                return;
              }
              logInfo(`ShareParseWeb webError code=${errCode} info=${errInfo}`);
              logWarn(`抖音解析 Web 主文档加载出错: ${errInfo}`);
              this.settleDouyinWeb(null, new Error(DOUYIN_WEB_FAIL_MESSAGE), 'web-error');
            }
          } catch (e) {
            // 读不到错误详情就等超时收尾
          }
        })
      Column({ space: 8 }) {
        // r439：紧凑居中弹窗形态——标题在顶、输入框紧随其后、动作钮行内
        // 收尾（撤 r435–r437 的整页式 Blank 锚定/居中，见结构体头注）。
        Text('解析分享链接').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        TextInput({ placeholder: '粘贴分享链接或整段分享文案', text: this.localText })
          .height(40)
          .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5')
          .borderRadius(20)
          .padding({ left: 16, right: 16 })
          .placeholderColor('#8E8E93')
          .fontColor($r('sys.color.font_primary'))
          .onChange((v: string) => {
            this.localText = v;
          })
        // r436：「解析」改回布局流内的普通钮（撤 r434 的材质栏，见结构
        // 体头注），走内容区玻璃配方（与结果弹窗行内钮同款）；点击逻辑
        // 与原栏内钮逐项一致（忙碌态文案/禁用、空输入 toast、onParse
        // 成功自关、失败复位忙碌态）。r439：钮回到输入框正下方的行内位
        // （撤 r435 起的 Blank 页底锚定）。
        Button(this.parsing ? '解析中…' : '解析')
          .border({ width: 1, color: Theme.controlBorder() })
          .systemMaterial(Theme.material())
          .width('100%').height(56).borderRadius(28)
          .fontSize(15)
          .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin)
          .fontColor($r('sys.color.font_primary'))
          .enabled(!this.parsing)
          .onClick(async () => {
            if (this.parsing) {
              return;
            }
            const t: string = this.localText.trim();
            if (t.length === 0) {
              promptAction.showToast({ message: '请先粘贴分享链接' });
              return;
            }
            this.parsing = true;
            const ok: boolean = await this.onParse(t);
            if (ok) {
              this.controller?.close();
            } else {
              this.parsing = false;
            }
          })
      }
      .padding(16)
      .width('100%')
    }
    .width('100%')
    // r439：撤根 height('100%') 与 r435 不透明卡面底——弹窗回到按表单
    // Column 定尺的紧凑居中形态（r342 的 Web 绝对定位正为此定尺方式）。
  }
}

/**
 * r312：分享解析结果弹窗。标题是作品名（单行省略号），每行一个媒体候选 + 下载钮；
 * 多个候选时顶部有「全部下载」。无关闭钮（点外侧/侧滑关）。
 * r317：点「下载」成功、或「全部下载」至少一项成功后，弹窗自动关闭（用户问为什么
 * 点完下载窗口还在）；「已添加」行状态保留，只是在关闭前不再有机会被看到。
 * r322：r317 的关窗仍要等回调里的建任务（addTask：取目录 + 探测 + 落库）逐个完成，
 * 真机上表现为弹窗等下载都跑完才关、「全部下载」建完一条才建下一条。回调改为同步
 * 派发：点击时只把建任务发起（后台跑），派发成功立刻关窗；建任务成败的 toast 仍由
 * 调用方在后台按原样弹。弹窗据派发结果标行，关闭时机不再被任何下载拖住。
 * r434：行内钮（候选「下载」/「全部下载」/字幕「下载」）改内容区玻璃配方
 * （Theme.glass() + BlurStyle.Thin），撤掉原来的平灰填充 rgba(128,128,128,0.18)
 * ——行内钮不在任何材质栏里，按用户定版走玻璃配方对齐观感，尺寸/行为不变。
 */
@CustomDialog
export struct ShareResultDialog {
  controller?: CustomDialogController;
  result: ShareParseResult = new ShareParseResult();
  /** 同步派发单个候选的下载（建任务在后台完成）；返回 true 表示已派发 */
  onDownloadOne: (index: number) => boolean = (index: number): boolean => false;
  /** 同步派发全部候选；返回与 candidates 等长的逐项派发结果 */
  onDownloadAll: () => boolean[] = (): boolean[] => [];
  onDismiss: () => void = () => {};
  @State added: boolean[] = [];

  aboutToAppear(): void {
    const flags: boolean[] = [];
    for (const c of this.result.candidates) {
      flags.push(false);
    }
    this.added = flags;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  /** r399pre2：候选里有没有实况行（有才分组显示） */
  private hasLiveCandidates(): boolean {
    for (const c of this.result.candidates) {
      if (c.isLive) {
        return true;
      }
    }
    return false;
  }

  /** r399pre2：静态图片区——非实况候选在 result.candidates 里的原始下标 */
  private staticIndices(): number[] {
    const out: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      if (!this.result.candidates[i].isLive) {
        out.push(i);
      }
    }
    return out;
  }

  /** r399pre2：实况区——实况候选（静图行+视频行）在 result.candidates 里的原始下标 */
  private liveIndices(): number[] {
    const out: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      if (this.result.candidates[i].isLive) {
        out.push(i);
      }
    }
    return out;
  }

  /** r399pre2：候选行（按原始下标渲染，下载/已添加记账都走原始下标） */
  @Builder
  candidateRow(i: number) {
    Row({ space: 8 }) {
      Text(this.result.candidates[i].label).fontSize(15).fontColor(Theme.text()).layoutWeight(1)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Button(this.added[i] ? '已添加' : '下载').border({ width: 1, color: Theme.controlBorder() })
        .systemMaterial(Theme.material()).padding({ left: 14, right: 14 }).height(34).borderRadius(17).fontSize(14)
        .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin).fontColor($r('sys.color.font_primary'))
        .enabled(!this.added[i])
        .onClick(() => {
          const ok: boolean = this.onDownloadOne(i);
          if (ok) {
            const next: boolean[] = this.added.slice();
            next[i] = true;
            this.added = next;
            // r317/r322：已派发就关弹窗，toast「已添加下载」照旧由调用方在后台弹
            this.controller?.close();
          }
        })
    }.width('100%').padding({ left: 4, right: 4, top: 6, bottom: 6 })
  }

  /**
   * r340：下载一条字幕轨道成 SRT 落盘（弹窗不关，用户可接着下别的轨道/视频）。
   * timedtext 地址自带 fmt=srv3——直接追加 fmt=json3 会被服务器忽略、回的还是
   * srv3 的 XML（本地实测坐实），所以已有 fmt 参数时替换其值、没有才追加。
   * 拉取走 Aria2Bridge.fetchText（动态 import，与引擎同款：.so 加载失败不拖垮弹窗），
   * 落点与分享下载同口径：ensurePublicDirPath + MediaHelper.downloadDirForDownload。
   */
  private async downloadSubtitle(index: number): Promise<void> {
    const track: ShareCaptionTrack | undefined = this.result.captions[index];
    if (!track) {
      return;
    }
    try {
      let url: string = track.baseUrl;
      if (/[?&]fmt=[^&]*/.test(url)) {
        url = url.replace(/([?&])fmt=[^&]*/, '$1fmt=json3');
      } else {
        url = url + (url.includes('?') ? '&' : '?') + 'fmt=json3';
      }
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const bridge: typeof import('../services/Aria2Bridge') = await import('../services/Aria2Bridge');
      const tmpPath: string = `${ctx.tempDir}/subtitle_${Date.now()}.json`;
      const jsonText: string = await bridge.fetchText(url, {}, tmpPath);
      const srt: string = spJson3ToSrt(jsonText);
      if (srt.length === 0) {
        throw new Error('字幕轨道没有可用条目');
      }
      await PublicDownloadDir.ensurePublicDirPath(ctx);
      const dir: string = MediaHelper.downloadDirForDownload(ctx);
      let base: string = 'YouTube视频';
      if (this.result.candidates.length > 0) {
        const fn: string = this.result.candidates[0].fileName;
        const dot: number = fn.lastIndexOf('.');
        base = dot > 0 ? fn.substring(0, dot) : fn;
      }
      const fileName: string = sanitizeFileName(`${base}_${track.languageCode}.srt`);
      const path: string = `${dir}/${fileName}`;
      const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, srt);
      } finally {
        fs.closeSync(file);
      }
      logInfo(`字幕已保存: ${path}`);
      promptAction.showToast({ message: `字幕已保存：${fileName}` });
    } catch (e) {
      logWarn(`字幕下载失败: ${(e as Error).message}`);
      promptAction.showToast({ message: '字幕下载失败' });
    }
  }

  build() {
    Column({ space: 8 }) {
      Text(this.result.title).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      if (this.result.candidates.length > 1) {
        Row({ space: 8 }) {
          Button('全部下载').border({ width: 1, color: Theme.controlBorder() })
            .systemMaterial(Theme.material()).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
            .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin).fontColor($r('sys.color.font_primary'))
            .onClick(() => {
              const oks: boolean[] = this.onDownloadAll();
              const next: boolean[] = this.added.slice();
              let anyOk: boolean = false;
              for (let i: number = 0; i < next.length && i < oks.length; i++) {
                if (oks[i]) {
                  next[i] = true;
                  anyOk = true;
                }
              }
              this.added = next;
              // r317/r322：至少一项已派发就关弹窗（一个都没派发出去时留着让用户重试）；
              // 建任务在后台继续，关窗不等它、更不等下载完成
              if (anyOk) {
                this.controller?.close();
              }
            })
        }
      }
      if (this.hasLiveCandidates()) {
        // r399pre2：有实况时分两区——静态图片在前、实况（静图行+视频行）在后，
        // 行记账仍走候选原始下标；某区无行时整区（标题+列表）不渲染
        if (this.staticIndices().length > 0) {
          Text('静态图片').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%')
          List({ space: 6 }) {
            ForEach(this.staticIndices(), (idx: number) => {
              ListItem() {
                this.candidateRow(idx)
              }
            }, (idx: number) => `${idx}`)
          }
          .width('100%')
          .height(Math.min(this.staticIndices().length * 52, 260))
          .scrollBar(BarState.Auto)
        }
        if (this.liveIndices().length > 0) {
          Text('实况').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%')
          List({ space: 6 }) {
            ForEach(this.liveIndices(), (idx: number) => {
              ListItem() {
                this.candidateRow(idx)
              }
            }, (idx: number) => `${idx}`)
          }
          .width('100%')
          .height(Math.min(this.liveIndices().length * 52, 260))
          .scrollBar(BarState.Auto)
        }
      } else {
        List({ space: 6 }) {
          ForEach(this.result.candidates, (c: ShareCandidate, i: number) => {
            ListItem() {
              this.candidateRow(i)
            }
          }, (c: ShareCandidate, i: number) => `${i}`)
        }
        .width('100%')
        .height(Math.min(this.result.candidates.length * 52, 300))
        .scrollBar(BarState.Auto)
      }
      if (this.result.captions.length > 0) {
        Text('字幕').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%')
        List({ space: 6 }) {
          ForEach(this.result.captions, (t: ShareCaptionTrack, i: number) => {
            ListItem() {
              Row({ space: 8 }) {
                Text(spCaptionLabel(t)).fontSize(15).fontColor(Theme.text()).layoutWeight(1)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Button('下载').border({ width: 1, color: Theme.controlBorder() })
                  .systemMaterial(Theme.material()).padding({ left: 14, right: 14 }).height(34).borderRadius(17).fontSize(14)
                  .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin).fontColor($r('sys.color.font_primary'))
                  .onClick(() => {
                    this.downloadSubtitle(i);
                  })
              }.width('100%').padding({ left: 4, right: 4, top: 6, bottom: 6 })
            }
          }, (t: ShareCaptionTrack, i: number) => `${i}`)
        }
        .width('100%')
        .height(Math.min(this.result.captions.length * 52, 208))
        .scrollBar(BarState.Auto)
      }
    }
    .padding(16)
    .width('100%')
  }
}

/** 删除确认：文案与原版一致——“确定要删除 "xxx" 吗？”+ 删除（红色）。
 * r290：「取消」按钮曾按用户要求删除，取消走点弹窗外/侧滑（autoCancel 默认开）。
 * r333：用户定向修正——仅删除确认弹窗恢复「取消」按钮（中性玻璃，与「删除」
 * 同底同描边、主文字色），在左、「删除」在右；点「取消」只关弹窗、无副作用，
 * 点弹窗外关闭的行为保留。其他弹窗不放取消按钮的规则不变。
 * r434：「取消」/「删除」同改内容区玻璃配方（Theme.glass() +
 * BlurStyle.Thin），撤平灰填充；「删除」红字不变。 */
@CustomDialog
export struct DeleteConfirmDialog {
  controller?: CustomDialogController;
  taskName: string = '';
  onConfirm: () => void = () => {};
  onDismiss: () => void = () => {};

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 8 }) {
      Text('确认删除').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
      Text(`确定要删除 "${this.taskName}" 吗？下载好的文件也会一起删掉。`)
        .fontSize(13).fontColor(Theme.muted())
      Row({ space: 8 }) {
        Button('取消').border({ width: 1, color: Theme.controlBorder() }).systemMaterial(Theme.material()).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
          .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin).fontColor(Theme.text()).borderRadius(20)
          .onClick(() => {
            this.controller?.close();
          })
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).systemMaterial(Theme.material()).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
          .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin).fontColor(Color.Red).borderRadius(20)
          .onClick(() => {
            this.onConfirm();
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceAround)
    }
    .padding(16)
    .width('100%')
  }
}
