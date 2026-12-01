# 0.3.38 外部审查复核与 0.3.39 修复验证

日期：2026-12-01。原基线提交 `1293951055f6ee3a4abc6a0215f4953126e969b7`，本轮不改动既有配色报告、WSL 证据和六份 HANDOFF。

## 审查对象与复现

用户指定桌面 ZIP 在本机给定路径不可见；仓库本地 `releases/inkbridge.moon.koplugin-v0.3.38-alpha.zip` 的 SHA-256 经独立读取，为 `00cc118e08aef455e630b23c792896de73ff973af8bf4d7bab08c6349eff7a01`，与外部报告提供的对象摘要一致。

用户提供 `D:/WORKTREE/review_checks.lua`。先阅读全部 154 行，确认网络/UI 都使用桩，更新安装器使用内存文件树；之后在 WSL Nvidia_SDKM_Ubuntu_22.04_JetPack_6.2.3、原仓库根执行 `luajit /mnt/d/WORKTREE/review_checks.lua`。输出如下：

```text
REPRODUCED: EPUB GET failure still permits PUT without backup
REPRODUCED: div-wrapped paragraphs disappear from EPUB write coordinates
REPRODUCED: automatic remote check never initializes seen baseline
REPRODUCED: successful update deletes existing Moon backup files
REPRODUCED: same folder on different servers skips configured sync server
All 5 isolated reproductions confirmed.
```

该脚本用断言证明旧缺陷存在，保留原文件，不把修复后原断言失败误称为测试失败；修复后的期望转为仓库现有五组 spec 中的回归。

| 发现 | 源码原因 | 修复与验证 |
|---|---|---|
| EPUB GET 失败仍可覆盖 | `build_push_job` 直接使用旧样本，未区分 404 与失败 | 非 404 失败或无效正文中止；写前复读、强 ETag 条件覆盖；仅明确 404 条件创建 |
| 在线更新删除 `.po` 快照 | 快照位于整个被替换清理的插件目录内 | 新快照用 KOReader 设置目录；旧快照迁出插件，迁移/替换失败回滚；恢复失败仍留存数据 |
| 自动远端检查不建立基线 | `select_updates` 跳过未知来源，调用处从未初始化 | 首次设备服务器时间入库且不提示；后续新时间提示；忽略后同时间不重复提示 |
| 嵌套 div 吞掉段落 | 首个同名关闭标签结束扫描，整个容器被当成单块 | 栈式分块保留 p、标题、直接文本及顺序；过滤脚本/样式/注释；更新两种统计缓存版本 |
| 同目录跨服务器跳过同步 | 只比较 `url` | 比较服务器类型、地址、账号、密码、目录；四种差异均实际扫描两次，同目标仅一次 |

## 最终回归

WSL LuaJIT 完整 `sh tests/run_all.sh`：**20 组、2471 条断言、0 失败**；相对 0.3.38 的 2386 条增加 85 条。

| spec | 通过 |
|---|---:|
| moon | 178 |
| moontxt | 149 |
| moonsync | 461 |
| update | 59 |
| update_install | 66 |
| fileio | 51 |
| webdav | 463 |
| main | 219 |
| menu | 33 |
| rebuild | 125 |
| state | 84 |
| home | 195 |
| home_sync | 52 |
| library | 53 |
| calendar | 23 |
| home_preview | 19 |
| book_files | 31 |
| material | 61 |
| book_metadata | 50 |
| reading_skin | 99 |

条件写回覆盖服务器拒绝 403/412/500、请求抛错、错误回读状态、远端变化、无/弱 ETag、目标 URL 与文件名拒绝及备份失败不 PUT。持久备份目录使用真实 KOReader `util.makePath` 的接口契约；旧实现的 `ffi/util.makePath` 在当前运行库不存在，已一并修正，测试覆盖递归创建与失败。

## 本地包与边界

- 版本 `0.3.39-alpha`，通过相邻 `墨桥-samples/build_release.py` 生成并执行 `--check`。
- ZIP：`releases/inkbridge.moon.koplugin-v0.3.39-alpha.zip`，245810 字节。
- SHA-256：`1b72d140ed3d3b25ad2b52d138a2922e0c77c9e1807103d20e18d351ea49714c`；MD5：`e4031512d31df794bab0fd63bdde050b`。
- ZIP 的 32 项（31 文件与插件目录项）、精确文件集合、逐文件字节/摘要、manifest、sidecar、CRC 与 Lua 纯 LF 均通过。
- 未访问用户云端、未操作用户设备；本轮没有真实 KOReader 设备或 WebDAV 服务端端到端验证。缺少强 ETag 的服务会拒绝覆盖，这是新增的明确兼容边界。
- 首次由 0.3.38 及以前升级时仍由旧安装器运行，不能倒推认为已经具备新迁移逻辑。安装前须将旧插件内 `moon_backup/` 复制到插件目录外；新版开始持久保存快照，后续更新才由新版安装器保护旧式快照。
