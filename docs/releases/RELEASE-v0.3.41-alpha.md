# 0.3.41-alpha：首页预览 Kindle 性能小优化

## 优化

本版只做一处模块的两处性能改动，不改功能、不改判定语义，目标设备是 Kindle 低算力 e-ink。改动均在 `inkbridge.koplugin/inkbridge_home_preview.lua`：

- **正文原偏移 `original_offset`**：原来逐字符 `text:sub(i, i):match("%s")` 判断空白，每个字节都要建临时字符串并启动 Lua 模式引擎。改为 `text:byte(i)` + 直接判字节，覆盖 Lua `%s` 的六种空白（空格、制表、换行、垂直制表、换页、回车），与 `compact` 的 `%s+` 同口径。
- **唯一锚点 `analyzer:feed`**：`match.count` 只用于区分 0 / 1 / ≥2，达到 2 即已判定 ambiguous。原来即使已判 2 仍会把整段文本继续扫完；现在 `while match.count < 2` 命中两次即停，已判为多个匹配的锚点在后续批次直接跳过。

全书唯一命中、标题取正文、跨文件续文等行为不变；取消、解析失败、身份变化和迟到回调的守卫不变。

## 验证

- 提交前重跑 WSL LuaJIT 完整回归：20 组、2520 条断言，全部通过；其中 `home_preview_spec.lua` 19 条。
- `git diff --check`、暂存的 `git diff --cached --check` 均通过。
- 本版没有改协议、网络或界面交互逻辑，未做真机验证。这不是雷电模拟器、Kindle 或用户实体设备验证；回归通过不代表在其他环境没有其他问题。

## 包

本地包由仓库内 `tools/build_release.py` 生成并校验（布局 = `LICENSE` + `inkbridge.koplugin/`，包名 `inkbridge.moon.koplugin-v<版本>.zip`）。

- 文件：`releases/inkbridge.moon.koplugin-v0.3.41-alpha.zip`
- 大小：248836 字节
- SHA-256：`7d09ebb91d63662ef347962d0795c0bbff535c770c14f920bfd863df35b77194`
- 构建器逐文件核对、ZIP CRC、32 项布局、包内目录名 `inkbridge.koplugin/`、Lua 纯 LF 均通过。

本版仅本地提交与本地包，未 push / tag / release。
