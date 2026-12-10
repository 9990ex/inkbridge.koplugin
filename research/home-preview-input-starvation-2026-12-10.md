# 首页预览输入饥饿：真实调度器对照

## 结论与边界

[已确认] KOReader v2026.07.1 的 `UIManager:handleInput()` 在 `_task_queue_dirty` 为真时重复执行 `_checkTasks()` 和绘制，之后才进入输入轮询。原书预览每处理一个 spine 条目调用 `nextTick(step)`，不断使队列变动，可在全书扫描期间饿死输入。

工作树中的修复将首批和续批改为 `scheduleIn(0.05, step)`，完成和取消时 `unschedule(step)` 并关闭归档。此修复及对应测试在本次调查期间由另一写入者修改，本会话保留并独立核验，没有覆盖或认领这些代码的作者身份。

## Android 现场证据

ADB 设备9ad98e53，P7 / Android14 / MemTotal3709356KB（约4GB），KOReader v2026.07.1。16:03:56 的系统ANR日志明确报告 `Input dispatching timed out`，等待MotionEvent超过5000ms；KOReader线程14852在采样窗口约101% CPU。现场并非持续挂死：16:12后采样进程睡眠，截图停留墨桥首页，已显示《蛊真人错别字修改版4.0》的章节与选段。

仅通过ADB只读获取该EPUB用于隔离实验：12943222字节，2356个归档条目，解压总量28852863字节。没有修改设备插件、设置、阅读位置或云端。

## WSL真实KOReader对照

真实运行时 `Koreader/release-v2026.07.1/lib/koreader`，独立KO_HOME，软件渲染。调用真实Preview、归档和UIManager；在实际 `Device.input.waitEvent` 入口计数，并在2秒期限取消。书籍身份函数由探针固定，未验证真实身份散列性能；没有真实触摸注入、没有完整关书事件，因此不等同于设备端到端验证。

| 实现 | 处理批次 | 输入轮询次数 | 取消耗时 | 退出码 |
|---|---:|---:|---:|---:|
| HEAD旧预览 | 892 | 0 | 2.003926秒 | 0 |
| 工作树50ms调度 | 35 | 36 | 2.003946秒 | 0 |

结果证明旧调度会持续排斥输入，新调度可在扫描期间进入输入轮询。初版探针因插件加载器重新设置package.path导致模块缺失，修正后上述两组正常执行；初版失败不作为产品故障。

证据目录：`C:/Users/burn/AppData/Local/Temp/opencode/ib-close-0353/`（probe.lua、runtime.py、runtime-result.json、screen.png）；最终隔离运行目录 `/home/nvidia/ib-close-0353-sykjpn2o/`。

完整 `sh tests/run_all.sh` 已执行，23组全部通过；`home_preview_spec.lua` 为21条断言。构建器 `--check` 核实当前0.3.53包每个文件与工作树一致：240798字节，SHA256 `0686e5e7ef6bf110a7f5d0d5e4e2ff4baa345b8c9a1689c6fce8ebfa7b8ab11e`。

## 未覆盖

P7及KPW6修复后的完整关书→首页→设置流程尚未由本会话实测。单个大正文条目的解析、TXT初始化和同步WebDAV请求仍可能阻塞UI，50ms调度并不能中断单批工作。此前尝试按自动首页跳过关书上传的改动已完整撤回，自动上传功能保留。KPW6内存容量未采集，不能假定其内存型号参数。
