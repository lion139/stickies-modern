# 手写便签 Modern (Stickies Modern)

个人项目。原生 iOS 手写便签应用：SwiftUI，手写停顿自动上屏，iOS 16.0 部署目标，
Bundle ID `com.yli.stickiesmodern`。当前源码为 v20（2026-12-12）。

## 自动编译（GitHub Actions）

推送到 `main` 或在 Actions 页手动运行 **Build**，会在 macOS runner 上无签名编译，
产物 `StickiesModern-unsigned.ipa` 在该次运行的 Artifacts 里下载，
再用自己的签名工具签名、覆盖安装（不要先删旧 App，会丢数据）。

注：仓库推送只支持文本文件，App 图标 PNG 未入库；workflow 会生成占位图标保证编译，
正式图标请在本地工程中替换。
