# AGENTS.md

本文件为在此仓库工作的 AI 编码代理提供约定。人类开发者也欢迎参考。

## 项目速览

- iOS 桌面模式浏览器，部署目标 iOS 15.0（真机验证环境 iOS 15.7.1），Swift 6 + SwiftUI + WebKit。
- 全部 Swift 源码集中在 `DesktopBrowser/BrowserView.swift`（单文件应用）。
- `DesktopBrowser.xcodeproj/project.pbxproj` 为手工维护的最小工程文件，无 Xcode 自动生成内容可依赖。
- 无第三方依赖，不使用 SPM/CocoaPods；不要引入新依赖。

## 工作流程（必须遵守）

1. **版本号**：每次改动必须递增版本号，三位格式。修改 `project.pbxproj` 中 Debug 与 Release 两处的
   `MARKETING_VERSION`（末位 +1）和 `CURRENT_PROJECT_VERSION`（+1）。
2. **Git**：改完只执行 `git add` 暂存并向用户展示 diff；等用户明确确认后 commit；再次确认后才 push。
   用户说「提交&推送」视为一次性授权这两步。
3. **生成物位置**：所有生成文件（图片、导出、临时产物）写入工作区内，优先放 `.gitignore` 忽略的目录；
   不要写到工作区外。不要提交临时脚本，用完即删。
4. **提交前检查**：`git diff --cached --check` 通过。

## 编码约定

- `let` 优先于 `var`；数据用 `struct`；状态用带关联值的 `enum`（如 `LoadingState`）。
- 不用强制解包 `!`；用 `guard let` / `??`。
- 并发：`async/await`、`@MainActor`；共享可变状态用 actor，不用锁。
- UI 遵循现有模式：`BrowserStore`（标签管理）+ `BrowserTab`（每标签独立 `WKWebView`，KVO 转发到 `objectWillChange`）。
- 布局改动注意：根视图对键盘安全区使用 `.ignoresSafeArea(.keyboard, edges: .bottom)` 保持稳定，
  键盘弹出只位移底部控件，避免 WebView 重排卡顿。

## JS 注入脚本

- 桌面指纹、视口、GitHub 兼容等逻辑以 `WKUserScript` 字符串形式内嵌，注意注入世界：
  指纹/视口/GitHub 资源在 `.page`，GitHub 文件树点击兜底在 `.defaultClient`。
- 修改注入脚本后，本机无 iOS 环境，用 Node 的 `vm` 模块做语法与逻辑仿真测试（模拟 DOM 事件序列）。
- 伪装必须自洽：Safari UA 不得暴露 Chrome 特征（`navigator.userAgentData` 置 `undefined`），
  不声明触屏能力。

## 构建与验证

- Windows 开发机无 Xcode/iOS SDK，**无法本地编译 Swift**；类型正确性依赖代码审查，实际编译由
  GitHub Actions（macos-15，`.github/workflows/ios-build.yml`）验证。
- 推送后到 Actions 查看构建结果；构建产物为未签名 IPA 与模拟器 zip。
- 真机行为（键盘、手势、网页兼容性）无法在本机验证，交付时向用户说明需真机确认的点。

## 已知陷阱

- `project.pbxproj` 使用 Tab 缩进；批量替换用精确唯一片段，改后用能解析的 JSON-ish 方式校验。
- 流水线触发的路径过滤只包含 `DesktopBrowser/**`、`DesktopBrowser.xcodeproj/**` 和工作流文件本身；
  仅改文档不会触发 CI。
- 不要在 WebView 的 SwiftUI 封装里重建 `WKWebView`（`WebPage` 直接返回既有实例）。
- 自定义协议一律取消，不让网页拉起其他 App；`bilibili://`、`intent://` 走网页回退。
