# 桌面浏览器（DesktopBrowser）

一款运行在 iPhone（iOS 15+）上的浏览器，以「Mac Safari 桌面环境」请求和渲染网页：伪装桌面 User-Agent、桌面级浏览器指纹、桌面视口，让只有桌面版的网站（如 GitHub、爱奇艺等）在手机上正常可用。

## 功能特性

- **桌面模式伪装**
  - macOS Safari 15.6 User-Agent
  - `navigator.platform = MacIntel`、`maxTouchPoints = 0`、Safari 语言列表等页面指纹
  - 隐藏触屏/移动方向属性，`screen` 伪装为 1440×900，`devicePixelRatio = 1`
  - 动态视口注入：竖屏 `width=1024`、横屏 `width=1280`
  - 请求头 `Accept-Language: zh-CN,zh;q=0.9,en;q=0.8`
- **多标签页**
  - 每标签独立 `WKWebView`，地址栏左右滑动切换标签
  - 方向感知的标签过渡动画（支持「减弱动态效果」降级）
- **Safari 风格地址栏**
  - 显示上/下相邻历史页面的 URL 预览，点击即前进/后退
  - 滑动手势优先走页面历史，无历史时切换标签
  - 一键清除、长按系统编辑菜单、键盘工具栏（取消 / 收起键盘 / 前往）
- **网页交互兼容**
  - 弹窗/新标签页（`target=_blank`）、`alert/confirm/prompt` 原生对话框
  - GitHub 文件树点击、`include-fragment` 延迟加载兜底
  - 拦截自定义协议拉起 App，`bilibili://`、`intent://` 自动转为网页地址
- **地址栏安全区域优化**：键盘弹出只移动底部控件，不触发 WebView 重排

## 项目结构

```
DesktopBrowser/
├── BrowserView.swift      # 全部 Swift 源码（单一文件）
├── Info.plist             # ATS 网页内容例外
├── Assets.xcassets/       # App 图标（1024×1024 单一 universal 图标）
DesktopBrowser.xcodeproj/  # 手工维护的 Xcode 工程文件
.github/workflows/
└── ios-build.yml          # GitHub Actions：macOS 构建未签名 IPA + 模拟器包
```

## 构建

### 本地（需要 macOS + Xcode 16+）

```bash
xcodebuild -project DesktopBrowser.xcodeproj -scheme DesktopBrowser \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO build
```

### CI（任意平台推送即触发）

推送到 `main`（改动 `DesktopBrowser/**` 或工程文件）后，GitHub Actions 在 macos-15 上产出：

- `DesktopBrowser-unsigned.ipa` — 未签名设备包
- `DesktopBrowser-simulator.zip` — 模拟器包

未签名 IPA 无法直接安装到普通 iPhone，需配合签名工具（如 Sideloadly、AltStore、自签证书）安装。

## 版本规则

版本号采用三位格式（`MARKETING_VERSION`），每次改动递增末位；构建号（`CURRENT_PROJECT_VERSION`）同步递增。见 `DesktopBrowser.xcodeproj/project.pbxproj`。

## 系统要求

- 运行：iOS 15.0+（已验证目标设备 iOS 15.7.1）
- 构建：Xcode 16 / Swift 6（部署目标 15.0）
