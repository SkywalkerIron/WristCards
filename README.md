# WristCards

Apple Watch 独立复习客户端、iPhone 管理端和单账号 Anki Bridge。当前源码 **0.2.1**。参见[本轮复查与验证](docs/REVIEW-0.2.1.md)和[升级、重装、MCP 与回退说明](docs/UPDATE-0.2.md)。

![Watch 圆形预览](docs/Watch-preview.png) ![iPhone 预览](docs/iPhone-preview.png)

**仅用合成数据验证。** 先升级后端再装客户端。0.1.1 的 Apple 构建结果仅适用于旧版。跨日离线评分可能进入冲突队列，重装前务必核对手表上传与 Anki 确认。

## 在 Windows 上试用

在仓库根目录使用 PowerShell 和 Python 3.11 / 3.12 x64。命令中的 `data` 必须尚不存在。

```powershell
py -3.11 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r backend\requirements-dev.txt
Set-Location backend
..\.venv\Scripts\python.exe -m pytest -q tests
..\.venv\Scripts\python.exe -m app.synthetic ..\data --count 100
$env:WC_DATA = (Resolve-Path ..\data).Path
$env:WC_PASSWORD_HASH = ..\.venv\Scripts\python.exe -m app.auth
$env:WC_ENABLE_WRITES = "synthetic-local"
..\.venv\Scripts\python.exe -m uvicorn app.main:app --host 127.0.0.1 --port 8765 --no-access-log --no-proxy-headers
```

在新终端执行 `Invoke-RestMethod http://127.0.0.1:8765/ready`。管理密码交互输入，至少 16 位。`synthetic-local` 只在有合成标记的隔离目录生效，最多确认到 `applied`。在模拟环境测试完整原生上游链路使用 `tests/test_roundtrip.py`，避免向日常账号导入测试数据。

## 开发入口

| 入口 | 用途 |
| --- | --- |
| [部署](docs/DEPLOYMENT.md) · [安全与恢复](docs/SECURITY.md) | Linux、群晖、反向代理、停机备份和隔离恢复 |
| [Apple](docs/APPLE.md) · [构建配置](codemagic.yaml) | XcodeGen、Codemagic、签名与架构检查 |
| [架构](docs/ARCHITECTURE.md) · [调度](docs/SCHEDULER.md) | Watch 本地数据库、队列、日界、扰动 |
| [协议](docs/SYNC_PROTOCOL.md) · [OpenAPI](docs/openapi.json) | 设备绑定、增量游标、幂等重试与冲突 |
| [研究](docs/RESEARCH.md) · [核心实验](docs/CORE.md) · [ADR](docs/adr/001-replay.md) | 版本依据与历史回放边界 |
| [验收报告](docs/TEST_REPORT.md) · [限制](docs/KNOWN_LIMITATIONS.md) · [进度](PROGRESS.md) | 实测数据、复现方法及待办 |

## Apple 客户端

在 Codemagic 手动启动 `apple-checks`，通过后再配置开发证书与两个匹配的描述文件，运行 `apple-development-ipa`。没有自动发布。客户端只接受受信任的 HTTPS 根地址，自动追加 `/api/v1`。手机登录后选择牌组、音频和同步偏好，再发送配对码。Watch 也能手动输入地址和短码，成功后使用自己 Keychain 中的设备凭证。

初次同步后核对已存卡片、跳过原因和音频进度。断网复习时先显示答案再评分。可连续撤销尚未尝试发送的评分。联网后打开同步页检查待确认和冲突。删除应用或撤销设备前先核对待确认记录，当前版本没有跨设备身份的离线历史迁移工具。

项目采用 [AGPL-3.0-or-later](LICENSE)，见 [第三方依赖](THIRD_PARTY.md)。与 Anki 官方产品无隶属关系。
