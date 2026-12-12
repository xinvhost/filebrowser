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
#    ./filebrowser logs                查看日志路径、大小与末 50 行
#    ./filebrowser doctor              输出诊断信息（贴图求助用）
#    ./filebrowser set-port 9000       修改 HTTP 端口（默认 61234）
#    ./filebrowser set-https-port 9443 修改 HTTPS 端口（默认 61235）
#    ./filebrowser set-root /data/xxx  修改数据根目录
#    ./filebrowser set-ssl CERT KEY    指定 HTTPS 证书与私钥（none 为关闭）
#    ./filebrowser reset-password [新密码]  重置管理密码（不给则随机生成）
#    ./filebrowser enable-autostart    注册开机自启
#    ./filebrowser disable-autostart   取消开机自启
#    ./filebrowser uninstall           停服务 + 移除自启（不删数据目录）
#    ./filebrowser -p 9000             兼容旧用法：等价于 set-port + 后台启动
#    ./filebrowser --help / --version
#
#  配置持久化在 $CACHE_BASE/config.sh（默认 ~/.filebrowser_portable/config.sh）。
# =============================================================================
set -eu
# 缓存目录里有 auth.json、初始密码、会话状态：一律只给属主读写，
# 避免其它本地用户读到管理密码或篡改配置文件。
umask 077

VERSION="2.2.0"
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
  ./filebrowser status                查看状态（PID / 端口 / 根目录 / 日志 / 熔断原因）
  ./filebrowser logs                  查看日志路径、大小与末 50 行
  ./filebrowser doctor                输出诊断信息（架构 / 端口 / PID 校验 / 自启 / 错误）
  ./filebrowser config                查看当前保存的配置
  ./filebrowser set-port 9000         修改 HTTP 端口（默认 61234）
  ./filebrowser set-https-port 9443   修改 HTTPS 端口（默认 61235）
  ./filebrowser set-root /data/xxx    修改数据根目录（文件都在这个目录）
  ./filebrowser set-ssl CERT KEY      指定 HTTPS 证书 PEM 与私钥 PEM
  ./filebrowser set-ssl none          关闭 HTTPS（仅 HTTP）
  ./filebrowser reset-password [新密码]  重置管理密码；不给参数则随机生成并打印
  ./filebrowser enable-autostart      注册开机自启（systemd / cron / rc.local）
  ./filebrowser disable-autostart     取消开机自启
  ./filebrowser uninstall             停止服务并移除自启（不删除数据目录）
  ./filebrowser -p 9000               兼容旧用法：set-port 9000 后后台启动
  ./filebrowser --help / --version

架构: x86_64 (AMD64) / aarch64 (ARM64) 自动识别
系统: glibc >= 2.17（CentOS 7+、Ubuntu 14.04+、Debian 8+ 及更新）

运行机制:
  - 主程序由独立监督进程守护，nginx 与 Python 任一崩溃会自动拉起；
    健康探测走 /__ping，连续 3 次失败才重启，重启按 3→6→12→24→48→60s 退避，
    连续 10 次无法恢复则熔断退出（status 会显示最近错误），不再无限重启；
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
  systemd 托管时，stop / restart 会经由 systemctl 执行，避免被 Restart=always 拉回。

日志与 PID: ~/.filebrowser_portable/service.log、service.pid 等同目录。
EOF
}

# ---- 全局路径 ----
SELF=$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")
# 缓存目录必须落在可长期使用的家目录：不再回落到 /tmp（重启即被清理、
# 且通常全局可写，容易造成权限错乱与多用户串号）。
if [ -n "${FB_CACHE_DIR:-}" ]; then
  CACHE_BASE="$FB_CACHE_DIR"
elif [ -n "${HOME:-}" ]; then
  CACHE_BASE="$HOME/.filebrowser_portable"
else
  echo "[filebrowser] 错误：无法确定用户家目录（HOME 为空）。" >&2
  echo "[filebrowser] 请显式指定缓存目录后重试，例如：" >&2
  echo "  FB_CACHE_DIR=/var/lib/filebrowser ./filebrowser start" >&2
  exit 1
fi
# 默认数据根目录（HOME 已在上面校验非空）
DEFAULT_ROOT="$HOME/filebrowser_share"
# CACHE 在 detect_arch() 中按架构确定（ARCH 尚未设置，不能在此引用）
CONFIG="$CACHE_BASE/config.sh"
PIDF="$CACHE_BASE/service.pid"
FLASKPID="$CACHE_BASE/flask.pid"
NGINXPID="$CACHE_BASE/nginx.pid"
LOG="$CACHE_BASE/service.log"
METHOD_FILE="$CACHE_BASE/autostart.method"
STATE_FILE="$CACHE_BASE/service.state"
LOCKFILE="$CACHE_BASE/service.lock"

# ---- 通用输出 ----
die() { echo "[filebrowser] 错误：$*" >&2; exit 1; }
warn() { echo "[filebrowser] 警告：$*" >&2; }

# 缓存目录按需创建（--help / --version 不创建），并强制 700；
# 仅当运维显式要求 nginx worker 降权（FB_NGINX_USER）时放宽为 711：
# 711 只给"穿越"权限、不给列目录权限，认证子目录仍是 700，worker 读不到
# auth.json / 初始密码，但能到达 $CACHE/tmp 写上传临时文件。
ensure_cache_base() {
  if [ ! -d "$CACHE_BASE" ]; then
    mkdir -p "$CACHE_BASE" 2>/dev/null || die "无法创建缓存目录: $CACHE_BASE"
  fi
  if [ -n "${FB_NGINX_USER:-}" ]; then
    chmod 711 "$CACHE_BASE" 2>/dev/null || true
  else
    chmod 700 "$CACHE_BASE" 2>/dev/null || true
  fi
}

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

# ---- 版本指纹 ----
# 只比 VERSION 会漏掉"同版本号重新打包"的情况：升级换了二进制却仍跑旧代码。
# 因此把可执行文件自身的 sha256 前 12 位拼进 .version。
self_fingerprint() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$SELF" 2>/dev/null | cut -c1-12 || true
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$SELF" 2>/dev/null | cut -c1-12 || true
  else
    echo ""
  fi
}

self_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$SELF" 2>/dev/null | cut -d' ' -f1 || true
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$SELF" 2>/dev/null | cut -d' ' -f1 || true
  else
    echo ""
  fi
}

