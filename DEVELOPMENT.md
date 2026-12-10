# InkBridge+ / 墨桥+ — 开发说明

> **2026-12-10 界面布局**：0.3.55-alpha。首页设置及书库选项增加界面布局，三档密度同步书库行高，首页时间/最近阅读/较早记录可上移，一键恢复默认。导航横排，保留至少48逻辑像素触控高度。书库行高64/76/96，不再均摊空白；页码更新后失效导航布局缓存。完整WSL23组2738断言通过。真实KOReader v2026.07.1隔离605×921屏，37本测试书紧凑9行5页、标准7行6页、宽松5行8页，中间/末页显示核对通过。P7/KPW6尚未测试本版，不能将模拟屏结果视为设备结果。后续书库逐步向文件管理器靠拢，本轮不扩展文件操作。

> **2026-12-10 上传提示调整**：0.3.54-alpha 上传耗时为0秒时省略耗时文案，保留成功/失败结果与一秒以上耗时；自动上传逻辑不变。WSL LuaJIT完整23组2722断言通过，覆盖零秒成功/失败、关书上传与非零耗时显示。P7尚未部署此版。

> **2026-12-10 P7 实机修复**：0.3.52-alpha。设备 P7，Android 14，MemTotal 3709356KB，arm64，KOReader v2026.07.1。在 KOReader 原生 LuaJIT 的临时用户补丁中实测 `/storage/emulated/0/Books`：renameat2 返回22，link 返回13，O_EXCL创建成功；旧publish_new返回失败13。允许link的EACCES进入独占复制后，publish_new成功、回读内容一致，再次发布拒绝17且原内容保留。独立探针文件及目录正常清理。该验证覆盖保存原语，不等同于完整WebDAV下载界面流程。

> **2026-12-10 首页输入饥饿修复**：0.3.53-alpha。P7 / Android 14 / KOReader v2026.07.1 的ANR为输入分发超时；真实KOReader v2026.07.1隔离对照证实，旧预览 `nextTick` 链在2秒内处理892批、输入轮询0次；50ms延时调度处理35批、轮询36次并正常取消。P7实机上已部署并重启新版，返回墨桥首页后打开设置并关闭，再打开“墨”菜单进入首页成功；但未完成关书后紧接设置/书库的高负载复现，故ANR因果及原路径修复尚未实机确认。KPW6未测。完整范围见 `research/home-preview-input-starvation-2026-12-10.md` 与工作区 `.opencode/inkbridge-handoff.md`。

> **2026-12-10 存储兼容修复**：0.3.51-alpha 在原子无覆盖重命名、硬链接不可用时用 Linux `open(O_WRONLY|O_CREAT|O_EXCL, 0600)` 独占创建，再以 64KB 块复制。拒绝已有目标、处理短写及零写、读写/关闭失败删除本次半成品，清理失败报告路径。此降级仍不覆盖，但不再提供原子可见性；进程被强制终止可能留下半成品。尚未做 Android 实机验证。

> **2026-12-10 下载进度更新**：0.3.50-alpha 增加下载百分比、进度条、字节量和区间下载速度。子进程由父进程每秒采样暂存文件大小，写入端每秒最多 flush 一次；Android 由 sink 每秒报告并主动绘制。取消/关闭后屏蔽迟到进度，无新增常驻调度。未知总大小不估算百分比，校验前最多 99%。Android 仍为同步下载，网络等待期间不能即时处理取消。新增界面尚无实体设备验证。

> **2026-12-10 基线更新**：0.3.48-alpha 打包首页原生退出和重启、关书自动上传后跳过历史清理、上传耗时提示、云端同设备提示过滤和 WebDAV 相对时间修正。详见 [0.3.48 说明](docs/releases/v0.3.48-alpha.md)。

> **2026-12-08 基线更新**：0.3.46-alpha 修复 WebDAV 文件更新后仍显示旧下载标识，以及下载后仍显示其他版本的云端记录。刷新书库时比较云端文件大小及已记录的远端修改时间。旧绑定没有远端修改时间时仍可按已有信息核对。完整回归 23 组、2630 条断言通过。

> **2026-12-09 基线更新**：0.3.47-alpha 修复墨桥首页未响应 KOReader 原生 Exit/Restart 事件，导致首页窗口留在窗口栈中；增加首页生命周期回归。

> **2026-12-07 基线更新**：用户指定的 `releases/交付包/inkbridge.moon.koplugin-v0.3.44-alpha.zip` 已导入，当前在此基础上修复为 0.3.45-alpha。旧书库测试失败确认为完整文件名显示契约变化，已更新；下载超过书目声明大小现于超额块写盘前停止。补齐三个下载 spec 后 WSL 完整 23 组、2624 断言全过；真实 WSL KOReader 七项下载/取消/书库验证通过，用户原配置前后哈希相同。未做实体设备验证。详见 `research/download-0.3.45-validation-2026-12-07.md`；下方原有验证记录按历史解释。

KOReader 插件 InkBridge+(墨桥+)的开发文档。功能:通过 KOReader 自带的 WebDAV 云存储,
在不同设备之间手动同步当前阅读位置。

## 目录结构

公开的仓库里只有两项:

| 路径 | 说明 |
|---|---|
| `inkbridge.koplugin/` | **插件本体(唯一开发目录)**。改代码只改这里。 |
| `tests/` | 回归测试。用桩替换 KOReader 的界面/网络模块,**不需要设备**即可运行。 |

本地开发时还有几份**不随仓库发布**的参考资料(已在 `.gitignore` 中排除):

| 路径 | 说明 |
|---|---|
| `koreader-master/` | KOReader 上游源码快照,用于核对 API 契约 |
| `reference/koreader-base/` | koreader-base 的 C/C++ 源码(`cre.cpp`、`xtext.cpp`),xpointer 的真实语义在这里 |
| `reference/syncery-*/` | Syncery 插件源码,KOReader 云存储/WebDAV 接口的现成参考实现 |
| `releases/` | 历史版本 zip,仅作档案 |

## 如何验证

