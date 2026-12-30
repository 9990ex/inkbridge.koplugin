# 第三方代码来源

## Appearance：轻量正文配色

- 项目：Appearance / appearance.koplugin
- 作者及上游维护者：Euphoriyy 与 Appearance 贡献者
- 主页：https://github.com/Euphoriyy/appearance.koplugin
- 参考版本：本地 `appearance.koplugin-master`，`_meta.lua` 标记 1.9.0；下载快照未附 Git 提交号，不将版本号视为精确提交身份。
- 许可：GNU General Public License version 3（GPL-3.0）；完整许可随墨桥安装包根目录 `LICENSE` 提供。

`inkbridge_reading_skin.lua` 的正文 `ReaderStyleTweak:getCssText` 注入、独立夜间显示色补偿、文档图像反色判断，以及夜间模式/图像反色切换后的 CSS 刷新，裁剪改编自上游：

- `book/background_color.lua` 的 `calculateHex` 与正文 CSS 注入；
- `book/font_color.lua` 的 `calculateHex` 与正文 CSS 注入；
- `book/book.lua` 的 `UIManager.ToggleNightMode`、`ReaderTypeset.onToggleNightmodeImages` 包装；
- `lib/common.lua` 的反色、灰度及文档反色判断。

2026-11-28 墨桥改动：将背景/文字两色合并为一个模块；增加默认关闭的手动彩屏开关、四个预设、两色输入、日夜分开保存、恢复默认、输入校验和 Appearance 冲突保护。仅处理 crengine 正文，保留原 CSS 与原事件处理；不搬入 UI 全局颜色替换、图片背景、固定版式逐像素改色、字体替换、主题系统或更新器。原生对比度/字重入口委托 KOReader 原面板。

本目录的改编代码继续以 GPL-3.0 分发。保留上游署名；此说明不表示 Appearance 上游对墨桥进行背书或提供支持。