# 可选增强：发布时若附带 filebrowser.sha256，则校验自身完整性，
# 防止传输/存储过程中被截断或篡改（截断的文件通常也会在解压阶段失败）。
verify_payload_sha() {
  [ -f "$SELF.sha256" ] || return 0
  want=$(sed -n '1s/[[:space:]].*//p' "$SELF.sha256" 2>/dev/null || true)
  [ -n "$want" ] || return 0
  got=$(self_sha256)
  if [ -z "$got" ]; then
    warn "缺少 sha256sum / shasum，跳过 $SELF.sha256 校验"
    return 0
  fi
  if [ "$want" != "$got" ]; then
    echo "[filebrowser] 错误：可执行文件校验失败（期望 $want，实际 $got）" >&2
    echo "[filebrowser] 请重新下载本文件；若确认无误请删除 $SELF.sha256" >&2
    exit 1
  fi
}

# ---- 磁盘余量 ----
# 运行环境解压后约 120MB，压缩包解压过程需要额外空间；不足 300MB 直接拒绝，
# 避免解压到一半磁盘满导致缓存目录处于半损坏状态。
check_disk_space() {
  avail=$(df -Pk "$CACHE_BASE" 2>/dev/null | awk 'NR==2 {print $4}' || true)
  case "${avail:-}" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$avail" -lt 307200 ]; then
    echo "[filebrowser] 错误：$CACHE_BASE 剩余空间不足：$((avail/1024))MB，至少需要 300MB" >&2
    echo "[filebrowser] 请清理磁盘或改用 --help 查看 FB_CACHE_DIR 用法" >&2
    exit 1
  fi
}

# ---- 载荷输出 ----
# 单文件自解压链路保持不变：grep -abo 定位 marker → tail/head 截取本架构 tar.gz。
# 这里只把它包成函数以便"先检查后解压"读两遍载荷，定位算法一字未改。
payload_stream() {
  OFF=$(LC_ALL=C grep -abo "$MARKER" "$SELF" | head -n 1 | cut -d: -f1 || true)
  if [ -z "$OFF" ]; then
    echo "[filebrowser] 错误：未找到内嵌运行环境，文件可能已损坏" >&2
    exit 1
  fi
  START=$((OFF + ${#MARKER}))
  if [ "$ARCH" = "amd64" ]; then
    OFF2=$(LC_ALL=C grep -abo "$M_ARM64" "$SELF" | head -n 1 | cut -d: -f1 || true)
    if [ -z "$OFF2" ]; then
      echo "[filebrowser] 错误：未找到载荷边界，文件可能已损坏" >&2
      exit 1
    fi
    COUNT=$((OFF2 - OFF - ${#MARKER} - 1))
    tail -c +$((START + 1)) "$SELF" | head -c "$COUNT"
  else
    tail -c +$((START + 1)) "$SELF"
  fi
}

# ---- 按需解压 ----
ensure_extracted() {
  fp=$(self_fingerprint)
  if [ -n "$fp" ]; then
    VERSION_ID="$VERSION+$fp"
  else
    VERSION_ID="$VERSION"
  fi
  NEED=0
  if [ ! -x "$CACHE/python/bin/python3.12" ] || [ ! -x "$CACHE/nginx/sbin/nginx" ]; then
    NEED=1
  elif [ ! -f "$CACHE/.version" ] || [ "$(cat "$CACHE/.version" 2>/dev/null)" != "$VERSION_ID" ]; then
    NEED=1
  fi
  [ "$NEED" -eq 1 ] || return 0

  verify_payload_sha
  check_disk_space
  echo "[filebrowser] 首次运行或运行环境更新，正在解压 $ARCH 运行环境到 $CACHE ..." >&2

  NEWC="$CACHE.new"
  rm -rf "$NEWC" 2>/dev/null || true
  mkdir -p "$NEWC" 2>/dev/null || die "无法创建临时目录: $NEWC"

  # 解压前先列一次载荷内容：含绝对路径或 .. 逃逸立即拒绝
  # （tar 自身会做一定防护，但不同 tar 实现行为不一致，不能依赖）。
  if payload_stream | tar tzf - 2>/dev/null | grep -E '^/|\.\./' >/dev/null 2>&1; then
    rm -rf "$NEWC" 2>/dev/null || true
    die "运行环境载荷包含非法路径（绝对路径或 .. ），已拒绝解压"
  fi

  if ! payload_stream | tar xz -C "$NEWC"; then
    rm -rf "$NEWC" 2>/dev/null || true
    die "解压失败，请检查磁盘空间与文件完整性"
  fi

  # 解压完整性校验：关键二进制必须存在且可执行，否则不替换旧环境
  if [ ! -x "$NEWC/python/bin/python3.12" ] || [ ! -x "$NEWC/nginx/sbin/nginx" ]; then
    rm -rf "$NEWC" 2>/dev/null || true
    die "解压结果不完整（缺少 python 或 nginx），已放弃并保留原环境"
  fi

  # 原子替换：旧环境先改名保留，新环境就位后再删；中途失败可回滚
  rm -rf "$CACHE.old" 2>/dev/null || true
  if [ -d "$CACHE" ]; then
    if ! mv "$CACHE" "$CACHE.old"; then
      rm -rf "$NEWC" 2>/dev/null || true
      die "无法重命名旧运行环境: $CACHE"
    fi
  fi
  if ! mv "$NEWC" "$CACHE"; then
    warn "替换运行环境失败，正在回滚..."
    if [ -d "$CACHE.old" ]; then mv "$CACHE.old" "$CACHE" 2>/dev/null || true; fi
    rm -rf "$NEWC" 2>/dev/null || true
    die "替换运行环境失败: $CACHE"
  fi
  rm -rf "$CACHE.old" 2>/dev/null || true
  echo "$VERSION_ID" > "$CACHE/.version"
  echo "[filebrowser] 解压完成。" >&2
}

# ---- 配置读写 ----
# 去掉值最外层的一对单/双引号（旧配置由 shlex.quote 写出，可能带引号）
strip_quotes() {
  _v=$1
  case "$_v" in
    \"*\") _v=${_v#\"}; _v=${_v%\"} ;;
    \'*\') _v=${_v#\'}; _v=${_v%\'} ;;
  esac
  printf '%s' "$_v"
}

load_config() {
  CFG_ROOT="${ROOT:-$DEFAULT_ROOT}"
  CFG_PORT="$DEFAULT_PORT"
  CFG_TLSPORT="$DEFAULT_TLSPORT"
  CFG_TLS_CERT="${FB_TLS_CERT:-}"
  CFG_TLS_KEY="${FB_TLS_KEY:-}"
  CFG_AUTH="${AUTH_DATA_DIR:-}"
  [ -f "$CONFIG" ] || return 0

  # 绝不 source 配置文件：它位于缓存目录、属主可写，一旦被替换成
  # `CFG_PORT=$(任意命令)`，source 就等于以服务身份执行任意代码。
  # 这里逐行解析 KEY=VALUE，只认白名单键，非法行告警后忽略。
  _ln=0
  while IFS= read -r _line || [ -n "$_line" ]; do
    _ln=$((_ln + 1))
    # 去首尾空白
    _line=$(printf '%s' "$_line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$_line" in ''|'#'*) continue ;; esac
    case "$_line" in
      *=*) : ;;
      *) warn "配置文件第 $_ln 行无法解析，已忽略: $_line"; continue ;;
    esac
    _key=${_line%%=*}
    _val=${_line#*=}
    # 兼容旧格式：允许 `export KEY=VALUE`
    _key=$(printf '%s' "$_key" | sed -e 's/^export[[:space:]]*//' -e 's/[[:space:]]*$//')
    _val=$(strip_quotes "$(printf '%s' "$_val" | sed -e 's/^[[:space:]]*//')")
    case "$_key" in
      CFG_ROOT)     CFG_ROOT="$_val" ;;
      CFG_PORT)     CFG_PORT="$_val" ;;
      CFG_TLSPORT)  CFG_TLSPORT="$_val" ;;
      CFG_TLS_CERT) CFG_TLS_CERT="$_val" ;;
      CFG_TLS_KEY)  CFG_TLS_KEY="$_val" ;;
      CFG_AUTH)     CFG_AUTH="$_val" ;;
      *) warn "配置文件第 $_ln 行键名不在白名单（$_key），已忽略" ;;
    esac
  done < "$CONFIG"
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
  ROOT_FINAL="${CFG_ROOT:-$DEFAULT_ROOT}"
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

