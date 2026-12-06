# filebrowser — 安全加固的 Web 文件浏览器

一个带应用层登录鉴权的 Web 文件浏览器：登录后可浏览目录、上传/下载、新建/删除/重命名/移动文件与目录，支持大文件分片上传与断点续传、远程下载、机器状态监控；文件直链免登录，便于对外分享。

提供两种运行形态：

- **便携单文件版**：内置 nginx + Python + Flask，零依赖、后台常驻、支持 HTTPS 与开机自启（见根目录 `使用说明.md`）。
- **源码版**：仅依赖 Flask，可直接用 Python 运行，便于二次开发。

---

## 功能特性

| 功能 | 说明 |
|---|---|
| 目录浏览 | 面包屑导航、返回上级、文件夹进入、实时文件列表（大小/时间）、磁盘空间 |
| 文件直链 | 静态风格路径 `/目录/文件`，免登录，支持 Range 与 `dl=1` 强制下载；单文件版由 nginx 零拷贝发送 |
| 上传 | 批量上传（多文件并发）、按原目录结构上传文件夹、小文件单请求、超过 16 MB 自动分片（8 MB/片）、断点续传与进度控制 |
| 远程下载 | 服务端按 URL 拉取到指定目录，含 SSRF 防护、大小/超时设置、进度/速度显示、取消任务、刷新恢复队列 |
| 文件操作 | 新建/删除目录、删除/重命名文件、**批量移动**文件与文件夹 |
| 机器状态 | CPU、内存、硬盘、负载、进程数、开机时间、程序指标、网络流量（网络每秒刷新，其余每 3 秒） |
| 登录鉴权 | 管理页与接口需密码；未登录只返回极简登录页；连续输错 4 次锁定来源 IP 24 小时；登录后可在页面改密 |
| 访问码 | 页面内设置 sharecode，此后本页所有链接自动附加该参数 |

---

## 目录结构

```
filebrowser/
├── server.py            # Flask 后端：全部 API、页面分流、安全响应头
├── auth.py              # 认证：PBKDF2 哈希、会话、IP 锁定
├── templates/
│   ├── login.html       # 未登录时下发的极简登录页
│   └── index.html       # 登录后下发的完整应用页
└── README.md
```

认证数据目录（默认 `~/.fb_auth`，位于可浏览根目录之外）保存密码哈希、会话、失败记录与远程下载配置。

---

## 快速开始

### 一键启动命令

**单文件版**（先下载 release 中的 `filebrowser`）：

```bash
chmod +x filebrowser && ./filebrowser && ./filebrowser status
# 开机自启：./filebrowser enable-autostart
# 改端口：  ./filebrowser -p 9000
# HTTPS：   ./filebrowser set-ssl /path/cert.pem /path/key.pem
```

**源码版**：

```bash
python3 -m venv .venv && . .venv/bin/activate && pip install flask && python3 server.py
```

浏览器打开 `http://127.0.0.1:8080/`。首次启动会在日志打印随机初始密码，并写入认证数据目录下的 `initial_password.txt`。

---

## 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PORT` | `8080` | 监听端口 |
| `ROOT` | 当前工作目录 | 可浏览/可分享的根目录 |
| `AUTH_DATA_DIR` | `~/.fb_auth` | 认证数据目录，**必须位于 ROOT 之外** |
| `FB_XACCEL` | `0` | 设为 `1` 时由前置 nginx 通过 `X-Accel-Redirect` 零拷贝发送文件 |

自定义示例：

```bash
PORT=9000 ROOT=/data/share AUTH_DATA_DIR=~/.my_fb_auth python3 server.py
```

> **认证数据目录绝不能放进 `ROOT`**，否则会被免密文件接口读取。反向代理需透传 `Cookie` / `Set-Cookie`，并保留（而非覆盖）客户端 `X-Forwarded-For` 头。若网关限制了单请求体大小，需相应下调前端 `CHUNK_SIZE`（默认 8 MB）。

---

## API 接口参考

管理接口需登录会话 Cookie；直链与鉴权状态接口免登录。业务错误以 HTTP 200 + `{"ok":false,"error":"..."}` 返回，401/403/404 用于鉴权与资源不存在。