| 测试文件 | 覆盖内容 |
|---|---|
| `tests/moon_spec.lua` | `.po` 进度格式的解析与生成（spine 索引、章内字符偏移、百分比回退、嵌套 EPUB 块、越界与畸形输入） |
| `tests/moontxt_spec.lua` | TXT 严格解码、UTF-16 源索引、手机/平板分块显示坐标、短段确认回退、反向全文唯一与往返核对 |
| `tests/moonsync_spec.lua` | 静读天下互通：下载列表、条件写回（远端复读/强ETag/持久备份/回读校验）、兼容平台、手动选文件、目录换算与输入兜底、`peek_po` |
| `tests/webdav_spec.lua` | 云存储层：远端路径校验、只读下载、延后/重复调度、WebDAV 共享配置隔离、条件删除、跨书跳转身份守卫、历史筛选、目录及 `show_unsupported` 还原、**借 KOReader 云浏览器选目录（`pick_folder`）**、**跳转方式分级 `_plan_jump`**、错误码说明、全文搜索期间的输入防护 |
| `tests/main_spec.lua` | 云端文件名生成（格式、分段、UTF-8 截断、非法字符）、位置比较、上传后清理暂存文件、未联网时的提示流程、**下载临时路径为纯 ASCII**、**带完整身份和强 ETag 的云端历史保留策略**、WebDAV 目标变化隔离、**设备名探测与截断** |
| `tests/menu_spec.lua` | 墨桥页签原位下拉图标网格：原生页签与页脚、动作委托、动态配置、窄屏与 DPI、自高级子菜单返回 |
| `tests/rebuild_spec.lua` | EPUB 正文提取、实体与路径校验、章名误判防护、卷层级、脚本内容、章号章名合并、spine 顺序、打包回读、重名保护、取消清理、打开新副本、阶段进度与每秒节流 |
| `tests/state_spec.lua` | 文本锚点规范化（UTF-8 按字符计数、**xpointer 字符偏移**）、阅读位置采集、记录校验与向后兼容、紧凑载荷的结构与体积 |
| `tests/update_spec.lua` | 版本号比较与 release 页面解析 |
| `tests/update_install_spec.lua` | 更新包摘要、ZIP 路径拒绝、插件替换及回滚、旧 Moon+ 快照迁移与保留 |
| `tests/fileio_spec.lua` | 记录与进度快照共用的完整写入、POSIX/Windows 覆盖替换、恢复备份与失败清理 |
| `tests/download_file_spec.lua` | 整书只读 GET、书目大小流式上限、HTTP/传输/写入/关闭失败与最终大小核验 |
| `tests/library_download_spec.lua` | 下载编排、来源绑定、取消/超时/目标变化、同名另存、落盘前占用与符号链接拒绝 |
| `tests/download_worker_spec.lua` | 子进程启动、轮询、终止/回收、超时/目标变化和单次完成 |
| `tests/home_spec.lua` | 首页正文缓存上限、去重、书籍版本、正在阅读与独立历史分页、固定栏目与布局缓存、启动设置恢复、时钟生命周期和唯一锚点重放 |
| `tests/home_sync_spec.lua` | 首页手动只读补全与整书云端删除：三书限量、完整身份、强 ETag 条件删除、目标变化/异常守卫、大量历史逐条让出 UI、离线、超时、迟到回调和部分失败 |
| `tests/library_spec.lua` | 本地目录递归扫描、目录优先级、取消和文件过滤、WebDAV 递归书目扫描、服务器/账号/目录身份、原地目标变化保护、完整身份归组与单条云端删除守卫 |
| `tests/calendar_spec.lua` | 离线公历转农历、实际日期对照、闰月与非法日期 |
| `tests/home_preview_spec.lua` | 原书章节与正文选段、全书唯一锚点、标题取正文、跨文件续文、空章与重复拒绝、UTF8、分批处理、取消及身份变化 |
| `tests/book_files_spec.lua` | 本地文件改名与两种删除、保留保护、历史与缓存迁移、名称与文件身份检查、同名拒绝、失败不更新数据 |
| `tests/material_spec.lua` | 图标按钮原生按压契约、菜单分页引用、窄屏、动态选中与禁用状态、多级返回及说明 |
| `tests/book_metadata_spec.lua` | 本机元数据身份守卫、字段校验、落盘回读、四字段合并保存、保留非表单字段、预填与取消 |
| `tests/reading_skin_spec.lua` | 默认墨水屏、手动彩屏、配色校验与两时段保存、Appearance 夜间补偿矩阵、CSS及缓存刷新、冲突保护、自定义和恢复、原生增强委托 |

> 断言**条数刻意不写在这里**：每加一条测试它就会变，这张表曾经因此烂掉过一版
> （还留着早就不存在的文件与对不上的数字）。权威数字在 [`AGENTS.md`](AGENTS.md) 的
> 硬性要求第 1 条；跑一遍也能直接看到。

在仓库根目录执行(需要 LuaJIT —— 与 KOReader 运行时同款,LuaJIT 官网或包管理器都能装):

```bash
sh tests/run_all.sh            # 一次跑完全部测试；任何一份崩掉都会被判为失败
# 或者单跑:
luajit tests/moon_spec.lua
luajit tests/moontxt_spec.lua
luajit tests/moonsync_spec.lua
luajit tests/webdav_spec.lua
luajit tests/main_spec.lua
luajit tests/state_spec.lua
luajit tests/update_spec.lua
luajit tests/home_spec.lua
luajit tests/home_sync_spec.lua
```

Windows 上可 `winget install DEVCOM.LuaJIT`,装完在
`%LOCALAPPDATA%\Programs\LuaJIT\bin\luajit.exe`,用全路径调用即可。

已知环境限制:Windows 上 LuaJIT 通过 ANSI 代码页打开文件,含中文的**本地**路径会报
`Illegal byte sequence`,所以测试夹具刻意使用 ASCII 本地文件名(远端名仍含中文)。
设备端是 Linux/UTF-8,不受此限制。

## 版本控制

```bash
git log --oneline                              # 改动历史
git diff HEAD -- inkbridge.koplugin            # 未提交的改动
git diff v0.2.13-alpha -- inkbridge.koplugin   # 与迁移前的基线对比
```

