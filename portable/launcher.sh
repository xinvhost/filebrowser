#!/bin/sh
# =============================================================================
#  文件浏览器 · Linux 便携单文件版（内置 nginx 高并发加速 + HTTPS + 服务化）
# -----------------------------------------------------------------------------
#  直接运行即后台常驻；机器重启后按已保存配置自动恢复（需先 enable-autostart）。
#
#  常用命令:
#    ./filebrowser                     后台启动（默认）
#    ./filebrowser stop                停止服务
#    ./filebrowser restart             重启服务
#    ./filebrowser status              查看运行状态
#    ./filebrowser set-port 9000       修改 HTTP 端口（默认 61234）
#    ./filebrowser set-https-port 9443 修改 HTTPS 端口（默认 61235）
#    ./filebrowser set-root /data/xxx  修改数据根目录
#    ./filebrowser set-ssl CERT KEY    指定 HTTPS 证书与私钥（none 为关闭）
#    ./filebrowser reset-password [新密码]  重置管理密码（不给则随机生成）
#    ./filebrowser enable-autostart    注册开机自启
#    ./filebrowser disable-autostart   取消开机自启
#    ./filebrowser -p 9000             兼容旧用法：等价于 set-port + 后台启动
#    ./filebrowser --help / --version
#
#  配置持久化在 $CACHE_BASE/config.sh（默认 ~/.filebrowser_portable/config.sh）。
# =============================================================================
set -eu

VERSION="2.1.0"
DEFAULT_PORT=61234
DEFAULT_TLSPORT=61235

# marker 分片构造，避免完整字面量出现在脚本正文中影响载荷定位
_M='__PYFB_'
M_AMD64="${_M}ARCH_AMD64__"
M_ARM64="${_M}ARCH_ARM64__"

show_help() {
    cat <<'EOF'
文件浏览器 · Linux 便携单文件版（服务化）

自包含：内置 nginx（静态零拷贝 + HTTPS）、Python 运行时、Flask 依赖、CA 证书与
前后端全部代码。目标机器无需安装任何软件。直接运行即在后台常驻运行。

用法:
  ./filebrowser                       后台启动（默认）
  ./filebrowser start                 后台启动
  ./filebrowser stop                  停止服务
  ./filebrowser restart               重启服务
  ./filebrowser status                查看状态（PID / 端口 / 根目录 / 日志）
  ./filebrowser config                查看当前保存的配置
  ./filebrowser set-port 9000         修改 HTTP 端口（默认 61234）
  ./filebrowser set-https-port 9443   修改 HTTPS 端口（默认 61235）
  ./filebrowser set-root /data/xxx    修改数据根目录（文件都在这个目录）
  ./filebrowser set-ssl CERT KEY      指定 HTTPS 证书 PEM 与私钥 PEM
  ./filebrowser set-ssl none          关闭 HTTPS（仅 HTTP）
  ./filebrowser reset-password [新密码]  重置管理密码；不给参数则随机生成并打印
  ./filebrowser enable-autostart      注册开机自启（systemd / cron / rc.local）
  ./filebrowser disable-autostart     取消开机自启
  ./filebrowser -p 9000               兼容旧用法：set-port 9000 后后台启动
  ./filebrowser --help / --version

架构: x86_64 (AMD64) / aarch64 (ARM64) 自动识别
系统: glibc >= 2.17（CentOS 7+、Ubuntu 14.04+、Debian 8+ 及更新）

运行机制:
  - 主程序由独立监督进程守护，nginx 与 Python 任一崩溃会自动拉起；
  - 关闭终端、退出 SSH 不影响服务（脱离终端后台运行）；
  - 所有设置在 config.sh 持久化，重启机器后按配置恢复（须先 enable-autostart）。

首次启动:
  1. 解压运行环境到缓存目录（约 100~120MB，仅一次）；
  2. 生成管理密码，写入 AUTH_DATA_DIR/initial_password.txt；
  3. 浏览器打开 http://<IP>:61234/ 输入密码使用；
  4. 文件直链 /<目录>/<文件> 由 nginx 直接发送，免登录、可高并发。

开机自启:
  enable-autostart 会按系统依次为：systemd（需 root）→ cron @reboot → /etc/rc.local。
  自启指向当前可执行文件的绝对路径，请不要移动/删除本文件，否则自启失效。

日志与 PID: ~/.filebrowser_portable/service.log、service.pid 等同目录。
EOF
}

