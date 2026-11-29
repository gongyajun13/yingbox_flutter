# 映匣 Flutter 架构

## 目标

把 UI 与业务编排全部放在 Flutter，原生只保留系统能力（解码、媒体库、下载、通知、PiP、更新）。
原 Kotlin/Compose 工程 `/Users/bd/HotDog/Yingbox` 冻结保留，本工程 `/Users/bd/HotDog/yingbox_flutter` 为唯一在研版本。

## 分层

```
features/*   UI + 交互 + 页面状态
data/*       仓储：本地库、偏好、媒体索引
yingbox_core 通道门面（唯一的原生出入口）
原生核心       player(exo/ijk) · media · download · pip · update
```

依赖只能自上而下：

- `features` 之间不互相 import，共享代码下沉到 `core`
- `core` 不依赖 `features`
- 原生层不含中文文案、不做业务判断

## 目录

```
lib/
├── main.dart                 # 启动、竖屏锁定、数据库注入
├── app/
│   ├── app.dart              # MaterialApp.router、字号限幅
│   ├── router.dart           # go_router 路由表
│   └── providers.dart        # 全局 provider（数据库、仓储）
├── core/
│   ├── theme/                # 设计 token（颜色/字号/间距/圆角）
│   ├── layout/               # 断点、方向策略
│   ├── widgets/              # 通用控件
│   └── platform/             # 原生门面（预留）
├── data/
│   ├── db/                   # sqflite 建库与迁移
│   └── repo/                 # 进度/历史/下载记录仓储
├── features/
│   ├── shell/                # 底部四栏外壳
│   ├── home/                 # 首页
│   ├── library/              # 媒体库
│   ├── downloads/            # 下载
│   ├── settings/             # 设置
│   └── player/               # 播放页
└── dev/                      # 技术验证页（仅 debug 入口）
```

## 技术选型

| 项 | 选择 | 说明 |
| --- | --- | --- |
| 状态管理 | Riverpod | 跨页面长生命周期状态（播放、下载）用 provider 作用域管理，避免全局单例 |
| 路由 | go_router | `StatefulShellRoute.indexedStack` 保留各 tab 状态；播放页为根导航全屏路由 |
| 本地库 | sqflite | Flutter 3.38 的 `meta 1.17.0` 与 drift_dev 冲突，改用 sqflite 手写 SQL |
| 设置 | shared_preferences | 键值型偏好 |
| 依赖注入 | 仅 Riverpod | 不引入 get_it |

## 播放器

- 双内核：ExoPlayer（MP4/AVI/HLS/HTTP）与 ijkplayer（WMV/ASF/RM/RMVB）
- 路由在 Dart：`ybNeedsIjk(uri)` 按扩展名判定，原生只接收 `engine` 参数
- 渲染：两端都走 `TextureRegistry.SurfaceTextureEntry`，画面进 Flutter Texture；
  旋转由 Dart 侧 `RotatedBox` 处理（原生上报 `rotation`）
- 失败降级：Exo 失败后同文件改用 ijk 重试一次，仍失败进错误页
- 状态机：`PlayerController` 持有 phase/position/duration/speed/locked/pip/字幕轨

### M2 播放内核接线（已完成）

- `PlayerPage` 为 `ConsumerStatefulWidget`，`_demo` 判定（uri 为空走模拟 ticker），真实态由 `_bindPlayer()` 建 `YbPlayer`（按 `ybNeedsIjk(uri, displayName: title)` 选核）
- 事件：全局单订阅 → 按 `playerId` 分发到各 `StreamController`；`state/playing/progress/videoSize/error` 五类落到 `_ready/_playing/_buffering/_ended/_error/_position/_duration/_buffered/_videoAspect/_rotation`
- 画面：`_PlayerStage` 常驻 `AspectRatio + RotatedBox + Texture`，封面层 `AnimatedOpacity` 首帧后淡出；未就绪中央暖金环，失败层带「重试」（拆旧重建）
- 控制层：播放键/±10s/进度条 seek/横滑 seek/倍速药丸/长按 3x 全部下发内核；缓冲层用 `bufferedMs` 画淡白条
- 副标题：`本地 · 清晰度 · 解码方式`，清晰度取真实 `videoSize` 短边（1080P/720P/480P），ijk 显示「软解」
- 续播：`progress_repository` 读位置，**拿到真实 duration 后**才 seek；剩余 <3s 视为看完从头播；播放中每 5s + 暂停 + dispose 落库，`<3s` 不写，播完删除记录
- 真机：MP4（exo，1080×2336 竖屏）与 RMVB（ijk，480P 30:33）均接入真实画面；中途退出再进续播、播完再进从头、二次进入均正常

