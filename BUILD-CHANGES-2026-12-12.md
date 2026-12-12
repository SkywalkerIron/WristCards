# 本次构建修改记录 · 2026-12-12

基线：`WristCards-UI-source.zip`（0.1.1，含 `StudyInteraction.swift`）。以下改动全部为「让 Apple 端真正能编译、能出包」所必需，业务逻辑与调度算法未改动。

## 1. `project.yml` — 两个 target 显式指定 SDK

**问题**：XcodeGen 2.49.1 配 Xcode 26.4 生成的工程里，iOS / watchOS target 没有落到正确 SDK。`xcodebuild` 只列出 macOS destination，报
`Unable to find a destination matching the provided destination specifier: { generic:1, platform:iOS }`。

**改动**：

- `WristCards`（iOS）：`SDKROOT: iphoneos`、`SUPPORTED_PLATFORMS: "iphoneos iphonesimulator"`
- `WristCards Watch App`：`SDKROOT: watchos`、`SUPPORTED_PLATFORMS: "watchos watchsimulator"`
- iOS target 补 `INFOPLIST_KEY_UILaunchScreen_Generation: YES`、`INFOPLIST_KEY_UISupportedInterfaceOrientations(_iPad)`，避免新 iPhone 以兼容分辨率运行并消除方向警告
- 两个 target 补 `ALWAYS_SEARCH_USER_PATHS: NO`，消除 headermap 警告

核对方式：`xcodebuild -showBuildSettings -target WristCards | grep PLATFORM_NAME` → `iphoneos`；watch target → `watchos`。

## 2. `scripts/apple-build-matrix.sh` / `experiments/WatchProbe/check.sh` / `codemagic.yaml` — lipo 参数顺序

**问题**：`lipo -verify_arch arm64 <file>` 顺序写反。Xcode 26.4 的 lipo 会把文件路径当成架构名，报
`unknown architecture specification flag: ... in specifying -verify_arch operation`，导致架构校验必然失败。

**改动**：统一改成 `lipo "<file>" -verify_arch arm64`（watch 为 `-verify_arch arm64_32 arm64`）。`bash -n` 查不出这类错误，只有真跑 lipo 才暴露。

## 3. `experiments/WatchProbe/project.yml` — 补 `PRODUCT_NAME`

**问题**：缺 `PRODUCT_NAME` 时产物名退化成 `.app`，Xcode 报
`Multiple commands produce '.../Release-watchsimulator/.app'`。

**改动**：补 `PRODUCT_NAME: WristProbe`，同时补 `SDKROOT` / `SUPPORTED_PLATFORMS` / `ALWAYS_SEARCH_USER_PATHS`。

## 4. `codemagic.yaml` — 新增 `apple-unsigned-ipa` 工作流

原有两个工作流只能出 `.app` 和需要签名的 IPA。新增第三个：

- Release 设备构建（`CODE_SIGNING_ALLOWED=NO`）
- 校验 `WristCards.app/Watch/WristCards Watch App.app` 存在
- 打成 `Payload/` 结构的未签名 IPA（SideStore 可直接重签安装）
- 输出 IPA 的 SHA-256

另在 `apple-checks` 里加了一步 `Diagnose destinations`，失败时把 `xcodebuild -list`、两个 target 的 `SDKROOT`/`PLATFORM_NAME`、`-showdestinations` 写进 `diag.log` 产物。

## 5. 文档

- `docs/TEST_REPORT.md` 新增「Apple 云端真机架构构建」章节：25 项 Swift 测试、四路构建、架构切片、归档与未签名 IPA 的实际结果和 SHA-256
- `PROGRESS.md`：Apple 编译部分勾选完成，签名与真机部分保留未完成

## 实测结果

| 项目 | 结果 |
| --- | --- |
| Swift 测试 | 25 项通过（macOS arm64，Xcode 26.4） |
| iOS Simulator / 设备 | 通过 / 通过，`arm64` |
| watchOS Simulator / 设备 | 通过 / 通过，`arm64_32 + arm64` |
| WatchProbe | 通过，`arm64_32 + arm64` |
| 归档 | 24 MB `.xcarchive`，Watch app 正确嵌入 |
| 未签名 IPA | 1,641,530 B，SHA-256 `fd4bcd7f34259416de76e6c77e8c0d10bf89712fa5a40739211177b12513bd30` |
| 后端 pytest | 34 项通过（Python 3.12） |

## 仍未验证

签名、真机安装、触屏滚动、触感、音频路由、后台任务、低电量行为。`apple-development-ipa` 签名工作流未执行（需要开发者证书和两个描述文件）。
