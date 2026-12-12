# filebrowser — 便携单文件文件浏览器（nginx 高并发 + HTTPS）

一个**自包含可执行文件**：内置 nginx、Python 3.12 运行时、Flask 及全部依赖，目标机器无需安装任何软件，赋予执行权限即可运行。

它把「文件浏览 / 上传 / 下载 / 重命名 / 移动 / 远程下载」与「密码登录保护、免密直链分享、机器状态监控」整合在一个文件里；文件直链由 nginx 零拷贝发送（`sendfile` + 原生 Range），并发能力接近纯静态服务器。

---

## 功能特性

| 分类 | 说明 |
|------|------|
| 文件浏览 | 面包屑导航、目录/文件列表（大小、时间）、磁盘空间显示 |
| 上传 | 批量上传（多文件并发）、按原目录结构上传文件夹、大文件分片（8 MB/片）与断点续传 |
| 下载与直链 | 免密直链 `/目录/文件`（支持 `sharecode` 访问码、`dl=1` 强制下载、Range 断点续传） |
| 文件操作 | 新建目录、删除、重命名、**批量移动文件/文件夹到目标目录** |
| 远程下载 | 由服务端按 URL 拉取到指定目录，含 SSRF 防护、大小/超时设置、进度/速度显示、取消任务、刷新恢复队列 |
| 登录保护 | 管理页与接口需密码；未登录只返回极简登录页；连续输错 4 次锁定来源 IP 24 小时；登录后可在页面内改密（密码 4–64 位，不限字符构成） |
| 机器状态 | CPU、内存、硬盘、负载、进程数、开机时间、本程序指标、网络流量（网络每秒刷新，其余每 3 秒） |
| 服务化 | 后台常驻、崩溃看门狗、配置持久化、开机自启、HTTPS（需自备证书与私钥） |

---

## 支持平台

| 项目 | 说明 |
|------|------|
| CPU 架构 | x86_64（AMD64）、aarch64（ARM64），自动识别 |
| 系统 | CentOS 7+ / RHEL 7+、Ubuntu 14.04+、Debian 8+ 及更新版本 |
| 最低要求 | glibc ≥ 2.17；内存建议 ≥ 512 MB，磁盘约 120 MB（首次解压缓存） |

---
## 快速开始

以下整段可直接复制执行。

**① 一键安装 + 后台启动 + 开机自启**

```bash
curl -fL -o filebrowser https://github.com/xinvhost/filebrowser/releases/latest/download/filebrowser && chmod +x filebrowser && ./filebrowser enable-autostart && ./filebrowser start
```

> 上面命令以 root 运行、且 `latest` 是可变地址。若对完整性有要求，请先在 release 页面核对校验和再执行。

浏览器打开 `http://<服务器IP>:61234/`，用密码登录。初始密码在首次启动时随机生成，存放在缓存目录下的 `<arch>/auth/initial_password.txt`（`<arch>` 为 `amd64` 或 `arm64`；缓存目录默认 `~/.filebrowser_portable`，故默认路径为 `~/.filebrowser_portable/<arch>/auth/initial_password.txt`）。若通过 `FB_CACHE_DIR` 改过缓存目录，密码文件随之落到 `$FB_CACHE_DIR/<arch>/auth/initial_password.txt`；用 `./filebrowser doctor` 查看「认证目录」一项可确认真实位置。也可用 `./filebrowser reset-password` 自行重置。首次启动的日志会打印该文件路径，但不打印密码本身。
```bash
./filebrowser status          # 查看状态、端口、根目录与日志位置
```
首次启动会解压内置运行环境（约 100~120 MB，仅一次），之后秒级启动。

**② 一键指定端口、数据目录与密码**

```bash
./filebrowser set-port 9000 && \
./filebrowser set-root /data/share && \
./filebrowser reset-password '你的密码' && \
./filebrowser restart
```

**③ 一键启用 HTTPS**（用你自己的证书与私钥，HTTPS 默认端口 61235）

```bash
./filebrowser set-ssl /path/cert.pem /path/key.pem && \
./filebrowser set-https-port 9443 && \
./filebrowser restart
```