#### M2 收尾（音频焦点 / 缓冲反馈 / seek 手势）

- **音频焦点**：Exo 用 `setAudioAttributes(USAGE_MEDIA + CONTENT_TYPE_MOVIE, handleAudioFocus = true)`，中断与恢复交给 media3 的 AudioFocusManager；ijk 走自建 `YbAudioFocus`（API 26+ AudioFocusRequest / 旧版 requestAudioFocus），失焦暂停、抢回恢复、可 duck 时音量降到 20%，`release()` 里 abandon。`dumpsys audio` 已确认两条分支都持有 `gain: GAIN` 的焦点。
- **缓冲反馈**：中央暖金环由 `_buffering` 驱动（不再限于首帧前），140ms 淡入；ijk 在 `seekTo` 前后补发 `buffering/ready`，seek 期间不空窗。
- **seek 手势**：进度条按下即 seek；全屏横滑 seek 加 12px 误触门槛（不足则松手不 seek），消除「点一下先跳 0 再跳目标」的双 seek；取消拖动只复位不落位。
- **已知限制**：RMVB 长距离 seek（>10 分钟跨度）偶发回片头，属 ijk/片源索引限制；短距离与 MP4 全部精确。

## 适配策略

| 宽度 | 档位 | 形态 |
| --- | --- | --- |
| < 600dp | compact | 单列 + 底部四栏 |
| 600–839dp | medium | 双栏（列表 + 详情） |
| ≥ 840dp | expanded | 双栏 + 侧边导航 |

- 断点只看可用宽度，不看设备类型
- 播放页控件布局由可用区域长宽比决定，不看设备方向
- 方向：外壳固定竖屏（`YbOrientation.lockPortrait`），播放页跟随传感器
- 安全区：画面 edge-to-edge，控件层用 `SafeArea` + `viewPadding`，横屏读取 `displayCutout`
- 字号：系统缩放限幅 0.85–1.3；时间码用 tabular figures
- 点击热区不小于 44dp

## 视觉方案（A「暗匣 · 暖金」）

- 定位：私人放映匣。深色为品牌主形态，浅色为同源的「素匣」；播放页永远深色。不复用原生版三套套图与启动页。
- 色（深）：底 `#0A0A0B`～`#141112` 暖灰渐变，面 `#161415`，分隔 `#2C2825`，正文 `#F4F1EC`，次要 `#9C968E`，强调暖金 `#E8B768`（低饱和，只做点线面强调，不大面积铺）。
- 色（浅）：底 `#FBFAF7`～`#EFEDE7` 纸白微暖，面 `#FFFFFF`，次面 `#F1EFE9`，分隔 `#E4E0D9`，正文 `#16161A`，次要 `#6E6E75`，强调金压深到 `#B37C1E`（保证白底可读），危险 `#C43C3C`。
- 取色：两套色板是 `YbPalette.dark` / `YbPalette.light`，以 `ThemeExtension` 挂在 `ThemeData.extensions`，页面统一 `context.yb.xxx`；压封面图上的文字恒用 `YbColors`（固定浅色），不跟随主题。
- 主题切换：`themeModeProvider`（Riverpod `Notifier<ThemeMode>`，跟随系统 / 深色 / 浅色）写回 `SharedPreferences` 的 `yb.themeMode`，由 `main()` 注入实例；设置页「外观」三段胶囊切换，即时生效。
- 字：品牌字 34/300/字距 10；标题 24；小节 17；正文 15；说明 13；注释 11；英文 eyebrow 10/字距 2.2；时间码 12 tabular。
- 形：圆角 12 字段 / 16 列表 / 22 卡片 / 28 播放面板 / 999 药丸；间距 4 的倍数。
- 动效：120 短反馈、200 常规、320 位移、420 转场；主曲线 `Cubic(0.2, 0, 0, 1)`。
- 标志性交互：封面共享元素进播放页、hero 卡滚动缩到 0.96 + 视差 + 光晕淡出、控制层上滑浮现 / 5s 下沉且画面缩到 0.98、进度拖拽气泡跟手、长按倍速波纹、列表 20ms 错峰入场、tab 图标形变。
- 播放页画幅：16:9 居中留黑（影院画幅），不做全屏裁切；横屏控制层直接压画面 + 底部渐变，不铺玻璃面板。
- 素材：`assets/covers/` 为原型占位静帧（AI 生成），M1 换成媒体库缩略图。

