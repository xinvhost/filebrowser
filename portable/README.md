# 便携单文件版 · 构建源码

本目录存放单文件版（`filebrowser`）的启动器与 nginx 配置源码。最终产物是一个自包含可执行文件：启动器脚本 + 双架构运行时载荷（内置 Python 3.12、Flask、nginx、应用代码）。

## 文件

| 文件 | 说明 |
|------|------|
| `launcher.sh` | 启动器：解压运行时、生成 nginx 配置、服务化守护、开机自启、全部管理命令 |
| `nginx.conf.tpl` | nginx 主配置模板（静态直连、反向代理、安全响应头） |
| `nginx_ssl_block.tpl` | HTTPS server 块模板 |

## 关键实现

- **按需解压**：启动器从自身二进制尾部读取内嵌 tar.gz 载荷，解压到缓存目录 `$HOME/.filebrowser_portable/<架构>/`，版本变化时自动重新解压。
- **服务化**：`__supervise` 监督进程 + 看门狗守护 nginx / Python；配置持久化到 `config.sh`；`enable-autostart` 支持 systemd / cron / rc.local。
- **配置解析**：`load_config()` 不 `source` 配置文件，而是逐行解析 `KEY=VALUE` 并只认白名单键（`CFG_ROOT` / `CFG_PORT` / `CFG_TLSPORT` / `CFG_TLS_CERT` / `CFG_TLS_KEY` / `CFG_AUTH`）；配置文件被替换成恶意内容也不会被执行。
- **后端仅监听回环**：Flask 走内部端口 `PUBLIC_PORT+10000`（默认 71234，超出 65535 时回落为 `20000+端口%10000`），并固定 `FB_BIND=127.0.0.1`，对外只暴露 nginx 的 HTTP / HTTPS 端口。
- **nginx 配置生成**：`gen_conf()` 把模板占位符替换为运行时路径与端口。**以 root 运行时会注入 `user root;`**——否则 nginx worker 默认降权为 `nobody`，无法穿越 `/root`（权限 700）写入上传临时文件，导致大文件上传返回 500、前端报「分片响应异常」。非 root 运行时无需该指令。默认即为该行为；如确需降权，显式设置 `FB_NGINX_USER=nobody`（启动器会实测该用户能否读 ROOT、写上传临时目录，不满足则自动回退 root）。
- **静态直连**：`location /` 用 `root + try_files` 命中真实文件后由 nginx `sendfile` 直接发送，未命中才回退 Flask；主动内容（HTML/SVG/JS 等）经 `map` 强制附件下载并加 `CSP: sandbox`。

## 与平台版应用代码的关系

单文件内嵌的 `app/`（`server.py`、`auth.py`、`templates/`）与本仓库根目录的同名文件**完全一致**。修改应用代码后，需同步更新载荷中的 `app/` 再重新打包。

## 单文件结构

```
launcher.sh + marker + amd64 载荷 + "\n" + marker + arm64 载荷
```

- marker：`__PYFB_ARCH_AMD64__`、`__PYFB_ARCH_ARM64__`
- 载荷：对应架构的 tar.gz，内含 `app/`、`python/`、`nginx/`

> 构建时需要预先准备好双架构运行时载荷（内置 Python / nginx / Flask）；本目录仅提供脚本与配置源码，不含体积较大的二进制运行时。