> **往 GitHub 上发东西（push / tag / release）必须先得到用户明确指示，
> 而且要等他在这台机器之外的真机上测试通过。** 回归测试全绿只说明"没写错",
> 不说明"能用" —— 插件碰界面与云存储交互的地方,开发环境里跑不了真机。
> **也不要主动去问、去提醒"要不要发"** —— 用户想发时会自己讲。
> 详见 [`AGENTS.md`](AGENTS.md) 硬性要求第 6 条。

基线标签 `v0.2.13-alpha` 是「从旧工作目录迁移过来的原始状态」。

> 历史教训:迁移之前没有 git,只能用「复制目录 + 打 zip」记版本,导致同名内容的多份副本并存
> (例如 `work/inkbridge.koplugin` 与 `inkbridge.koplugin-v0.2.13-alpha/inkbridge.koplugin`
> 内容完全相同)。以后一律用 git 记录,不再复制目录、不再手动打 zip。

## 安装到设备

书库默认读取本地文件夹，顶部「本地 / WebDAV」切换来源。独立本地目录存于
`inkbridge_library_local_folder`，未配置时依次采用有效的 KOReader 主目录、当前文件管理器目录、
上次浏览目录；显式选择的目录失效时报告错误，不静默改扫其他目录。WebDAV 书目目录存于
`inkbridge_library_webdav_server`，同步记录仍使用 `inkbridge_webdav_server`，互不覆盖。
本地扫描每批最多处理 100 项，最多五层子目录和五万个条目，过滤隐藏项、同步记录与符号链接，
离开页面即取消。普通本地浏览不联网，云端记录在书籍详情中手动读取；记录按完整书籍身份核对。
切换服务器的临时客户端必须继承原插件接口，包括 `_download_staging_path` 和 `_staging_dir`。
`inkbridge_library_view` 保存文件夹／全部书籍视图、列表行高与排序，默认按文件夹浏览。
`.sdr` 是 KOReader 伴随目录，不显示在书库中。
`inkbridge_book_files.lua` 管理详情页的本地文件改名和删除；确认前生成文件身份与属性快照，
执行前重新检查，不处理符号链接和当前打开的文件。改名拒绝覆盖，保留扩展名，通过
`DocSettings.updateLocation`、ReadHistory、ReadCollection 更新相关数据，并迁移墨桥缓存。
`inkbridge_library_keep_files` 保存路径保留标记；标记保留时禁止删除。删除可保留伴随数据，
或按用户确认一并清理。文件变动后的索引更新若部分失败，会明确报告失败的项目。
原生文件管理器入口位于首页设置中。

### Material Ink 视觉层（0.3.28-alpha）

`inkbridge_material.lua` 提供插件专属的圆角卡片、组合图标按钮、图标菜单和原生输入/确认包装。
不修改全局控件原型。菜单使用 FocusManager 与 Button 绘制图标网格，窄屏两列，常规三列；
超过容量显式分页，保留同一弹窗对象，避免原回调关闭过期引用。菜单必须实现 onShow 重绘和返回事件。
窗口尺寸变化时关闭旧菜单，让底层页面按新尺寸重建，重新打开时绑定新的页面回调。
按钮的 `label_widget` 必须保持带 fgcolor 的文本叶节点，不能替换为 group，否则原生按压反馈会崩溃。
业务回归通过 `tests/material_business_stub.lua` 保留原有业务桩；视觉模块本身由 material_spec 和真实界面检查覆盖。
书籍行右侧的三点按钮独占 48 像素触控区，其余书籍行直接打开书籍；文件夹用图标及整行进入。
同步子菜单按动态表构建，保留 checked_func、enabled_func 和帮助文本，返回上一级图标菜单。

首页四个区域显示时钟日期农历、当前书与最近一次记录、两次较早记录、导航。当前 EPUB/TXT
的三个同步锚点若尚无选段缓存，`inkbridge_home_preview.lua` 分批只读扫描原书，验证书籍 ID、
读取前后文件指纹和全书唯一命中，再补入真实标题及最多 220 字正文。标题锚点取本章紧随的正文，
不跨入下一章。缓存保存 `preview_version/stamp/status`，不修改原 `text` 锚点，不上传章节或选段。
取消、解析失败、身份变化和迟到回调不得复活已删除记录。农历数据来自 solarlunar（ISC 声明随模块保留），
2026 年日期按香港天文台对照表核对。

把 `inkbridge.koplugin/` 整个目录放进 KOReader 的 `plugins/` 下,重启 KOReader,
在顶栏独立的「桥」页签里使用墨桥功能。

### 轻量阅读配色（0.3.35-alpha）

`inkbridge_reading_skin.lua` 裁剪改编自 Appearance 1.9.0 的正文 CSS 注入、独立夜间色补偿与两个刷新点；作者、源文件和许可见插件 `THIRD_PARTY_NOTICES.md`。UI 在 `inkbridge_reading_skin_ui.lua`，不引入 Appearance 运行依赖。

`inkbridge_color_device` 仅接受布尔 `true`，缺失或其他值默认墨水屏。高级设置手动控制，关闭隐藏彩色菜单并立即撤下 CSS；`inkbridge_reading_skin` 保存独立 day/night 两色，缺失时透传原样。颜色限六位 HEX，拒绝相同两色和 CSS 注入。恢复默认清除两个时段，不修改原书、原生字体设置或其他插件设置。

只有勾选彩屏且没有 Appearance 配色钩子时才安装包装，重复安装不叠加；运行期间同样检查接管条件。关闭后保留配色选择，但包装透传。原 `getCssText`、夜间事件和图像反色返回值保留。热切换清除调用缓存，派发原生 `ApplyStyleSheet`、`RedrawCurrentView`，由 KOReader 更新样式、页缓存和当前位置。若日夜只有一侧设置配色，切换另一侧也刷新以撤下旧色。默认墨水屏不安装这些包装。

原生增强入口从当前 `ReaderConfig.options` 中找 `font_gamma` 所在页签并打开原面板，对比度索引、字重、保存与长按设为默认均由 KOReader 管理。固定版式不接管，脚注弹窗与全局 UI 不改色。验证范围见本版本研究报告。