# ---- 证书自检（仅告警，不阻断启动） ----
# 证书与私钥不配对时 nginx 会启动失败并只在 error.log 里留一行 ssl 报错，
# 用户很难定位；这里提前用 openssl 比对 modulus 与有效期。
check_tls_cert() {
  [ "${TLS_ON:-0}" -eq 1 ] || return 0
  command -v openssl >/dev/null 2>&1 || return 0
  _cm=$(openssl x509 -noout -modulus -in "$CERT" 2>/dev/null | openssl md5 2>/dev/null || true)
  _km=$(openssl rsa -noout -modulus -in "$KEY" 2>/dev/null | openssl md5 2>/dev/null || true)
  if [ -n "$_cm" ] && [ -n "$_km" ] && [ "$_cm" != "$_km" ]; then
    warn "证书与私钥不匹配（modulus 不一致），HTTPS 将无法启动：$CERT / $KEY"
  fi
  if ! openssl x509 -checkend 2592000 -noout -in "$CERT" >/dev/null 2>&1; then
    warn "证书将在 30 天内过期或已过期，请及时更换：$CERT"
  fi
  return 0
}

# ---- nginx worker 降权 ----
# root 部署时 nginx worker 默认降到 nobody；若 nobody 无法穿越 ROOT（例如 /root
# 是 700）或无法写上传临时目录，就会出现大文件上传 500、直链 403。
# 因此先实测：确实能读 ROOT 且能写临时目录才降权，否则退回 user root; 并明确
# 告警——绝不为了"形式上的降权"牺牲上传与直链可用性。
detect_worker_directive() {
  WORKER_DIRECTIVE=""
  [ "$(id -u)" = "0" ] || return 0

  # 默认保持原有行为：root 部署时 nginx worker 同样以 root 运行。
  #
  # 为什么默认不降权：worker 降为 nobody 后，静态直链与 X-Accel 发送都要以 worker
  # 身份读取 ROOT 下的真实文件。而 ROOT 常在 /root（700）下，或其子目录属主/权限
  # 各不相同（例如某个子目录 700 归 root），此时只有访问到那个具体文件才 404，
  # 线上表现为"部分文件打不开、部分正常"，极难定位；上传临时目录同理。
  # 也就是说：降权的代价是可用性，而收益仅在"nginx 自身被攻破"时才体现。
  # 因此默认可用性优先，与历史行为保持一致。
  #
  # 需要降权的场景请显式指定：FB_NGINX_USER=nobody ./filebrowser restart
  # 并自行保证 ROOT 全树对该用户可读（chmod -R o+rX "$ROOT"）。
  if [ -z "${FB_NGINX_USER:-}" ]; then
    WORKER_DIRECTIVE="user root;"
    return 0
  fi

  _u="$FB_NGINX_USER"
  case "$_u" in
    *[!A-Za-z0-9_-]*)
      warn "FB_NGINX_USER 含非法字符，已忽略并回退 root: $_u"
      WORKER_DIRECTIVE="user root;"
      return 0 ;;
  esac
  if ! id "$_u" >/dev/null 2>&1; then
    warn "FB_NGINX_USER 指定的用户不存在，已回退 root: $_u"
    WORKER_DIRECTIVE="user root;"
    return 0
  fi
  if ! command -v su >/dev/null 2>&1; then
    warn "缺少 su，无法实测降权可行性，已回退 root"
    WORKER_DIRECTIVE="user root;"
    return 0
  fi

  # 显式降权时先放开缓存目录链的穿越位（认证子目录仍为 700）
  mkdir -p "$CACHE/tmp" 2>/dev/null || true
  chmod 711 "$CACHE_BASE" "$CACHE" 2>/dev/null || true
  chown "$_u" "$CACHE/tmp" 2>/dev/null || true

  if su -s /bin/sh "$_u" -c "test -r \"$ROOT_FINAL\" && test -x \"$ROOT_FINAL\" && test -w \"$CACHE/tmp\"" >/dev/null 2>&1; then
    WORKER_DIRECTIVE="user $_u;"
    echo "[filebrowser] nginx worker 用户: $_u（显式指定；请确认 ROOT 全树对该用户可读）" >&2
  else
    warn "worker 用户 $_u 无法读取 $ROOT_FINAL 或无法写入 $CACHE/tmp，已回退 root"
    WORKER_DIRECTIVE="user root;"
  fi
}

