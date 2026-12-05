# 键芒 · KeyArc

[English](README.md) · [简体中文](README.zh-CN.md)

「键芒」是一款 macOS 菜单栏工具，可以改键、单独反转鼠标滚轮，并用右键手势触发快捷键。0.3.0 需要 macOS 27 或更新版本，发布的 DMG 适用于 Apple 芯片。

[项目主页](https://anoninz.github.io/KeyArc/) · [下载最新发布版](https://github.com/Anoninz/KeyArc/releases/latest)

## 主要功能

- **键盘改键与媒体键。** 将按键或组合键改为其他按键、快捷键，或播放、暂停、音量等媒体操作。四列表格显示原按键、触发按键、动作说明和操作。规则可添加说明，也可单独停用。编辑时可直接录制快捷键，也可手动选择按键和修饰键。
- **单独反转鼠标滚轮。** 只改变鼠标滚轮的垂直方向，触控板继续沿用系统方向。设置页实时显示 macOS「自然滚动」状态，并说明鼠标与触控板各自的方向。
- **右键鼠标手势。** 按住右键试划即可触发快捷键或媒体键，轻点仍会打开原有右键菜单。可以导入 8 条常用手势、在编辑器画板试划，并按需显示实时轨迹与动作提示。游戏或 3D 软件需要保留原生右键拖动时，可从与 ⌘Tab 对齐的运行中应用列表添加排除，也可在拖动前按住任一修饰键。
- **状态一目了然。** 菜单栏图标的键帽与鼠标按各自的运行状态点亮，设置侧栏显示正在运行或需要处理的功能。界面可跟随系统，也可手动切换简体中文或英文。
- **多台 Mac 共用规则。** 默认文件夹是 `~/.configs/KeyArc`。要用 iCloud Drive 同步，只需在各台 Mac 选择同一个文件夹。该文件夹内的 `rules.json` 和 `gestures.json` 保存键盘规则、鼠标手势及应用排除。授权和功能开关在各台 Mac 上分别设置。

[键盘示例](Resources/example-rules.json)和 [8 条手势示例](Resources/example-gestures.json)包含配置格式。编辑器也能读取旧规则，包括以数组保存的旧手势配置。

## 安装和授权

1. 打开[发布版 DMG](https://github.com/Anoninz/KeyArc/releases/latest)，把「键芒」拖到 Applications，再从「应用程序」打开。
2. 如果 macOS 提示无法验证，请确认安装包来自项目发布页。进入「系统设置 → 隐私与安全性」，点「仍要打开」并确认。[Apple 的操作说明](https://support.apple.com/zh-cn/102445)
3. 在「设置 → 通用 → 输入权限」按提示授权。若系统使用「辅助功能」引导，把引导小窗中的「键芒」拖进辅助功能列表并打开开关。回到键芒后点「重新检查」。
4. 在「键盘设置」添加改键规则，或在「鼠标设置」开启反转与手势。「通用」可更改规则文件夹。如果隐藏了菜单栏图标，从「应用程序」或聚焦搜索打开键芒即可回到设置。

### 首次升级到 0.3.0 及后续更新

首次升级到键芒 0.3.0 时，先退出旧版，再手动安装新 DMG。键芒会一次性沿用已保存的规则路径和应用偏好，也会识别旧默认规则目录并在原地读取。由于 App 的 Bundle ID 已变更，每台 Mac 可能需要重新完成系统授权，并再次开启「登录时启动」。

之后，键芒每天检查新版并下载匹配的 DMG。可从更新提示、菜单栏或「设置 → 关于」打开安装包，把新版拖到 Applications，点「替换」后重新打开。「关于」也提供手动检查更新和发布页入口。

## 设计与权限

键芒由单个 App 进程运行，按需使用 macOS 的输入授权，无需「输入监控」权限、常驻助手或驱动。要把 Caps Lock 改成 Control，请在「系统设置 → 键盘 → 键盘快捷键 → 修饰键」里为对应键盘设置。由于 App 接管 Caps Lock 可能需要额外监控或更底层的输入机制，让系统直接处理更符合最小权限原则。

## 本机构建与发版

使用带 macOS 27 SDK 的 Mac。在钥匙串访问中准备一个受信任的「代码签名」身份，或复用已有身份。连续构建使用同一签名身份，可在首次授权后维持稳定的应用签名身份。

```sh
bash tests/run-tests.sh
./build.sh --signing-identity 'KeyArc Local'
bash package-dmg.sh --signing-identity 'KeyArc Local'
```

将 `KeyArc Local` 替换为实际签名身份的名称或 SHA-1 指纹。构建产物为 `build/KeyArc.app` 和 `build/KeyArc-<version>-macOS27-<arch>.dmg`。本地开发也可直接运行 `./build.sh` 以临时签名构建。更换签名身份后可能需要重新授权。

[发版工作流](.github/workflows/package-dmg.yml)从 [VERSION](VERSION) 读取版本号和构建号。推送更高版本到 `main` 时，GitHub Actions 会打包、验证签名并发布 Release。只改构建号会跳过发布。在 `main` 手动运行工作流只构建和验证产物。

GitHub Actions 的 `release-signing` 环境继续复用既有配置名 `KEYREMAP_SIGNING_P12`（Base64 编码的 PKCS#12）、`KEYREMAP_SIGNING_PASSWORD`（PKCS#12 密码）与 `KEYREMAP_SIGNING_SHA1`（证书指纹）。

键芒按 MIT 许可发布。[项目许可](LICENSE)与[第三方许可](THIRD-PARTY-NOTICES.txt)中包含 Hammerspoon 2 致谢。