0.3.36 修正冷启动夜间补偿：`ReaderTypeset:onReadSettings` 先读取 CSS，随后才设置实例的 `_nightmode_images`。实例未初始化时，使用书籍 `configurable.nightmode_images`，避免把 CreDocument 原型的默认 `true` 当作实际状态；初始化后仍以实例实际状态为准。未接管配色时，`getCssText` 原样返回原生结果，包括 `nil`。

### 安卓夜间圆角兼容（0.3.34-alpha）

Android 的 Blitbuffer C 绘制忽略 `inverse` 标记，在 framebuffer 输出时统一反色；RGB 圆角因缺少对应 C 实现而退回 Lua 逐像素绘制，该路径使用 `inverse`，会与矩形中间部分产生相反颜色。灰度日间和桌面绘制路径不受同样机制影响。

`inkbridge_material.lua` 仅包装墨桥自身卡片、按钮和弹窗实例的 `paintTo`。Android、反色标记开启且 C 绘制启用时，在同步绘制期间临时清除标记，完成或异常后恢复；嵌套绘制只切换一次，重复包装不叠加。纯 Lua 绘制和其他设备直接使用原路径，不修改全局控件原型、配色或设置。

完整回归及真实 KOReader 组件在 Android 绘制路径下的隔离复现见 [圆角修复验证](research/android-rounded-validation-2026-11-25.md)。这是 WSL 真实运行时加 Android 绘制路径模拟，尚无安卓设备回测结果。

### 阅读中的进度选择（0.3.33-alpha）

`WebDAV.choose_history` 使用 `Material.recordList` 的无图标纵向卡片，展示章节、时间／设备和两行原文选段。先显示列表，再分次只读获取最近三条记录；完整 book_id 相符才通过原跳转规划核验本机目标，从目录读取真实章节，从核验过的原文位置延展至最多 100 字。无法核验时保留记录自带短锚点，章节明确提示无法核验。静读天下附加项通过已有字符坐标还原与唯一正文核验生成预览，选择仍走原导入确认。

记录列表翻页／刷新保留同一弹窗对象；关闭、旋转和切书使迟到预览失效。预览不上传、不删除、不跳转，用户选中后仍重新下载并核验记录，再显示差异确认。验证见 [进度列表验证](research/history-list-validation-2026-11-24.md)。

### 在线更新异常处理（0.3.32-alpha）

下载地址校验先构造完整前缀，再取长度；原来的 `#"https://github.com/" .. REPO .. ...` 只对第一段取长度，拼接后传入 `string.sub` 导致下载前必然抛异常。下载文件由请求外层统一关闭，sink 不再关闭文件，避免 HTTP 错误或连接中断后二次关闭。确认安装的 UI 回调用 `pcall` 将模块加载、解压等异常转成失败提示。旧版更新器本身有缺陷，首次修复需手动覆盖插件目录。

### 同步前差异预览与阅读记录（0.3.31-alpha）

当前工作树增加手动下载的同步前差异预览：选择不同的墨桥远端记录后，同时显示本机与远端位置、章节、正文锚点和跳转预估，可选择跳转、上传本机或取消。远端章节仅从已核验的本机目标位置读取，不上传展示字段。WSL 双实例验证、窄屏修正及取消/只读审计见 [验证记录](research/sync-preview-validation-2026-11-23.md)。

顶栏自有PNG换为统一线宽的双向箭头和调节滑杆，保留原图标ID及安装时逐字节更新机制。
生成源位于本地墨桥-samples/build_menu_icons.py，不依赖字体或外部图像库。
书库详情移除独立的阅读历史、管理同步记录入口，统一为阅读记录。Material.recordList采用模态分页卡片，
直接显示时间、来源、章节和两行摘录；原生textviewer详情也通过Material包装保持模态。
先关闭书籍菜单再打开列表，先关闭列表再打开详情；关闭详情返回列表，列表返回书籍菜单。
本机/云端删除仍分别委托原来的逐条守卫，成功后仅移除原条目并刷新列表，拒绝或取消均保留条目。
最近阅读时间来自原生readhistory；章节/摘要仅来自原记录，缺失不猜测。
文件名编辑移入EPUB元信息表单的次级按钮，继续委托Files.rename，随后按新路径重建会话，保留四项草稿。
文件名操作立即生效；元信息仍需保存。非EPUB的改名入口保留，元信息仍只写本机伴随数据。

### 桥与墨、元信息表单（0.3.29-alpha）

`main.lua` 在阅读器和文件管理器中把「桥、墨」提升为前两个平级页签，保留其他页签相对顺序。
桥只保留同步入口；墨提供重构、目录、搜索、快速跳转和首页，后三个阅读动作委托当前阅读器的 toc、search、gotopage 模块。
菜单图标底色为48dp圆形，图形24dp，文字位于圆形下方并留8dp；Material菜单圆形为40dp。
旧版Button不转发alpha参数，须释放首次图标缓存后在图标叶节点显式设置alpha，避免灰色圆形内出现白色方块。
从模态图标菜单打开的输入、确认与通知也使用模态层级，避免被菜单覆盖。
按钮实例通过quietButton关闭_doFeedbackHighlight/_undoFeedbackHighlight，不修改全局flash_ui设置或Button类。
普通页面按钮48dp，底部按钮88dp、导航区域96dp；首页和书库共用同一基线，分页区位于导航上方。
卡片内宽同时扣除padding和border；空记录文本不得使用页面全宽，以免白色背景盖住边框。

`inkbridge_book_metadata.lua` 使用KOReader本机自定义元数据机制。编辑入口为MultiInputDialog四字段表单：
书名(title)、作者(authors)、分类(keywords)、系列(series)，一次校验并合并写入原生custom_metadata.lua。
写入前检查原书身份、大小及时间戳，不处理当前打开的书；保存后回读并广播原生元数据刷新事件。
保留doc_props原始备份及其他custom_props字段，不重打包EPUB、不改文件名、不更换book_id。
表单尺寸变化时关闭旧键盘与表单，在nextTick按新屏幕尺寸重建并保留未保存字段。

首次使用先配云同步:**高级选项 → 存储选项 → 墨桥同步目录**
(只配了一台服务器时会直接进目录浏览)——**必须长按**「Long-press here to choose current folder」
那一项才能选中目录(KOReader 的标准交互)。