# ---- 生成 nginx 运行时配置 ----
gen_conf() {
  mkdir -p "$CACHE/tmp" 2>/dev/null || true
  "$PY" - "$NGINX_CONF/nginx.conf.tpl" "$CACHE/nginx.runtime.conf" \
        "$NGINX_CONF/nginx_ssl_block.tpl" "$CACHE" "$NGINX_CONF" \
        "$ROOT_FINAL" "$PUBLIC_PORT" "$INNER" "$TLS_ON" "$CERT" "$KEY" "$TLSPORT" \
        "$WORKER_DIRECTIVE" <<'PYEOF'
import sys, os
(tpl, out, ssl_tpl, cache, nconf, root, port, inner, tls_on,
 cert, key, tlsport, worker) = sys.argv[1:]
s = open(tpl, encoding="utf-8").read()
# 是否降权由调用方实测决定（能读 ROOT、能写临时目录才降权），
# 无法安全降权时由调用方在日志里给出明确告警。
if worker:
    s = worker + "\n" + s
s = (s.replace("__CACHE__", cache).replace("__NGINX_CONF__", nconf)
       .replace("__PORT__", port).replace("__ROOT__", root)
       .replace("__INNER__", inner).replace("__SSL_BLOCK__", ""))
if tls_on == "1":
    # 仅在启用 HTTPS 时插入整站跳转：否则 HTTP 站点会 301 到不存在的 TLS 端口
    redirect = ("        # 已启用 HTTPS：HTTP 站点整站 301，避免明文入口绕过 TLS\n"
                "        return 301 https://$host:%s$request_uri;\n" % tlsport)
    s = s.replace("__HTTP_REDIRECT__", redirect)
    blk = open(ssl_tpl, encoding="utf-8").read()
    blk = (blk.replace("__TLSPORT__", tlsport).replace("__CERT__", cert)
               .replace("__KEY__", key).replace("__ROOT__", root)
               .replace("__INNER__", inner).replace("__CACHE__", cache))
    idx = s.rfind("}")
    s = s[:idx] + blk + "\n" + s[idx:]
else:
    s = s.replace("__HTTP_REDIRECT__", "")
if os.environ.get("FB_PRIVATE", "0") == "1":
    # 私有模式：/api/file 与 /<path> 已由 Flask 校验会话，但 nginx 的静态直链
    # 会先命中文件、绕过鉴权。这里把 try_files 的候选换成一个必然不存在的名字，
    # 强制所有请求回落到 @flask / @flask_tls，由 Python 统一鉴权后再 X-Accel 发送。
    s = s.replace("try_files      $uri @flask;",
                  "try_files      /.fb-private-only @flask;   # FB_PRIVATE：静态直链禁用")
    s = s.replace("try_files      $uri @flask_tls;",
                  "try_files      /.fb-private-only @flask_tls;   # FB_PRIVATE：静态直链禁用")
open(out, "w", encoding="utf-8").write(s)
PYEOF
}

export_runtime() {
  SSL_CERT_FILE="${CACHE}/python/lib/python3.12/site-packages/certifi/cacert.pem"
  [ -f "$SSL_CERT_FILE" ] && export SSL_CERT_FILE REQUESTS_CA_BUNDLE="$SSL_CERT_FILE"
  export ROOT="$ROOT_FINAL" AUTH_DATA_DIR="$AUTH_FINAL"
  export FB_XACCEL=1
  export PORT="$INNER"
  # 后端默认只监听回环（nginx 前置），并显式声明信任 nginx 覆盖写入的 X-Real-IP：
  # 否则内网端口可绕过 nginx（无 TLS/无安全头），且 IP 锁定可被伪造 XFF 绕过。
  # 允许外部显式覆盖（少数场景需要自己挂反代/调试），非空即沿用。
  export FB_BIND="${FB_BIND:-127.0.0.1}"
  export FB_TRUST_REAL_IP=1
  umask 077
}

# ---- 端口就绪探测 ----
port_open() {
  "$PY" -c "import socket,sys; s=socket.socket(); r=s.connect_ex(('127.0.0.1',$1)); s.close(); sys.exit(0 if r==0 else 1)" 2>/dev/null
}

# 打印占用指定 TCP 端口的监听项（ss 不可用则不输出）
port_owner() {
  command -v ss >/dev/null 2>&1 || return 0
  ss -lptn 2>/dev/null | awk -v p=":$1" 'NR>1 && index($4, p) { print }' || true
  return 0
}

# ---- HTTP 健康探测 ----
# 返回: 0=健康  1=不健康  2=后端还没有 /__ping（旧载荷，调用方降级为进程存活判断）
http_ping() {
  "$PY" - "$1" <<'PYEOF' >/dev/null 2>&1
import sys, urllib.request, urllib.error
port = sys.argv[1]
# 显式禁用代理：本地回环探测不能走 http_proxy
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
try:
    with opener.open("http://127.0.0.1:%s/__ping" % port, timeout=3) as r:
        sys.exit(0 if 200 <= r.status < 300 else 1)
except urllib.error.HTTPError as e:
    sys.exit(2 if e.code in (404, 405) else 1)
except Exception:
    sys.exit(1)
PYEOF
}

# ---- PID 身份校验 ----
# 只看 kill -0 是不够的：进程重启后 PID 会被复用，/proc 里的同号进程可能是
# 毫无关系的程序，于是 status 假阳性、stop 误杀。这里校验 cmdline。
pid_cmdline_has() {
  _pid=$1; _pat=$2
  case "$_pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$_pid" 2>/dev/null || return 1
  [ -r "/proc/$_pid/cmdline" ] || return 1
  _cl=$(tr '\000' ' ' < "/proc/$_pid/cmdline" 2>/dev/null || true)
  case "$_cl" in *"$_pat"*) return 0 ;; esac
  return 1
}

# 监督进程：systemd 单元用 `__run`，命令行用 `__supervise`，兜底比对自身路径
pid_is_supervisor() {
  pid_cmdline_has "$1" "__supervise" && return 0
  pid_cmdline_has "$1" "__run" && return 0
  pid_cmdline_has "$1" "$SELF" && return 0
  return 1
}

is_running() {
  [ -s "$PIDF" ] || return 1
  p=$(cat "$PIDF" 2>/dev/null || true)
  pid_is_supervisor "$p"
}

# ---- 自启方式 / 状态文件 ----
autostart_method() {
  [ -f "$METHOD_FILE" ] && cat "$METHOD_FILE" 2>/dev/null || true
}

