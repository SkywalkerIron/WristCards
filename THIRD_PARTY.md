# 第三方软件清单

项目源码按 AGPL-3.0-or-later 提供，见 [LICENSE](LICENSE)。下表为直接使用和锁定的 Python 包及构建工具。实际镜像底层操作系统、二进制 wheel 内含的组件仍以其发行方的版权声明为准。对外分发时需复核完整依赖和对应源代码提供方式。

| 组件 | 版本与许可 | 来源 |
| --- | --- | --- |
| Anki Python/Rust | 26.11，AGPL-3.0-or-later | [源码及内含 Rust 依赖](https://github.com/ankitects/anki/tree/26.11)，含 fsrs 6.6.2 |
| Swift-FSRS | 6.0.0，MIT | [原始提交](https://github.com/open-spaced-repetition/swift-fsrs/tree/74cb02977ba94dd505aa2a13149238b5f5d48a1b)，[版权声明](licenses/swift-fsrs-MIT.txt) |
| SQLite | Apple 系统库，Linux 测试 3.50.4，public domain | [SQLite](https://www.sqlite.org/copyright.html) |
| XcodeGen | 2.49.1，MIT，仅构建 | [源码](https://github.com/yonaskolb/XcodeGen/tree/2.49.1) |
| Python | 3.12.16 Linux、3.11.6 Windows，PSF | [Python](https://www.python.org/)，容器固定 Debian bookworm slim 摘要 |
| Swift | 6.2.3 Linux 测试，Apache-2.0 with Runtime Library Exception | [Swift](https://github.com/swiftlang/swift) |
| Apple 平台框架、SDK、Xcode | 构建环境提供，按 Apple 条款 | SwiftUI、WatchKit、WatchConnectivity、Security、AVFoundation、CryptoKit、Network |

## Python

以下按发行包元数据分组，版本以 [运行清单](backend/requirements.txt) 和 [测试清单](backend/requirements-dev.txt) 为准。

- MIT · annotated-doc 0.0.7、annotated-types 0.8.0、anyio 4.16.0、charset-normalizer 3.5.3、fastapi 0.121.3、h11 0.16.0、pydantic 2.14.4、pydantic_core 2.50.5、typing-inspection 0.4.5、urllib3 2.8.0、iniconfig 2.3.1、pluggy 1.7.0、pytest 8.4.2、PyYAML 6.0.3。
- BSD-3-Clause · click 8.5.1、idna 3.22、Markdown 3.11.4、protobuf 7.37.0、starlette 0.50.0、uvicorn 0.38.0、httpcore 1.0.9、httpx 0.28.1、psutil 7.1.3。
- BSD-2-Clause · decorator 5.3.2、Pygments 2.21.0。BSD · PySocks 1.7.1、colorama 0.4.6。
- Apache-2.0 · requests 2.34.2、distro 1.9.0（Linux）。Apache-2.0 OR BSD-2-Clause · packaging 26.4。
- MPL-2.0 · certifi 2026.11.20。MPL-2.0 AND (Apache-2.0 OR MIT) · orjson 3.13.0。PSF-2.0 · typing_extensions 4.16.0。

`fixtures/tone.mp3` 是本项目生成的 660 Hz 合成音。Anki 样本均为测试生成。glechic/anki-connect-server 仅用于源码调研，未纳入依赖。
