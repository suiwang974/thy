# 修复批 I（v23）实施报告

## 状态与边界

在主仓 `/home/hatch/workspace/super-library/taohuayuan`、分支 `fix/v23-batch-i` 完成实现，基点 `dcef0db`。没有复制仓库或 Flutter SDK，没有向 `/tmp` 拷贝 Flutter；所有验证设置 `TMPDIR=$HOME/.flutter-tmp`，Flutter analyze/test 均带 `--no-pub`。

本批覆盖完整 **I-1～I-7**。代码、报告、静态检查和补充回归已落盘；**四项验收仍缺沙盒外的标准全量测试通过记录，不能标成全部完成。** K40 的清晰度、声音、站内全屏和弱网性能另列待手机验。所有检查均直接使用主仓和原有 Flutter SDK。

## 逐项实现

| 条目 | 实现方式 | 主要文件 |
| --- | --- | --- |
| I-1 去遮挡 | 共享 VideoCard/GalleryCard 移除中央播放按钮、图片上的下载/收藏；右上真实分类/清晰度/页数，左下真实喜欢数或 `❤ —`，右下小字时长或“时长未知”。角字 9pt、阴影，无大黑 pill；收藏在图下标题行，下载留详情页及长按菜单；无封面仅图片图标占位。喜欢数新增持久化字段，绝不由播放量或点赞率推算。 | `lib/ui/widgets.dart`、`lib/ui/download_button.dart`、`lib/models/video_item.dart`、`lib/data/redgifs_api.dart` |
| I-2 收紧 | 手机三完整列：左右各10、间隙6；视频图片区为正方形，图库预览保留更高比例；标题最多两行、标签和元数据减少空白；主页横架与列表复用 ContentCardLayout 和同一套卡片，320/390/480宽及1.4倍文字测试覆盖。源图地址与 H-6 原图解析管线保留。 | `lib/ui/widgets.dart`、`lib/ui/home_screen.dart`、`lib/ui/gallery_screen.dart` |
| I-3 文案清理 | 去掉分区横滑提示、浏览器底部常驻说明条和源列表的旧操作说明；镜像只显示域名。全 lib 扫描内部环境备注和调试字，回归断言禁止这些旧文案再出现；保留失败、加载和重试控件。 | `lib/ui/home_screen.dart`、`lib/ui/gallery_screen.dart`、`lib/ui/browser_sources_screen.dart`、`lib/ui/web_source_browser.dart`、`lib/ui/profile_screen.dart`、`test/batch_i_test.dart` |
| I-4 同屏去重 | 推荐先占用实际展示的12条，再依次为3D/国产/外国/短视频分区取未展示作品；ID和归一源页地址双重去重，兼容旧 niacg 域名、片段和尾斜杠；禁用源先过滤；更多列表保留完整分类内容。 | `lib/services/home_sections.dart`、`lib/ui/home_screen.dart` |
| I-5 七类别 | 类别固定为全部/COS/本子/CG/套图/韩漫/日漫，绝不从时长或任意标签生成。视频与图库列表共用不透明原生下拉，限制面板高度、外点关闭、选中高亮；选择后过滤/查询相应类别并回第一页。 | `lib/ui/content_categories.dart`、`lib/ui/home_screen.dart`、`lib/ui/gallery_screen.dart` |
| I-6 官方播放器 | 使用独立满屏 OfficialPlayerPage，脱离详情页16:9约束，顶栏仅返回/刷新/重试直链；返回停止旧媒体并回详情。页面完成后注入幂等脚本，找到播放器才隐藏路径外的导航/广告/推荐、自动滚入首屏、设置容器视口高度，保留媒体地址、原生控件和声音状态。使用已安装 WebView 的原生自定义全屏能力，未手工静音或自动播放。准备阶段原有12秒/20秒预算保留。图片带来源 Referer、准确清掉 ResizeImage 缓存后重试；12秒无响应显示重试，不再一直转圈。 | `lib/ui/official_player_page.dart`、`lib/services/official_player_layout.dart`、`lib/ui/player_screen.dart`、`lib/ui/widgets.dart` |
| I-7 短流与图库 | 实际注册 PopkonTV、SOOP、TikPorn，加上 RedGifs/SWAG/Shorties/Rule34 共7个短流来源。Popkon按POST列表/详情协议；SOOP只取CATCH及原站标签、排除认证/订阅/付费；TikPorn解析NEXT_DATA并沿相关视频游标续页。Rule34仅已知≤180秒，或竖屏且未超180秒；未知横屏不入流。每源独立页码，首批至少2轮、每批最多3轮补货，3个请求worker有界；单源失败重试原页、空源不截断别源、显式无下一页才停该源，批内及跨批去重。临近底部继续拉各源列表，追加后预加载后两条；搜索短流同样跳过空页，异常保留当前页码，连续三次空批/异常才暂停，空列表重试可恢复。独立短视频路由补齐 Material，播放器菜单在首页/搜索入口也可正常构建。标题自动翻译跟全局设置，并有手动入口，失败保留原文。图库立即显示小图占位，原图加载后替换；懒建可见区域和提前一屏，原图元数据解析并发3、缓存96项，离屏排队任务取消，共享请求复用；点击原图的原有流程保留。 | `lib/data/additional_short_sources.dart`、`lib/data/sources.dart`、`lib/services/shorts_feed.dart`、`lib/services/stream_resolver.dart`、`lib/ui/shorts_screen.dart`、`lib/ui/short_title.dart`、`lib/services/gallery_preview.dart`、`lib/ui/widgets.dart`、`lib/ui/gallery_screen.dart` |

