# InkBridge+ / 墨桥+

面向 KOReader 的书籍调校与跨平台阅读进度同步插件。

InkBridge+（墨桥+）继承 InkBridge 的同步能力，以「墨」整理书籍和阅读界面，以「桥」连接不同设备的阅读位置。

[下载最新版](https://github.com/9990ex/inkbridge.koplugin/releases/latest) · [0.3.30 图文指南](docs/v0.3.30-guide.md) · [完整使用说明](inkbridge.koplugin/README.md)

![统一阅读记录卡片：来源、时间、章节与正文摘要](docs/images/v0.3.30/reading-records.png)

新增的阅读记录页将本机阅读历史与同步记录管理放到一起；EPUB 元数据编辑器同时提供文件名编辑入口。更多实际界面和操作步骤见 [图文指南](docs/v0.3.30-guide.md)。

## 首页预览 Kindle 性能小优化（0.3.41-alpha）

首页原书预览在 Kindle 上两处逐字节开销已优化：把逐字符 `sub` + `match("%s")` 改为直接判字节（覆盖 Lua `%s` 的六种空白），不再为每个字节建临时字符串并启动模式引擎；唯一锚点计数达到 2 即判定含多个匹配并停止扫描，已判定的锚点在后续批次跳过。全书唯一命中的判定语义不变。实现与验证范围见 [0.3.41 说明](docs/releases/RELEASE-v0.3.41-alpha.md)。

## 云端删除与异步目标隔离审查（0.3.40-alpha）

整书删除和自动清理在删除前下载核对完整书籍身份，并使用强 ETag `If-Match`；任一候选无法完成核对时整轮自动清理中止，整书删除也在预检全部完成前不发删除请求。整书删除逐项让出 UI 队列，异常或目标配置变化时停止。手动同步、首页补全和书库扫描都固定使用启动时的 WebDAV 目标，原地修改服务器配置不会把后续请求切到另一服务器。阅读记录跳转再次核验当前书籍完整身份，静读天下与首页记录也携带该身份，阻止切书后采用旧记录。

实现细节及验证范围见 [0.3.40 修复说明](docs/releases/v0.3.40-alpha.md)。

## Moon+ 写回与远端基线修复（0.3.39-alpha）

静读天下写回在覆盖前重新读取远端正文并要求强 ETag 条件匹配；只对明确返回 404 的 EPUB 使用“仅当仍不存在时创建”，网络错误或服务器不支持条件请求时拒绝覆盖。原值快照保存到 KOReader 设置目录；在线更新会把旧插件内快照迁出并保留。首次读取各同步设备只建立服务器时间基线，之后才提示更改。EPUB 嵌套段落坐标和独立书库同步服务器识别也已修正。详见 [0.3.39 修复说明](docs/releases/v0.3.39-alpha.md)。

从 0.3.38 或更早版本首次升级时，旧版本的在线更新器无法执行新迁移逻辑；如插件目录仍有 `moon_backup/`，首次升级前请先将其复制到插件目录之外。运行 0.3.39 后，新快照保存在设置目录，后续更新器会保留旧式快照。

## 延后 WebDAV 请求与文件替换保护（0.3.38-alpha）

离线排队期间不再占用共享 WebDAV 配置；真正发起请求时才临时应用目标服务器设置，完成后立即恢复。重复调度不会重复读写或删除。记录与重构进度共用完整写入/替换逻辑，更新器发现二次解压缺项或读取错误时不会切换插件目录。书库同名歧义和长章节续篇标题也得到修正。实现与回归范围见 [0.3.38 修复说明](docs/releases/v0.3.38-alpha.md)。

## 旧版 KOReader 上传异常恢复（0.3.37-alpha）

在缺少 KOReader `Cloud:uploadFile` 辅助接口时，墨桥会调用原生 WebDAV provider 兼容上传。现在即使 provider 抛出异常，也会恢复其共享配置并只向调用方报告一次结果，避免后续云存储操作继承临时配置。实现与回归范围见 [0.3.37 修复说明](docs/releases/v0.3.37-alpha.md)。

## 轻量阅读配色（0.3.36-alpha）

从 **桥 → 高级** 手动勾选 **彩屏设备**，再进 **阅读显示** 设置正文背景／文字颜色。默认不勾选，墨水屏只显示原生对比度与字重入口。彩屏提供四个预设、自定义两色、日夜分别保存及恢复默认；关闭彩屏立即恢复正文原样。仅作用于 crengine 正文，与墨桥界面颜色分开。

实现裁剪改编自 [Euphoriyy 的 Appearance](https://github.com/Euphoriyy/appearance.koplugin) 1.9.0（GPL-3.0），保留其 CSS 注入与夜间反色补偿；详细署名、源文件及修改范围见 [第三方来源说明](inkbridge.koplugin/THIRD_PARTY_NOTICES.md)。Appearance 同时安装并加载时，墨桥提示先停用它并重启，避免双重接管。

此前安卓夜间 RGB 配色下的墨桥卡片亮色碎角已作局部修复；这不代表 Appearance 全局配色已全面兼容。使用墨桥正文配色前，请先停用 Appearance 并完整退出 KOReader 后重开；继续使用 Appearance 时，关闭墨桥“彩屏设备”即可。功能、冲突处理与代码改编说明见 [0.3.36 发布说明](docs/releases/v0.3.36-alpha.md)。

## 第一阶段目标

- 在不同平台的 KOReader 设备之间同步当前阅读位置；
- 以 WebDAV 作为首要云端传输方式；
- 使用图书内容哈希识别同一本书，减少路径差异带来的问题；
- 尽量保留 KOReader 的精确位置（xpointer），并提供百分比回退；
- 支持手动同步与跳转确认；
- 冲突时保护本地阅读进度，不静默覆盖用户数据。

## 后续方向

- Moon+ Reader（静读天下）阅读进度互通；
- Legado 等其他 Android 阅读器适配（只差一份真机进度文件样本）；
- 不同阅读器位置格式之间的转换；
- 更适合手机和平板的 KOReader 工作流。

> **Readest 明确不做**：它的 WebDAV 通道只认 EPUB CFI、不解析 KOReader 的 xpointer，
> 接上去位置不会动还可能把对方拖回前面；它自带免费的 KOReader 同步通道。
> 破译结论与逐条证据见 [`research/readest-webdav-format.md`](research/readest-webdav-format.md)。

## 暂不计划

- 书籍文件同步；
- 批注、笔记和高亮同步；
- 阅读统计与社交功能；
- 不必要的后台服务和复杂功能。

## 当前状态

**当前版本为 0.3.41-alpha**。在 0.3.40 基础上，优化首页原书预览在 Kindle 上的两处逐字节扫描开销。保留云端删除的完整身份与 ETag 条件、异步 WebDAV 目标隔离、切书跳转守卫、Moon+ 条件写回、阅读配色、默认墨水屏开关、桥墨页签、本地／WebDAV 书库、离线农历与书籍工具。
0.3.0 是正式版基线；之后的小改动继续走 **`0.3.x-alpha`**（0.3.1-alpha、0.3.2-alpha…），
不跳大版本号。
上传、下载与跨设备跳转已在 Android 与 Kindle 设备上实测；具体覆盖范围和精度限制见插件说明。

这是 0.x 版本：核心功能已真机验证，但仍在打磨，不代表稳定版本。使用前请先读插件自己的说明
[`inkbridge.koplugin/README.md`](inkbridge.koplugin/README.md)。

### 安装

1. 到 [Releases](../../releases) 下载最新的 `inkbridge.moon.koplugin-v*-alpha.zip`；
2. 解压得到 `inkbridge.koplugin/` 目录（**不要**只解压里面的文件）；
3. 放进 KOReader 的 `plugins/` 目录：
   - Kobo：`.adds/koreader/plugins/`
   - Kindle：`koreader/plugins/`
   - Android：`/sdcard/koreader/plugins/`
4. 完整重启 KOReader，顶栏 **桥** 用于跨设备同步，旁边的 **墨** 用于书籍工具与首页。

首次使用从 **桥 → 高级选项 → 存储选项 → 墨桥同步目录** 配置云同步
（只配了一台服务器时会直接进目录浏览），并在里面**长按**「Long-press here to choose current folder」
那一项来选定云端目录（KOReader 的标准交互）。

> 包内目录名**永远**是 `inkbridge.koplugin/`，只有压缩包的**文件名**带 `.moon.`
> —— KOReader 靠目录名认插件，改名会让老用户升级时多出一个旧插件。

### 参与开发

见 [`DEVELOPMENT.md`](DEVELOPMENT.md)：如何跑回归测试（断言数见 `AGENTS.md`，不需要设备）、
进度记录的定位原理，以及已知问题清单。

## 设计原则

- 小而专注；
- 数据由用户自己掌控；
- WebDAV 优先；
- 失败不覆盖本地进度；
- 兼容性和可恢复性优先；
- 不把实验性功能包装成稳定功能。

## 说明

InkBridge 是独立项目，与 Syncery 没有官方隶属关系。早期设计会参考现有开源项目的经验，
但不会把未完成的实验代码当作本项目的正式实现。

## 开发方式

**Powered by DeepSeek** —— 本项目的代码、回归测试与文档均在 DeepSeek 的辅助下完成。
当前回归覆盖及最新断言数见 [`AGENTS.md`](AGENTS.md) 与 [`DEVELOPMENT.md`](DEVELOPMENT.md)，
关键链路由真机验证。

> DeepSeek 在这里是开发工具。本项目与 DeepSeek 官方没有任何隶属关系。

## 名称

**InkBridge+ / 墨桥+**：连接不同阅读设备，也连接不同阅读软件之间的阅读进度。

## 许可证

本项目以 [GNU General Public License v3.0](LICENSE) 授权。

> 说明：InkBridge+ 是 KOReader 的插件，运行时会 `require` KOReader 自身的模块；
> KOReader 本体以 AGPL-3.0 发布。