**④ 一键停用**

```bash
./filebrowser disable-autostart && ./filebrowser stop
```

---

## 管理命令

所有配置持久化到 `~/.filebrowser_portable/config.sh`，改配置时若服务正在运行会自动重启生效。

| 命令 | 说明 |
|------|------|
| `./filebrowser start` | 后台启动（默认行为，脱离终端常驻） |
| `stop` | 停止服务并回收全部子进程 |
| `restart` | 重启服务 |
| `status` | 查看状态（PID / 端口 / 根目录 / 日志 / 自启状态 / 熔断原因） |
| `logs` | 查看日志路径、大小与末 50 行 |
| `doctor` | 输出诊断信息（架构 / 端口 / PID 校验 / 自启 / 错误） |
| `config` | 查看当前保存的全部配置 |
| `set-port <端口>` | 修改 HTTP 端口（默认 61234） |
| `set-https-port <端口>` | 修改 HTTPS 端口（默认 61235） |
| `set-root <目录>` | 修改数据根目录（默认 `$HOME/filebrowser_share`） |
| `set-ssl <证书.pem> <私钥.pem>` | 指定 HTTPS 证书与私钥；`none` 关闭 HTTPS |
| `reset-password [新密码]` | 重置管理密码（不给参数则随机生成），旧会话立即失效；密码长度 4–64 位，不限字符构成 |
| `enable-autostart` | 注册开机自启（systemd → cron @reboot → rc.local 三级回退） |
| `disable-autostart` | 取消开机自启 |
| `uninstall` | 停止服务并移除自启（不删除数据目录） |
| `-p <端口>` | 兼容旧用法：等价 `set-port` 后启动 |
| `--help` / `--version` | 帮助 / 版本 |

> 开机自启指向当前可执行文件的**绝对路径**，请勿移动或删除该文件。日志位于 `~/.filebrowser_portable/service.log`。

端口：HTTP `61234`、HTTPS `61235`；此外 Flask 使用内部端口 `PUBLIC_PORT+10000`（默认 `71234`，超出 65535 时回落为 `20000+端口%10000`），仅监听 `127.0.0.1`、由 nginx 反向代理，无需对外开放。

### 可选环境变量

以下变量由应用层读取，在启动命令前给出即可（如 `FB_PRIVATE=1 ./filebrowser restart`）；经 systemd 自启时需自行在单元文件里补 `Environment=`。

| 变量 | 说明 |
|------|------|
| `FB_VERIFY_TLS=1` | 远程下载时校验证书。**默认关闭**：自签或过期证书的站点会直接下载失败；关闭时不校验对端证书，存在中间人风险，仅建议对自己指定的可信 URL 开启 |
| `FB_PRIVATE=1` | 免密直链也要求登录（默认为分享而关闭）。开启后静态直链一并交由后端鉴权，便携版与源码运行均生效 |
| `FB_BIND` | 后端监听地址，默认 `127.0.0.1`。便携版由启动器固定为回环、该变量不生效，仅在从源码运行时用于调整监听地址 |
| `MAX_UPLOAD_MB` | 单文件大小上限（默认 `65536`，即 64 GB） |
| `FB_CACHE_DIR` | 缓存目录（默认 `~/.filebrowser_portable`）；`HOME` 为空时必须显式设置 |

---

## HTTPS

nginx 已编译 SSL 模块，提供证书与私钥即自动开启 HTTPS 站点（默认 61235；未启用 HTTP/2），静态直链在 HTTP 与 HTTPS 下都走零拷贝发送。证书路径与 HTTPS 端口均持久化，重启后自动恢复。

```bash
./filebrowser set-ssl /path/cert.pem /path/key.pem   # 开启（运行中自动重启）
./filebrowser set-ssl none                           # 关闭，仅保留 HTTP
./filebrowser set-https-port 9443                    # 修改 HTTPS 端口
```

只有证书与私钥同时存在且可读时才启用 HTTPS。自签证书可工作，但浏览器会提示不受信任。

---

## 安全说明