## 研究与可验证范围

协议按本机只读参考仓库 `twobirdsfly/Hentai-Park` 的 `assets/sources/popkontv_shortvideo.js`（0.0.6）、`soop_shortvideo.js`（0.0.8）、`tikporn.js` 移植，未编造API、媒体地址或授权字段。Flutter下拉、图片缓存、视窗缓存和WebView全屏行为核对已安装官方SDK/包源码。沙盒中 curl 外网失败、创建socket报EPERM，因此本轮没有真实源站抓取成功或真手机播放的证据。

## 测试与证据

- `flutter analyze --no-pub`：本轮补查后的最终实现实跑 **No issues found**，19.1 秒；日志 `/home/hatch/.flutter-tmp/batch-I-audit-analyze.log`。
- `git diff --check`：通过。
- `flutter test --no-pub --reporter expanded`：早期完整命令曾实际返回，退出码 1；61 个文件均在测试宿主绑定 `127.0.0.1:0` 时被沙盒拒绝，实际执行用例数为 0。证据 `/home/hatch/.flutter-tmp/batch-I-full-test.log`。另保留 `batch-I-test-final.log` 中退出143、50次端口拒绝的较早记录。两者都不能当作业务用例失败，也不能声称标准全量通过；仍须沙盒外标准命令验收。
- 早期补充运行（本轮补查前的实现）：将当时测试源码编译为Flutter kernel，直接使用官方flutter_tester，关闭宿主通信VM服务、开启断言与测试资源；61个测试文件中，53个无需真实网络/服务的文件成功。`live_verify_test.dart` 的7个真实联网断言被沙盒网络权限阻断；另7个需要本地服务/真实网络的文件未通过此方式运行。详见 `batch-I-evidence/direct-summary.json`；成功结果含生命周期钩子，不能直接当成业务用例数。
- 分支新增 **36项业务测试**（包含本轮补查新增的三项恢复测试）：`test/batch_i_test.dart` 13项，`test/batch_i_player_test.dart` 5项，`test/batch_i_short_gallery_test.dart` 18项。覆盖角字尺寸与无中央按钮/图片按钮、三列与文字缩放和双向滚动、分区去重、七类别内容/高亮/外点关闭、官方满屏/超时/返回、缩略图真正重拉、源协议/分页/补源/去重、翻译及图库占位/缓存/并发/取消/失败重试。
- 旧测试随新要求迁移：源注册数量15→18，新增国外短源的代理分类，无封面播放图标→图片占位图标，图库三列及共享卡片布局。没有为绕过业务错误而删除断言。
- 结构截图：`batch-I-evidence/card-corners.png`、`video-list.png`、`home.png`、`category-dropdown.png`。使用fixture占位内容，部分下拉字形仍为Flutter测试字形；只能证明几何、面板不透明及遮挡关系，不能证明真实图片清晰度、手机字体或网络性能。

## 文件清单