# state 文件第 1 行=状态(running/failed/stopped)，第 2 行=说明（最近错误）
state_write() {
  {
    echo "$1"
    if [ $# -ge 2 ]; then echo "$2"; fi
  } > "$STATE_FILE" 2>/dev/null || true
}

state_read() {
  ST_STATE=""; ST_MSG=""
  [ -f "$STATE_FILE" ] || return 0
  ST_STATE=$(sed -n '1p' "$STATE_FILE" 2>/dev/null || true)
  ST_MSG=$(sed -n '2p' "$STATE_FILE" 2>/dev/null || true)
  return 0
}

# ---- 日志轮转（保留 1 份 .1） ----
rot_log() {
  _f=$1
  [ -f "$_f" ] || return 0
  _sz=$(wc -c < "$_f" 2>/dev/null || echo 0)
  case "${_sz:-}" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_sz" -gt 52428800 ]; then
    if mv -f "$_f" "$_f.1" 2>/dev/null; then
      echo "[filebrowser] 日志已轮转（超过 50MB）: $_f -> $_f.1" >&2
    fi
  fi
  return 0
}

# ---- 启动失败时的现场信息 ----
start_failure_report() {
  echo "[filebrowser] ---- $LOG 末 20 行 ----" >&2
  tail -n 20 "$LOG" 2>/dev/null >&2 || true
  _o1=$(port_owner "$PUBLIC_PORT")
  _o2=$(port_owner "$INNER")
  if [ -n "$_o1" ] || [ -n "$_o2" ]; then
    echo "[filebrowser] ---- 端口占用（ss -lptn）----" >&2
    if [ -n "$_o1" ]; then echo "$_o1" >&2; fi
    if [ -n "$_o2" ]; then echo "$_o2" >&2; fi
  else
    echo "[filebrowser] ---- 未发现端口占用（或系统缺少 ss）----" >&2
  fi
  return 0
}

# ---- 前台/监督模式真正跑服务 ----
run_server() {
  ensure_extracted
  load_config
  resolve_all
  check_tls_cert
  detect_worker_directive
  gen_conf
  export_runtime
  echo $$ > "$PIDF"
  STOPFLAG="$CACHE_BASE/.stopping"
  rm -f "$STOPFLAG"
  tls_log="关闭"
  [ "$TLS_ON" -eq 1 ] && tls_log="启用(端口 $TLSPORT)"
  echo "[filebrowser] HTTP 端口: $PUBLIC_PORT   HTTPS: $tls_log  根目录: $ROOT_FINAL" >>"$LOG" 2>&1
  echo "[filebrowser] 管理密码见: $AUTH_FINAL/initial_password.txt" >>"$LOG" 2>&1
  state_write running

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
    rm -f "$PIDF" "$FLASKPID" "$NGINXPID" "$CACHE/nginx.pid"
    # 必须显式退出：sh 的 TERM trap handler 返回后会从被打断的看门狗循环继续执行，
    # 于是刚刚被清掉的 Flask / nginx 会被重新拉起成为孤儿进程（表现为"停不掉"）。
    exit 0
  }
  trap cleanup TERM INT EXIT

  # ---- 看门狗 ----
  # 探测三层：Flask 进程存活 → nginx master 存活 → HTTP /__ping 探活。
  # 只有"进程都在但连续 3 次探活失败"才判定故障，避免瞬时抖动误杀；
  # 恢复动作按 3→6→12→24→48→60s 退避，连续 10 次仍不恢复则熔断退出，
  # 由 systemd/人工介入，杜绝无限重启把机器拖死。
  PING_BAD_MAX=3
  RESTART_MAX=10
  ping_bad=0
  ping_rounds=0
  restart_cnt=0
  healthy_iters=0
  PING_AVAILABLE=1
  LAST_ERR=""
  while :; do
    [ -f "$STOPFLAG" ] && break            # 收到停止信号，退出看门狗循环

    why=""
    restart_flask=0
    restart_nginx=0
    if ! kill -0 "$FLASK_P" 2>/dev/null; then
      why="Python 进程已退出"; restart_flask=1
    else
      np=$(nginx_master)
      if [ -z "$np" ] || ! kill -0 "$np" 2>/dev/null; then
        why="nginx 进程已退出"; restart_nginx=1
      elif [ "$PING_AVAILABLE" -eq 1 ]; then
        r=0
        http_ping "$INNER" || r=$?
        case "$r" in
          0) ping_bad=0; ping_rounds=0 ;;
          2) PING_AVAILABLE=0
             echo "[filebrowser] 后端未提供 /__ping，健康检查降级为进程存活判断" >>"$LOG" 2>&1 ;;
          *) ping_bad=$((ping_bad + 1))
             echo "[filebrowser] 健康检查失败 $ping_bad/$PING_BAD_MAX" >>"$LOG" 2>&1
             if [ "$ping_bad" -ge "$PING_BAD_MAX" ]; then
               why="健康检查连续 $PING_BAD_MAX 次失败"
               restart_flask=1
               # 第一轮只重启 Flask；恢复不了再连 nginx 一起重启，
               # 避免因 nginx 内部异常导致反复重启 Python 的死循环
               if [ "$ping_rounds" -gt 0 ]; then restart_nginx=1; fi
               ping_rounds=$((ping_rounds + 1))
             fi ;;
        esac
      fi
    fi

    if [ -z "$why" ]; then
      # 必须连续 3 次"零失败"探测才复位：否则"起来就崩"的循环里每轮都会把
      # 计数清零，永远走不到熔断，退化成无限重启。
      if [ "$ping_bad" -eq 0 ]; then
        healthy_iters=$((healthy_iters + 1))
        if [ "$healthy_iters" -ge 3 ]; then restart_cnt=0; fi
      else
        healthy_iters=0
      fi
      sleep 3
      continue
    fi

    ping_bad=0
    healthy_iters=0
    restart_cnt=$((restart_cnt + 1))
    LAST_ERR="$why"
    if [ "$restart_cnt" -ge "$RESTART_MAX" ]; then
      msg="已熔断（连续 $restart_cnt 次恢复失败），最近错误：$LAST_ERR"
      echo "[filebrowser] $msg；看门狗退出，等待人工介入。" >>"$LOG" 2>&1
      state_write failed "$msg"
      exit 1                               # 触发 cleanup，回收全部子进程
    fi
    case "$restart_cnt" in
      1) delay=3 ;; 2) delay=6 ;; 3) delay=12 ;;
      4) delay=24 ;; 5) delay=48 ;; *) delay=60 ;;
    esac
    echo "[filebrowser] $why；${delay}s 后进行第 $restart_cnt 次恢复（上限 $RESTART_MAX 次）" >>"$LOG" 2>&1
    sleep "$delay"
    [ -f "$STOPFLAG" ] && break

    if [ "$restart_flask" -eq 1 ]; then
      echo "[filebrowser] 重启 Python 进程..." >>"$LOG" 2>&1
      start_flask
    fi
    if [ "$restart_nginx" -eq 1 ]; then
      echo "[filebrowser] 重启 nginx..." >>"$LOG" 2>&1
      start_nginx
    fi
  done
}