- **完全隔离**：Web 只能访问数据根目录；源码、认证数据与 nginx 配置位于缓存目录内，Web 无法触达；点开头的隐藏文件/目录被拒绝访问。
- **登录隔离**：未登录仅下发极简登录页，不泄露任何应用代码或接口。
- **免密直链**：直链本身无需登录；HTML/SVG/XML/JS 等主动内容强制以附件下载并附 `CSP: sandbox`，避免脚本被滥用。
- **路径与传输校验**：拒绝路径穿越、同名覆盖、软链逃逸；远程下载含 SSRF 与 DNS 重绑定防护。
- **访问码（sharecode）**：由部署环境的网关校验。本服务负责在页面内设置该参数并自动附加到所有直链上，实际的准入判断由该环境的网关完成。
- **安全边界**：ROOT 内的文件默认**免密可读**，密码保护的是列表、变更与系统信息接口。不要把隐私文件放进 ROOT；需要私有请在启动前设置 `FB_PRIVATE=1`，或把服务限制在可信网络内。

---

## 卸载与删除

**停止服务 → 取消开机自启 → 删除文件 → 删除缓存、配置、日志、认证数据**

```bash
./filebrowser stop && ./filebrowser disable-autostart && rm -f /path/to/filebrowser && rm -rf ~/.filebrowser_portable && rm -rf filebrowser
```
> 若改过缓存目录（环境变量 `FB_CACHE_DIR`），删的是对应目录，例如 `rm -rf "$FB_CACHE_DIR"`。

**数据目录默认 `~/filebrowser_share`，里面是你上传的文件，卸载不会自动删除。** 确认不再需要后手动删除：

```bash
rm -rf ~/filebrowser_share
```

一键彻底清除所有（程序 + 缓存 + 默认数据目录，**数据不可恢复，请确认后执行**）：

```bash
./filebrowser stop && ./filebrowser disable-autostart && rm -f /path/to/filebrowser && rm -rf ~/.filebrowser_portable ~/filebrowser_share filebrowser
```

> 若曾通过 `set-root` 改成其他数据目录，需把上面最后一行的 `~/filebrowser_share` 换成实际路径（可用 `./filebrowser config` 查看 `CFG_ROOT`）。若曾通过 `set-ssl` 指定过证书，证书在 `~/.filebrowser_portable/` 之外，按需单独删除。

> 执行删除前，建议先跑一次 `./filebrowser config` 确认 `CFG_ROOT` / `CFG_AUTH` 的真实路径，避免误删其他目录；也可用 `./filebrowser uninstall` 只停服务、移除自启，数据目录保留待你自行确认。

---

## 从源码运行

```bash
cd filebrowser           # 源码目录
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
python3 server.py
```

默认监听 `127.0.0.1:8080`（可用 `PORT` / `FB_BIND` 修改），浏览根目录由 `ROOT` 指定，**默认 `/workspace`**，与启动时所在目录无关。平台版部署时由网关注入并校验 `sharecode` 访问口令。

---

## 目录结构

```
filebrowser/
├── server.py            # Flask 后端：API、页面分流、安全响应头
├── auth.py              # 认证：PBKDF2 哈希、会话、IP 锁定
├── templates/
│   ├── login.html       # 未登录时的极简登录页
│   └── index.html       # 登录后的完整应用页
├── portable/
│   ├── launcher.sh      # 单文件启动器：解压运行时、服务化、全部管理命令
│   ├── nginx.conf.tpl   # nginx 主配置模板
│   ├── nginx_ssl_block.tpl  # HTTPS server 块模板
│   └── README.md        # 便携版构建说明
└── README.md
```

---

## 注意事项

1. 单个文件采用「自解压启动器 + 双架构内置运行时」实现，效果等价于一文件、零依赖、跨发行版；首次启动会解压约 100~120 MB 到缓存目录。
2. 仅支持 x86_64 / aarch64，不支持 32 位或 ARMv7。
3. 内置 Flask 开发服务器适合内网与个人使用；对外高并发场景建议前置网关策略。
4. HTTPS 需自备证书；不提供则仅 HTTP。