> 压缩包的文件名是 `inkbridge.moon.koplugin-v*-alpha.zip`,但**包内目录名永远是
> `inkbridge.koplugin/`** —— KOReader 靠目录名认插件,改它会让老用户升级时多出一个旧插件。

## 已修复(相对 v0.2.13-alpha,待真机验证)

1. **下载功能此前必然报错。** `inkbridge_webdav.lua` 的远端路径校验写作
   `remote_path:find("[\\\r\n\0]", 1)`,而 Lua 的模式扫描器在字符类里遇到 NUL 字节会
   认为模式结束,该模式**非法**,`string.find` 直接抛 `malformed pattern (missing ']')`。
   它位于 `download()` 开头且无 pcall 保护,所以任何一次下载都会抛错。
   → 改为不依赖模式语义的逐字节校验 `is_safe_remote_path()`(拒绝反斜杠、控制字符、`..`、`://`)。
2. **历史记录列表永远为空。** `list_history` 用 `(txt|json)$` 表达「扩展名是 txt 或 json」,
   但 **Lua 模式没有 `|` 运算符**,它是字面量字符,该模式实际要求文件名以 `txt|json` 结尾,
   永远无法命中——于是下载流程永远找不到任何历史记录。
   → 改为 `is_inkbridge_record()`:先取出扩展名逐个比较,再用字面量比较主干。
3. 上传成功后不删除本地暂存文件,导致设备设置目录无限增长。
   → 上传回调里无论成败都 `os.remove`(必须放在回调内,provider 此时才读完该文件)。
4. 未联网时完全无反馈:provider 的 `run()` 内部是 `NetworkMgr:willRerunWhenConnected()`,
   未联网时直接返回且不执行回调,用户点了菜单既无成功也无失败提示。
   → 新增 `_with_network()`,先用 `NetworkMgr:promptWifiOn()` 征询并等待连接,失败则明确提示。
5. `provider.base` 此前直接引用插件保存的设置表;上游 KOReader 用的是
   `util.tableDeepCopy(server)`。provider 可能往 `base` 写字段(如 Dropbox 的 `access_token`),
   直接引用会把这类写入回落到 `settings.reader.lua`。
   → 统一改用副本(`provider_base()`),上传兼容路径用完还恢复原对象。
6. 文档口径更正:账号密码确实会明文保存在 `settings.reader.lua`(README 原文声称不会);
   文件名示例里多了个 `+`;「秒级时间戳可避免重名」的说法不成立(同秒仍会重名覆盖)。
7. **跨设备定位不准(0.2.15)。** 实测:在 8922 页的设备上于第 2222 页上传,到 8689 页的设备
   落到第 2164 页——正好等于 `floor(percent × 本机总页数) + 1`,说明走的是页数比例换算。
   根因有两层:
   - 记录里的 `percent` 来自 `ReaderFooter:getBookProgress()` = `pageno / pages`,
     它是「页序占本机总页数的比例」,**天然依赖排版**,不可能跨设备精确;
   - `confirm_jump` 只在 `ui.rolling and isXPointerInDocument(...)` 成立时才用 xpointer,
     该校验失败就直接掉进页数比例分支,xpointer 等于被忽略。
   → 记录新增两个与排版无关的锚点:`pos_percent`(内容高度比例)与 `text_anchor`(正文片段);
     跳转改为分级 `_plan_jump()`:xpointer → 文本锚点全文搜索(用 pos_percent 消歧)→ 页数比例。
     同时把使用的方式显示在确认框里,便于诊断。字段是可选新增,schema_version 仍为 1,
     旧记录自动降级。
   → 另注:无效 xpointer **不能**直接交给 crengine,`gotoXPointer` 在 `createXPointer` 失败时
     `SetPos(0)` 会跳到书首;而 `getPageFromXPointer` 失败时静默返回 1,也不能当判据。
     所以有效性预检必须保留(`isXPointerInDocument` = `!createXPointer().isNull()`)。

8. **记录体积过大(0.2.16)。** 实测一份记录 541 字节,而 Moon+ Reader 的 `.po` 只有 28 字节。
   拆账后发现一大半是可省的:
   - `book_file`(上传方本机绝对路径,如 `/storage/emulated/0/Books/…`)约 85 字节 ——
     接收方只用 `book_id` 认书,这个字段**任何地方都没有被读取**;
   - `book_name` 约 52 字节 —— 云端文件名本身就带书名,载荷里再存一遍是重复;
   - 百分比 17 位有效数字,保留 5 位即可;
   - 长字段名换两字母短名。
   → 新增紧凑载荷层(`State.to_payload` / `State.from_payload`),`encode` 写短名,
     `decode` **同时接受新旧两种字段名**(云上已有的旧记录仍可下载)。
     实测 541 → **270 字节**。测试里加了体积上限断言(≤300 字节)防止回涨。
   → 注:Moon+ 能到 28 字节是因为文件名固定、载荷无需带书籍身份、只存自己的字符偏移;
     墨桥的 xpointer 本身就 46 字节,且保留追加式历史,不可能压到那个量级。
9. 文本锚点长度 32 → 20 字(多个命中还会用 `pos_percent` 消歧,20 字已足够唯一)。
10. **云端文件名整理(0.2.17)。** 原名 `死人经…-0612日58分36秒-c7t8147.d31f852b.InkBridge.txt`,
    85 字节。两个问题:
    - 时间格式 `%d%H日%M分%S秒` 是「日+时+分+秒」,**不含月份** —— 9 月 6 日与 10 月 6 日
      会生成一模一样的名字;而且「日/分/秒」三个汉字多占 9 字节。
    - 设备名后又拼了「设备 ID 尾四位」(如 `c7t8147`),但**没有任何代码读它**,
      设备名本身已经在前面了。
    → 新格式 `<书名>-MMDD-HHMMSS-<设备名>.<短哈希>.InkBridge.txt`(75 字节),
      时间可读、可按字典序排序、纯 ASCII;去掉设备 ID 尾四位;书名/设备名分别限 40/16 字符。
      短哈希与 `.InkBridge.txt` 后缀保持不变 —— 前者是跨设备认书的依据,后者是 KOReader
      WebDAV 列表的显示条件,都不能动。旧文件名的记录仍能被 `is_inkbridge_record` 匹配
      (它只看 `.<短哈希>.InkBridge.<扩展名>`),所以云上已有的记录无需改名。