## 图标与启动页

- 印记：老式放映机剪影（上下双片盘 + 机身片门窗 + 镜头筒 + 向右淡出光锥）。墨底暖金，金色渐变与 `YbColors.accent` 同源；砖底为暖黑渐变 + 极弱暖光 + 细颗粒 + 暗角，外加一条极细鎏金边线，保证在深色壁纸上仍有轮廓。
- 母版：2048 程序化合成（PIL，圆角砖半径 `0.225S`）→ Lanczos 下采样；不做位图手绘，改参数可整批重出。
- 自适应图标三层：`drawable-nodpi/ic_launcher_background.png`（432 墨底）+ `mipmap-*/ic_launcher_foreground.png`（印记占 58% 安全区）+ `mipmap-*/ic_launcher_monochrome.png`（Android 13 主题图标，纯白剪影取 alpha）；`mipmap-anydpi-v26/ic_launcher.xml` 与 `ic_launcher_round.xml` 组装，Manifest 同时声明 `icon` 与 `roundIcon`。
- 启动页双轨：`values/styles.xml`、`values-night/styles.xml` 走 legacy `launch_background`（`@color/launch_bg` `#0A0A0B` + 居中 `drawable-nodpi/launch_tile.png`）；`values-v31/styles.xml` 走 SplashScreen API（`windowSplashScreenBackground` / `windowSplashScreenAnimatedIcon` / `windowSplashScreenIconBackgroundColor`）。
- v31 不要写 `android:postSplashScreenTheme`（aapt 不识别，`processDebugResources` 直接失败）；系统 splash 结束后自动回 `NormalTheme`。
- Flutter 侧 `lib/features/splash/view/yb_splash_gate.dart`：一次性 1300ms 时间轴（tile 0.92→1、暖光、映匣上移 12 + 字距 18→10、eyebrow、金线 0→56、尾段淡出 + scale 1.03），静态 `_played` 保证每进程只演一次；挂在 `MaterialApp.router(builder:)` 的 Stack 顶层。文字必须包 `Material(type: transparency)`，字距用 `Transform.translate(dx: letterSpacing / 2)` 补偿视觉居中。
- 同源资源四处，换图标要一起改，否则桌面与启动页会不一致：`mipmap-*/ic_launcher*.png`、`drawable-nodpi/ic_launcher_background.png`、`drawable-nodpi/launch_tile.png`、`assets/brand/{app_icon,mark}.png`。

## 媒体库（M1）

- 链路：`YbMedia.hasPermission()` → 未授权先展示引导卡 → `YbMedia.listVideos()` 拉 MediaStore → Dart 侧过滤排序。
- 排序 / 搜索 / 文件夹筛选全在 Dart：`libraryQueryProvider`（排序 + 关键词 + 文件夹）、`visibleVideosProvider`（派生列表）、`libraryFoldersProvider`（目录聚合 + 计数）。
- 版式：封面矩阵。`CustomScrollView` + 2 列 16:9 大封面卡（`_VideoCard`），按修改时间分「今天 / 昨天 / 本周 / 更早」四段，组头带计数；卡片 = 封面 + 文件夹角标 + 时长胶囊 + 标题 + 「大小 · 时间」。标题 `13/w500`，卡片按压 0.965 回弹，`_RiseIn` 按索引 0.018 步长错峰入场，`RefreshIndicator` 下拉重扫。
- 封面：原生 `YbMediaStore.thumbnail()` 用 `MediaMetadataRetriever` 自己抽帧（先取 1s 处避开片头黑场，失败退回首帧），压缩成 JPEG 落 `cacheDir/yb_thumbs/v2-<id>-<size>.jpg`。**不用 `ContentResolver.loadThumbnail`**——它解码失败时会返回一张带文件夹名文字的灰色占位图，进网格立刻露馅；抽不到帧返回 null，由 Dart 的 `_CardPlaceholder` 画墨底 + 暖金片匣标记。
- 目录名：`_folderAlias` 把 `Download/Downloaded/Movies/Camera/DCIM/WeiXin/MicroMsg/...` 映射成中文，只影响展示，筛选 key 仍是原始目录名。
- 文件夹筛选：横向极简标签（文字 + 计数，选中只留 18px 金线 + 金色文字），右侧 26px 渐隐；排序入口是磨砂玻璃 BottomSheet（blur 26 / radius 28 / 勾选当前项）。
- 搜索：头部放大镜展开成可收合胶囊，`librarySearchFocusProvider` 支持从首页一次性聚焦；空态与「无匹配」各有文案与动作。
- 入口：首页右上搜索按钮 → 切到媒体库分支并自动聚焦搜索框。
- 点条目直接进播放页，带 `uri / title / duration / cover`；封面为文件路径时播放页走 `Image.file`。M2 接内核前，真实文件没读到时长按 0 处理，不做假进度。

