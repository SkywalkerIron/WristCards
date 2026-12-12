> 当前源码为 0.2.0。请先看[本版变更与验证边界](UPDATE-0.2.md)。以下保留 0.1.1 的设计和历史记录。

# 部署指南

## 单容器合成验证

环境为 Linux x86_64 或相同架构群晖 Container Manager，需 Docker Compose v2。仓库根目录操作。已测 Docker Engine 镜像和容器，未在群晖或 Compose CLI 上运行。只用新目录；如 data 已存在，停下核对来源，不能重新初始化。目录权限需允许 UID/GID 10001 读写。以下命令在 Linux 仅创建全新专用目录。

```bash
test ! -e data && test ! -e .env || exit 1
umask 077
docker build -t wristcards-bridge:0.1.1 ./backend
docker run --rm -it --network none wristcards-bridge:0.1.1 python -m app.auth
cp .env.example .env
# 在权限受限的编辑器中将上一步验证值写入 WC_PASSWORD_HASH
mkdir -m 700 data
sudo chown 10001:10001 data
docker compose run --rm --no-deps bridge python -m app.synthetic /data/lab --count 100
```

上面创建的集合位于 `/data/lab`。首次运行之前在 .env 设置 `WC_DATA=/data/lab`，若要在合成集合中实际回放评分可设 `WC_ENABLE_WRITES=synthetic-local`。保持 `WC_ANKI_URL` 和 `WC_ANKI_USER` 为空。手机和手表会提示上游未启用。本地应用的记录保持 applied，不能显示为已同步上游。

```bash
docker compose up -d --no-build
curl -fsS http://127.0.0.1:8765/ready
docker compose ps
docker compose stop bridge
```

也可从交付包加载已构建镜像，用 `docker load -i WristCards-bridge-0.1.1-linux-amd64.tar.gz` 代替 docker build。镜像已带 wristcards-bridge:0.1.1 标签。群晖请在专用共享文件夹中创建项目，映射同一数据目录，核对 10001 ACL，使用本机回环端口。实际磁盘、CPU 和内存数据见 [测试报告](TEST_REPORT.md)。单进程运行，禁止水平复制同一数据卷。

已有 0.1.0 的合成环境应先停机备份，保留原来的 .env、数据目录和 WC_DATA 路径，无需重新生成测试集合。升级版首次打开账本时自动增加按 revision 排序的索引，原有事件、游标和确认状态不变。启动后核对 /ready、版本号与待确认记录。

## 网络与 HTTPS

默认映射 127.0.0.1:8765。现有同主机 HTTPS 反代或 Tunnel 将专用主机名转到该地址。使用客户端信任的证书，保留 Authorization 和完整路径，禁用缓存、响应改写、请求体日志和认证重定向。建议代理读取超时覆盖集合扫描及原生媒体同步。禁止直接公布 8765 或跳过证书校验。手机填写类似 `https://cards.example.org` 的根地址，不能重复添加 API 前缀。此处未新增任何域名或隧道。

## 正式副本机制与停机条件

当前版本仅建议合成验证。现有 Anki 服务器保持独立运行，不挂载其目录。正式接入依赖 [独立备份与恢复](SECURITY.md)、受控测试账号验收、设备验证和明确的写入授权。通过后才考虑以下机制。

1. 单独运行 `python -m app.onboard --help`。工具需要 `WC_ANKI_URL`（HTTPS，末尾带 /）、`WC_ANKI_USER` 和 `WC_ANKI_SECRET_FILE`。密码由运行时私密挂载提供，只允许服务用户读取。Compose 默认未挂载该文件，需部署方另行以只读方式注入 `/run/secrets/anki`。环境变量不要携带密码。
2. 需显式提供 `--drill-backup`、`--drill-restore`、`--confirmed-existing-collection-backup` 和 `--download-into-new-directory`。先做恢复演练，再仅向不存在的独立目录下载。失败目录留待检查。程序无法替用户核实正式账号的备份。
3. 在隔离验证完成前不设置写入开关。正式副本不能复用合成目录。正常原生同步可能上传本地修改，因此只有 `verified-and-enabled` 与已验证来源匹配时才运行。遇 full_sync_required、冲突、时区变化或来源不符，应停下保留两边数据并复核，服务不会自动覆盖。
