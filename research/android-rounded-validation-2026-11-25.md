# 安卓夜间圆角修复验证（2026-11-25）

用户安卓截图显示：首页阅读卡片四角出现亮色块，刷新、继续阅读、同步记录及底部导航按钮出现亮色半圆或四分之一圆。页面布局与文字位置本身正常。

## 原因与修复

根据本地 KOReader v2026.07.1 的真实 `ffi/blitbuffer.lua`：

- 711–740 行说明 Android 的 C 绘制忽略 `inverse`，在最终 framebuffer 输出时统一反色；桌面则在反色时退回 Lua。
- 2016–2083 行的 `paintRoundedCorner` 对 RGB 颜色使用 Lua 的 `setPixelClamped`，不能走仅支持灰度颜色的 C 圆角接口。
- 838–845 行的 `setPixel` 读取 `inverse`，而矩形中间部分可走忽略它的 C 路径。两部分因此颜色不一致。

独立使用真实 LuaJIT、Blitbuffer 与 libblitbuffer 复现：Android 分支、反色开启、RGB 圆角的中心像素为 50，圆角内部像素却为 205；灰度颜色、日间模式与桌面分支没有该差异。截图的外观与随后完整首页的复现一致，但未读取用户设备的 KOReader 日志或配色配置。

修复位于 `inkbridge_material.lua`：仅包装墨桥卡片、按钮及弹窗实例。在 Android、反色开启且 C 绘制可用的组合下，绘制期间临时将目标缓冲区 `inverse` 设为 0，完成或报错后恢复。嵌套控件不重复切换，重复包装不叠加。不修改 KOReader 全局类、配色、设置、圆角半径或布局。

## 完整回归

WSL 发行版 `Nvidia_SDKM_Ubuntu_22.04_JetPack_6.2.3` 中执行 `sh tests/run_all.sh`：18 组、2007 条断言通过，0 失败。其中 material_spec 为 61 条，新增 14 条覆盖颜色一致、状态恢复、坐标与返回值、按钮和弹窗、嵌套、重复包装、异常恢复、日间、纯 Lua、其他设备及全局原型不变。新增测试在修复前先出现 6 条失败，修复后全部通过。

## 真实 KOReader 组件与 Android 绘制路径模拟

实际运行 KOReader v2026.07.1、原生首页控件及插件，使用独立 KO_HOME、书籍副本和软件渲染。为复现 Android，在初始化 Blitbuffer 时只对该模块的环境检测提供 `IS_ANDROID`，随后恢复；设备和窗口仍为 WSL SDL，最终图像按 Android framebuffer 的规则统一反色。使用 RGB 浅灰背景及暖色文字模拟截图配色。

修复前后与各控制场景分别启动独立进程，避免缓存跨平台/反色状态污染。早期在同一进程切换绘制分支的实验产生文本缓存差异，已改为独立进程；最终证据仅来自 `ib-rounded-native-20261125-v2`。

| 场景 | 修复前 | 修复后 |
|---|---|---|
| 605×921，Android 夜间 RGB，C 绘制 | 32 个圆角采样点全部颜色不一致 | 32 个全部一致 |
| 420×720，Android 夜间 RGB，C 绘制 | 32 个圆角采样点全部颜色不一致 | 32 个全部一致 |
| 420×720，Android 日间 | 正常 | 首页原始像素逐字节一致 |
| 420×720，Android 纯 Lua 夜间 | 原生处理路径 | 首页原始像素逐字节一致 |
| 420×720，桌面夜间 | 正常 | 首页原始像素逐字节一致 |

采样涵盖两张阅读卡片、刷新按钮、继续阅读、同步记录及三个底部导航按钮，每项四角。全部绘制完成后保留原有反色标记。已目检窄屏修复前后截图，与用户亮色碎角现象吻合，修复后保留完整圆角和布局。

证据位于 [evidence/android-rounded-2026-11-25](evidence/android-rounded-2026-11-25/)，包括十个独立进程的 evidence.json、对应截图和三组控制场景的像素摘要。测试脚本与最小绘图库复现脚本也保存在该目录。

![修复前：Android 夜间绘制模拟](evidence/android-rounded-2026-11-25/narrow-android-night-before.png)

![修复后：Android 夜间绘制模拟](evidence/android-rounded-2026-11-25/narrow-android-night-after.png)

## 验证范围

这是 WSL 中的真实 KOReader 运行和 Android 绘制分支模拟，不是 Android 系统、安卓模拟器或 Kindle 真机测试。当前 ADB 无设备连接，仍需用户在原安卓设备回测。未配置或访问用户云端、未改原 KO_HOME；所有测试进程正常退出。测试书与无同步记录空态仅用于界面验证，没有制造用户同步历史。