# ---- 全局路径 ----
SELF=$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")
CACHE_BASE="${FB_CACHE_DIR:-${HOME:-/tmp}/.filebrowser_portable}"
# CACHE 在 detect_arch() 中按架构确定（ARCH 尚未设置，不能在此引用）
CONFIG="$CACHE_BASE/config.sh"
PIDF="$CACHE_BASE/service.pid"
FLASKPID="$CACHE_BASE/flask.pid"
NGINXPID="$CACHE_BASE/nginx.pid"
LOG="$CACHE_BASE/service.log"
METHOD_FILE="$CACHE_BASE/autostart.method"

mkdir -p "$CACHE_BASE" 2>/dev/null || true

# ---- 架构检测 ----
detect_arch() {
  m=$(uname -m 2>/dev/null || echo unknown)
  case "$m" in
    x86_64|amd64)   ARCH=amd64; MARKER="$M_AMD64" ;;
    aarch64|arm64)  ARCH=arm64; MARKER="$M_ARM64" ;;
    *)
      echo "[filebrowser] 不支持的 CPU 架构: $m" >&2
      echo "[filebrowser] 仅支持 x86_64(AMD64) 与 aarch64(ARM64)" >&2
      exit 1 ;;
  esac
  CACHE="$CACHE_BASE/$ARCH"
}

# ---- 运行环境二进制路径 ----
setup_paths() {
  PY="$CACHE/python/bin/python3.12"
  NGINX="$CACHE/nginx/sbin/nginx"
  NGINX_CONF="$CACHE/nginx/conf"
  if [ "$ARCH" = "arm64" ]; then
    NGINX_LOADER="$CACHE/nginx/lib/ld-musl-aarch64.so.1"
    NGINX_LIB="$CACHE/nginx/lib"
    nginx_run() { "$NGINX_LOADER" --library-path "$NGINX_LIB" "$NGINX" "$@"; }
  else
    nginx_run() { "$NGINX" "$@"; }
  fi
}