11. **文件名截断按字节的 bug。** `safe_filename_component` 原来用 `value:sub(1, n)` 截断,
    对中文是按字节切 —— 会把一个汉字劈成半个,生成非法 UTF-8 文件名。
    → 改用 `State._utf8_sub` 按字符截断。
12. **用户可见文案统一为中文,内部错误码不再外泄(0.2.18)。** 原先
    `inkbridge_webdav.lua` 的 toast 全是英文、`main.lua` 是「中文外壳包英文内核」
    (`InkBridge: 下载失败：remote_record_invalid_json`)。
    → 新增 `WebDAV.describe_error()`:回调里仍返回稳定的英文错误码(测试依赖它们),
      只在显示时翻译;HTTP 状态码单独摘出来并附常见原因(401 认证、403 权限、404 不存在、
      409 路径冲突、507 空间不足…)。未知错误**原样返回**,不吞排查线索。
    → 删除空壳 `inkbridge_i18n.lua`(只有 `_meta.lua` 在用,`translate` 就是原样返回)。
      以后真要国际化,正统做法是 `require("gettext")` + 英文源串,可直接复用
      KOReader 自带的几十种语言翻译;现在文案是中文硬编码。
13. **一批小清理(0.2.18)。**
    - `_download_staging_path()` 不再用远端(中文)文件名当本地临时名,改为固定的
      ASCII 名 `download.tmp` —— 避免 Windows 上 ANSI 代码页打不开中文路径;
    - 删除死代码 `_staged_path()`;
    - 删除 `pick_server()` 里不可达的 `apps/cloudstorage/syncservice` 兜底
      (现行 KOReader 的云存储已迁到 `plugins/cloudstorage.koplugin`),改为给出
      可执行的提示;
    - `findAllText` 全文搜索前后用 `Device:setIgnoreInput()` 吞掉输入(照
      readersearch.lua 的做法),异常路径也保证恢复;
    - `_sync` 下载分支的内层回调把外层的 `ok` 遮蔽了,改名为 `download_ok` 并重排了缩进。

14. **首行文字成为权威锚点，落点差几行如实报告(0.3.6)。** 用户要求「在不同设备上第一行
    内容要一样」。查证后确认：分页模式在**绘制**层面就是一整页一整页画的
    (`ReaderView:drawPageView` → `CreDocument:drawCurrentViewByPage` → `gotoPage(page)`,
    `readerview.lua:487`、`credocument.lua:850`)，只有滚动模式才按 y 定位
    (`drawCurrentViewByPos`, `readerview.lua:496`)；`_gotoXPointer` 在 page 模式也一律
    换算成页首(`readerrolling.lua:1203`)。**所以分页模式下屏幕顶端物理上只可能是
    「本机某一页的第一行」，定位再准也控制不了它显示在屏幕第几行。**
    → 用户选择保持翻页模式，插件据此改为：
    - 用记录里的 `text_anchor`（就是**远端屏幕第一行的正文**）逐字核对 xpointer：
      第三方分支的 crengine（如汉王 C7T）会「解析成功却指到别处」，核对不过就改用全文搜索，
      并在确认框里写明「远端 xpointer 在本机指到别处，已忽略」；
    - 落点取「包含远端那一行的那一页」（**宁可重读，不可漏读**），并把
      「远端那一行在本页第几行」算出来（`WebDAV._landing_info`：优先读取 KOReader 实际渲染的行框，
      避免段落间距被算成正文行；较旧构建缺少行框 API 时才按页首 y 与目标 y 的行高估算），
      在确认框与自动跳转提示里如实写出，不假装对齐；
    - 算不出行号时（缺接口/缺字体设置）就报 nil，不编数字，也不声称「对齐」或「不对齐」。
    → 测试从 199 条加到 256 条（`tests/webdav_spec.lua` 第 5b 节），全库 888 条。

15. **2026-10-08 按用户三个优先级自查，修掉四个 bug（0.3.6）。**
    - **`list_folder` 的 `show_unsupported` 还原时机错**（静读天下目录/时间戳共用这条路）：
      未联网时 provider 的 `run()` 会把回调推迟到联网之后
      （`NetworkMgr:willRerunWhenConnected` 返回 true 就立即返回），原来的代码在 `run`
      返回后立刻还原开关 —— 推迟执行时 listFolder 真正跑起来，`.po` 又被按扩展名过滤掉，
      表现为「目录里没有 .po 文件」。→ 还原移进 `finish`（回调真正执行后），并留档
      「用户取消联网提示 → 开关残留 true」的取舍（只影响 KOReader 自己的文件浏览，
      内存态、不写设置）。测试补了推迟执行用例。
    - **滚动模式下误报「首行对不齐」**：滚动模式 `GotoXPointer` 走 `_gotoPos` 把目标行
      放到视野顶部，首行天然对齐；落点核算（`_landing_info`）却会按「落点页第几行」
      算出 >1 并误报。→ `_plan_jump` 在 `ui.view.view_mode == "scroll"` 时跳过核算。
    - **静读天下导入的多命中消歧会选错章**：`.po` 的 `:%`（静读天下显示的整书百分比）
      与 `_plan_jump` 的比例消歧（`pos_percent × doc_height`，像素域）是两把尺；
      20 字锚点重复命中且比例又偏时可能跳到**别的章**。→ `import_from_moon` 传
      `fragment = star + 1`（star 0 基 = DocFragment 序号 − 1，项目已真机验证），
      搜索命中先只在**本章内**做比例消歧，章内没有命中再退回全体（不制造新失败）。
    - **自动跳转提示漏报**：`first_line_same == false` 但算不出行号（缺字体设置）时，
      自动跳转的提示会静默退回「已跳转到云端位置」。→ 补一句「首行对不齐」。
    → 测试 865 → 888（moonsync 258 → 265：新增「import_from_moon 交给 confirm_jump
      的记录」；webdav 240 → 256：滚动模式跳过核算、章内优先、推迟执行、漏报文案）。

