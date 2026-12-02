# 0.3.41-alpha：首页预览 Kindle 性能小优化

## 优化

本版只做一处模块的两处性能改动，不改功能、不改判定语义，目标设备是 Kindle 低算力 e-ink。改动均在 `inkbridge.koplugin/inkbridge_home_preview.lua`：

- **正文原偏移 `original_offset`**：原来逐字符 `text:sub(i, i):match("%s")` 判断空白，每个字节都要建临时字符串并启动 Lua 模式引擎。改为 `text:byte(i)` + 直接判字节，覆盖 Lua `%s` 的六种空白（空格、制表、换行、垂直制表、换页、回车），与 `compact` 的 `%s+` 同口径。
- **唯一锚点 `analyzer:feed`**：`match.count` 只用于区分 0 / 1 / ≥2，达到 2 即已判定 ambiguous。原来即使已判 2 仍会把整段文本继续扫完；现在 `while match.count < 2` 命中两次即停，已判为多个匹配的锚点在后续批次直接跳过。

全书唯一命中、标题取正文、跨文件续文等行为不变；取消、解析失败、身份变化和迟到回调的守卫不变。

## 从 GitHub 上一公开版 0.3.36 升级

本次发布同时包含此前仅在本地保留的 0.3.37～0.3.40 修复：

- WebDAV 延后请求、重复回调和共享配置隔离，文件写入及更新解压完整性检查。
- Moon+ 写回前重新读取旧记录，使用强 ETag 条件覆盖；仅明确 404 的 EPUB 允许条件创建。缺少强 ETag 的服务器会拒绝覆盖。
- 新 Moon+ 快照保存到 KOReader 设置目录；修复 EPUB 嵌套段落解析、首次远端检查基线和跨服务器书库识别。
- 云端删除核对完整书籍身份并使用强 ETag，批量删除完整预检；同步固定开始时目标，切书或关书后拒绝旧跳转回调。

**升级前备份**：从 0.3.38 或更早版本在线升级时，执行的是旧安装器。若 `inkbridge.koplugin/moon_backup/` 存在，请先将它复制到插件目录外，再升级；新包中的迁移代码无法保护这一次由旧安装器执行的替换。手动覆盖安装时也请保留这批快照。新版生成的快照存于 KOReader 设置目录下的 `inkbridge/moon_backup/`。

## 验证

- 提交前重跑 WSL LuaJIT 完整回归：20 组、2520 条断言，全部通过；其中 `home_preview_spec.lua` 19 条。
- `git diff --check`、暂存的 `git diff --cached --check` 均通过。
- 本版没有改协议、网络或界面交互逻辑，未做真机验证。这不是雷电模拟器、Kindle 或用户实体设备验证；回归通过不代表在其他环境没有其他问题。
- 本轮独立审查累计源码改动，并重新执行完整回归和发布包一致性检查。此前 0.3.40 的隔离 WSL KOReader 验证覆盖条件删除、并发改写拒绝、历史清理及关书后的迟到回调，见 [验证报告](https://github.com/9990ex/inkbridge.koplugin/blob/v0.3.41-alpha/research/review-0.3.40-validation-2026-12-02.md)。项目另有 0.3.41 雷电与 WSL 经本机 SFTPGo 双向同步记录；这些均不等于 Kindle 性能或实体设备验证。
- 本轮额外以 WSL LuaJIT 核对全部 256 种字节的空白判定，并用固定随机种子执行 2000 组多批次输入，与优化前实现逐批比较章节、正文选段和状态，结果一致。

## 包

本地包由仓库内 `tools/build_release.py` 生成并校验（布局 = `LICENSE` + `inkbridge.koplugin/`，包名 `inkbridge.moon.koplugin-v<版本>.zip`）。

- 文件：`releases/inkbridge.moon.koplugin-v0.3.41-alpha.zip`
- 大小：248836 字节
- SHA-256：`7d09ebb91d63662ef347962d0795c0bbff535c770c14f920bfd863df35b77194`
- 构建器逐文件核对、ZIP CRC、32 项布局、包内目录名 `inkbridge.koplugin/`、Lua 纯 LF 均通过。

安装时将包内 `inkbridge.koplugin/` 放入 KOReader 的 `plugins/` 目录，完整退出并重启。当前版使用普通 GitHub Release，以便插件的「检查更新」发现新版；版本名称仍沿用 alpha。