# ---- 按需解压 ----
ensure_extracted() {
  NEED=0
  if [ ! -x "$CACHE/python/bin/python3.12" ] || [ ! -x "$CACHE/nginx/sbin/nginx" ]; then
    NEED=1
  elif [ ! -f "$CACHE/.version" ] || [ "$(cat "$CACHE/.version" 2>/dev/null)" != "$VERSION" ]; then
    NEED=1
  fi
  if [ "$NEED" -eq 1 ]; then
    echo "[filebrowser] 首次运行或版本更新，正在解压 $ARCH 运行环境到 $CACHE ..." >&2
    OFF=$(LC_ALL=C grep -abo "$MARKER" "$SELF" | head -n 1 | cut -d: -f1 || true)
    if [ -z "$OFF" ]; then
      echo "[filebrowser] 错误：未找到内嵌运行环境，文件可能已损坏" >&2
      exit 1
    fi
    START=$((OFF + ${#MARKER}))
    mkdir -p "$CACHE"
    if [ "$ARCH" = "amd64" ]; then
      OFF2=$(LC_ALL=C grep -abo "$M_ARM64" "$SELF" | head -n 1 | cut -d: -f1 || true)
      if [ -z "$OFF2" ]; then
        echo "[filebrowser] 错误：未找到载荷边界，文件可能已损坏" >&2
        exit 1
      fi
      COUNT=$((OFF2 - OFF - ${#MARKER} - 1))
      tail -c +$((START + 1)) "$SELF" | head -c "$COUNT" | tar xz -C "$CACHE"
    else
      tail -c +$((START + 1)) "$SELF" | tar xz -C "$CACHE"
    fi
    echo "$VERSION" > "$CACHE/.version"
    echo "[filebrowser] 解压完成。" >&2
  fi
}

# ---- 配置读写 ----
load_config() {
  CFG_ROOT="${ROOT:-${HOME:-/tmp}/filebrowser_share}"
  CFG_PORT="$DEFAULT_PORT"
  CFG_TLSPORT="$DEFAULT_TLSPORT"
  CFG_TLS_CERT="${FB_TLS_CERT:-}"
  CFG_TLS_KEY="${FB_TLS_KEY:-}"
  CFG_AUTH="${AUTH_DATA_DIR:-}"
  if [ -f "$CONFIG" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG"
  fi
}

save_config() {
  "$PY" - "$CONFIG" "$CFG_ROOT" "$CFG_PORT" "$CFG_TLSPORT" \
        "$CFG_TLS_CERT" "$CFG_TLS_KEY" "$CFG_AUTH" <<'PYEOF'
import sys, os, shlex
out, root, port, tlsport, cert, key, auth = sys.argv[1:]
data = [
    ("CFG_ROOT", root), ("CFG_PORT", port), ("CFG_TLSPORT", tlsport),
    ("CFG_TLS_CERT", cert), ("CFG_TLS_KEY", key), ("CFG_AUTH", auth),
]
tmp = out + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    for k, v in data:
        f.write("%s=%s\n" % (k, shlex.quote(str(v))))
os.replace(tmp, out)
PYEOF
}

# ---- 解析与校验目录/端口 ----
resolve_all() {
  # ROOT
  ROOT_FINAL="${CFG_ROOT:-${HOME:-/tmp}/filebrowser_share}"
  mkdir -p "$ROOT_FINAL" 2>/dev/null || true
  CACHE_REAL="$(cd "$CACHE" 2>/dev/null && pwd -P || echo "$CACHE")"
  ROOT_FINAL="$(cd "$ROOT_FINAL" 2>/dev/null && pwd -P)" || {
    echo "[filebrowser] ROOT 目录不存在或不可访问: $ROOT_FINAL" >&2; exit 1; }
  case "$ROOT_FINAL/" in
    "$CACHE_REAL/"*)
      echo "[filebrowser] 出于安全，ROOT 不能是运行环境缓存目录或其子目录：$CACHE_REAL" >&2
      exit 1 ;;
  esac
  # AUTH
  AUTH_FINAL="${CFG_AUTH:-$CACHE/auth}"
  mkdir -p "$AUTH_FINAL" 2>/dev/null || true
  AUTH_REAL="$(cd "$AUTH_FINAL" 2>/dev/null && pwd -P || echo "$AUTH_FINAL")"
  case "$AUTH_REAL/" in
    "$ROOT_FINAL/"*)
      echo "[filebrowser] 出于安全，认证数据目录不能位于 ROOT 内：$AUTH_REAL" >&2
      exit 1 ;;
  esac
  # 端口
  PUBLIC_PORT="$CFG_PORT"
  case "$PUBLIC_PORT" in ''|*[!0-9]*)
    echo "[filebrowser] HTTP 端口配置非法: $PUBLIC_PORT" >&2; exit 1 ;; esac
  if [ "$PUBLIC_PORT" -lt 1 ] || [ "$PUBLIC_PORT" -gt 65535 ]; then
    echo "[filebrowser] HTTP 端口必须在 1~65535: $PUBLIC_PORT" >&2; exit 1; fi
  TLSPORT="$CFG_TLSPORT"
  case "$TLSPORT" in ''|*[!0-9]*)
    echo "[filebrowser] HTTPS 端口配置非法: $TLSPORT" >&2; exit 1 ;; esac
  if [ "$TLSPORT" -lt 1 ] || [ "$TLSPORT" -gt 65535 ]; then
    echo "[filebrowser] HTTPS 端口必须在 1~65535: $TLSPORT" >&2; exit 1; fi
  # TLS
  CERT="$CFG_TLS_CERT"; KEY="$CFG_TLS_KEY"
  TLS_ON=0
  if [ -n "$CERT" ] && [ -n "$KEY" ] && [ -f "$CERT" ] && [ -f "$KEY" ]; then TLS_ON=1; fi
  # Flask 内部端口
  INNER=$((PUBLIC_PORT + 10000))
  if [ "$INNER" -gt 65535 ]; then INNER=$((20000 + PUBLIC_PORT % 10000)); fi
}

# ---- 生成 nginx 运行时配置 ----
gen_conf() {
  mkdir -p "$CACHE/tmp" 2>/dev/null || true
  "$PY" - "$NGINX_CONF/nginx.conf.tpl" "$CACHE/nginx.runtime.conf" \
        "$NGINX_CONF/nginx_ssl_block.tpl" "$CACHE" "$NGINX_CONF" \
        "$ROOT_FINAL" "$PUBLIC_PORT" "$INNER" "$TLS_ON" "$CERT" "$KEY" "$TLSPORT" <<'PYEOF'
import sys, os
tpl, out, ssl_tpl, cache, nconf, root, port, inner, tls_on, cert, key, tlsport = sys.argv[1:]
s = open(tpl, encoding="utf-8").read()
# 以 root 运行时，nginx worker 默认降权到 nobody，无法穿越 /root(700) 写入
# client_body 上传临时文件、也无法读取 /root 下的静态直链文件，导致上传 500 /
# 直链失败。让 worker 与主进程同用户，root 部署即可正常上传与直链。
# 非 root 运行时 worker 本就是当前用户，无需该指令（加了也会被 nginx 忽略）。
if os.geteuid() == 0:
    s = "user root;\n" + s
s = (s.replace("__CACHE__", cache).replace("__NGINX_CONF__", nconf)
       .replace("__PORT__", port).replace("__ROOT__", root)
       .replace("__INNER__", inner).replace("__SSL_BLOCK__", ""))
if tls_on == "1":
    blk = open(ssl_tpl, encoding="utf-8").read()
    blk = (blk.replace("__TLSPORT__", tlsport).replace("__CERT__", cert)
               .replace("__KEY__", key).replace("__ROOT__", root)
               .replace("__INNER__", inner).replace("__CACHE__", cache))
    idx = s.rfind("}")
    s = s[:idx] + blk + "\n" + s[idx:]
open(out, "w", encoding="utf-8").write(s)
PYEOF
}

export_runtime() {
  SSL_CERT_FILE="${CACHE}/python/lib/python3.12/site-packages/certifi/cacert.pem"
  [ -f "$SSL_CERT_FILE" ] && export SSL_CERT_FILE REQUESTS_CA_BUNDLE="$SSL_CERT_FILE"
  export ROOT="$ROOT_FINAL" AUTH_DATA_DIR="$AUTH_FINAL"
  export FB_XACCEL=1
  export PORT="$INNER"
}

# ---- 端口就绪探测 ----
port_open() {
  "$PY" -c "import socket,sys; s=socket.socket(); r=s.connect_ex(('127.0.0.1',$1)); s.close(); sys.exit(0 if r==0 else 1)" 2>/dev/null
}

is_running() {
  [ -s "$PIDF" ] || return 1
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

# ---- 前台/监督模式真正跑服务 ----
run_server() {
  ensure_extracted
  load_config
  resolve_all
  gen_conf
  export_runtime
  echo $$ > "$PIDF"
  STOPFLAG="$CACHE_BASE/.stopping"
  rm -f "$STOPFLAG"
  tls_log="关闭"
  [ "$TLS_ON" -eq 1 ] && tls_log="启用(端口 $TLSPORT)"
  echo "[filebrowser] HTTP 端口: $PUBLIC_PORT   HTTPS: $tls_log  根目录: $ROOT_FINAL" >>"$LOG" 2>&1
  echo "[filebrowser] 管理密码见: $AUTH_FINAL/initial_password.txt" >>"$LOG" 2>&1

  start_flask() {
    # 用绝对路径启动，避免后台子 shell 工作目录不确定导致找不到 server.py
    ( cd "$CACHE/app" && exec "$PY" "$CACHE/app/server.py" ) >>"$LOG" 2>&1 &
    FLASK_P=$!
    echo "$FLASK_P" > "$FLASKPID"
  }
  # 精确清理本实例的所有 nginx 进程（按 /proc/<pid>/exe 指向的二进制比对，
  # 覆盖 master 被 SIGKILL 后 PPID=1 的孤儿 worker）
  kill_nginx_all() {
    ngxbin=$(readlink -f "$NGINX" 2>/dev/null || echo "$NGINX")
    for d in /proc/[0-9]*; do
      [ -r "$d/exe" ] || continue
      exe=$(readlink -f "$d/exe" 2>/dev/null || true)
      if [ "$exe" = "$ngxbin" ]; then
        pid=${d#/proc/}
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    sleep 0.3
    for d in /proc/[0-9]*; do
      [ -r "$d/exe" ] || continue
      exe=$(readlink -f "$d/exe" 2>/dev/null || true)
      if [ "$exe" = "$ngxbin" ]; then
        pid=${d#/proc/}
        kill -KILL "$pid" 2>/dev/null || true
      fi
    done
  }
  start_nginx() {
    # daemon 模式：nginx 自行后台化，master PID 写入 $CACHE/nginx.pid
    kill_nginx_all                          # 先清残留 worker，避免端口占用
    rm -f "$CACHE/nginx.pid"
    nginx_run -e "$CACHE/nginx-error.log" -c "$CACHE/nginx.runtime.conf" >>"$LOG" 2>&1 || true
    i=0
    while [ "$i" -lt 20 ]; do
      np=$(cat "$CACHE/nginx.pid" 2>/dev/null || true)
      [ -n "$np" ] && break
      i=$((i+1)); sleep 0.1
    done
    [ -n "$np" ] && echo "$np" > "$NGINXPID"
  }
  start_flask
  start_nginx

  nginx_master() { cat "$NGINXPID" 2>/dev/null || true; }

  cleanup() {
    trap - TERM INT EXIT
    touch "$STOPFLAG"                      # 通知看门狗停止拉起，避免竞态
    kill "$FLASK_P" 2>/dev/null || true
    # nginx -s stop 让 master 优雅停止并回收所有 worker
    nginx_run -e "$CACHE/nginx-error.log" -c "$CACHE/nginx.runtime.conf" -s stop 2>/dev/null || true
    np=$(nginx_master)
    if [ -n "$np" ] && kill -0 "$np" 2>/dev/null; then
      kill -TERM "$np" 2>/dev/null || true
      i=0; while kill -0 "$np" 2>/dev/null && [ "$i" -lt 20 ]; do i=$((i+1)); sleep 0.1; done
    fi
    kill_nginx_all                          # 兜底回收所有 worker，杜绝孤儿进程
    rm -f "$PIDF" "$FLASKPID" "$NGINXPID" "$STOPFLAG" "$CACHE/nginx.pid"
  }
  trap cleanup TERM INT EXIT

  # 看门狗：任一进程意外退出即拉起（nginx 用 nginx.pid 里的真实 master PID）
  while :; do
    [ -f "$STOPFLAG" ] && break            # 收到停止信号，退出看门狗循环
    if ! kill -0 "$FLASK_P" 2>/dev/null; then
      echo "[filebrowser] Python 进程退出，自动拉起..." >>"$LOG" 2>&1
      start_flask
    fi
    np=$(nginx_master)
    if [ -z "$np" ] || ! kill -0 "$np" 2>/dev/null; then
      echo "[filebrowser] nginx 进程退出，自动拉起..." >>"$LOG" 2>&1
      start_nginx
    fi
    sleep 3
  done
}

# ---- 后台启动 ----
cmd_start() {
  detect_arch; setup_paths; ensure_extracted
  if is_running; then
    echo "[filebrowser] 服务已在运行 (PID $(cat "$PIDF"))"
    return 0
  fi
  load_config; resolve_all
  rm -f "$PIDF" "$FLASKPID" "$NGINXPID" "$CACHE_BASE/.stopping"
  if command -v setsid >/dev/null 2>&1; then
    setsid "$SELF" __supervise >>"$LOG" 2>&1 < /dev/null &
  else
    nohup "$SELF" __supervise >>"$LOG" 2>&1 < /dev/null &
  fi
  i=0
  while [ "$i" -lt 60 ]; do
    [ -s "$PIDF" ] && break
    i=$((i+1)); sleep 0.2
  done
  i=0
  while [ "$i" -lt 100 ]; do
    if port_open "$PUBLIC_PORT"; then break; fi
    i=$((i+1)); sleep 0.2
  done
  echo "[filebrowser] 已后台启动。"
  cmd_status
}

# ---- 停止 ----
cmd_stop() {
  detect_arch; setup_paths
  touch "$CACHE_BASE/.stopping"             # 先让看门狗退出，杜绝拉起竞态
  if [ -s "$PIDF" ]; then
    p=$(cat "$PIDF" 2>/dev/null || true)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      kill -TERM "$p" 2>/dev/null || true    # 触发监督进程 cleanup，优雅停 nginx
      i=0
      while [ "$i" -lt 60 ]; do
        kill -0 "$p" 2>/dev/null || break
        i=$((i+1)); sleep 0.2
      done
      kill -KILL "$p" 2>/dev/null || true
    fi
  fi
  # 兜底：杀 Flask；nginx 用 -s stop 让 master 回收 worker，绝不单独 KILL master
  if [ -s "$FLASKPID" ]; then
    p=$(cat "$FLASKPID" 2>/dev/null || true)
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true
  fi
  if [ -x "$NGINX" ] && [ -f "$CACHE/nginx.runtime.conf" ]; then
    nginx_run -e "$CACHE/nginx-error.log" -c "$CACHE/nginx.runtime.conf" -s stop 2>/dev/null || true
  fi
  # 最后兜底：按 nginx.pid 停 master（daemon 模式 worker 由 master 回收）
  if [ -f "$CACHE/nginx.pid" ]; then
    np=$(cat "$CACHE/nginx.pid" 2>/dev/null || true)
    [ -n "$np" ] && kill -TERM "$np" 2>/dev/null || true
  fi
  rm -f "$PIDF" "$FLASKPID" "$NGINXPID" "$CACHE_BASE/.stopping" "$CACHE/nginx.pid"
  echo "[filebrowser] 已停止。"
}

# ---- 重启 ----
cmd_restart() {
  cmd_stop
  cmd_start
}

# ---- 状态 ----
cmd_status() {
  detect_arch; setup_paths
  load_config
  tls_desc="关闭"
  if [ -n "$CFG_TLS_CERT" ] && [ -n "$CFG_TLS_KEY" ] && [ -f "$CFG_TLS_CERT" ] && [ -f "$CFG_TLS_KEY" ]; then
    tls_desc="启用 (端口 $CFG_TLSPORT)"
  fi
  if is_running; then
    echo "[filebrowser] 状态: 运行中 (PID $(cat "$PIDF"))"
    echo "  HTTP 端口 : $CFG_PORT"
    echo "  HTTPS     : $tls_desc"
    echo "  数据根目录: $CFG_ROOT"
    echo "  证书      : ${CFG_TLS_CERT:-未设置}"
    echo "  日志      : $LOG"
  else
    echo "[filebrowser] 状态: 未运行"
    echo "  HTTP 端口 : $CFG_PORT    HTTPS: $tls_desc"
    echo "  数据根目录: $CFG_ROOT"
  fi
  if [ -f "$METHOD_FILE" ]; then
    echo "  开机自启  : 已启用 ($(cat "$METHOD_FILE"))"
  else
    echo "  开机自启  : 未启用"
  fi
}

# ---- 查看配置 ----
cmd_config() {
  detect_arch; setup_paths
  load_config
  echo "配置文件: $CONFIG"
  echo "  CFG_ROOT=$CFG_ROOT"
  echo "  CFG_PORT=$CFG_PORT"
  echo "  CFG_TLSPORT=$CFG_TLSPORT"
  echo "  CFG_TLS_CERT=${CFG_TLS_CERT:-}"
  echo "  CFG_TLS_KEY=${CFG_TLS_KEY:-}"
  echo "  CFG_AUTH=${CFG_AUTH:-（默认 $CACHE/auth）}"
}

# ---- 配置变更后续动作 ----
after_change() {
  echo "[filebrowser] 配置已保存到 $CONFIG"
  if is_running; then
    echo "[filebrowser] 服务正在运行，自动重启以应用新配置..."
    cmd_restart
  else
    echo "[filebrowser] 下次启动时生效（现在执行 start 即可）。"
  fi
}

valid_port() {
  case "$1" in ''|*[!0-9]*) echo "[filebrowser] 端口必须是数字: $1" >&2; exit 1 ;; esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || { echo "[filebrowser] 端口必须在 1~65535: $1" >&2; exit 1; }
}

cmd_set_port() {
  [ $# -ge 1 ] || { echo "用法: filebrowser set-port <端口>" >&2; exit 1; }
  valid_port "$1"
  detect_arch; setup_paths; ensure_extracted; load_config
  CFG_PORT="$1"; save_config; after_change
}

cmd_set_https_port() {
  [ $# -ge 1 ] || { echo "用法: filebrowser set-https-port <端口>" >&2; exit 1; }
  valid_port "$1"
  detect_arch; setup_paths; ensure_extracted; load_config
  CFG_TLSPORT="$1"; save_config; after_change
}

cmd_set_root() {
  [ $# -ge 1 ] || { echo "用法: filebrowser set-root <目录>" >&2; exit 1; }
  detect_arch; setup_paths; ensure_extracted; load_config
  mkdir -p "$1" 2>/dev/null || true
  newroot=$(cd "$1" 2>/dev/null && pwd -P) || { echo "[filebrowser] 目录不存在或不可访问: $1" >&2; exit 1; }
  CACHE_REAL="$(cd "$CACHE" 2>/dev/null && pwd -P || echo "$CACHE")"
  case "$newroot/" in
    "$CACHE_REAL/"*) echo "[filebrowser] 出于安全，ROOT 不能在缓存目录内: $CACHE_REAL" >&2; exit 1 ;;
  esac
  CFG_ROOT="$newroot"; save_config; after_change
}

cmd_set_ssl() {
  detect_arch; setup_paths; ensure_extracted; load_config
  if [ "$1" = "none" ] || [ $# -eq 0 ]; then
    CFG_TLS_CERT=""; CFG_TLS_KEY=""
    echo "[filebrowser] HTTPS 已关闭（仅 HTTP）。"
  else
    [ $# -ge 2 ] || { echo "用法: filebrowser set-ssl <证书.pem> <私钥.pem>  或  set-ssl none" >&2; exit 1; }
    [ -f "$1" ] || { echo "[filebrowser] 证书文件不存在: $1" >&2; exit 1; }
    [ -f "$2" ] || { echo "[filebrowser] 私钥文件不存在: $2" >&2; exit 1; }
    c=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    k=$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")
    CFG_TLS_CERT="$c"; CFG_TLS_KEY="$k"
    echo "[filebrowser] HTTPS 证书已设置。"
  fi
  save_config; after_change
}

cmd_reset_password() {
  detect_arch; setup_paths; ensure_extracted; load_config; resolve_all
  newpwd="${1:-}"
  out=$("$PY" - "$CACHE/app" "$AUTH_FINAL" "$newpwd" <<'PYEOF'
import sys, os, secrets
appdir, authdir, new = sys.argv[1:4]
sys.path.insert(0, appdir)
os.environ["AUTH_DATA_DIR"] = authdir
import auth
pwd = new if new else secrets.token_urlsafe(9)
store = auth._init_store()
store["salt"] = secrets.token_hex(16)
store["algo"] = "pbkdf2"
store["hash"] = auth._hash_pbkdf2(store["salt"], pwd)
store["sessions"] = {}
store["fails"] = {}
auth._write(store)
try:
    with open(auth.INIT_PWD_FILE, "w", encoding="utf-8") as f:
        f.write(pwd + "\n")
except Exception:
    pass
print("NEWPASSWORD=" + pwd)
PYEOF
)
  pwdval=$(printf '%s' "$out" | sed -n 's/^NEWPASSWORD=//p')
  echo "[filebrowser] 管理密码已重置。"
  echo "  新密码: $pwdval"
  echo "  已写入: $AUTH_FINAL/initial_password.txt"
  echo "  所有旧会话已失效，浏览器中需重新登录。"
}

cmd_enable_autostart() {
  detect_arch; setup_paths; ensure_extracted; load_config; resolve_all
  ok=0
  # 1) systemd（需 root）
  if [ "$(id -u)" = "0" ] && command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ] && [ -w /etc/systemd/system ]; then
    cat > /etc/systemd/system/filebrowser.service <<EOF
[Unit]
Description=FileBrowser Portable
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$SELF __run
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable filebrowser.service >/dev/null 2>&1 || true
    echo "systemd" > "$METHOD_FILE"
    echo "[filebrowser] 已注册 systemd 服务: filebrowser.service (开机自启)"
    ok=1
  fi
  # 2) cron @reboot
  if [ "$ok" -eq 0 ] && command -v crontab >/dev/null 2>&1; then
    tmp="$CACHE_BASE/cron.tmp"
    ( crontab -l 2>/dev/null || true ) | grep -v -F "$SELF start" > "$tmp" || true
    echo "@reboot $SELF start >/dev/null 2>&1" >> "$tmp"
    if crontab "$tmp" 2>/dev/null; then
      echo "cron" > "$METHOD_FILE"
      echo "[filebrowser] 已添加 cron @reboot 开机自启。"
      ok=1
    fi
    rm -f "$tmp"
  fi
  # 3) rc.local
  if [ "$ok" -eq 0 ] && [ -w /etc/rc.local ]; then
    tmp="$CACHE_BASE/rclocal.tmp"
    grep -v -F "$SELF start" /etc/rc.local > "$tmp" 2>/dev/null || true
    line="$SELF start >/dev/null 2>&1"
    # 插入到 exit 0 之前
    if grep -q '^exit 0' "$tmp" 2>/dev/null; then
      sed -i "s|^exit 0|$line\nexit 0|" "$tmp"
    else
      echo "$line" >> "$tmp"
    fi
    cp "$tmp" /etc/rc.local && chmod +x /etc/rc.local
    echo "rclocal" > "$METHOD_FILE"
    echo "[filebrowser] 已写入 /etc/rc.local 开机自启。"
    ok=1
    rm -f "$tmp"
  fi
  if [ "$ok" -eq 0 ]; then
    echo "[filebrowser] 无法自动注册开机自启（无 root 权限且无 crontab/rc.local 写权限）。" >&2
    echo "[filebrowser] 请手动添加计划任务: @reboot $SELF start" >&2
    exit 1
  fi
  echo "[filebrowser] 自启指向: $SELF （请勿移动或删除本文件）"
}

cmd_disable_autostart() {
  detect_arch; setup_paths; ensure_extracted
  method=""
  [ -f "$METHOD_FILE" ] && method=$(cat "$METHOD_FILE")
  if [ "$method" = "systemd" ] || { [ -z "$method" ] && [ "$(id -u)" = "0" ] && command -v systemctl >/dev/null 2>&1 && [ -f /etc/systemd/system/filebrowser.service ]; }; then
    systemctl disable filebrowser.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/filebrowser.service
    systemctl daemon-reload >/dev/null 2>&1 || true
    echo "[filebrowser] 已移除 systemd 开机自启。"
  fi
  if [ "$method" = "cron" ] || [ -z "$method" ]; then
    if command -v crontab >/dev/null 2>&1; then
      tmp="$CACHE_BASE/cron.tmp"
      ( crontab -l 2>/dev/null || true ) | grep -v -F "$SELF start" > "$tmp" || true
      crontab "$tmp" 2>/dev/null || true
      rm -f "$tmp"
      echo "[filebrowser] 已移除 cron 开机自启。"
    fi
  fi
  if [ "$method" = "rclocal" ] || [ -z "$method" ]; then
    if [ -w /etc/rc.local ]; then
      tmp="$CACHE_BASE/rclocal.tmp"
      grep -v -F "$SELF start" /etc/rc.local > "$tmp" 2>/dev/null || true
      cp "$tmp" /etc/rc.local 2>/dev/null || true
      rm -f "$tmp"
      echo "[filebrowser] 已移除 rc.local 开机自启。"
    fi
  fi
  rm -f "$METHOD_FILE"
  echo "[filebrowser] 开机自启已取消（服务本身不受影响）。"
}

# ---- 命令分发 ----
detect_arch
setup_paths
CMD=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)    show_help; exit 0 ;;
    --version)    echo "filebrowser-portable $VERSION"; exit 0 ;;
    -p)           [ $# -ge 2 ] || { echo "[filebrowser] -p 需要端口" >&2; exit 1; }
                  PORTVAL="$2"; shift 2 ;;
    -p=*)         PORTVAL="${1#-p=}"; shift ;;
    -*)           echo "[filebrowser] 未知参数: $1 （用 --help 查看）" >&2; exit 1 ;;
    *)            CMD="$1"; shift; break ;;
  esac
done

if [ -n "${PORTVAL:-}" ]; then
  valid_port "$PORTVAL"
  ensure_extracted
  load_config
  CFG_PORT="$PORTVAL"
  save_config
fi

case "${CMD:-start}" in
  start)             cmd_start ;;
  stop)              cmd_stop ;;
  restart)           cmd_restart ;;
  status)            cmd_status ;;
  config)            cmd_config ;;
  set-port)          cmd_set_port "$@" ;;
  set-https-port)    cmd_set_https_port "$@" ;;
  set-root)          cmd_set_root "$@" ;;
  set-ssl)           cmd_set_ssl "$@" ;;
  reset-password)    cmd_reset_password "$@" ;;
  enable-autostart)  cmd_enable_autostart ;;
  disable-autostart) cmd_disable_autostart ;;
  __supervise|__run) run_server ;;
  *)
    echo "[filebrowser] 未知命令: $CMD （用 --help 查看）" >&2
    exit 1 ;;
esac

# 单文件末尾拼接着双架构 tar.gz 二进制载荷；命令执行完必须显式退出，
# 否则 sh 会继续把二进制当脚本解析而报语法错误（run_server 为死循环不会走到这里）。
exit 0
