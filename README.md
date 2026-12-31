# 墨桥1.0.1; inkbridge 1.0.1

## [打开墨桥 1.0.1 逐项图解说明书](docs/manual.md)

**[下载墨桥 1.0.1 安装包（ZIP）](https://github.com/9990ex/inkbridge.koplugin/releases/download/v1.0.1/inkbridge.moon.koplugin-v1.0.1.zip)** · [PDF 说明书](https://github.com/9990ex/inkbridge.koplugin/releases/download/v1.0.1/inkbridge-manual-v1.0.1.pdf) · [离线网页版说明书](https://github.com/9990ex/inkbridge.koplugin/releases/download/v1.0.1/inkbridge-manual-v1.0.1.html)

[打开第一本书](docs/manual.md#s01) · [安装与升级](docs/manual.md#s02) · [两台设备接着读](docs/manual.md#s14) · [静读天下](docs/manual.md#s15) · [手机传书](docs/manual.md#s17)

墨桥是 KOReader 的阅读进度同步与书库插件。你可以用自己的 WebDAV 目录在多台设备间续读，也可以与静读天下（Moon+ Reader）交换 EPUB、TXT 的阅读位置。

[图文使用指南](docs/使用指南.md) · [常见问题与恢复](docs/常见问题.md) · [隐私与卸载](PRIVACY.md) · [更新记录](CHANGELOG.md) · [验收结果](docs/验收记录.md)

打开 **首页 → 设置** 即可查看本机版本。[发行说明与校验附件](https://github.com/9990ex/inkbridge.koplugin/releases/tag/v1.0.1) · [核对大小与 SHA-256](docs/发行说明-v1.0.1.md)

| 阅读 | 书库 | 同步前位置对比 |
|:---:|:---:|:---:|
| <img src="docs/images/reading.png" width="240" alt="最近阅读与进度摘录"> | <img src="docs/images/library.png" width="240" alt="按目录浏览本地书库"> | <img src="docs/images/compare.png" width="240" alt="比对两台设备的进度后选择跳转、上传或取消"> |

截图来自隔离的桌面版 KOReader，使用合成书籍和示例进度。点击[图文指南](docs/使用指南.md)查看其余界面和操作步骤。

## 先选你要用的功能

| 用途 | 入口 | 重要区别 |
|---|---|---|
| 在两台设备间接着读 | **桥 → 上传进度 / 下载进度** | 传递位置和短正文，需要两端各有同一份书。 |
| 从静读天下接着读 | **桥 → 同步设置** | 支持 EPUB、TXT；先核对 `.po` 所在目录，TXT 还须选择手机或平板及缩进设置。 |
| 管理和下载书籍 | **墨 → 首页 → 书库** | 本地书库可离线使用；WebDAV 书库可单独选目录，按需下载整本书。 |
| 用手机传书 | **桥 → Web 后台** | 可信 Wi-Fi 下扫码，一次一本 TXT / EPUB，最多 32 MiB，每本在阅读器上确认。 |
| 阅读和整理 | **墨 → 阅读显示 / 书籍重构** | 调整显示，或为文字类 EPUB 另存整理章节后的副本。 |

## 安装与升级

1. 完全退出 KOReader。升级前备份原插件目录、本机设置、单书阅读数据和进度快照。把旧插件移到 `plugins/` 之外。备份可能含明文密码，请单独保管。
2. 使用本目录里的 `inkbridge.koplugin/`，或解压正式安装包 `inkbridge.moon.koplugin-v1.0.1.zip`。把整个插件目录放到 KOReader 的 `plugins/` 下，确认文件路径为 `plugins/inkbridge.koplugin/main.lua`。
3. 重启 KOReader，在插件管理中核对安装的版本。顶栏有两个入口：**桥（双向箭头）** 用来同步与传书，**墨（滑杆）** 用来进入首页、调整阅读显示与重构 EPUB。

在线更新只使用 [GitHub Releases](https://github.com/9990ex/inkbridge.koplugin/releases)。从 **首页 → 设置 → 检查更新** 或 **桥 → 关于墨桥 → 检查更新** 进入。已发布的 1.0 在「桥」中名为「插件更新」。选择安装后，插件会核对 SHA-256、文件名、大小、包内路径和版本号。安装成功后重启 KOReader。手动包校验与回退见[安装与升级](docs/使用指南.md#install)。

## 第一次同步

> 新装默认开启「上传时写回静读天下」。只想在 KOReader 之间续读，或想先只读试用手机进度，请在每台设备的 **桥 → 同步设置** 中先关掉它。

1. 在 KOReader 云存储中配置 WebDAV，进入 **桥 → 同步设置 → 墨桥同步目录**，选择服务器，长按目录选择项确认。建议两端设置不同的设备名称。
2. 在两台设备上打开同一份书籍文件，并选用同一个同步目录。先在第一台上点 **桥 → 上传进度**，等待成功提示。
3. 在第二台上点 **桥 → 下载进度**，核对设备、章节和正文预览，再确认跳转。进度同步不传输书籍文件。

开书时默认联网核对，同一目标同一本书约 10 分钟内不会重复自动检查。正常关书且已联网时会尝试追加墨桥历史，不写回静读天下；离线关书没有补传队列，直接退出或重启也不会新建关书上传。换设备前建议手动上传并等到结果明确。

## 使用前须知

- **账号**：同步和书库的 WebDAV 配置含明文密码，保存在本机 `settings.reader.lua`。建议使用 HTTPS、专用账号或应用密码。Web 后台使用明文 HTTP，扫码者可能看到服务器地址、用户名和目录。Android 暂不支持作为 Web 后台接收端。
- **定位**：分页模式显示含目标文字的一页。两端字号、段落设置和静读天下重存位置可能导致偏差，请对照正文。先用一本短书[验证静读天下双向同步](docs/使用指南.md#moon)。
- **设备**：1.0.1 已在隔离的 KOReader v2026.07.1 验证菜单和返回操作。1.0 首发的功能覆盖范围见[验收记录](docs/验收记录.md)。大 TXT、慢网络下的手动更新可能让界面暂时无响应；看板按小时刷新为实验选项，默认关闭。
- **恢复**：云端历史自动清理关闭。需要减少记录或恢复误写进度时，请先留存当前副本，参阅[常见问题与恢复](docs/常见问题.md)。

## 源码与验证

- `inkbridge.koplugin/`：运行文件、图标、[快速说明](inkbridge.koplugin/README.md)与[第三方声明](inkbridge.koplugin/THIRD_PARTY_NOTICES.md)。版本号以 `_meta.lua` 为准。
- `tests/`：在项目根目录用 LuaJIT 运行 `sh tests/run_all.sh`。27 组测试使用模拟的界面和网络接口，无需设备或个人账号。
- 可选宿主验证：在 Linux 或 WSL 安装 Xvfb，将 `KOREADER_RUNTIME` 指向含 `luajit` 和 `reader.lua` 的 KOReader v2026.07.1 运行目录，再执行 `python3 -B tests/runtime_power.py`。脚本使用本地回环服务和隔离配置，日志保存在 `~/inkbridge-tests/` 下。
- `tools/build_release.py`：使用 Python 3.10 及以上版本，在项目根目录运行 `python tools/build_release.py` 生成安装包、`.sha256` 和逐文件清单，输出到 `releases/`。加 `--check` 只校验已有包。

更多验证步骤：[验收清单](docs/验收清单.md) · [发行检查与复核](docs/发行检查.md)。反馈问题请参考[脱敏反馈模板](docs/常见问题.md#feedback)。本项目采用 [GPL-3.0](LICENSE) 许可证。
