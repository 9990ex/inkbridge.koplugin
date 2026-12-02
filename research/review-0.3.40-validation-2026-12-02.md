# 0.3.40-alpha 系统审查记录（2026-12-02）

## 审查基线

- 版本：`0.3.39-alpha`
- 工作树基线提交：`925e8418745641a7b0cc19c3d9bc744725450c2f`
- 审查侧重：WebDAV 数据删除、异步服务器配置变化、跨书跳转、更新安装、文件替换和 UI 生命周期。

## 修复项

1. **删除边界**：整书删除和自动历史清理都用完整 `book_id` 核对记录，并只允许强 ETag 条件删除；完整预检未通过时不发删除请求。短哈希仅作候选过滤。
2. **批量删除生命周期**：整书删除预检全部候选后才执行，逐条 `nextTick` 释放 UI；provider 抛错或回调重复时停止并释放锁。自动清理的每个候选也经调度让出执行权。
3. **WebDAV 目标隔离**：同步、首页补全及书库扫描使用开始时的服务器配置快照；目标字段变化后停止后续请求。上传回调不会在目标切换后把 Moon+ 写回或历史清理发往新服务器。
4. **跨书跳转**：远端记录在最终跳转入口与当前文档身份复核；Moon+ 导入和首页回放记录提供完整身份，拒绝旧书回调应用到已切换的书。

## 运行契约核对

对照 `Koreader/release-v2026.07.1`：

- `plugins/cloudstorage.koplugin/providers/webdav.lua` 的 `downloadFile` 返回 HTTP code 和响应 ETag；`run` 可能通过网络管理延后调用。
- 原生 `deleteFile` 不提供条件头，墨桥的强 ETag 删除路径使用带 `If-Match` 的直接 HTTP DELETE，且禁用重定向。
- `frontend/apps/reader/readerui.lua` 在 `document:close()` 前派发 `CloseDocument`，关书采集位置的时机成立。
- 更新安装器采用暂存目录、解压后二次核验和备份回滚；文件替换模块在 Windows 覆盖失败时先保存原文件。本轮未发现足够证据支持修改这两处的事务语义。

## 测试

`sh tests/run_all.sh`：20 组、2520 条断言通过。测试覆盖本轮新增的完整身份、强 ETag、预检失败、目标变化、异常恢复、超时后排队任务取消、UI 调度和跨书迟到跳转场景。

## WSL KOReader 真实运行验证

使用 KOReader v2026.07.1 的真实 SDL/X11 运行时和独立 `KO_HOME=/home/nvidia/ib-review-0340-20261202-v5`，打开实验目录里的合成 TXT。只在 `127.0.0.1` 启动临时 HTTP/WebDAV 服务，模拟 PROPFIND/GET/条件 DELETE；所有载荷均由测试即时生成。

- 真实阅读器显示同步确认框；身份相符时按下确认确实改变位置。
- 完整身份相同的整书删除只删一条相符记录，并带强 ETag `If-Match`；同短哈希异身份记录保留。
- 弱 ETag 预检拒绝整批删除，不发送 DELETE；读取后对象被并发改写时服务器返回 412，插件报告失败并解锁。
- 自动清理五条记录只删两条、保留最近三条。
- 真实 `ReaderUI:onClose` 释放 document 后，旧确认框回调安全返回，不触碰已关闭文档。
- 九项检查通过，HTTP 方法/状态码及响应 ETag 收据和界面截图在 `research/evidence/review-0.3.40-2026-12-02/`。WSL KOReader 正常退出，测试服务关闭。
- 前后对 `/home/nvidia/koreader-dev` 的设置、阅读历史及 29 个插件文件做 SHA-256 比对，全部一致。雷电模拟器、Kindle、用户实体设备和外部 WebDAV 服务端未操作/未验证。

测试桩及这个本机测试服务仍不能证明所有外部 WebDAV 服务端正确遵守 `If-Match`；真实 KOReader 运行也不是实体设备验证。

## 本地包

- `releases/inkbridge.moon.koplugin-v0.3.40-alpha.zip`：248340 字节，SHA-256 `d90a9ec4677da7b51105ea46fdbd6df2b66f89e5d144a97cc5a5d88bf0df4206`。
- 构建脚本 `--check`、ZIP CRC、包布局及所有 Lua 纯 LF 校验均通过。
