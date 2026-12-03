# 键位

「键位」在 macOS 菜单栏运行。它能把按键和组合键改成另一个按键，也能发送播放、快进和音量等媒体键。把 `rules.json` 放进 iCloud Drive，几台 Mac 可以各自选中同一个文件夹。

[项目主页](https://anoninz.github.io/KeyRemap/) · [下载发布版](https://github.com/Anoninz/KeyRemap/releases/latest)

## 设计底线

- 面向个人长期使用，保持轻量。改键由一个「键位」App 进程完成，额外常驻服务、独立的改键助手和键盘驱动都超出范围。
- 沿用现有改键授权。需要额外授予「输入监控」的功能不采用。
- 支持多台 Mac 共用一份规则，规则文件夹可以放在 iCloud Drive，包括同步的「文稿」文件夹。
- 系统键盘设置由使用者选择。Caps Lock 改 Control 目前在系统设置中完成，由 App 管理临时系统映射的方案尚未选定。

## 待做需求

- 支持左、右 Ctrl、Option、Command 各自作为一颗独立的原键。例如，同一份规则可以把左 Ctrl 改成 Option，把右 Ctrl 改成 Command。目标是修饰键时，按住期间应能和别的键组成快捷键，松开时也应同步松开。

## 从 DMG 安装

1. 打开 GitHub 发布附件中的 DMG，把「键位」拖到同一个窗口里的 Applications，再从「应用程序」打开。
2. 如果提示 Apple 无法验证「键位」，确认安装包来自可信来源且未经改动，然后点「完成」。打开「系统设置 → 隐私与安全性」，向下找到「安全性」，点「仍要打开」，再确认「打开」。 [Apple 的打开 App 说明](https://support.apple.com/zh-cn/102445)
3. 在「键位」选择规则文件夹，再点「授权并启用」。共用规则的 Mac 选择同一个 iCloud 文件夹，各自在系统里完成授权。

## 更新版本

键位每天检查 GitHub，有新版时会自动下载 DMG。看到提示后点「打开安装包并退出」，把新版拖到 Applications，选择「替换」，再从「应用程序」打开。点「稍后」可以在「通用设置 → 软件更新」找到已下载的安装包。

也可以在软件更新里点「检查更新」。从 0.2.11 或更早版本升级时，手动下载一次 DMG。自己签名安装的版本可以把新版先复制到临时文件夹，用原来的证书签名，再覆盖安装。

## 构建和开始使用

在 macOS 27 的 Mac 上准备好 Xcode 和 macOS 27 SDK，然后在项目目录执行：

```sh
./build.sh
```

把 `build/KeyRemap.app` 复制到「应用程序」，再从那里打开。选择规则文件夹。App 会读取已有的 `rules.json`。第一次用可以新建空白规则，或使用 12 条 Ctrl 导航、删除和媒体键示例。

选好规则后点「授权并启用」。在 macOS 27.2 上，App 会打开「辅助功能」和一个引导小窗。把小窗里的「键位」拖到列表，再打开开关。两台 Mac 分别授权，再选 iCloud Drive 中的同一规则文件夹。每台 Mac 的启用状态和登录时启动选项在本机设置。

早期版本使用固定的规则目录。该目录已改名为同层的 `keyremap` 时，0.2.6 会在启动时识别新位置。仍在运行早期版本的 Mac 可以从菜单栏点「选择规则文件夹…」，选中 iCloud 中同一个 `keyremap` 文件夹。

在已有规则的编辑窗口点「删除这条规则」，确认后会更新共用的规则文件。确认期间若另一台 Mac 的修改已同步，重新打开最新的规则再删除。

菜单栏的「设置…」打开通用设置，可以控制本机是否显示菜单栏入口、是否登录时在后台打开。菜单栏入口隐藏后，可以从访达、聚焦或 Raycast 打开「键位」回到通用设置。

## 将 Caps Lock 改为 Control

在「改键规则」底部点「打开键盘设置…」，或手动打开「系统设置 → 键盘」。 [Apple 的修饰键说明](https://support.apple.com/zh-hans/guide/mac-help/mchlp1011/mac)

1. 点「键盘快捷键」（Keyboard Shortcuts），再在侧栏选「修饰键」（Modifier Keys）。
2. 有多个键盘时，先选要设置的键盘。将「大写锁定键」（Caps Lock）设为 **Control**，再点「完成」（Done）。

每台 Mac 分别设置。

## 用固定签名构建

在「钥匙串访问」里使用「证书助理 → 创建证书」，为这台 Mac 准备一个自签名的「代码签名」身份。给它一个便于识别的名字，例如 `KeyRemap Local`。使用已有的本机代码签名身份也可以。 [Apple 的自签名证书说明](https://support.apple.com/guide/keychain-access/create-self-signed-certificates-kyca8916/mac)

```sh
security find-identity -v -p codesigning
./build.sh --signing-identity 'KeyRemap Local'
```

将名字替换为钥匙串里的实际身份。同一台 Mac 更新时复用该身份。首次从临时签名切换到固定签名时，请按 App 中的步骤检查授权。

用自己的签名打包时执行 `bash package-dmg.sh --signing-identity 'KeyRemap Local'`，同样将名字替换为实际使用的身份。

2026-12-01 在本机 macOS 27.2.1 上实测。用 `KeyRemap Local` 给 0.2.4 签名并完成辅助功能授权，再在原安装位置换成同签名的 0.2.5。0.2.5 在后台启动后直接显示「改键已启用」，并加载原有的 12 条规则。

## GitHub Actions 发版

`VERSION` 的一行包含发布版本和构建号。例如 `0.2.13 17` 表示发布版本 0.2.13、构建号 17。改这两个数字后，本机打包和 GitHub Actions 都会使用新版本。

把 `VERSION` 的改动推到 `main`，Actions 会与最新的 GitHub Release 比较。发布版本更高时，GitHub 托管的 Mac 会使用 `KeyRemap Release` 签名打包。校验 DMG 里的 App 签名后，Actions 会发布对应的 Release。只改构建号会跳过打包。

维护者可以在「Actions → Release DMG → Run workflow」验证当前版本的签名，签好的测试 DMG 在该次运行的 **Artifacts**。这条手动路径只用于验证。

发版身份保存在 `release-signing` 环境中，只有 `main` 上的任务能使用。配置需要 Base64 编码的 PKCS#12 文件 `KEYREMAP_SIGNING_P12`、文件密码 `KEYREMAP_SIGNING_PASSWORD` 和公开的证书指纹变量 `KEYREMAP_SIGNING_SHA1`。维护者可从钥匙串中的 `KeyRemap Release` 导出同一身份，用于恢复发版配置。

首次从旧签名覆盖升级到 `KeyRemap Release` 时，每台 Mac 按 App 提示重新授权一次。之后的 GitHub 发版沿用同一签名身份。

## 更新后显示「需要授权」

临时签名会随构建改变。如果在 macOS 27.2 的「辅助功能」里已经打开「键位」，App 仍显示「需要授权」，可在引导小窗点「开关已打开？」。按提示移除旧条目，再拖入当前版本并打开开关。授权完成后如果键盘监听启动失败，可以在同一个小窗点「重试」。显示「改键已启用」表示键盘监听已启动。

macOS 27.3 的新权限入口兼容性待验证。 [Apple 的权限变更说明](https://developer.apple.com/news/?id=oqng0zjk)

第三方代码来源和许可证见 [第三方许可说明](THIRD-PARTY-NOTICES.txt)。