# ---- 单实例锁 ----
# start / stop / restart 互斥：并发执行会互相删对方的 PID 文件、抢同一端口。
with_lock() {
  if ! command -v flock >/dev/null 2>&1; then
    "$@"                                  # 极简系统无 flock 时退化为不互斥
    return $?
  fi
  if ! exec 9>"$LOCKFILE"; then
    die "无法创建锁文件: $LOCKFILE"
  fi
  if ! flock -n 9; then
    exec 9>&-
    echo "[filebrowser] 另一个实例正在运行或正在执行操作（锁已被占用），请稍后重试。" >&2
    return 1
  fi
  rc=0
  "$@" || rc=$?
  exec 9>&-
  return "$rc"
}

# ---- 后台启动 ----
_start_impl() {
  detect_arch; setup_paths; ensure_extracted
  if is_running; then
    echo "[filebrowser] 服务已在运行 (PID $(cat "$PIDF"))"
    return 0
  fi
  load_config; resolve_all
  check_tls_cert
  if [ -s "$PIDF" ]; then
    echo "[filebrowser] 清理残留 PID 文件（进程已不属于本服务）"
  fi
  rm -f "$PIDF" "$FLASKPID" "$NGINXPID" "$CACHE_BASE/.stopping"
  rot_log "$LOG"
  rot_log "$CACHE/nginx-error.log"
  if port_open "$PUBLIC_PORT"; then
    warn "端口 $PUBLIC_PORT 已被占用，启动可能失败："
    _o=$(port_owner "$PUBLIC_PORT"); if [ -n "$_o" ]; then echo "$_o" >&2; fi
    warn "如占用者为上次异常退出的 nginx，可忽略；否则请 ./filebrowser set-port <端口>"
  fi

  # systemd 托管时必须经由 systemctl，否则会出现"停不掉/起来两份"的错配
  method=$(autostart_method)
  STARTED_VIA="direct"
  if [ "$method" = "systemd" ] && command -v systemctl >/dev/null 2>&1 \
     && [ -f /etc/systemd/system/filebrowser.service ]; then
    if systemctl start filebrowser.service 2>/dev/null; then
      STARTED_VIA="systemd"
      echo "[filebrowser] 已通过 systemctl 启动 filebrowser.service"
    else
      warn "systemctl start filebrowser.service 失败，改为直接启动"
    fi
  fi
  if [ "$STARTED_VIA" = "direct" ]; then
    # 9>&- 关闭锁 fd：否则子进程继承锁，后续 stop 会一直认为"正在操作"
    if command -v setsid >/dev/null 2>&1; then
      setsid "$SELF" __supervise >>"$LOG" 2>&1 < /dev/null 9>&- &
    else
      nohup "$SELF" __supervise >>"$LOG" 2>&1 < /dev/null 9>&- &
    fi
  fi

  i=0
  while [ "$i" -lt 60 ]; do
    [ -s "$PIDF" ] && break
    i=$((i+1)); sleep 0.2
  done
  if ! is_running; then
    echo "[filebrowser] 错误：服务未能启动。" >&2
    start_failure_report
    exit 1
  fi
  i=0
  ready=0
  while [ "$i" -lt 100 ]; do
    if port_open "$PUBLIC_PORT"; then ready=1; break; fi
    i=$((i+1)); sleep 0.2
  done
  if [ "$ready" -eq 0 ]; then
    echo "[filebrowser] 错误：端口 $PUBLIC_PORT 在 20 秒内未就绪。" >&2
    start_failure_report
    exit 1
  fi
  # HTTP 层探活：进程在监听但后端未就绪同样视为启动失败（给出真实原因）
  r=0
  i=0
  while [ "$i" -lt 100 ]; do
    r=0; http_ping "$INNER" || r=$?
    [ "$r" -eq 0 ] && break
    [ "$r" -eq 2 ] && break               # 旧载荷无 /__ping，不作强校验
    i=$((i+1)); sleep 0.2
  done
  if [ "$r" -ne 0 ] && [ "$r" -ne 2 ]; then
    echo "[filebrowser] 错误：服务端口已监听但 HTTP 探活失败（后端未就绪）。" >&2
    start_failure_report
    exit 1
  fi
  echo "[filebrowser] 已后台启动。"
  cmd_status
}

cmd_start() { with_lock _start_impl; }

