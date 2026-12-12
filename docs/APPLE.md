> 当前源码为 0.2.1。请先看[本版变更与验证边界](UPDATE-0.2.md)。以下保留 0.1.1 的设计和历史记录。

# Apple clients and builds

## iPhone manager

The iOS app configures and diagnoses the Bridge connection. It provides:

- HTTPS Bridge login and an authenticated connection/status refresh.
- Watch pairing through a one-time code. The iPhone sends the exact saved Bridge URL, the one-time code, and study preferences to WatchConnectivity; it never sends a device token or Bridge password.
- Server-provided deck selection, all-decks mode, audio policy, Wi-Fi preference, automatic sync, and Watch audio cache limit.
- Bridge and Anki version/status, media index totals, Watch summary counters, per-deck scheduler configuration, and device listing/revocation.
- A user-initiated Bridge-to-Anki sync request and a Watch audio-cache clear signal.

The device credential is stored by `CredentialStore` in the local Keychain with `ThisDeviceOnly` accessibility. The password field is cleared after the login request and is not persisted. Study preferences are non-secret and stored in `UserDefaults`. The app only receives aggregate Watch counters over WatchConnectivity; iPhone downloads review history independently from the authenticated Bridge.

The Watch target is an independently runnable watchOS app and is embedded in the iOS companion for distribution. It owns its separate device credential and can talk to the Bridge directly. WatchConnectivity is used for optional setup and summary transfer, not as the Watch's network or study-data dependency. Apple documents independent Watch operation and the opportunistic, latest-value semantics of application context in [Creating independent watchOS apps](https://developer.apple.com/documentation/watchos-apps/creating-independent-watchos-apps), [Setting up a watchOS project](https://developer.apple.com/documentation/watchos-apps/setting-up-a-watchos-project), and [`updateApplicationContext(_:)`](https://developer.apple.com/documentation/watchconnectivity/wcsession/updateapplicationcontext(_:)).

The iOS manager currently exposes server media inventory and Watch cache size, and controls the Watch's audio policy/cache limit. It does not download media onto iPhone or display per-file Watch transfer progress.

## XcodeGen project

`project.yml` generates the `WristCards.xcodeproj` with XcodeGen 2.49.1 or newer. Both Apple targets compile `apps/Common/Link.swift` directly and link the root `WristCore` local Swift package. The bundle identifiers are `org.wristcards.WristCards` and `org.wristcards.WristCards.watchkitapp`; change both IDs and the matching Codemagic setting together before using a developer team.

The project sets iOS 17 and watchOS 10 minimums and Swift 5 language mode. It intentionally does not override `ARCHS` or `EXCLUDED_ARCHS`, leaving Xcode's standard architecture selection in place. The Watch bundle declares its iOS companion and `WKRunsIndependentlyOfCompanionApp`. Apple describes that key and the required companion bundle relationship in its [watchOS project setup guide](https://developer.apple.com/documentation/watchos-apps/setting-up-a-watchos-project) and [SwiftUI watchOS project technote](https://developer.apple.com/documentation/technotes/tn3157-updating-your-watchos-project-for-swiftui-and-widgetkit).

XcodeGen's local-package, target dependency, and build-scheme settings follow its [ProjectSpec](https://github.com/yonaskolb/XcodeGen/blob/master/Docs/ProjectSpec.md). The watch app is included as an embedded target of the iOS app; generated-project/package layout must be checked by Xcode on macOS before distribution.

## Build workflows

Run `bash scripts/apple-install-xcodegen.sh` and then `bash scripts/apple-check.sh` on macOS with Xcode, command-line tools and the watchOS simulator runtime installed. The installer verifies the 2.49.1 tag commit. The checks run Swift tests, build both simulator and generic device targets, check slices, inspect the embedded Watch companion keys and run `experiments/WatchProbe/check.sh`. The helper in `scripts/apple-device-archive.sh` creates an unsigned generic iOS archive for packaging checks. The workflows target the [Codemagic Xcode 26.4 image](https://docs.codemagic.io/specs-macos/xcode-26-4/).

`codemagic.yaml` has two manual workflows:

- `apple-checks` runs macOS Swift tests, the WatchProbe architecture check, and simulator builds. It exports built `.app` artifacts and Xcode logs.
- `apple-development-ipa` requires a development certificate and matching profiles for both bundle identifiers, the correct team and registered test devices. It builds a signed development IPA and checks both signatures and the Watch slices before export. There is no publishing step. Verify that the local Swift dependency resolves and the embedded profile is selected before attempting installation.

The Codemagic YAML structure, supported Xcode selection, and signing setup follow [Codemagic's YAML guide](https://docs.codemagic.io/yaml/yaml/), [iOS signing guide](https://docs.codemagic.io/yaml-code-signing/signing-ios/), and [native iOS build guide](https://docs.codemagic.io/yaml-basic-configuration/building-a-native-ios-app/). A signed IPA build requires matching certificates/profiles to be configured in the Codemagic team; this repository contains no signing secrets.

## 交互验收清单

以下检查需在合成牌组和测试设备上进行。手表和 iPhone 的应用内触感开关各自保存在本机，默认开启。系统控件和数码表冠的反馈由系统管理。

| 操作 | 预期结果 |
| --- | --- |
| 轻点长题面、左滑、上下滚动、从边缘返回 | 轻点或明显左滑显示答案并轻触提示。竖向滚动和返回不评分。关闭左滑后仍可点按 |
| 点「再看题目」后重新翻卡 | 重新计算四档间隔，保留本题开始时间，原评分按钮失效 |
| 选择任意评分并连续点击 | 保存一条记录后切换题面，给向上触感。没有完成写入时不切卡，显示错误 |
| 本轮最后一张评分后撤销 | 完成时给成功提示，显示本机保存和待确认数量。撤销成功给向下触感，恢复待学队列 |
| 发音加载时换卡或离开 | 旧卡不再开始播放，下一张的发音按钮可用 |
| 手动同步、断网、关闭上游、制造冲突 | 全部确认后提示成功。待确认时轻触提示。失败或有冲突时提示需处理。自动同步不触发应用触感 |
| 关闭操作触感并重启、开启减弱动态效果、启用 VoiceOver 和辅助大字号 | 开关保留，内容可滚动，评分名称和间隔可朗读，大字号评分切换单栏，减弱动态效果时取消缩放 |
| iPhone 下拉刷新并查看最近手表回报 | Bridge 状态独立刷新，手表统计由手表汇报。移除手机登录前需要确认 |

## Verification state

This configuration has been run on Codemagic (Xcode 26.4, mac_mini_m2) for the unsigned IPA workflow; the signed workflow still requires Apple developer certificates and matching profiles. It has not been validated on Apple hardware. Swift Linux checks do not validate SwiftUI, WatchConnectivity, generated Xcode project structure, simulator/device builds, or signatures. The WatchProbe script distinguishes simulator compilation from device-binary architecture checks; neither proves successful installation on an Apple Watch. Series 8 installation and a newer Watch installation still need real hardware and a signed build.
