# 阅读配色代码审查与冷启动修复

日期：2026-11-29。基线：`cb78cc7`（0.3.35-alpha）及既有未提交中文文案。修复版：0.3.36-alpha。

## 审查范围与发现

检查配色内核、菜单/输入表单、main 初始化与删除设置的接入，核对 KOReader v2026.07.1 的 ReaderTypeset、ReaderStyleTweak、CreDocument、DeviceListener、InputDialog 及 Material 菜单生命周期。

1. **夜间冷启动配色颠倒。** `ReaderTypeset:onReadSettings` 先调用 `getCssText`，最后才调用 `setNightmodeImages`。旧实现直接读 `doc._nightmode_images`，在实例未初始化时取到了 CreDocument 原型默认值 `true`，忽略书籍中关闭该选项的设置。夜间 CSS 错误抵消了一次反色，导致冷启动颜色颠倒；重新应用时因实例已初始化而显示正确。
2. **无配色时没有完全透传原生接口。** 旧包装总是执行 `(original or "") .. colors`，会将原生的 `nil` 转为空字符串。在关闭、未配置和非支持文档路径中都应返回原始结果。本项为接口兼容修正，没有证据表明此前已导致独立用户故障。

## 修复

- 夜间补偿使用 `rawget` 区分实例实际标志与原型默认；实例未初始化时优先读取书籍 `configurable.nightmode_images`，没有配置时才回退原型默认。初始化后仍保留实例实际状态优先级。
- 没有墨桥 CSS 时直接返回原生 `getCssText` 的结果；需要注入时才拼接。
- 保留既有 UI 中文文案、Appearance 冲突守卫和日夜独立设置，不修改全局绘图、同步或云端行为。

## 回归

新增 7 条断言，覆盖原型默认与书籍配置不一致、背景与文字的冷启动补偿、开启与缺失设置、关闭后原生 `nil`、非支持文档透传和无原生样式时的正常注入。新测试先在旧代码运行：95 条通过、4 条失败；修复后 reading_skin 为 99 条全通过。

完整 `sh tests/run_all.sh`：19 组、2113 条通过，0 失败。新 spec 仍由原 runner 完整执行，AGENTS 计数已更新。

## WSL 真实验证

WSL 发行版 `Nvidia_SDKM_Ubuntu_22.04_JetPack_6.2.3`，KOReader v2026.07.1 SDL/X11，605×921。全新隔离 `KO_HOME=/home/nvidia/ib-skin-audit-20261129`，使用既有隔离 EPUB 副本及伴随数据。没有操作用户原配置、原书或云端。

在书籍 `copt_nightmode_images=0`、KOReader 夜间开启、夜间配色 `#20242A / #D8CCB8` 时：

| 场景 | 实际背景 | 实际文字 |
|---|---|---|
| 旧版冷启动 | `#DFDBD5` | `#273347` |
| 旧版重新应用 | `#20242A` | `#D8CCB8` |
| 修复版冷启动 | `#20242A` | `#D8CCB8` |
| 修复版重新应用 | `#20242A` | `#D8CCB8` |

正文采样区域 `(0,60)-(605,881)`，修复后背景精确色值 371,961 个像素、文字色值 26,544 个像素。修复版冷启动与重新应用、运行中从开启图像反色切回关闭，以及日间未配色透传后返回夜间，正文区 496,705 个像素均完全一致。

另以 `copt_nightmode_images=1` 冷启动修复版，颜色正确，冷启动与重新应用后正文区域同样 100% 一致。读取得到的页码与 xpointer 均维持原位置。图像反色选项实际调用原生处理并保留其返回值。

证据：[reading-skin-audit-2026-11-29](evidence/reading-skin-audit-2026-11-29/)。测试驱动仅置于隔离 KO_HOME 的用户补丁，不替换业务模块。截图是真实 KOReader 输出；验证通过源于实际冷启动、重新应用与像素对比，不仅是 `getCssText()` 回读。图像选项两种分支可对文字边缘抗锯齿产生差异，因此仅在相同图像设置内要求逐像素一致。

代码审查阶段只完成 WSL 真实运行和 LuaJIT 回归；随后按用户要求补全雷电 Android 9 模拟器回测，在安卓明确复现0.3.35旧故障并验证0.3.36修复。EPUB/TXT图像反色开关两种冷启动、原生运行中切换、日夜四预设、自定义、关闭与恢复默认、退出重启均通过。详见 [安卓回测报告](reading-skin-android-validation-2026-11-29.md)。尚未完成Kindle或用户实体安卓设备回测。

## 本地安装包

使用相邻 `墨桥-samples/build_release.py` 生成 `releases/inkbridge.moon.koplugin-v0.3.36-alpha.zip`，242274 字节，30 个文件。精确文件集合、逐文件 SHA256、manifest、sidecar、ZIP CRC 及 Lua 纯 LF 校验通过。

- SHA256：`49ce31567b212c45ba0dcc6eb029dda950e64c56c77965a6e426f128aba507b2`
- MD5：`3d2fd2b1bf37ef387990a1f2919194e8`

验证完成后隔离实例已正常退出；保留隔离配置和证据。随证据保存的脚本绑定本次隔离目录和既有测试辅助脚本，仅供审阅、适配，不应原样重跑或操作原 KO_HOME。