# ---- 停止 ----
_stop_impl() {
  detect_arch; setup_paths
  touch "$CACHE_BASE/.stopping"             # 先让看门狗退出，杜绝拉起竞态
  method=$(autostart_method)

  # systemd 托管：Restart=always 会在 RestartSec 后把服务拉回来，并可能覆盖
  # 新实例写的 PID 文件，因此必须交给 systemd 停。
  if [ "$method" = "systemd" ] && command -v systemctl >/dev/null 2>&1 \
     && [ -f /etc/systemd/system/filebrowser.service ]; then
    systemctl stop filebrowser.service >/dev/null 2>&1 || true
    p=$(cat "$PIDF" 2>/dev/null || true)
    i=0
    while [ "$i" -lt 60 ]; do
      [ -n "$p" ] && kill -0 "$p" 2>/dev/null || break
      i=$((i+1)); sleep 0.2
    done
  fi

  if [ -s "$PIDF" ]; then
    p=$(cat "$PIDF" 2>/dev/null || true)
    if pid_is_supervisor "$p"; then
      kill -TERM "$p" 2>/dev/null || true    # 触发监督进程 cleanup，优雅停 nginx
      i=0
      while [ "$i" -lt 60 ]; do
        kill -0 "$p" 2>/dev/null || break
        i=$((i+1)); sleep 0.2
      done
      if pid_is_supervisor "$p"; then
        kill -KILL "$p" 2>/dev/null || true
      fi
    else
      # PID 已被复用或进程早已退出：只清 PID 文件，绝不误杀无关进程。
      # .stopping 标记会保留，真正的监督进程最多 3 秒内自行退出。
      echo "[filebrowser] PID $p 已不属于本服务，仅清理 PID 文件（服务将自行退出）。"
      # 兜底：PID 文件不可信时，按 cmdline（本可执行文件 + __supervise）精确找出
      # 残留监督进程，等它按 .stopping 自行退出；仍不退出才发 TERM。
      i=0
      stray=""
      while [ "$i" -lt 20 ]; do
        stray=""
        for d in /proc/[0-9]*; do
          [ -r "$d/cmdline" ] || continue
          _sp=${d#/proc/}
          [ "$_sp" = "$$" ] && continue
          if pid_cmdline_has "$_sp" "__supervise" && pid_cmdline_has "$_sp" "$SELF"; then
            stray="$_sp"; break
          fi
        done
        [ -z "$stray" ] && break
        i=$((i+1)); sleep 0.2
      done
      if [ -n "$stray" ]; then
        echo "[filebrowser] 仍在运行的监督进程 PID $stray，发送 TERM 请求退出。"
        kill -TERM "$stray" 2>/dev/null || true
      fi
    fi
  fi
  # 兜底：杀 Flask（同样校验 cmdline，避免 PID 复用误杀）
  if [ -s "$FLASKPID" ]; then
    p=$(cat "$FLASKPID" 2>/dev/null || true)
    if pid_cmdline_has "$p" "server.py"; then kill -KILL "$p" 2>/dev/null || true; fi
  fi
  if [ -x "$NGINX" ] && [ -f "$CACHE/nginx.runtime.conf" ]; then
    nginx_run -e "$CACHE/nginx-error.log" -c "$CACHE/nginx.runtime.conf" -s stop 2>/dev/null || true
  fi
  # 最后兜底：按 nginx.pid 停 master（daemon 模式 worker 由 master 回收）
  if [ -f "$CACHE/nginx.pid" ]; then
    np=$(cat "$CACHE/nginx.pid" 2>/dev/null || true)
    [ -n "$np" ] && kill -TERM "$np" 2>/dev/null || true
  fi
  # 注意：故意不清除 .stopping —— 它是"停止请求"的持久标记。
  # 若此处删除，而监督进程因 PID 校验未通过没能被杀掉，看门狗醒来会误以为
  # 用户没在停止服务，把 Flask / nginx 重新拉起来（服务"停不掉"）。
  # 该标记由下一次 start（及新实例的 run_server）负责清除。
  rm -f "$PIDF" "$FLASKPID" "$NGINXPID" "$CACHE/nginx.pid"
  state_write stopped
  echo "[filebrowser] 已停止。"
}

cmd_stop() { with_lock _stop_impl; }

# ---- 重启 ----
_restart_impl() {
  _stop_impl
  _start_impl
}

cmd_restart() { with_lock _restart_impl; }

# ---- 状态 ----
cmd_status() {
  detect_arch; setup_paths
  load_config
  state_read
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
    if [ -s "$PIDF" ]; then
      echo "  注意      : PID 文件残留（PID $(cat "$PIDF") 已不属于本服务），将在下次 start 时清理"
    fi
    echo "  HTTP 端口 : $CFG_PORT    HTTPS: $tls_desc"
    echo "  数据根目录: $CFG_ROOT"
  fi
  if [ "$ST_STATE" = "failed" ] && [ -n "$ST_MSG" ]; then
    echo "  服务状态  : $ST_MSG"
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

# ---- 日志 ----
cmd_logs() {
  detect_arch; setup_paths
  echo "[filebrowser] 日志目录: $CACHE_BASE"
  for f in "$LOG" "$LOG.1" "$CACHE/nginx-error.log" "$CACHE/nginx-error.log.1"; do
    if [ -f "$f" ]; then
      sz=$(wc -c < "$f" 2>/dev/null || echo 0)
      printf '  %s  %s 字节\n' "$f" "${sz:-0}"
    fi
  done
  echo ""
  echo "---- 末 50 行 $LOG ----"
  tail -n 50 "$LOG" 2>/dev/null || true
  if [ -f "$CACHE/nginx-error.log" ]; then
    echo ""
    echo "---- 末 50 行 $CACHE/nginx-error.log ----"
    tail -n 50 "$CACHE/nginx-error.log" 2>/dev/null || true
  fi
  return 0
}

# ---- 诊断（便于用户贴图求助） ----
cmd_doctor() {
  detect_arch; setup_paths
  load_config
  echo "================ filebrowser 诊断 ================"
  echo "版本      : $VERSION"
  echo "架构      : $(uname -m 2>/dev/null || echo unknown) → $ARCH"
  echo "系统      : $(uname -srm 2>/dev/null || echo unknown)"
  echo "运行身份  : uid=$(id -u 2>/dev/null) user=$(id -un 2>/dev/null || echo unknown)"
  echo "HOME      : ${HOME:-（空）}"
  echo "CACHE_BASE: $CACHE_BASE"
  if [ -d "$CACHE_BASE" ]; then
    echo "  权限    : $(ls -ld "$CACHE_BASE" 2>/dev/null | awk '{print $1}')"
    echo "  占用    : $(du -sh "$CACHE_BASE" 2>/dev/null | awk '{print $1}')"
  else
    echo "  状态    : 目录不存在（尚未首次启动）"
  fi
  echo "解压目录  : $CACHE $([ -d "$CACHE" ] && echo '（已解压）' || echo '（未解压）')"
  echo "版本指纹  : $(cat "$CACHE/.version" 2>/dev/null || echo '无')"

  # 端口与占用
  PUBLIC_PORT="$CFG_PORT"
  case "$PUBLIC_PORT" in ''|*[!0-9]*) PUBLIC_PORT=0 ;; esac
  if [ "$PUBLIC_PORT" -gt 0 ]; then
    INNER=$((PUBLIC_PORT + 10000))
    if [ "$INNER" -gt 65535 ]; then INNER=$((20000 + PUBLIC_PORT % 10000)); fi
    echo "HTTP 端口 : $CFG_PORT  内部端口: $INNER  HTTPS 端口: $CFG_TLSPORT"
    _o1=$(port_owner "$PUBLIC_PORT"); _o2=$(port_owner "$INNER")
    if [ -n "$_o1" ]; then echo "  占用(HTTP): $_o1"; fi
    if [ -n "$_o2" ]; then echo "  占用(内部): $_o2"; fi
    if [ -z "$_o1" ] && [ -z "$_o2" ]; then echo "  占用    : 未见监听（或系统缺少 ss）"; fi
  fi

  # 目录
  echo "数据根目录: $CFG_ROOT"
  if [ -d "$CFG_ROOT" ]; then
    echo "  权限    : $(ls -ld "$CFG_ROOT" 2>/dev/null | awk '{print $1}')"
  else
    echo "  状态    : 不存在"
  fi
  echo "认证目录  : ${CFG_AUTH:-$CACHE/auth}"

  # PID 校验
  echo "---- PID 校验 ----"
  if [ -s "$PIDF" ]; then
    _p=$(cat "$PIDF" 2>/dev/null || true)
    if pid_is_supervisor "$_p"; then
      echo "  监督进程: PID $_p 有效（cmdline 匹配 __supervise/__run）"
    else
      echo "  监督进程: PID $_p 无效（进程已退出或 PID 被复用）"
    fi
  else
    echo "  监督进程: 无 PID 文件"
  fi

  # 日志
  echo "---- 日志 ----"
  if [ -f "$LOG" ]; then
    echo "  service.log      : $(wc -c < "$LOG" 2>/dev/null || echo 0) 字节"
  else
    echo "  service.log      : 不存在"
  fi
  if [ -f "$CACHE/nginx-error.log" ]; then
    echo "  nginx-error.log  : $(wc -c < "$CACHE/nginx-error.log" 2>/dev/null || echo 0) 字节"
  else
    echo "  nginx-error.log  : 不存在"
  fi

  # 自启 / 状态
  echo "---- 服务 ----"
  if [ -f "$METHOD_FILE" ]; then
    echo "  开机自启: 已启用 ($(cat "$METHOD_FILE"))"
  else
    echo "  开机自启: 未启用"
  fi
  if [ -f /etc/systemd/system/filebrowser.service ]; then
    echo "  systemd 单元: 存在"
  else
    echo "  systemd 单元: 不存在"
  fi
  state_read
  if [ -n "$ST_STATE" ]; then
    echo "  末次状态: $ST_STATE ${ST_MSG}"
  else
    echo "  末次状态: 无记录"
  fi

  # 证书
  CERT="$CFG_TLS_CERT"; KEY="$CFG_TLS_KEY"
  TLS_ON=0
  if [ -n "$CERT" ] && [ -n "$KEY" ] && [ -f "$CERT" ] && [ -f "$KEY" ]; then TLS_ON=1; fi
  if [ "$TLS_ON" -eq 1 ]; then
    echo "---- 证书 ----"
    echo "  cert: $CERT"
    echo "  key : $KEY"
    check_tls_cert
    if command -v openssl >/dev/null 2>&1; then
      echo "  到期: $(openssl x509 -noout -enddate -in "$CERT" 2>/dev/null | sed 's/^notAfter=//' || echo 未知)"
    fi
  else
    echo "---- 证书 ----"
    echo "  未启用 HTTPS"
  fi

  # 磁盘
  echo "---- 磁盘 ----"
  df -Pk "$CACHE_BASE" 2>/dev/null | awk 'NR==2 {printf "  %s 可用 %d MB\n", $6, $4/1024}' || true
  echo "================================================="
  return 0
}

# ---- 卸载（不删数据） ----
cmd_uninstall() {
  detect_arch; setup_paths
  echo "[filebrowser] 正在停止服务..."
  cmd_stop || true
  echo "[filebrowser] 正在移除开机自启..."
  cmd_disable_autostart || true
  load_config
  cat <<EOF

[filebrowser] 服务已停止、开机自启已移除。
[filebrowser] 以下内容不会自动删除，请确认后手动清理（避免误删用户数据）：
  - 运行环境与配置: $CACHE_BASE
  - 数据根目录    : $CFG_ROOT
  - 本可执行文件  : $SELF
EOF
  return 0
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
  # 注意：必须先判 $#，否则 set -u 下无参数时引用 $1 会直接崩溃
  if [ $# -eq 0 ]; then
    CFG_TLS_CERT=""; CFG_TLS_KEY=""
    echo "[filebrowser] 未提供参数，按关闭 HTTPS 处理（仅 HTTP）。"
    echo "[filebrowser] 如需启用：filebrowser set-ssl <证书.pem> <私钥.pem>"
  elif [ "${1:-}" = "none" ]; then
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
    # 立即做一次配对与有效期自检，避免用户在 start 后才从 nginx 报错里找线索
    CERT="$c"; KEY="$k"; TLS_ON=1
    check_tls_cert
  fi
  save_config; after_change
}

cmd_reset_password() {
  detect_arch; setup_paths; ensure_extracted; load_config; resolve_all
  newpwd="${1:-}"
  if [ -n "$newpwd" ]; then
    echo "[filebrowser] 注意：命令行传入的密码会出现在 ps 与 shell history 中，" >&2
    echo "[filebrowser] 建议改用无参形式由程序随机生成：filebrowser reset-password" >&2
  fi
  out=$("$PY" - "$CACHE/app" "$AUTH_FINAL" "$newpwd" <<'PYEOF'
import sys, os
appdir, authdir, new = sys.argv[1:4]
sys.path.insert(0, appdir)
os.environ["AUTH_DATA_DIR"] = authdir
import auth
# 必须走 auth.reset_password：它会在认证库损坏时先把旧文件改名留档再覆盖，
# 否则 auth._init_store() 会因 JSON 损坏抛 RuntimeError，用户被卡死。
# 密码策略（4–64 位，不限字符构成）由 auth.check_password_policy 统一裁定。
try:
    pwd = auth.reset_password(new or "")
except ValueError as e:
    sys.stderr.write("[filebrowser] 密码不符合要求：%s\n" % e)
    sys.exit(2)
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
# systemd 系统服务不注入 HOME：缺省会因缓存目录无法确定而启动即失败
Environment="HOME=$HOME"
WorkingDirectory="$CACHE_BASE"
ExecStart="$SELF" __run
# 先 SIGTERM 让监督进程优雅关闭 nginx 与 Flask；超时后按 control-group 整体清理，
# 避免 master 被杀后留下 PPID=1 的孤儿 worker 继续占端口
ExecStop=/bin/kill -TERM \$MAINPID
KillMode=control-group
TimeoutStopSec=30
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

ensure_cache_base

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
  logs)              cmd_logs ;;
  doctor)            cmd_doctor ;;
  config)            cmd_config ;;
  uninstall)         cmd_uninstall ;;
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