## 媒体权限与文件管理

| 能力 | 28 及以下 | 29（Android 10） | 30–32 | 33+ |
| --- | --- | --- | --- | --- |
| 读取列表 / 封面 | `READ_EXTERNAL_STORAGE` | 同左 | 同左 | `READ_MEDIA_VIDEO` |
| 重命名 / 删除 | `WRITE_EXTERNAL_STORAGE` + 直改 | MediaStore 授权弹窗（`RecoverableSecurityException`）；legacy 写权限补删物理文件 | 授权弹窗；兜底 `createWriteRequest` / `createDeleteRequest` | 同左（写/删不需要额外权限，全是系统确认） |

- Manifest：`READ_EXTERNAL_STORAGE`（maxSdk 32）+ `READ_MEDIA_VIDEO` + `WRITE_EXTERNAL_STORAGE`（maxSdk 29）；`application` 开 `requestLegacyExternalStorage="true"`，只在 Android 10 生效，用来在 MediaProvider 不删文件时补刀，11+ 系统会忽略。
- 统一流程：先直接执行 `ContentResolver.update/delete`；抛 `RecoverableSecurityException` 就把它自己的 `IntentSender` 交给系统弹窗，用户允许后重试（重试不再二次弹窗）；30+ 拿不到该异常时退回 `createWriteRequest` / `createDeleteRequest`。
- 删除后清理：删掉该 id 的封面缓存文件、`play_progress` 里对应的续播记录；缩略图内存 memo 按 id 清空。
- 长按封面 → 磨砂改实体操作面板（重命名 / 删除 / 取消）；重命名弹窗只让改主名，扩展名固定；删除弹窗明示不可恢复。
- 已知边界：Android 10 上 `MediaProvider` 直接删非本应用文件时可能只摘索引（实测 EMUI 10），所以额外用 legacy 写权限删物理文件；仍失败时 `fileLeft` 上报，UI 提示「已移出媒体库，文件仍被系统占用」。
- **SAF 目录授权（11+ 兜底，29 同样生效）**：设置 → 存储 → 可管理文件夹，用 `ACTION_OPEN_DOCUMENT_TREE` 选目录并 `takePersistableUriPermission`；授权列表来自 `contentResolver.persistedUriPermissions`（只取写权限），可撤销。
  - 删文件时先看有没有覆盖它的授权树：有就走 `DocumentsContract.deleteDocument` 真删，再删 MediaStore 索引；没有就走原有 MediaStore 流程。
  - 索引删不掉但文件已经没了：`MediaScannerConnection.scanFile` 触发扫描，把残留条目带走，按成功处理。
  - 既没文件权限也没有目录授权时，原生返回 `needSaf + path`，库页弹「授权文件夹」，选完目录后 `deletePath` 立即补删并刷新列表。
  - 实测（YAL-AL00 / Android 10）：授权 Movies 后删除 `yb_saf2.rmvb`，日志 `saf delete primary:Movies/yb_saf2.rmvb -> true` + `index-only delete, scan ...`，文件与索引双双清掉，库从 299 → 298。

## 里程碑

| 阶段 | 内容 |
| --- | --- |
| M0 | 骨架：路由、主题 token、布局基建、Riverpod、数据库、通道文档 |
| M0.5 | 视觉原型：首页 + 播放页动效可跑（假数据、未接内核） |
| M1 | 媒体库：MediaStore、SAF、缩略图、排序搜索、空状态 |
| M2 | 播放页：双内核、手势、锁定、倍速、字幕、进度记忆 |
| M3 | 下载：队列、HLS、入库 |
| M4 | 设置、更新、PiP、外链 |

## 约定

- 中文文案只出现在 `features` 与 `core/widgets`，原生只回错误码
- 页面不写裸 `MediaQuery.of(context).size.width` 比较，统一用 `context.layout`
- 颜色/字号/间距一律取自 `YbColors` / `YbText` / `YbSpace`，禁止裸色值
- 改完代码先 `flutter analyze` + 残留引用检查；`flutter test` 由项目负责人执行
- 不自动 git 提交
