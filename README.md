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
| 登录保护 | 管理页与接口需密码；未登录只返回极简登录页；连续输错 4 次锁定来源 IP 24 小时；登录后可在页面内改密 |
| 机器状态 | CPU、内存、硬盘、负载、进程数、开机时间、本程序指标、网络流量（网络每秒刷新，其余每 3 秒） |
| 服务化 | 后台常驻、崩溃看门狗、配置持久化、开机自启、HTTPS（自带证书） |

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
浏览器打开 `http://<服务器IP>:61234/`，用密码登录。初始密码见 `status` 输出，或用 `./filebrowser reset-password` 自行重置。
```bash
./filebrowser status          # 查看状态、密码路径、日志位置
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
| `status` | 查看状态（PID / 端口 / 根目录 / 日志 / 自启状态） |
| `config` | 查看当前保存的全部配置 |
| `set-port <端口>` | 修改 HTTP 端口（默认 61234） |
| `set-https-port <端口>` | 修改 HTTPS 端口（默认 61235） |
| `set-root <目录>` | 修改数据根目录（默认 `$HOME/filebrowser_share`） |
| `set-ssl <证书.pem> <私钥.pem>` | 指定 HTTPS 证书与私钥；`none` 关闭 HTTPS |
| `reset-password [新密码]` | 重置管理密码（不给参数则随机生成），旧会话立即失效 |
| `enable-autostart` | 注册开机自启（systemd → cron @reboot → rc.local 三级回退） |
| `disable-autostart` | 取消开机自启 |
| `-p <端口>` | 兼容旧用法：等价 `set-port` 后启动 |
| `--help` / `--version` | 帮助 / 版本 |

> 开机自启指向当前可执行文件的**绝对路径**，请勿移动或删除该文件。日志位于 `~/.filebrowser_portable/service.log`。

---

## HTTPS

nginx 已编译 SSL / HTTP2 模块，提供证书即自动开启 HTTPS 站点（默认 61235），静态直链在 HTTP 与 HTTPS 下都走零拷贝发送。证书路径与 HTTPS 端口均持久化，重启后自动恢复。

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
- **访问码（sharecode）**：登录后可在页面内设置，之后本页打开的所有链接自动附带该参数，无需手动改 URL。

---

## 卸载与删除

卸载分三步：**停止服务 → 取消开机自启 → 删除文件**。按顺序执行即可彻底清除。

```bash
# 1. 停止服务（若正在运行）
./filebrowser stop

# 2. 取消开机自启（清理 systemd / cron / rc.local 三种注册）
./filebrowser disable-autostart

# 3. 删除程序本体
rm -f /path/to/filebrowser
```

以上只删程序与自启。运行环境缓存、配置、日志、认证数据在 `~/.filebrowser_portable/`，需单独删除：

```bash
rm -rf ~/.filebrowser_portable
```

> 若改过缓存目录（环境变量 `FB_CACHE_DIR`），删的是对应目录，例如 `rm -rf "$FB_CACHE_DIR"`。

**数据目录默认 `~/filebrowser_share`，里面是你上传的文件，卸载不会自动删除。** 确认不再需要后手动删除：

```bash
rm -rf ~/filebrowser_share
```

一键彻底清除（程序 + 缓存 + 默认数据目录，**数据不可恢复，请确认后执行**）：

```bash
./filebrowser stop && ./filebrowser disable-autostart && \
rm -f /path/to/filebrowser && \
rm -rf ~/.filebrowser_portable ~/filebrowser_share
```

> 若曾通过 `set-root` 改成其他数据目录，需把上面最后一行的 `~/filebrowser_share` 换成实际路径（可用 `./filebrowser config` 查看 `CFG_ROOT`）。若曾通过 `set-ssl` 指定过证书，证书在 `~/.filebrowser_portable/` 之外，按需单独删除。

---

## 从源码运行

```bash
cd filebrowser           # 源码目录
python3 -m venv .venv && . .venv/bin/activate
pip install flask
python3 server.py
```

默认监听 `0.0.0.0:8080`，浏览根目录为当前工作目录。平台版部署时由网关注入 `sharecode` 访问口令。

---

## 目录结构

```
filebrowser/
├── server.py            # Flask 后端：API、页面分流、安全响应头
├── auth.py              # 认证：PBKDF2 哈希、会话、IP 锁定
├── templates/
│   ├── login.html       # 未登录时的极简登录页
│   └── index.html       # 登录后的完整应用页
└── README.md
```

---

## 注意事项

1. 单个文件采用「自解压启动器 + 双架构内置运行时」实现，效果等价于一文件、零依赖、跨发行版；首次启动会解压约 100~120 MB 到缓存目录。
2. 仅支持 x86_64 / aarch64，不支持 32 位或 ARMv7。
3. 内置 Flask 开发服务器适合内网与个人使用；对外高并发场景建议前置网关策略。
4. HTTPS 需自备证书；不提供则仅 HTTP。