| 接口 | 方法 | 鉴权 | 说明 |
|---|---|---|---|
| `/` | GET | 按会话分流 | 未登录发登录页，已登录发应用页 |
| `/api/auth/state` | GET | 否 | 返回 `authed`/`locked`/`remaining` |
| `/api/auth/login` | POST | 否 | 登录，设置会话 Cookie |
| `/api/auth/logout` | POST | 是 | 退出 |
| `/api/auth/change_password` | POST | 是 | 改密，其他会话失效 |
| `/<目录>/<文件>` | GET | 否 | 静态风格文件直链，支持 Range 与 `dl=1` |
| `/api/file` | GET | 否 | 旧版直链接口，保留兼容 |
| `/api/list` | GET | 是 | 列出目录（过滤受保护项） |
| `/api/disk` | GET | 是 | 磁盘空间 |
| `/api/system_info` | GET | 是 | 机器状态（CPU/内存/负载/开机时间/程序指标） |
| `/api/network_info` | GET | 是 | 网络流量（实时速度与累计流量） |
| `/api/mkdir` | POST | 是 | 新建目录 |
| `/api/mkdirs` | POST | 是 | 批量创建目录（供文件夹上传） |
| `/api/delete` / `/api/rmdir` | POST | 是 | 删除文件 / 递归删除目录 |
| `/api/rename` | POST | 是 | 重命名文件/目录 |
| `/api/dirtree` | GET | 是 | 可移动到的目录列表 |
| `/api/move` | POST | 是 | 批量移动，先全量校验再逐项执行 |
| `/api/upload` 系列 | POST | 是 | 小文件上传、分片写入/查询/合并/放弃 |
| `/api/remote_download*` | POST/GET | 是 | 提交任务、查询进度、列出/取消、参数配置 |

---

## 安全设计

- **登录前零信息泄露**：未登录只下发极简登录页，不暴露任何应用代码或接口。
- **路径边界**：所有路径经服务端校验，拒绝越界、隐藏/受保护目录、软链逃逸；敏感目录位于 `ROOT` 之外。
- **会话与口令**：PBKDF2-HMAC-SHA256（20 万轮）加盐存储；HttpOnly Cookie；失败次数按真实 IP 统计并锁定。
- **免密直链防护**：HTML/SVG/XML/JS 等主动内容强制以附件下载并附 `CSP: sandbox`，避免脚本被滥用。
- **远程下载防护**：仅公网 http/https；逐跳复检重定向；拒绝内网与云元数据地址；固定解析 IP 直连以防 DNS 重绑定。
- **批量移动两阶段**：先全量校验（越界、隐藏、自包含循环、同名覆盖、软链逃逸、数量上限），全部通过后才执行，避免部分移动。

安全参数集中在 `auth.py` 顶部：`MAX_FAILS`（4）、`LOCK_SECONDS`（86400）、`SESSION_TTL`（604800）、`PBKDF2_ROUNDS`（200000）。

---

## 运维

- **重置密码**：删除认证数据目录下的 `auth.json` 后重启，会生成新的随机初始密码；或用单文件版 `reset-password` 命令。这会清空所有会话与 IP 锁定记录。
- **解除 IP 锁定**：默认 24 小时自动解除；紧急时清空 `auth.json` 的 `fails` 字段后重启。
- **备份**：备份 `ROOT` 数据目录与认证数据目录两部分。

### 常见问题

- **登录后刷新又回登录页？** 确认浏览器允许 Cookie，且反向代理正确透传 `Set-Cookie`。
- **文件直链 404？** 路径须相对 `ROOT`，且不属于源码目录或隐藏路径（这些被有意拦截）。
- **大文件上传报网络错误？** 多为网关请求体上限，调小前端 `CHUNK_SIZE`。
- **远程下载提示非公网地址？** 这是 SSRF 防护，只支持公网可访问的 http/https 直链。

---

## 边界说明

免密直链是设计需求（便于分享），因此所有敏感数据必须放在 `ROOT` 之外。本项目面向受控分享场景，未实现多用户与权限分级；如需多租户需另行扩展鉴权模型。