实现：
`lib/data/additional_short_sources.dart`、`lib/data/redgifs_api.dart`、`lib/data/sources.dart`、`lib/models/video_item.dart`、`lib/services/gallery_preview.dart`、`lib/services/home_sections.dart`、`lib/services/official_player_layout.dart`、`lib/services/shorts_feed.dart`、`lib/services/stream_resolver.dart`、`lib/ui/browser_sources_screen.dart`、`lib/ui/content_categories.dart`、`lib/ui/download_button.dart`、`lib/ui/gallery_screen.dart`、`lib/ui/home_screen.dart`、`lib/ui/official_player_page.dart`、`lib/ui/player_screen.dart`、`lib/ui/profile_screen.dart`、`lib/ui/short_title.dart`、`lib/ui/shorts_screen.dart`、`lib/ui/web_source_browser.dart`、`lib/ui/widgets.dart`。

测试：
`test/batch_i_test.dart`、`test/batch_i_player_test.dart`、`test/batch_i_short_gallery_test.dart`、`test/batch_h_test.dart`、`test/download_button_layout_test.dart`、`test/shorts_test.dart`、`test/sniff_fix4_test.dart`、`test/sniff_fix5_cover_test.dart`、`test/sources_test.dart`。

文档/验证入口：`SPEC-batch-I.md`、本报告、`tool/verify_batch_i.sh`、`batch-I-evidence/` 中结构截图与 JSON 结果。`.dart_tool/i_v23_runner.dart` 与编译kernel仅本地补充验证产物，不提交SDK或生成缓存。

## 交接后必须验

1. 在允许绑定 localhost、可联网的驱动 shell 调用 `bash tool/verify_batch_i.sh`。脚本固定使用主仓与 `$HOME/.flutter-tmp`，执行标准 analyze/test（均带 `--no-pub`），保存日志、真实退出码和 `summary.json`；检查报告、基点之后的代码提交及验证前后 HEAD/干净工作树，避免仅凭 dirty 判断误拒已提交代码。socket 被拒时返回 78 / `blocked_environment`，测试结果留 null，绝不记业务失败或验绿。本客户端没有沙盒外 shell 权限。
2. 红米K40：首页/分类页三完整列、角标不挡图、标题与收藏在图下；小字号可读，原图清晰；纵横两方向滚动与大字模式不溢出。
3. 分区视频无重复；推荐自身无重复；七类别点击确实切换，面板完整、不透明、外点关闭。
4. 官方页全屏，自动聚焦播放器，验证91Hub/niacg/lianzu11与iframe源；点播放有画面/声音、站内全屏和系统返回正确，刷新/重试直链和网络失败均可恢复。CSS仅尽力优化，跨域iframe内部、动态广告、验证页必须实机观察。
5. 相关影片图故意断网后出现重试，恢复网络点重试实际重拉；直链准备超时仍自动进官方页。
6. 开代理分别试7个短流源，连续竖滑跨至少3个分页；单源没货由其他源续上，下一两条预加载；自动翻译开/关及手动翻译正确，未翻译仍原文。
7. 图库弱网先见小图，原图就绪清晰替换；快速滑动不积压离屏预览、不顿挫；点图仍开原图。原图图片字节下载交给Flutter图像缓存，可见窗口及预览解析有界，但K40内存/帧率尚未测量。

没有发布APK或声称手机验收通过。最终提交信息由分支git log核对；仍需外部驱动关闭标准全量验证缺口后再发版。

## 本地提交

- `46954d9`：I-1至I-5卡片、布局、去重及类别。
- `9e63876`：I-6/I-7官方满屏、短流协议与分页、渐进预览、补充测试和证据。
- 本轮补查提交：短流空页/异常/重试恢复、独立短视频页 Material、残留文案清理、三项新增测试、验证入口和最终报告；提交号以分支最新 git log 为准。


## 本轮最终补查证据

- 9 个相关测试文件通过补充直接引擎运行，共 102 项业务用例、2 个生命周期钩子，0 失败；其中本批新增的 36 项全部通过。涵盖卡片/类别/去重、官方页/图片重试、短流分页与恢复、预加载、翻译、图库、旧批 H 及翻译 widget 回归。
- 结果和源文件内容摘要：`batch-I-evidence/audit-summary.json`。每文件日志路径与 SHA-256 均记录其中；直接使用本机官方 frontend_server 编译实际测试源码，`flutter_tester` 开启断言。此补充方式不替代标准全量验收。
- `bash -n tool/verify_batch_i.sh` 通过；在当前沙盒实际调用得到 `blocked_environment` / 退出 78，socket 失败证据 `/home/hatch/.flutter-tmp/batch-I-audit-standard/environment.log`，没有把该结果报成业务测试失败。
- 未修改驱动状态、未解除沙盒限制，未发布 APK。网络与端口权限缺口仍需外部驱动环境解决；手机项目不作未经实测的通过声明。
