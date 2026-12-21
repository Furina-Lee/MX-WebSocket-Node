# MX-WebSocket-Node

面向 Xboard 的独立 Linux 节点端。原版 `proxy-node` 接收客户端连接，节点端负责从面板获取配置和上报流量。支持 Linux amd64 和 arm64。其他代理协议应先在测试节点验证面板配置与原版二进制兼容。

## 20261221 内核兼容性

本次[内核发布](https://github.com/Furina-Lee/MX-WebSocket-Node/releases/tag/mx-node-20261221)包含五个可执行文件和一份 `SHA256SUMS`。更新前请确认架构，使用对应平台的文件。

| 系统 | 架构 | 更新方式 |
| --- | --- | --- |
| Linux | amd64、arm64 | 安装脚本和自动更新均已支持 |
| OpenBSD | amd64、arm64 | 手动替换对应的 `mx-proxy-node-openbsd-*`，已核对 ELF 格式和架构 |
| Windows | amd64 | 手动替换 `mx-proxy-node-windows-amd64.exe`，已核对 PE 格式和架构 |

- Linux 两种架构均在 Alpine 和 Debian 的隔离环境中验证了 MX 的 MC1、MundoRDP、WebSocket、XHTTP 监听和切换。测试使用模拟面板，未覆盖真实客户端端到端传输与计费。
- Linux 新内核在 MX 普通 TCP 配置下会以状态码 23 退出。请同时升级内核和 `mx_node.py`。节点端按内核 SHA-256 识别本版的两个 Linux 构建及 20261216 amd64 构建，仅对普通 TCP 节点启用同架构的 20261208 兼容内核。首次使用时需能访问 GitHub Releases，下载校验后缓存在实例状态目录的 `proxy-node-20261208`，该目录需允许执行文件。切回其余四种已验证的传输后自动使用新内核。
- 本版 Linux 内核在 MX 的 gRPC、HTTPUpgrade 测试配置中未启动成功。使用这两种传输的节点请先验证兼容性。OpenBSD 和 Windows 的文件未在对应系统试运行，Linux 安装器和自动更新器不适用于这两个系统。

## 选择部署方式

| 部署方式 | 适用场景 | 凭据 |
| --- | --- | --- |
| [A. 服务器管理一键安装](#a-服务器管理一键安装) | 一台机器由面板统一管理一个或多个节点 | 机器 ID 和机器 Token，由面板加入安装命令 |
| [B. 手动安装独立单节点](#b-手动安装独立单节点) | 节点独立部署，或单独测试 MX | 节点 ID 和面板服务端通信密钥 `api_key` |
| [C. 旧版 Docker Compose](#c-旧版-docker-compose) | 继续维护既有的旧版 Xboard-Node 容器 | 见旧版 Compose 文档 |

A、B 使用同一个安装脚本。单个面板在一台机器上管理多个节点时，使用 A。同一台机器连接不同面板时，为每个面板选择不同的 [节点实例名称](#同机连接多个面板)，各实例使用独立的服务和配置。

## 安装前检查

- **面板**使用已集成流量回执支持的 [Furina-Lee/Xboard 镜像](https://github.com/Furina-Lee/Xboard#docker-镜像)，确认已执行 `node_traffic_reports` 数据库迁移。WebSocket 为可选实时通道。启用时，反代应支持 `/ws` 升级；只用 HTTPS 时，节点也能同步配置并上报流量，无需对公网开放 `8076`。自编译旧版面板时，可先检查并应用 [面板补丁](xboard-panel.patch)，再重建面板并重启 WebSocket worker。补丁基于 Xboard 提交 `64b5e15`。
- **节点机**使用 Alpine Linux + OpenRC 或 systemd 发行版。需要 root 权限、Python 3 和 curl，并能访问面板 HTTPS、GitHub Raw、GitHub Releases 和 Python 依赖源。节点服务需要 Python 3.10 或更高版本。安装器可在旧版 Debian 的 Python 3.9 上完成引导，下面说明了运行环境的选择方式。
- **MX 内核**可以自动下载。安装器优先使用 `--binary /绝对路径/proxy-node` 指定的文件，或按顺序查找当前目录的 `proxy-node`、`/opt/proxy-node/proxy-node`、`/usr/local/bin/mx-proxy-node`、`/usr/local/bin/proxy-node`。找不到本地内核时，安装器根据 `uname -m` 自动下载并校验 SHA-256。本版 `x86_64` 和 `aarch64` 分别使用 20261221 的 Linux amd64 和 arm64 构建。所有来源都会检查 ELF 架构。
- **迁移**先备份旧配置，确认绑定端口及维护窗口。若旧 `xboard-node.service` 或 `proxy-node.service` 仍在运行，安装器会退出。停用旧服务会影响它管理的节点。已有本服务配置时，安装器会退出并保留配置。

## Debian 11 及其他 systemd 主机

安装器优先使用本机带 `venv`、`ensurepip`、`sqlite3` 和 `ssl` 的 Python 3.10+。如果默认的 `python3` 不满足要求，会继续查找已安装的其他兼容版本。

在 glibc 的 x86_64 和 aarch64 主机上，如果没有合适的解释器，安装器会下载 [Astral 的独立 CPython 3.13.18](https://github.com/astral-sh/python-build-standalone/releases/tag/20261215)，核对固定的 SHA-256 后解压至该实例安装目录。需要 `getconf`、`tar`、`gzip` 和 `sha256sum`。不会运行 APT、修改系统软件源或替换系统 Python。请保留安装目录中的 `.python-*`，当前虚拟环境和后续依赖升级都要用到它。此解释器版本由安装器固定，不随 MX 内核自动更新。

如果旧安装命令在安装 `python3-venv` 时出现 404，可从面板重新复制默认安装命令执行。此阶段尚未写入服务配置。无需更改软件源、重置机器凭据或指定新实例名。机器认证通过但显示 0 个节点时，普通安装仍可继续，随后在面板绑定并启用节点。旧服务迁移仍要求至少有一个已启用的节点。

[Debian 11 的官方长期支持](https://www.debian.org/releases/bullseye/)已于 2026 年 8 月 31 日结束。独立解释器仅解决节点依赖，建议安排系统升级。

## Alpine Linux（OpenRC）

适用于已启动 OpenRC 的 amd64 / arm64 主机。使用当前 Xboard 生成的命令，直接在 root 的 ash 中执行即可。普通用户需有 sudo 或 doas 权限。手动安装时先执行 `apk add --no-cache bash curl ca-certificates git`，再以 root 运行 B 中的命令，省略 sudo。安装器使用 apk 补齐依赖，使用独立 Python 虚拟环境，以 mxnode 账号运行并加入 default 运行级别。

```sh
rc-service mx-websocket-node status
rc-service mx-websocket-node restart
tail -f /var/log/mx-websocket-node.log
```

命名实例如 `--instance hk` 使用 `mx-websocket-node-hk` 作为服务名和日志文件名的前缀。升级时以 root 执行下方升级命令并省略 sudo。旧 systemd 服务迁移选项不适用于 OpenRC。未运行 OpenRC 的精简容器不适用。

## A. 服务器管理一键安装

1. 在 Xboard「服务器管理」创建或选择机器，把要运行的节点绑定到该机器并启用。
2. 在「系统配置 → 节点设置」确认安装地址指向下方地址。清除旧版本覆盖。需要固定版本时，只使用包含本安装脚本及配套文件的标签或提交。

   ```text
   https://raw.githubusercontent.com/Furina-Lee/MX-WebSocket-Node/dev/install.sh
   ```

3. 在「服务器管理」打开目标机器的详情并复制安装命令。在节点机运行。全新机器会自动下载 MX 内核。命令会包含 `--mode machine`、`--panel`、`--token` 和 `--machine-id`，因此无需另行输入节点 ID 或服务端通信密钥。
4. 安装器会先验证机器凭据，再安装并启动节点服务。运行中自动发现该机器下启用的节点，并在 WebSocket 可用时复用一条连接。WebSocket 不可用时，节点会改走面板 HTTPS。

复制的安装命令含机器 Token。请只在自己的节点机执行，分享日志或截图前遮住 Token。

## B. 手动安装独立单节点

先在面板创建一个独立部署的 MX 节点，记下节点 ID。运行以下命令。已有本地内核时，可以追加 `--binary /绝对路径/proxy-node`。

```bash
git clone --branch dev --depth 1 https://github.com/Furina-Lee/MX-WebSocket-Node.git
cd MX-WebSocket-Node
sudo bash install.sh
```

按提示填写面板 HTTPS 地址、节点 ID、面板服务端通信密钥 `api_key`。密钥输入不回显。此模式使用面板的**服务端通信密钥**，机器 Token 用于 A 的机器模式。

## C. 旧版 Docker Compose

已有旧版 Xboard-Node 容器的站点，继续使用 [`compose` 分支的维护说明](https://github.com/Furina-Lee/MX-WebSocket-Node/blob/compose/README.md)。该分支使用原有 `ghcr.io/furina-lee/xboard-node:v1.13-furina.7` 镜像。要部署此 README 的新版独立节点，使用 A 或 B。

## 同机连接多个面板

在每个 Xboard 面板的「系统配置 → 节点设置」填写不同的「节点实例名称」，再从「服务器管理」复制安装命令。也可手动追加 `--instance airport-a`。名称使用 1–32 个小写字母、数字或连字符，首字符须为字母或数字。

命名实例使用 `mx-websocket-node@airport-a.service`、`/etc/mx-websocket-node/airport-a.json` 和 `/var/lib/mx-websocket-node-airport-a/`。程序安装到 `/opt/mx-websocket-node/airport-a/`。请在各面板分配互不冲突的监听地址和端口。留空时使用默认服务和配置。同名 unit 已加载或配置文件已存在时，安装器会退出。同一台机器上的并行安装会排队执行。

管理命名实例时，带上完整服务名：

```bash
sudo systemctl status mx-websocket-node@airport-a.service
sudo systemctl restart mx-websocket-node@airport-a.service
sudo journalctl -u mx-websocket-node@airport-a.service -f
```

## 从旧 Xboard-Node 一键迁移

适用于同一台 Linux 机器上正在运行的 `xboard-node.service`，并使用新版 Xboard 面板的机器管理。先确认要迁移的节点都已绑定到该机器且已启用，协议与当前 `proxy-node` 兼容。记录原节点的监听端口。已有 Docker Compose 节点须先安排停止旧容器，随后使用 [机器一键安装](#a-服务器管理一键安装)。

**执行方法**：在面板「服务器管理」复制该机器的新版安装命令，在末尾追加 `--migrate-xboard-node`，例如：

```bash
curl -fsSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/Furina-Lee/MX-WebSocket-Node/dev/install.sh | sudo bash -s -- --mode machine --panel 'https://panel.example.com' --token '<机器 Token>' --machine-id 28 --migrate-xboard-node
```

使用实际面板地址、机器 Token 和机器 ID。无法自动下载时，追加 `--binary /path/to/proxy-node` 使用对应架构的本地内核。

脚本在旧服务仍在线时验证机器配置、准备新程序和 Python 依赖，再短暂停用旧服务。新服务须在验收窗口内启动面板分配的所有节点，否则脚本会尝试恢复旧服务。成功后停止并取消旧服务的开机启动，保留旧程序和配置。旧服务独有的本地证书及自定义内核参数不会自动搬迁，请事先核对。启动日志只能确认进程已加载配置，迁移后仍须刷新订阅、实际下载并核对计费。

如需手动回滚，在节点机执行：

```bash
sudo systemctl disable --now mx-websocket-node
sudo systemctl start xboard-node
```

如果旧服务迁移前设为开机启动，回滚后再执行 `sudo systemctl enable xboard-node`。保留新版的配置和状态目录，方便再次切换并保留待上报记录。

## 自动更新

从 `dev` 全新安装时，使用安装器下载的官方 Linux 内核默认开启自动更新。原 Xboard「服务器管理」复制的命令可直接使用。如需关闭，在安装命令末尾加 `--no-auto-update`。指定非 dev 版本、使用 `--binary` 或检测到本地内核时不会默认开启。

### 已安装的节点

在节点机以 root 执行一次下面两行，无需重装或重新填写机器 Token。非 root 用户可以在第二行的 bash 前加 sudo。命名实例在末尾加 `--instance airport-a`，每个实例分别启用。

```sh
upgrade=$(curl -fsSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/Furina-Lee/MX-WebSocket-Node/refs/heads/dev/upgrade.sh) &&
bash -c "$upgrade" -- --enable-auto
```

启用操作仅写入本机更新脚本和定时任务。首次检查在启动任务后约 5–20 分钟，之后约每 6 小时检查一次。旧安装通过 GitHub 正式版的内核 SHA-256 识别版本。无法识别时停止并保留原文件，待管理员确认版本。

### 管理任务

默认实例以 root 执行以下命令。命名实例把路径改成 `/opt/mx-websocket-node/airport-a/upgrade.sh`，同时在末尾加 `--instance airport-a`。

```sh
# 查看本地版本和定时任务状态
bash /opt/mx-websocket-node/upgrade.sh --status
# 只查询最新正式版
bash /opt/mx-websocket-node/upgrade.sh --check
# 关闭或重新启用
bash /opt/mx-websocket-node/upgrade.sh --disable-auto
bash /opt/mx-websocket-node/upgrade.sh --enable-auto
```

- systemd 使用 `mx-node-update.timer`，日志用 `journalctl -u mx-node-update.service -n 50` 查看。Alpine 使用独立的 OpenRC 服务 `mx-node-update`，日志位于 `/var/log/mx-node-update.log`。命名实例的任务名为 `mx-node-update-airport-a`。
- 只跟踪本仓库发布的正式 `mx-node-YYYYMMDD` 和数字修订版。忽略草稿、预发布、文件不全的版本和普通分支提交。版本相同或更旧时不重启，已停用的节点保持停止。默认安装和升级使用各实例程序目录内的 `.mx-release` 记录版本及内核哈希。
- 发现新版后，先校验内核、发行标签中的 Python 文件和依赖清单，再备份并重启。启动检查失败时尝试恢复旧版并暂停该版本的自动重试。网络故障或文件校验失败时不切换，下次定时检查会重试。升级会短暂中断该实例的连接。备份保存在 `/var/backups/mx-node-update.*`，请按需清理。
- 自动更新不执行远端分支的升级脚本。再次运行上面的启用命令可刷新本地更新器。需要长期固定版本时先关闭自动更新，再手动指定版本。

## 更新已安装的新版节点

在已安装 MX-WebSocket-Node 的 Linux 节点机运行。脚本会检查最新的正式发行版，已是同版或更新版本则直接退出，按系统架构下载内核，核验 SHA-256，备份现有程序，再重启指定实例。如果依赖清单有变化，脚本会先准备新版 Python 环境。启动检查失败时会尝试恢复备份。现有配置、机器凭据和状态目录会保留。

```bash
upgrade=$(curl -fsSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/Furina-Lee/MX-WebSocket-Node/dev/upgrade.sh) &&
sudo bash -c "$upgrade" --
```

命名实例在最后一行追加 `--instance airport-a`。需要手动重装或回退到指定版本时追加 `--version mx-node-20261208`，也可同时使用两个参数。升级会短暂断开该实例的连接。

自动更新识别形如 `mx-node-YYYYMMDD` 或 `mx-node-YYYYMMDD.1` 的正式 GitHub Release。每个发行版需在对应 Git 标签包含 `mx_node.py`、`machine.py`、`requirements.txt`，并上传 `SHA256SUMS` 和本次更新的 Linux 内核。更新器按架构选择带 GitHub SHA-256 摘要的正式版，跳过缺少本机架构的发行版。升级后可在 Xboard「服务器管理」查看负载，并用 `journalctl -u mx-websocket-node.service -n 50` 查看日志。命名实例请使用完整的 systemd 服务名。

## 协议与传输切换

机器模式通过节点发现跟踪同一节点的协议类型。切换协议类型时，会关闭旧进程再启动新进程。在同一协议内更换传输（如 MundoRDP 转 MC1）、监听端口或 TLS 设置时，节点会在收到 WebSocket 配置或下一次 HTTPS 配置查询后，仅重启该节点的 `proxy-node`。这会短暂断开该节点的现有连接。其他节点和流量上报队列继续运行。

独立模式的协议类型来自本地 `panel.node_type`。若要在它上面更换协议类型，还需要更新该字段。两种模式都支持同一协议内的传输、端口和 TLS 自动切换。

## 验收与维护

```bash
sudo systemctl status mx-websocket-node --no-pager
sudo journalctl -u mx-websocket-node -n 80 --no-pager
sudo ss -ltnup
```

- **配置与监听**：核对进程监听的端口是否与面板下发一致。在测试节点修改配置后，查看相应日志和实际监听，确认原版进程应用了变更。
- **机器负载**：机器模式启动后约一秒采样并通过 HTTPS 上报，之后每 60 秒上报 CPU、内存、交换空间、状态目录所在磁盘及非回环网卡进出速率。网速单位为字节/秒。即使没有绑定节点或 WebSocket 断开，仍可在 Xboard「服务器管理」查看负载。若一直显示暂无数据，查看 `Machine load report` 日志，确认机器 Token 有效且面板已执行机器负载表相关迁移。
- **计费**：有 WebSocket 时，日志应显示已连接并支持流量回执。仅使用 HTTPS 时，确认面板能访问 `/api/v2/server/report` 且没有持续的上报失败日志。用真实客户端选中测试节点访问目标并收到响应，再到面板确认账户流量入账。
- **连接失败**：机器模式先查节点是否绑定且启用、面板是否接受机器 Token。能登录但没有回执，再查面板镜像、数据库迁移和 `/ws` 反代。面板 WebSocket 使用独立主机或端口时，可在 `bridge.ws_url` 显式填写受信任的 `wss://` 地址。
- **配置文件**为 `/etc/mx-websocket-node/config.json`。证书字段见 [示例配置](config.example.json)。修改配置后执行 `sudo systemctl restart mx-websocket-node`。使用外部证书时，服务账号需能读取它。低端口可能需要额外的绑定权限。
- **运行数据**位于 `/var/lib/mx-websocket-node`，包括流量队列和子进程临时配置。升级或回滚时保留该目录。切回旧节点服务时，先停用新服务，再启用原先使用的旧服务。

## 实测连通和流量上报

1. 用测试账号刷新订阅，手动选中目标节点，确认显示的协议、传输、地址和端口匹配面板。验证网页能返回响应。
2. 记录测试账号的已用流量及节点倍率。用这个账号通过该节点完整下载一次约 10 MB 的 HTTPS 文件，随后停止代理流量。
3. 等待一个上报周期后刷新流量，按节点倍率比较增量。上传和协议开销也可能计入。再等一个周期确认没有重复增加同量级的流量。
4. 下载成功但没有入账时，按测试时间检查节点日志里的 `HTTPS traffic report` 错误或 WebSocket 回执能力，并核对面板的 `node_traffic_reports` 迁移。若只有延迟或 TCP 测试成功、网页仍超时，先检查节点实际加载的协议和传输，再查客户端握手。

## 通信与计费

节点通过 WebSocket 接收 `sync.config`，原版工作进程再从本机中继拉取配置，配置的拉取间隔为 10 秒。WebSocket 断开时改用面板 HTTPS 查询配置。用户列表、在线设备和状态走 HTTPS。

流量先写入本地 SQLite，通过 WebSocket 上报，收到计费回执后才从队列删除。断线补发沿用同一报告 ID。WebSocket 不可用或没有流量回执能力时，节点使用 `POST /api/v2/server/report`，沿用原报告 ID，收到 HTTPS 成功回执后再删除队列记录。两条发送路径按节点串行切换。若两条路径都不可用，流量留在本地队列。面板默认保留去重记录 7 天，若超过该窗口才补发已入账但未确认的记录，可能重复计费。子进程临时配置中的密钥仅用于本机中继。