16. **静读天下导入改用整书 Unicode 字符坐标（0.3.7-alpha）。**
    - `.po` 的 `*N#offset` 先按原 EPUB spine 顺序累计此前可读正文字符，再转为整书字符坐标；
      封面等非 HTML spine 项保留索引槽位但不增加字符数。`*N` 不再映射成本机 `DocFragment`。
    - 用换算坐标提取较长正文锚点，KOReader 全文搜索必须恰好命中一次才允许跳转；零命中、重复命中、
      搜索失败、越界或全书字符比例与 `.po` 相差超过 3 个百分点都会停止，不以页数百分比猜位置。
      `:%` 只作粗校验和显示，不参与命中挑选。
    - 《死人经》与《绍宋》的本地 `.po`/EPUB 样本可按同一套去空白 Unicode 字符规则解码；
      目前测试覆盖合成 spine（含非 HTML 项）及唯一命中/拒绝分支，新导入路径仍待设备实测。
    → 测试 888 → 923（moonsync 265 → 286；webdav 256 → 270）。

17. **2026-11-17 修正 Moon+ 阅读单元映射（0.3.8-alpha）。** 最初回收运行时的固定首封面偏移后，《死人经》两处实际跳转均落到下一章，证明该规则不成立。根据本机 Moon+ 10.7 安装包的阅读单元构建逻辑与双书真实记录，改为解析 NCX / EPUB3 toc 导航：前置漏项合成一个单元，中间及末尾漏项并入前单元。导入按单元范围解码，写回和方向比较使用相同映射及合并文件前缀字数；旧固定偏移缓存强制失效。暂不猜测同文件锚点拆章、倒序/重复或 spine 外导航、单目录条目的自动拆章。完整回归 984 条全绿；实际跳转与验证范围见 `research/siren-cross-validation-2026-11-17.md`。版本保持 0.3.8-alpha，尚未生成新包。

18. **TXT 独立坐标路径（0.3.9-alpha，2026-11-17）。** TXT 不再走 EPUB 归档；支持 UTF-8（有/无 BOM）、带 BOM UTF-16LE/BE、GB18030。GB18030 映射由 `tests/generate_gb18030.py` 生成纯 Lua 表，设备端无 Python/iconv 依赖。Moon+ TXT 的 `#` 是原文 UTF-16 块起点加处理后的显示块内偏移，而非原文字节数或直接累加字符数。手机块长 4096、平板 8192；CRLF 归一与段落缩进影响块内位置，四种配置必须显式选择，未配拒绝同步。双换行检测的 2000/500 阈值同样按 UTF-16 单元计数；块边界劈开代理对时安全拒绝。
    - 读取仍要求 KOReader 全文唯一命中；不足 8 字的独立短段仅提供“退到紧邻前段”的再次确认，不取下一段，不冒充精确定位。前段也短、重复或缺失则拒绝。
    - TXT 写回要求同书真实旧 `.po`、源文唯一核对、坐标往返一致、目标路径不变、写前重新 GET 未变化、备份成功与 PUT 后回读一致。不在 Moon+ 从未同步过的 TXT 上创建猜测记录。
    - 修复没有墨桥历史时手动下载提前返回、漏掉 Moon+ 的入口；删除设置同时清理 TXT profile。
    - 完整回归 1190 条全绿。三本新增 TXT 已实际跳转核对；《蛊真人》原 36.70% 通过，原 73.40% 经明确短段确认后退至前段。真实上传、备份、单目标修改与回读通过，**Moon+ 应用写回位置未确认，不算双向端到端通过**。细节见 `research/txt-0.3.9-validation-2026-11-17.md`。

19. **反向实测修复 Moon+ 忽略自身来源（0.3.9-alpha，同日补测）。** `.po` 首字段经 Moon+ 10.7 `Sync.notifyNewCloudPosition` 证实为 `deviceRandomID`，自动读取会忽略与自身相同的来源；此前“账号常量必须照抄”的解释错误。本机写回改用持久化独立数字标识（`inkbridge_moon_writer_ref`），EPUB/TXT 共用；旧样本缓存只作兼容守卫，不能再作上传来源。修复后《蛊真人》TXT 从 Moon+ 73.41% 实际确认跳到 KOReader 上传的 36.71%，首段一致；《死人经》EPUB 从章内 2/13 跳到 10/13，目标文字在当前页。备份与写前内容逐字节一致，两本外其他 `.po` 未变，测试后恢复全部八份原云端记录。完整回归 **1200 条通过、0 失败**；详见 `research/reverse-moon-0.3.9-validation-2026-11-17.md`。本条补充并取代上一条的“Moon+ 采用尚未确认”状态，不删除此前失败历史。

20. **不同分辨率双 KOReader 双向同步实测（2026-11-20）。** 《绍宋》相同 EPUB 分别在 454×721 / 20 号字 / 95% 行距与 800×1024 / 32 号字 / 140% 行距下排出 5,663 与 16,803 页。A→B 与 B→A 手动下载均落在相同 xpointer 和正文锚点；落点页的锚点分别在第 8 与第 15 行。实测同时发现原字号公式把段落间距计入行号，已改为读取 KOReader 实际渲染文字框并按垂直重叠合并同一行，临时切页后恢复原页；两个真实确认框与正文截图逐行吻合。测试 WebDAV 原有 15 个文件哈希全部未变，仅增加两条测试记录。完整数据、截图及云端审计见 `research/dual-koreader-validation-2026-11-20.md`；回归 **1354 条通过、0 失败**。

## 已知精度上限:分页模式是「页级」定位(特性,非 bug —— 记录在案,暂不修)

**现象**(实机,2026-10-06):两台设备同步后,**章节开头能完全对齐,章节中间会差几行**。
用户实测判定「非常接近,不影响接续阅读」,暂不处理。

**实测数据**(两份记录 × EPUB 原文交叉核对):

| | c7t(汉王) | kpw6(Kindle) |
|---|---|---|
| xpointer | `DocFragment[287] p[22] text().71` | `DocFragment[287] p[23] text().23` |
| 按该偏移到原文取字 | `龙王给出个说法，如果真有冒充者，请龙王指…` | `者，挺着硕大的肚子说：“有人对我说，我家…` |
| 与记录里的 `ta` 字段 | 逐字一致 | 逐字一致 |

- 两处相隔 **47 个字符 ≈ 两行**;
- `DocFragment[287]` ≡ `Text/chapter1_35.xhtml` ≡ 第二百八十二章「伏击」(spine 顺序与 ncx 目录双向确认);
- 两份记录都**忠实反映了各自设备屏幕顶端的位置**,所以差异不是采集错误。

**机制**(源码依据,`readerrolling.lua:1203`):

```lua
function ReaderRolling:_gotoXPointer(xpointer)
    if self.view.view_mode == "page" then
        self:_gotoPage(self.ui.document:getPageFromXPointer(xpointer))  -- 换算成页码
    else
        self:_gotoPos(self.ui.document:getPosFromXPointer(xpointer))    -- 精确纵向位置
    end
end
```

分页模式下,xpointer 被**换算成「包含该位置的页码」再跳到该页开头** —— 屏幕顶端是那一页的
首字,而不是记录的那个字。误差 = 记录位置在其页内的纵向偏移(通常几行,上限一页)。

**这正好解释「分型」**:章节开头本身就是页首,所以「跳到该页开头」== 记录位置 → 分毫不差;
章中是页内某处 → 只能落到页首 → 差几行。

**不是本插件独有的问题**:KOReader 自己的进度同步(kosync)用的是同一个 `GotoXPointer`,
页级粒度完全相同。分页模式下「页」是 crengine 的渲染单位,页内纵向位置无法单独指定。
**滚动模式例外**:那条分支走 `_gotoPos(getPosFromXPointer(xp))`,是逐字精确的。

**已排除的猜测**:曾怀疑 `self.xpointer` 在普通翻页时不刷新(`onPageUpdate` 只更新
`current_page`)。但点击/滑动翻页走的是 `onGotoViewRel`,`readerrolling.lua:947` 会重新
`getXPointer()`,且实测记录与屏幕首行逐字一致 —— 该猜测不成立。

**待做的判定实验**(三步,尚未执行):
1. A 停在章中某处并上传;
2. B 下载并跳转,**跳完不要移动**,记下屏幕首行;
3. B 直接上传,比较两份记录 —— 若 B 的位置比 A **早**(≤ 一页),且 A 的位置落在 B 同页靠下处,
   则「页首吸附」实锤。

**可能的应对方向**(均未实施):
1. 文档写明(已写入插件 README 的「当前限制」);
2. 重度用户切到滚动模式可获逐字精度(需改变阅读习惯);
3. 插件侧补偿:**精确对齐无路可走** —— 分页模式下连绘制都是整页的(见「已修复」第 14 条),
   0.3.6 起改为**如实报告**：落点取「包含远端那一行的那一页」,并把远端那一行在本页第几行
   写进确认框/提示,不再让用户以为「首行应该一样」。

> **跨阅读器(静读天下)的同类问题**另记在
> [`research/moonplus-po-format.md` §8](research/moonplus-po-format.md)：
> 除了"页级取整"，还有一条更隐蔽的 —— 写回对方进度时若写"本页页首"，
> 因为对方回写的是**它自己的屏首**（比我们写的早几十字），来回一趟会后退一页（**实测已确认**）。
> 该节同时论证了**为什么不该**把它"修"成写页尾（那会漏读一整页未读内容），
> 以及"不重读"与"不漏读"在两端排版不同时为何无法兼得。

## 仍未处理

1. **一个未闭环的疑问**:最初的实机现象是「在 8922 页的设备上于第 2222 页上传,在 8689 页的
   设备上落到第 2164 页」,而 2164 恰好等于 `floor(percent × 总页数) + 1`,说明当时走的是
   百分比分支;但后来实测跳转确认框显示的是「xpointer 内容锚点(精确)」,即 xpointer 是可解析的。
   两种可能:(a) 当时那条记录的 xpointer 在接收端确实解析失败(汉王 C7T 是第三方分支,
   crengine 的 DocFragment 切分可能与官方版不同);(b) xpointer 一直可用,2164 本来就是
   「那段文字在该设备上的页码」,只是页码数字不同。
   **下次双设备同步时请顺手记录两台分别停在第几页**,即可判定,然后更新本节。
   > 0.3.6 起多了一条判据：xpointer「解析成功但指到别处」时，确认框会写明
   > 「远端 xpointer 在本机指到别处，已忽略」——**看到这句话就是 (a)**。
2. 文本锚点的字符偏移是按 crengine 的字符口径解析的(与 `_utf8_*` 一致)。若某个 KOReader
   分支的 `text().N` 用的是别的口径,锚点会退化为「段落开头」水平 —— 需要真机走一次降级
   路径才能确认(目前只在单元测试里覆盖)。
3. ~~云端历史文件只增不减,没有自动清理~~ —— **已解决**:0.3.0 起每台设备每本书只留最近
   3 条(`InkBridge.HISTORY_KEEP` + `_prune_history`,上传成功后清理)；联网关书会自动追加墨桥记录，离线不自动开网。
   还没在真机上确认的是**收敛是否稳定**(坚果云里每台设备的记录数稳定在 ≤3×设备数),
   以及历史遗留的 `-KOReader.` 旧桶会被当成"另一台设备"各自留 3 条(不会误删,但占位)。
4. 真机矩阵仍不完整:目前在 Android 与 Kindle 上验证过完整流程,汉王 C7T 只作为上传端
   参与过,尚未做「同一台设备之间」与更多 KOReader 版本的交叉验证。
5. **分页模式的页级精度**(见上一节):用户判定不影响阅读,记录在案,暂不修。
6. **兼容平台的第三家(Readest)已判定不做**,不是在等样本:它的 WebDAV 通道只认 EPUB CFI、
   不解析 KOReader 的 xpointer,位置传不过去,还可能按时间戳把对方拖回前面。
   插件里因此有了第三种状态 `unsupported`(菜单写「不建议接」并指路官方 KOReader 通道)。
   完整破译与逐条源码证据:[`research/readest-webdav-format.md`](research/readest-webdav-format.md)。
   开源阅读(Legado)仍然只差**一份真机进度文件样本**。
