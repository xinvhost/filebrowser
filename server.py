#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
工作区文件浏览器 —— 后端服务（安全加固版）

功能：浏览 /workspace、下载/在线打开、磁盘空间、新建/删除/重命名目录文件、
小文件单请求上传、大文件分片上传 + 断点续传 + 暂停/继续/放弃。

应用层认证（auth.py）：
  - 未登录访问 "/" 只返回极简登录页，不含任何文件浏览器功能代码/JS/CSS。
  - 管理接口全部需要登录会话；文件直连 /api/file 免登录（便于分享）。
  - 连续输错 4 次锁定来源 IP 24 小时；全局失败滑窗防轮换 IP 爆破。
  - 平台 sharecode 由网关处理，本服务不参与、也不回显。

环境变量：PORT（默认8080）、ROOT（默认/workspace）、AUTH_DATA_DIR、
          FB_VERIFY_TLS（=1 时远程下载校验证书）、FB_PRIVATE（=1 时直链须登录）。
"""
import os
import sys
import errno
import shutil
import datetime
import time
import re
import socket
import ipaddress
import logging
import threading
import uuid
import json
import urllib.parse
import urllib.request
import http.client
import ssl
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout
from functools import wraps

from flask import Flask, request, jsonify, send_file, abort, make_response

import auth

app = Flask(__name__)

APP_VERSION = "2.2.0"            # 与 portable/launcher.sh 的 VERSION 保持一致
ROOT = os.path.realpath(os.environ.get("ROOT", "/workspace"))
PORT = int(os.environ.get("PORT", "8080"))
# 单文件上限：分片上传与一次性上传共用，避免「无上限」导致的磁盘/内存风险
MAX_UPLOAD_BYTES = int(os.environ.get("MAX_UPLOAD_MB", "65536")) * 1048576
# 框架级硬闸：multipart 会带边界与头开销，留 1MB 余量；超限由 413 处理器统一回 JSON。
app.config["MAX_CONTENT_LENGTH"] = MAX_UPLOAD_BYTES + 1048576
# X-Accel-Redirect 模式：由前置 nginx 通过 internal location 直接发送文件，
# 本服务只做路径校验并返回内部跳转头，文件字节不经过 Python（高并发优化）。
# 平台直连部署不设置该变量，保持原 send_file 行为。
XACCEL_MODE = os.environ.get("FB_XACCEL", "0") == "1"
XACCEL_PREFIX = "/__xaccel__/"
APP_DIR = os.path.realpath(os.path.dirname(os.path.abspath(__file__)))
TPL = os.path.join(APP_DIR, "templates")

# 审计日志：标准库 logging 直写 stderr，由 service.log / journald 留存。
# 单进程小服务，不做轮转、不引入日志框架；破坏性操作记 INFO 一条一行。
logging.basicConfig(level=logging.INFO,
                    format="%(asctime)s %(levelname)s [%(name)s] %(message)s",
                    stream=sys.stderr)
_audit = logging.getLogger("fb.audit")

auth.ensure_password()


# 受保护路径：应用自身源码、认证数据、隐藏目录 —— 免密文件接口绝不能触碰。
#
# 注意：这里刻意「按文件/按名单」保护，而不是把整个 APP_DIR 当子树屏蔽。
# 因为平台形态下 APP_DIR 可能等于或包含 ROOT（源码就放在 /workspace），
# 子树语义会把 ROOT 下所有用户文件都判为受保护，导致整站 404（已实测）。
PROTECTED_DIRS = [os.path.realpath(auth.DATA_DIR)]
PROTECTED_FILES = {os.path.join(APP_DIR, n) for n in
                   ("server.py", "auth.py", "requirements.txt", "config.sh")}
PROTECTED_TREES = [os.path.join(APP_DIR, d) for d in ("templates", "portable", ".git")]

# 启动自检：认证数据目录若落在 ROOT 内，免密直链即可读走会话令牌。
if PROTECTED_DIRS[0] == ROOT or PROTECTED_DIRS[0].startswith(ROOT + os.sep):
    raise SystemExit("AUTH_DATA_DIR 不能位于 ROOT 内（可被免密直链读取）：%s"
                     % PROTECTED_DIRS[0])


def _is_protected(target):
    abs_t = os.path.realpath(target)
    if abs_t in PROTECTED_FILES:
        return True
    for d in PROTECTED_DIRS + PROTECTED_TREES:
        d = os.path.realpath(d)
        if abs_t == d or abs_t.startswith(d + os.sep):
            return True
    # 相对 ROOT 的每一级，只要任一段是隐藏名（.cloudstudio / .codebuddy / .git 等）
    rel = os.path.relpath(abs_t, ROOT)
    for seg in rel.replace("\\", "/").split("/"):
        if seg.startswith(".") and seg not in (".", ".."):
            return True
    return False


# ---------- 工具 ----------
def safe_path(rel):
    rel = rel or ""
    rel = rel.replace("\\", "/").lstrip("/")
    target = os.path.realpath(os.path.join(ROOT, rel))
    if target != ROOT and not target.startswith(ROOT + os.sep):
        raise ValueError("非法路径：超出可浏览范围")
    return target


def public_safe_path(rel):
    """免密文件接口专用：在 safe_path 基础上再拦截应用源码与隐藏路径。"""
    target = safe_path(rel)
    if _is_protected(target):
        raise ValueError("该资源不可访问")
    return target


def safe_name(name):
    name = (name or "").strip()
    if not name or name in (".", "..") or "/" in name or "\\" in name or "\x00" in name:
        raise ValueError("非法名称")
    # 与 _is_protected 的隐藏规则对齐：点开头会被列表接口过滤、删除/重命名也拦，
    # 若允许创建就只会产出界面上看不见、又删不掉的「幽灵文件」。
    if name.startswith("."):
        raise ValueError("名称不能以点开头")
    return name


def upload_dir(rel, create=False):
    """上传接口专用目录解析：拒绝隐藏/受保护目录，可选自动创建多级目录。"""
    d = safe_path(rel)
    if _is_protected(d):
        raise ValueError("该目录不可访问")
    if create:
        os.makedirs(d, exist_ok=True)
    return d


def ts(st_mtime):
    try:
        return datetime.datetime.fromtimestamp(st_mtime).strftime("%Y-%m-%d %H:%M")
    except Exception:
        return ""


def ok(**kw):
    kw["ok"] = True
    return jsonify(kw)


def err(msg, code=200):
    return jsonify({"ok": False, "error": str(msg)}), code


def _friendly_oserror(e):
    """把 OSError 的 errno 映射成面向用户的短提示。

    绝不回显 str(e)：它通常含服务端绝对路径（/workspace/... 或 /root/.fb_auth/...），
    而错误文案会原样出现在页面上——等于免费交出目录结构。返回值仍是 error 字段。
    """
    code = getattr(e, "errno", None)
    if code in (errno.EACCES, errno.EPERM):
        return "没有权限"
    if code in (errno.ENOSPC, errno.EDQUOT):
        return "磁盘已满"
    if code == errno.ENOENT:
        return "路径不存在"
    if code == errno.EBUSY:
        return "文件被占用"
    if code == errno.ENOTDIR:
        return "路径中有一段不是目录"
    if code == errno.EISDIR:
        return "目标是一个目录"
    if code == errno.EEXIST:
        return "同名文件/目录已存在"
    if code == errno.EROFS:
        return "文件系统只读"
    if code == errno.ENAMETOOLONG:
        return "名称过长"
    if code == errno.ELOOP:
        return "符号链接层级过深"
    return "操作失败"


def _err_text(e):
    """统一错误文案：ValueError 是我们自己写的可读提示，OSError 一律走 errno 映射。"""
    if isinstance(e, OSError):
        return _friendly_oserror(e)
    return str(e)


def _audit_log(action, path, result):
    """破坏性操作审计：一行一条（时间 操作 路径 来源IP 结果），写 stderr。

    只记相对路径与来源 IP，绝不记文件内容、密码、令牌等敏感信息。
    """
    try:
        _audit.info("%s path=%s ip=%s result=%s",
                    action, path, auth.client_ip(request), result)
    except Exception:
        pass


def nocache(resp):
    resp.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
    resp.headers["Pragma"] = "no-cache"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["Referrer-Policy"] = "no-referrer"
    # 页面为完全静态的可信文件，无用户内容注入，允许内联脚本/样式；
    # 关键是禁止外部脚本加载、对象插件与 framing，阻断外带数据。
    resp.headers["Content-Security-Policy"] = (
        "default-src 'self'; script-src 'self' 'unsafe-inline'; "
        "style-src 'self' 'unsafe-inline'; "
        "img-src 'self' data: blob:; media-src 'self' blob:; connect-src 'self'; "
        "object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'self'"
    )
    return resp


@app.after_request
def _sec_headers(resp):
    # 所有响应统一附加基础安全头；动态页面额外禁缓存
    resp.headers.setdefault("X-Content-Type-Options", "nosniff")
    resp.headers.setdefault("X-Frame-Options", "DENY")
    resp.headers.setdefault("Referrer-Policy", "no-referrer")
    if request.path == "/" or request.path.startswith("/api/"):
        resp.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
    return resp


def require_auth(fn):
    """管理接口鉴权：未登录返回 401。"""
    @wraps(fn)
    def wrapper(*a, **kw):
        if not auth.valid_session(request):
            return jsonify({"ok": False, "error": "未登录", "need_login": True}), 401
        return fn(*a, **kw)
    return wrapper


def _is_https(req):
    """判断本次请求是否经由 TLS：优先信任前置 nginx 覆盖写的 X-Forwarded-Proto。"""
    if (req.headers.get("X-Forwarded-Proto", "") or "").lower() == "https":
        return True
    return req.is_secure


def _private_guard():
    """FB_PRIVATE=1 时，免密直链也要求登录会话；未登录返回 401。

    默认关闭（即保持原有分享行为）。开启后 /api/file 与 /<path:rel> 不再对外匿名，
    对应「直链共享了整个 ROOT」这一部署形态下的收紧需求。
    每次请求读取环境变量，便于测试与容器内热改。
    """
    if os.environ.get("FB_PRIVATE", "0") == "1" and not auth.valid_session(request):
        return jsonify({"ok": False, "error": "未登录", "need_login": True}), 401
    return None


# ================= 健康探测 =================
@app.route("/__ping")
def ping():
    """看门狗探活：免鉴权，只回存活与版本，不暴露任何文件/配置信息。"""
    return nocache(jsonify({"ok": True, "v": APP_VERSION, "ts": int(time.time())}))


# ================= 认证接口 =================
@app.route("/api/auth/state")
def api_auth_state():
    return nocache(jsonify({"ok": True, **auth.state(request)}))


@app.route("/api/auth/login", methods=["POST"])
def api_auth_login():
    # 全局失败滑窗：轮换 IP 也无法高速爆破。惩罚以 429 + Retry-After 返回，
    # 绝不在请求线程里 sleep —— 否则攻击者可用极低成本让所有人登录阻塞（DoS）。
    delay = auth.brute_penalty()
    if delay > 0:
        resp = jsonify({"ok": False, "error": "尝试过于频繁，请 %d 秒后重试" % delay,
                        "retry_after": delay})
        resp.headers["Retry-After"] = str(delay)
        return nocache(resp), 429
    body = request.get_json(silent=True) or {}
    pwd = body.get("password", "")
    success, info = auth.login(request, pwd)
    if success:
        resp = jsonify({"ok": True})
        resp.set_cookie(auth.COOKIE, info["token"], max_age=auth.SESSION_TTL,
                        httponly=True, samesite="Lax", path="/",
                        secure=_is_https(request))
        return nocache(resp)
    payload = {"ok": False, "error": "密码错误"}
    if info.get("locked"):
        payload["locked"] = True
        payload["remaining"] = info.get("remaining", 0)
        payload["error"] = "连续输错 %d 次，来源 IP 已锁定 24 小时" % auth.MAX_FAILS
    elif "attempts_left" in info:
        payload["attempts_left"] = info["attempts_left"]
        payload["error"] = "密码错误，还可尝试 %d 次" % info["attempts_left"]
    return nocache(jsonify(payload))


@app.route("/api/auth/logout", methods=["POST"])
def api_auth_logout():
    auth.logout(request)
    resp = jsonify({"ok": True})
    resp.delete_cookie(auth.COOKIE, path="/")
    return nocache(resp)


@app.route("/api/auth/change_password", methods=["POST"])
@require_auth
def api_auth_change_password():
    body = request.get_json(silent=True) or {}
    success, msg = auth.change_password(request, body.get("old", ""), body.get("new", ""))
    _audit_log("change_password", "-", "ok" if success else "fail:" + str(msg))
    return ok(message=msg) if success else err(msg)


# ================= 文件管理接口（需登录） =================
@app.route("/api/list")
@require_auth
def api_list():
    rel = request.args.get("path", "")
    try:
        d = safe_path(rel)
    except ValueError as e:
        return err(e)
    if not os.path.isdir(d):
        return err("目录不存在")
    items = []
    for name in os.listdir(d):
        full = os.path.join(d, name)
        if _is_protected(full):
            continue
        try:
            st = os.stat(full)
        except OSError:
            continue
        is_dir = os.path.isdir(full)
        rel_path = os.path.relpath(full, ROOT).replace(os.sep, "/")
        if rel_path == ".":
            rel_path = ""
        items.append({
            "name": name, "path": rel_path, "type": "dir" if is_dir else "file",
            "size": 0 if is_dir else st.st_size, "mtime": ts(st.st_mtime),
        })
    items.sort(key=lambda x: (x["type"] != "dir", x["name"].lower()))
    display = "" if rel == "" else rel.replace("\\", "/").lstrip("/")
    return ok(path=display, items=items)


# ---------- 文件直连（免登录，可公开分享） ----------
def _is_active_content(ctype):
    """是否为可在浏览器同源上下文执行脚本的主动内容类型。"""
    c = (ctype or "").lower()
    return any(c.startswith(x) for x in (
        "text/html", "image/svg+xml", "application/xhtml+xml",
        "text/xml", "application/xml", "text/javascript", "application/javascript"))


def _xaccel_resp(f, dl):
    """生成 X-Accel-Redirect 响应：路径按字节逐段 URL 编码，交给前置 nginx 发送。

    缓存绕过：nginx internal location 必须精确匹配本服务返回的内部 URI，
    因此把已经 realpath 校验过的绝对路径转换成相对于 ROOT 的安全路径再编码，
    任何含 ../ 或越界的路径都已被 public_safe_path 拒绝，不会到达这里。
    """
    rel = os.path.relpath(f, ROOT).replace(os.sep, "/")
    # 逐段编码，保留 / 作为路径分隔；避免 %2F 被 nginx 二次解码产生歧义
    enc = "/".join(urllib.parse.quote(seg, safe="") for seg in rel.split("/"))
    resp = make_response("")
    resp.headers["X-Accel-Redirect"] = XACCEL_PREFIX + enc
    # nginx 会沿用本响应的 Content-Type；按扩展名推断，保证视频/图片可正确内联播放
    import mimetypes
    ctype = mimetypes.guess_type(f)[0] or "application/octet-stream"
    resp.headers["Content-Type"] = ctype
    resp.headers["Accept-Ranges"] = "bytes"
    # M1：主动内容强制下载为附件并加沙箱，杜绝同源脚本借用 Cookie 调用管理 API
    active = _is_active_content(ctype)
    if dl or active:
        resp.headers["Content-Disposition"] = 'attachment; filename="%s"' % (
            urllib.parse.quote(os.path.basename(f)))
    if active:
        resp.headers["Content-Security-Policy"] = "sandbox"
    return resp


@app.route("/api/file")
def api_file():
    guard = _private_guard()
    if guard is not None:
        return guard
    rel = request.args.get("path", "")
    dl = request.args.get("dl", "")
    try:
        f = public_safe_path(rel)
    except ValueError:
        abort(404)
    if not os.path.isfile(f) or _is_protected(f):
        abort(404)
    if XACCEL_MODE:
        return _xaccel_resp(f, dl)
    resp = send_file(f, as_attachment=bool(dl), download_name=os.path.basename(f), conditional=True)
    if _is_active_content(resp.headers.get("Content-Type", "")):
        resp.headers["Content-Disposition"] = 'attachment; filename="%s"' % (
            urllib.parse.quote(os.path.basename(f)))
        resp.headers["Content-Security-Policy"] = "sandbox"
    return resp


@app.route("/<path:rel>")
def public_direct(rel):
    """静态风格文件直链：/<目录>/<文件>，等价于 /api/file?path=<rel>。

    免登录（便于分享）。平台版没有前置 nginx，由本路由经 public_safe_path()
    完整校验后 send_file——ROOT 含源码与隐藏目录，校验不可省略。
    单文件版中 nginx 的静态 location 会先命中并直接发送文件，本路由仅作兜底兼容。
    """
    guard = _private_guard()
    if guard is not None:
        return guard
    try:
        f = public_safe_path(rel)
    except ValueError:
        abort(404)
    if not os.path.isfile(f) or _is_protected(f):
        abort(404)
    dl = request.args.get("dl", "")
    resp = send_file(f, as_attachment=bool(dl), download_name=os.path.basename(f), conditional=True)
    if _is_active_content(resp.headers.get("Content-Type", "")):
        resp.headers["Content-Disposition"] = 'attachment; filename="%s"' % (
            urllib.parse.quote(os.path.basename(f)))
        resp.headers["Content-Security-Policy"] = "sandbox"
    return resp


@app.route("/api/disk")
@require_auth
def api_disk():
    try:
        usage = shutil.disk_usage(ROOT)
    except OSError as e:
        return err(_friendly_oserror(e))
    return ok(total=usage.total, used=usage.used, free=usage.free)


# ---------- 机器信息（需登录，读 /proc 标准库实现，无第三方依赖） ----------
PROCESS_START_TS = time.time()   # 本程序启动时间基准（模块加载时）
_CPU_SAMPLE = {"idle": 0, "total": 0, "ts": 0.0}
_CPU_LOCK = threading.Lock()
_NET_SAMPLE = {"rx": 0, "tx": 0, "ts": 0.0}
_NET_LOCK = threading.Lock()


def _read_net_bytes():
    """读取所有网卡（排除 lo）累计收/发字节数。"""
    rx = tx = 0
    with open("/proc/net/dev", "r", encoding="utf-8") as f:
        for line in f.readlines()[2:]:
            if ":" not in line:
                continue
            name, rest = line.split(":", 1)
            name = name.strip()
            if name == "lo":       # 排除回环，只看真实网络流量
                continue
            fields = rest.split()
            if len(fields) < 16:
                continue
            rx += int(fields[0])   # receive bytes
            tx += int(fields[8])   # transmit bytes
    return rx, tx


def _net_rates():
    """基于两次采样的差值计算实时收/发速度（字节/秒）；首次返回 0。"""
    rx, tx = _read_net_bytes()
    now = time.time()
    with _NET_LOCK:
        prev = dict(_NET_SAMPLE)
        _NET_SAMPLE.update(rx=rx, tx=tx, ts=now)
    if prev["ts"]:
        dt = now - prev["ts"]
        if dt > 0:
            down = max(0.0, (rx - prev["rx"]) / dt)
            up = max(0.0, (tx - prev["tx"]) / dt)
            return round(down, 1), round(up, 1), rx, tx
    return 0.0, 0.0, rx, tx


def _read_cpu_line():
    """返回 (idle, total) 的 CPU 累计节拍。"""
    with open("/proc/stat", "r", encoding="utf-8") as f:
        parts = f.readline().split()[1:]
    vals = [int(x) for x in parts[:8]]
    idle = vals[3] + (vals[4] if len(vals) > 4 else 0)   # idle + iowait
    return idle, sum(vals)


def _cpu_percent():
    """基于两次调用间的差值计算使用率；首次调用返回 0。"""
    idle, total = _read_cpu_line()
    now = time.time()
    with _CPU_LOCK:
        prev = dict(_CPU_SAMPLE)
        _CPU_SAMPLE.update(idle=idle, total=total, ts=now)
    if prev["ts"] and total > prev["total"]:
        dt = total - prev["total"]
        di = idle - prev["idle"]
        return max(0.0, min(100.0, (1.0 - di / dt) * 100.0))
    return 0.0


def _meminfo():
    vals = {}
    with open("/proc/meminfo", "r", encoding="utf-8") as f:
        for line in f:
            k, _, rest = line.partition(":")
            vals[k] = int(rest.split()[0]) * 1024  # kB -> bytes
    total = vals.get("MemTotal", 0)
    avail = vals.get("MemAvailable", vals.get("MemFree", 0))
    used = max(0, total - avail)
    return total, used, avail


def _cpu_model():
    try:
        with open("/proc/cpuinfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.lower().startswith("model name"):
                    return line.split(":", 1)[1].strip()
    except Exception:
        pass
    return ""


def _uptime_seconds():
    with open("/proc/uptime", "r", encoding="utf-8") as f:
        return float(f.read().split()[0])


def _proc_threads():
    """本进程线程数 + 系统进程数。"""
    threads = threading.active_count()
    try:
        with open("/proc/self/status", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("Threads:"):
                    threads = int(line.split()[1])
                    break
    except Exception:
        pass
    procs = 0
    try:
        procs = len([n for n in os.listdir("/proc") if n.isdigit()])
    except Exception:
        pass
    return threads, procs


def _fmt_uptime(sec):
    sec = int(sec)
    d, rem = divmod(sec, 86400)
    h, rem = divmod(rem, 3600)
    m, s = divmod(rem, 60)
    if d:
        return "%d天 %d小时 %d分" % (d, h, m)
    if h:
        return "%d小时 %d分 %d秒" % (h, m, s)
    return "%d分 %d秒" % (m, s)


def _boot_time_ts():
    """系统开机时间（Unix 时间戳）。"""
    try:
        with open("/proc/stat", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("btime"):
                    return int(line.split()[1])
    except Exception:
        pass
    # 回退：用当前时间减运行秒数
    return time.time() - _uptime_seconds()


def _fmt_datetime(ts):
    """把 Unix 时间戳格式化为本地可读时间。"""
    try:
        return datetime.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M:%S")
    except Exception:
        return ""


def _proc_start_ts():
    """本程序启动时间（Unix 时间戳）：由 /proc/self/stat 的 starttime + btime 得出。"""
    try:
        hz = os.sysconf("SC_CLK_TCK") or 100
        # comm 字段可能含空格，用 rfind 定位其右括号后的部分
        with open("/proc/self/stat", "r", encoding="utf-8") as f:
            raw = f.read()
        tail = raw[raw.rfind(")") + 2:].split()
        ticks_since_boot = int(tail[19])  # tail[0]=state(field3)，故 field22 索引为 19
        return _boot_time_ts() + ticks_since_boot / float(hz)
    except Exception:
        return PROCESS_START_TS


def _proc_rss():
    """本进程常驻内存 RSS（字节）。"""
    try:
        with open("/proc/self/status", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) * 1024
    except Exception:
        pass
    return 0


@app.route("/api/system_info")
@require_auth
def api_system_info():
    try:
        cpu_pct = round(_cpu_percent(), 1)
        cpu_cores = os.cpu_count() or 0
        mem_total, mem_used, mem_avail = _meminfo()
        usage = shutil.disk_usage(ROOT)
        load1, load5, load15 = os.getloadavg()
        uptime = _uptime_seconds()
        boot_ts = _boot_time_ts()
        threads, procs = _proc_threads()
        pstart = _proc_start_ts()
        proc_up = max(0.0, time.time() - pstart)
        return ok(
            cpu_percent=cpu_pct, cpu_cores=cpu_cores, cpu_model=_cpu_model(),
            mem_total=mem_total, mem_used=mem_used, mem_free=mem_avail,
            disk_total=usage.total, disk_used=usage.used, disk_free=usage.free,
            load1=round(load1, 2), load5=round(load5, 2), load15=round(load15, 2),
            uptime_seconds=int(uptime), uptime_text=_fmt_uptime(uptime),
            boot_time=_fmt_datetime(boot_ts), boot_ts=int(boot_ts),
            threads=threads, processes=procs,
            proc_start=_fmt_datetime(pstart), proc_ts=int(pstart),
            proc_uptime_seconds=int(proc_up), proc_uptime_text=_fmt_uptime(proc_up),
            proc_rss=_proc_rss(),
            hostname=socket.gethostname(),
        )
    except Exception as e:
        return err(_err_text(e))


@app.route("/api/network_info")
@require_auth
def api_network_info():
    """网络流量单独接口：前端每秒调用一次，基于相邻两次采样得到每秒速率。"""
    try:
        net_down, net_up, net_rx_total, net_tx_total = _net_rates()
        return ok(net_down=net_down, net_up=net_up,
                  net_rx_total=net_rx_total, net_tx_total=net_tx_total)
    except Exception as e:
        return err(_err_text(e))


@app.route("/api/mkdir", methods=["POST"])
@require_auth
def api_mkdir():
    rel = request.args.get("path", "")
    name = request.args.get("name", "")
    try:
        d = safe_path(rel)
        nm = safe_name(name)
        # H1：拒绝在受保护/隐藏目录内创建
        if _is_protected(d):
            raise ValueError("该资源不可访问")
    except ValueError as e:
        return err(e)
    target = os.path.join(d, nm)
    # 拒绝把新目录命名为隐藏项（避免绕过列表过滤后再被直链访问）
    if _is_protected(target):
        return err("该资源不可访问")
    if os.path.exists(target):
        return err("同名文件/目录已存在")
    try:
        os.mkdir(target)
        return ok(name=nm)
    except OSError as e:
        return err(_friendly_oserror(e))


@app.route("/api/mkdirs", methods=["POST"])
@require_auth
def api_mkdirs():
    """上传前的目录准备：已存在则跳过，不存在则递归创建；任一失败即整体报错。"""
    body = request.get_json(silent=True) or {}
    paths = body.get("paths", [])
    if not isinstance(paths, list) or not paths:
        return err("paths 必须是非空数组")
    # 阶段一：全部校验（不产生任何副作用），任一失败即整体报错
    resolved, failed = [], []
    for rel in paths:
        rel = str(rel)
        try:
            d = upload_dir(rel)  # 只解析与校验，不创建
            if os.path.exists(d) and not os.path.isdir(d):
                raise ValueError("目标已存在但不是目录")
            resolved.append((rel, d))
        except (ValueError, OSError) as e:
            failed.append({"path": rel, "error": _err_text(e)})
    if failed:
        return jsonify({"ok": False,
                        "error": "目标目录准备失败：" + failed[0]["error"],
                        "failed": failed})
    # 阶段二：全部合法后再创建
    prepared = []
    for rel, d in resolved:
        try:
            os.makedirs(d, exist_ok=True)
            if not os.path.isdir(d):
                raise ValueError("目标不是目录")
            prepared.append(os.path.relpath(d, ROOT).replace(os.sep, "/"))
        except (ValueError, OSError) as e:
            return jsonify({"ok": False,
                            "error": "目标目录创建失败：" + _err_text(e),
                            "failed": [{"path": rel, "error": _err_text(e)}]})
    return ok(prepared=prepared)


@app.route("/api/delete", methods=["POST"])
@require_auth
def api_delete():
    rel = request.args.get("path", "")
    try:
        f = safe_path(rel)
        # H1：绝不允许删除应用源码/隐藏路径
        if _is_protected(f):
            raise ValueError("该资源不可访问")
    except ValueError as e:
        return err(e)
    if f == ROOT:
        return err("不能删除根目录")
    if not os.path.isfile(f):
        return err("文件不存在或不是普通文件")
    try:
        os.remove(f)
        _audit_log("delete", rel, "ok")
        return ok()
    except OSError as e:
        _audit_log("delete", rel, "fail:" + _friendly_oserror(e))
        return err(_friendly_oserror(e))


@app.route("/api/rmdir", methods=["POST"])
@require_auth
def api_rmdir():
    rel = request.args.get("path", "")
    try:
        d = safe_path(rel)
        # H1：绝不允许删除应用源码/隐藏目录
        if _is_protected(d):
            raise ValueError("该资源不可访问")
    except ValueError as e:
        return err(e)
    if d == ROOT:
        return err("不能删除根目录")
    if not os.path.isdir(d):
        return err("目录不存在")
    try:
        shutil.rmtree(d)
        _audit_log("rmdir", rel, "ok")
        return ok()
    except OSError as e:
        _audit_log("rmdir", rel, "fail:" + _friendly_oserror(e))
        return err(_friendly_oserror(e))


@app.route("/api/rename", methods=["POST"])
@require_auth
def api_rename():
    rel = request.args.get("path", "")
    name = request.args.get("name", "")
    try:
        src = safe_path(rel)
        nm = safe_name(name)
        # H1：拒绝重命名应用源码/隐藏路径（源与目标都要校验）
        if _is_protected(src):
            raise ValueError("该资源不可访问")
    except ValueError as e:
        return err(e)
    if src == ROOT:
        return err("不能重命名根目录")
    if not os.path.exists(src):
        return err("原文件/目录不存在")
    parent = os.path.dirname(src)
    dst = os.path.join(parent, nm)
    if _is_protected(dst):
        return err("该资源不可访问")
    if os.path.exists(dst):
        return err("同名文件/目录已存在")
    try:
        os.rename(src, dst)
        _audit_log("rename", "%s -> %s" % (rel, nm), "ok")
        return ok(name=nm, path=os.path.relpath(dst, ROOT).replace(os.sep, "/"))
    except OSError as e:
        _audit_log("rename", "%s -> %s" % (rel, nm), "fail:" + _friendly_oserror(e))
        return err(_friendly_oserror(e))


@app.route("/api/dirtree", methods=["GET"])
@require_auth
def api_dirtree():
    """返回可用于“移动到”的目录相对路径列表（隐藏/受保护目录过滤，限深限量）。"""
    result, queue = [], [("", 0)]
    while queue and len(result) < 500:
        rel, depth = queue.pop(0)
        try:
            d = safe_path(rel)
        except ValueError:
            continue
        if _is_protected(d) or not os.path.isdir(d):
            continue
        result.append(rel)
        if depth >= 6:
            continue
        try:
            entries = sorted(os.scandir(d), key=lambda e: e.name)
        except OSError:
            continue
        for e in entries:
            # 不跟随符号链接，避免把链接指向的目录（可能越界）纳入候选
            if e.is_dir(follow_symlinks=False) and not e.name.startswith("."):
                child = (rel + "/" + e.name) if rel else e.name
                queue.append((child, depth + 1))
    return ok(dirs=result)


@app.route("/api/move", methods=["POST"])
@require_auth
def api_move():
    """批量移动文件/目录到指定目录。阶段一全部校验通过后才执行，避免非法项导致半途移动。"""
    body = request.get_json(silent=True) or {}
    sources = body.get("sources", [])
    dest_rel = str(body.get("dest", "") or "")
    if not isinstance(sources, list) or not sources:
        return err("sources 必须是非空数组")
    if len(sources) > 200:
        return err("一次最多移动 200 项")

    # 目标目录必须已存在，且非隐藏/受保护（不自动创建，避免任意写入）
    try:
        dest = upload_dir(dest_rel)
        if not os.path.isdir(dest):
            raise ValueError("目标目录不存在或不是目录")
    except (ValueError, OSError) as e:
        return err("目标目录不可用：" + _err_text(e))

    # 阶段一：只校验、不产生任何副作用（先去重，避免重复项造成半成功）
    resolved, seen, dedup = [], [], set()
    for raw in sources:
        rel = str(raw)
        norm = os.path.normpath(rel.replace("\\", "/")).lstrip("/")
        if norm in dedup:
            continue
        dedup.add(norm)
        try:
            src = safe_path(rel)
        except ValueError as e:
            return err("源路径非法：" + str(e))
        if src == ROOT:
            return err("不能移动根目录")
        if _is_protected(src):
            return err("该资源不可访问")
        if not os.path.lexists(src):
            return err("源不存在：" + rel)
        is_dir = os.path.isdir(src)
        # 禁止把目录移动到它自己或它的子目录内（形成自包含循环）
        if is_dir and (dest == src or dest.startswith(src + os.sep)):
            return err("不能把目录移动到它自己或它的子目录内")
        # 源之间不能互为父子，否则先移动父项会让子项路径失效
        for prev in seen:
            if src.startswith(prev + os.sep) or prev.startswith(src + os.sep):
                return err("不能同时移动互为父子关系的项目，请分批操作")
        seen.append(src)
        target = os.path.join(dest, os.path.basename(src))
        if _is_protected(target) or os.path.lexists(target):
            return err("目标位置已存在同名项：" + os.path.basename(src))
        resolved.append((rel, src, target))

    # 阶段二：逐项移动，记录成功/失败
    moved, failed = [], []
    for rel, src, target in resolved:
        try:
            if os.path.lexists(target):  # 执行前再查一次，缩小竞态窗口
                raise ValueError("目标位置已存在同名项")
            shutil.move(src, target)
            moved.append({"from": rel,
                          "to": os.path.relpath(target, ROOT).replace(os.sep, "/")})
        except (OSError, ValueError) as e:
            failed.append({"from": rel, "error": _err_text(e)})
    if failed:
        _audit_log("move", dest_rel, "partial:%d/%d" % (len(moved), len(resolved)))
        return jsonify({"ok": False, "error": "部分项目移动失败",
                        "moved": moved, "failed": failed})
    _audit_log("move", dest_rel, "ok:%d" % len(moved))
    return jsonify({"ok": True, "moved": moved, "failed": []})


def _limit_text():
    """把 MAX_UPLOAD_BYTES 转成可读文案；小于 1GB 时不要整除成 0。"""
    if MAX_UPLOAD_BYTES >= 1073741824:
        return "%d GB" % (MAX_UPLOAD_BYTES // 1073741824)
    return "%d MB" % max(1, MAX_UPLOAD_BYTES // 1048576)


@app.route("/api/upload", methods=["POST"])
@require_auth
def api_upload():
    rel = request.args.get("path", "")
    f = request.files.get("file")
    if not f or not f.filename:
        return err("没有选择文件")
    # 直传与分片必须共用同一上限，否则改走 /api/upload 即可绕过 MAX_UPLOAD_MB
    if request.content_length and request.content_length > MAX_UPLOAD_BYTES:
        return err("文件超过单文件上限 %s" % _limit_text())
    try:
        d = upload_dir(rel, create=True)
        nm = safe_name(f.filename)
    except (ValueError, OSError) as e:
        return err(_err_text(e))
    target = os.path.join(d, nm)
    # L1：与远程下载一致，绝不静默覆盖同名文件
    if os.path.exists(target):
        return err("同名文件已存在，已拒绝覆盖")
    try:
        f.save(target)
        size = os.path.getsize(target)
        if size > MAX_UPLOAD_BYTES:
            # 兜底：Content-Length 可被分块传输绕过，落盘后再量一次
            try:
                os.remove(target)
            except OSError:
                pass
            return err("文件超过单文件上限 %s" % _limit_text())
        return ok(name=nm, size=size)
    except OSError as e:
        return err(_friendly_oserror(e))


@app.route("/api/upload_status", methods=["POST"])
@require_auth
def api_upload_status():
    rel = request.args.get("path", "")
    name = request.args.get("name", "")
    try:
        d = upload_dir(rel)
        nm = safe_name(name)
    except (ValueError, OSError) as e:
        return err(_err_text(e))
    part = os.path.join(d, nm + ".part")
    uploaded = os.path.getsize(part) if os.path.isfile(part) else 0
    return ok(uploaded=uploaded)


@app.route("/api/upload_chunk", methods=["POST"])
@require_auth
def api_upload_chunk():
    rel = request.args.get("path", "")
    name = request.args.get("name", "")
    try:
        offset = int(request.args.get("offset", "0"))
    except ValueError:
        return err("offset 非法")
    try:
        total = int(request.args.get("size", "0") or 0)
    except ValueError:
        return err("size 非法")
    if offset < 0:
        return err("offset 非法")
    if total < 0:
        return err("size 非法")
    if total > MAX_UPLOAD_BYTES:
        return err("文件超过单文件上限 %s" % _limit_text())
    chunk = request.files.get("file")
    if not chunk:
        return err("没有分片数据")
    try:
        d = upload_dir(rel, create=True)
        nm = safe_name(name)
    except (ValueError, OSError) as e:
        return err(_err_text(e))
    part = os.path.join(d, nm + ".part")
    # 断点由服务端裁定，不信任客户端：只允许「从头顺序追加」或「重写已存在区间」。
    # 拒绝 offset > 当前长度，否则 seek 会打洞，产出一个长度正确但内容为空洞的坏文件。
    cur = os.path.getsize(part) if os.path.exists(part) else 0
    if offset > cur:
        return err("offset 与已上传长度不符（%d > %d），拒绝空洞写入" % (offset, cur))
    try:
        if shutil.disk_usage(d).free < 64 * 1024 * 1024:
            return err("磁盘空间不足")
    except OSError:
        pass
    written = 0
    try:
        # O_CREAT|O_WRONLY 且不带 O_TRUNC：并发/重试时不会把已写入的分片清零
        fd = os.open(part, os.O_CREAT | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "r+b") as fp:
            fp.seek(offset)
            while True:
                buf = chunk.stream.read(1024 * 1024)   # 流式落盘，不再整块读入内存
                if not buf:
                    break
                if total and offset + written + len(buf) > total:
                    fp.truncate(offset)               # 回滚本次越界写入
                    return err("分片写入超出声明大小 %d" % total)
                fp.write(buf)
                written += len(buf)
            fp.flush()
        return ok(uploaded=os.path.getsize(part))
    except OSError as e:
        return err(_friendly_oserror(e))


@app.route("/api/upload_merge", methods=["POST"])
@require_auth
def api_upload_merge():
    rel = request.args.get("path", "")
    name = request.args.get("name", "")
    try:
        size = int(request.args.get("size", "0"))
    except ValueError:
        size = 0
    if size <= 0:
        # 客户端必须声明总长；否则缺片/截断无法被发现（原实现 size 缺省即跳过校验）
        return err("缺少 size 参数，拒绝合并")
    try:
        d = upload_dir(rel)
        nm = safe_name(name)
    except (ValueError, OSError) as e:
        return err(_err_text(e))
    part = os.path.join(d, nm + ".part")
    final = os.path.join(d, nm)
    if not os.path.isfile(part):
        return err("分片文件不存在")
    # L1：拒绝覆盖已存在的同名文件
    if os.path.exists(final):
        return err("同名文件已存在，已拒绝覆盖")
    actual = os.path.getsize(part)
    # L2：严格校验分片总长度，既防截断也防超出预期写入
    if size and actual != size:
        return err("分片大小不匹配（实际 %d / 预期 %d）" % (actual, size))
    try:
        os.replace(part, final)
        _audit_log("upload_merge", ((rel + "/") if rel else "") + nm, "ok")
        return ok(name=nm, size=os.path.getsize(final))
    except OSError as e:
        _audit_log("upload_merge", ((rel + "/") if rel else "") + nm,
                   "fail:" + _friendly_oserror(e))
        return err(_friendly_oserror(e))


@app.route("/api/upload_abort", methods=["POST"])
@require_auth
def api_upload_abort():
    rel = request.args.get("path", "")
    name = request.args.get("name", "")
    try:
        d = upload_dir(rel)
        nm = safe_name(name)
    except (ValueError, OSError) as e:
        return err(_err_text(e))
    part = os.path.join(d, nm + ".part")
    try:
        if os.path.isfile(part):
            os.remove(part)
        return ok()
    except OSError as e:
        return err(_friendly_oserror(e))


# ================= 远程下载（需登录，含 SSRF 防护） =================
# 运行时可调整参数：默认 2GB / 60 秒；登录后可在页面实时修改，持久化到认证数据目录。
REMOTE_CFG_FILE = os.path.join(auth.DATA_DIR, "remote_config.json")
REMOTE_CFG_LOCK = threading.Lock()
REMOTE_DEFAULTS = {"max_mb": 2048, "timeout": 60}   # max_mb: 单文件上限(MB)，timeout: 网络超时(秒)
REMOTE_LIMITS = {"max_mb_min": 1, "max_mb_max": 1024 * 1024,   # 上限 1PB(MB)，实质不设限
                "timeout_min": 1, "timeout_max": 600}          # 超时 1 秒 ~ 10 分钟
_remote_cfg = dict(REMOTE_DEFAULTS)


def _load_remote_config():
    """启动时读取已保存的下载参数；非法值回退默认。"""
    global _remote_cfg
    try:
        with open(REMOTE_CFG_FILE, "r", encoding="utf-8") as f:
            d = json.load(f)
        mb = int(d.get("max_mb", REMOTE_DEFAULTS["max_mb"]))
        to = int(d.get("timeout", REMOTE_DEFAULTS["timeout"]))
        if (REMOTE_LIMITS["max_mb_min"] <= mb <= REMOTE_LIMITS["max_mb_max"]
                and REMOTE_LIMITS["timeout_min"] <= to <= REMOTE_LIMITS["timeout_max"]):
            _remote_cfg = {"max_mb": mb, "timeout": to}
    except Exception:
        pass


def _save_remote_config(mb, to):
    """校验并持久化下载参数，立即更新内存配置（对新任务实时生效）。"""
    global _remote_cfg
    if not (REMOTE_LIMITS["max_mb_min"] <= mb <= REMOTE_LIMITS["max_mb_max"]):
        raise ValueError("大小上限须在 %d ~ %d MB 之间" %
                         (REMOTE_LIMITS["max_mb_min"], REMOTE_LIMITS["max_mb_max"]))
    if not (REMOTE_LIMITS["timeout_min"] <= to <= REMOTE_LIMITS["timeout_max"]):
        raise ValueError("超时须在 %d ~ %d 秒之间" %
                         (REMOTE_LIMITS["timeout_min"], REMOTE_LIMITS["timeout_max"]))
    new = {"max_mb": mb, "timeout": to}
    try:
        tmp = REMOTE_CFG_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(new, f)
        os.replace(tmp, REMOTE_CFG_FILE)
    except Exception:
        pass  # 持久化失败不影响本次运行生效
    _remote_cfg = new
    return dict(new)


def _remote_cfg_snapshot():
    with REMOTE_CFG_LOCK:
        return dict(_remote_cfg)


_load_remote_config()

DL_TASKS = {}                                # task_id -> 进度状态
DL_LOCK = threading.Lock()
DL_MAX_TASKS = 50                            # 任务表容量上限（进行中的不淘汰）
# 固定 4 个下载工作线程 + 有界队列：原来是「每任务一个裸线程」，
# 连续提交 200 个 URL 就是 200 个线程同时抢带宽与磁盘，既打满内存也拖垮本服务。
DL_POOL = ThreadPoolExecutor(max_workers=4, thread_name_prefix="dl")
# DNS 解析线程池：getaddrinfo 没有 timeout 参数，放主线程会永久占住请求线程。
_DNS_POOL = ThreadPoolExecutor(max_workers=4, thread_name_prefix="dns")
DNS_TIMEOUT = 5                              # 单次域名解析超时（秒）


def _is_public_ip(ipstr):
    try:
        ip = ipaddress.ip_address(ipstr)
        return (ip.is_global and not ip.is_loopback and not ip.is_link_local
                and not ip.is_private and not ip.is_reserved and not ip.is_multicast
                and not ip.is_unspecified)
    except Exception:
        return False


def _validate_remote_url(raw):
    """校验远程 URL，返回 (url, host, port)。仅公网 http/https，防 SSRF。"""
    if not raw or len(raw) > 2048:
        raise ValueError("URL 为空或过长")
    u = urllib.parse.urlparse(raw)
    if u.scheme not in ("http", "https"):
        raise ValueError("仅支持 http / https 协议")
    host = u.hostname
    if not host:
        raise ValueError("URL 缺少主机名")
    # 禁止 userinfo（user:pass@host），防止混淆与凭据外带
    if u.username or u.password:
        raise ValueError("URL 不允许包含用户名/密码")
    try:
        port = u.port or (443 if u.scheme == "https" else 80)
    except ValueError:
        raise ValueError("端口非法")
    if not (1 <= port <= 65535):
        raise ValueError("端口非法")
    # 域名必须能解析，且所有解析结果都必须是公网 IP（解析带超时，见 _resolve_host）
    infos = _resolve_host(host, port)
    ips = set()
    for info in infos:
        addr = info[4][0]
        ips.add(addr)
        if not _is_public_ip(addr):
            raise ValueError("目标地址不属于公网，已拒绝")
    if not ips:
        raise ValueError("域名解析失败")
    # 返回已解析的全部公网 IP，下载阶段直连这些 IP，杜绝 DNS 重绑定（TOCTOU）
    return u.geturl(), host, port, u.path, sorted(ips)


def _resolve_host(host, port):
    """带超时的域名解析。

    socket.getaddrinfo 既不接受 timeout，也不受 socket.setdefaulttimeout 影响；
    如果目标域名指向一个故意不回包的 DNS，请求线程会被挂住几十秒——
    这是免登录之外的任何登录用户都能触发的线程耗尽入口。
    这里丢到固定大小的小线程池里等 5 秒，超时即失败（挂死的线程由 glibc
    自身的解析超时回收，池大小固定所以不会无限增长）。
    """
    try:
        fut = _DNS_POOL.submit(socket.getaddrinfo, host, port,
                               socket.AF_UNSPEC, socket.SOCK_STREAM)
    except RuntimeError:                      # 解释器正在退出，池已关闭
        raise ValueError("域名解析失败")
    try:
        return fut.result(timeout=DNS_TIMEOUT)
    except FutureTimeout:
        raise ValueError("域名解析超时")
    except Exception:
        raise ValueError("域名解析失败")


def _tls_context():
    """远程下载用的 TLS 上下文——**默认不校验证书**（产品既有行为）。

    取舍必须讲清楚，别让注释与代码打架：
      - 默认 verify_mode=CERT_NONE + check_hostname=False，即完全不校验证书链与
        主机名。原因：本项目的下载目标大量是自建/自签、证书过期或 IP 直连的站点，
        开校验会让这些用户直接下载失败。
      - 代价是真实且不可消除的：HTTPS 链路上的中间人可以替换下载内容而无法被察觉。
        因此该行为只适用于「用户自己主动输入的下载 URL」，且该 URL 不应用于获取
        可执行文件、安装包、镜像等要求来源可信的资源。
      - 需要完整校验时设置环境变量 FB_VERIFY_TLS=1，改用 ssl.create_default_context()
        （校验证书链 + 主机名，自签/过期站点会因此失败）。
    """
    if os.environ.get("FB_VERIFY_TLS") == "1":
        return ssl.create_default_context()
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def _warn_insecure_tls():
    """进程启动时提示一次「下载不校验证书」，不放在每次请求里打（否则刷屏）。"""
    if os.environ.get("FB_VERIFY_TLS") == "1":
        return
    logging.getLogger("fb").warning(
        "远程下载不校验 HTTPS 证书（存在中间人风险，仅适用于用户主动指定的 URL）；"
        "需要完整校验请设置 FB_VERIFY_TLS=1")


_warn_insecure_tls()


class _SNIHTTPSConnection(http.client.HTTPSConnection):
    """连接目标为 IP，但 TLS 握手用原域名做 SNI（并按 _tls_context 的策略校验）。

    标准 HTTPSConnection 没有 server_hostname 构造参数（它是 wrap_socket 的参数），
    直接传会报 TypeError。这里连接 IP、覆盖 connect()，在 wrap_socket 时把
    server_hostname 设为原域名：既防 DNS 重绑定，也让虚拟主机站点拿到正确的
    SNI（未开 FB_VERIFY_TLS 时不做证书校验，见 _tls_context 的取舍说明）。
    """
    def __init__(self, addr, port, sni_host, timeout, context):
        super().__init__(addr, port, timeout=timeout, context=context)
        self._sni_host = sni_host

    def connect(self):
        sock = socket.create_connection((self.host, self.port), self.timeout,
                                        self.source_address)
        if getattr(self, "_tunnel_host", None):
            self.sock = sock
            self._tunnel()
            server_hostname = self._tunnel_host
        else:
            server_hostname = self._sni_host
        self.sock = self._context.wrap_socket(sock, server_hostname=server_hostname)


def _pinned_open(url, host, port, ips, timeout, depth=0):
    """用校验阶段解析出的公网 IP 直连，并固定 Host 头，杜绝 DNS 重绑定。

    SNI 仍按原域名设置（server_hostname=host），虚拟主机站点因此能正常命中；
    证书校验按 _tls_context 的策略（默认关闭，见该函数的取舍说明）。
    重定向逐跳重新做完整 SSRF 校验，最多 5 跳。返回 (conn, resp)，调用方负责 close。
    """
    if depth > 5:
        raise ValueError("重定向次数过多")
    u = urllib.parse.urlparse(url)
    path = u.path or "/"
    if u.query:
        path += "?" + u.query
    # 非默认端口必须写进 Host，否则虚拟主机/签名类站点会按 80/443 处理而拒绝（实测 404）
    host_hdr = host if port in (80, 443) else "%s:%d" % (host, port)
    req_headers = {"Host": host_hdr, "User-Agent": "Mozilla/5.0 (FileBrowser)"}
    last_err = ""
    for ip in ips:
        conn = None
        resp = None
        try:
            conn_host = "[%s]" % ip if ":" in ip else ip  # IPv6 字面量需带方括号
            if u.scheme == "https":
                conn = _SNIHTTPSConnection(
                    conn_host, port, sni_host=host, timeout=timeout,
                    context=_tls_context())
            else:
                conn = http.client.HTTPConnection(conn_host, port, timeout=timeout)
            conn.request("GET", path, headers=req_headers)
            resp = conn.getresponse()
            break
        except Exception as e:
            last_err = str(e)
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass
    if resp is None:
        raise ValueError("连接目标失败：%s" % last_err)
    if resp.status in (301, 302, 303, 307, 308):
        loc = resp.getheader("Location", "")
        try:
            resp.close()
            conn.close()
        except Exception:
            pass
        if not loc:
            raise ValueError("重定向响应缺少 Location")
        next_url = urllib.parse.urljoin(url, loc)
        n_url, n_host, n_port, _n_path, n_ips = _validate_remote_url(next_url)
        return _pinned_open(n_url, n_host, n_port, n_ips, timeout, depth + 1)
    if resp.status != 200:
        code = resp.status
        try:
            resp.close()
            conn.close()
        except Exception:
            pass
        raise ValueError("目标返回 HTTP %d" % code)
    return conn, resp


def _name_from_url(url, path):
    # 优先用 URL 路径末段作为文件名，清洗后由 safe_name 校验
    base = os.path.basename(urllib.parse.unquote(path or ""))
    base = re.sub(r"[\\/\x00-\x1f]", "_", base).strip()
    if not base:
        base = "download_" + datetime.datetime.now().strftime("%Y%m%d%H%M%S")
    return safe_name(base)


def _dl_update(task_id, **kw):
    """安全更新任务状态。

    任务可能已被取消后移除、或因容量上限被淘汰，此时缺号不是错误，
    直接跳过即可——绝不能用 DL_TASKS[task_id] 触发 KeyError 把 worker 打死。
    """
    with DL_LOCK:
        info = DL_TASKS.get(task_id)
        if info is not None:
            info.update(kw)


def _dl_evict_locked():
    """任务表容量控制：超过 DL_MAX_TASKS 时淘汰最旧的「已结束」任务。

    调用方必须已持有 DL_LOCK。只淘汰 done/error/canceled 的任务：
    进行中的任务被删会让状态查询变成「任务不存在」，而 worker 还在往盘里写。
    全是进行中任务时不做任何淘汰（宁可短暂超限，也不破坏在跑的下载）。
    """
    if len(DL_TASKS) <= DL_MAX_TASKS:
        return
    finished = sorted((info.get("created", 0), tid)
                      for tid, info in DL_TASKS.items()
                      if info.get("status") in ("done", "error", "canceled"))
    for _, tid in finished:
        if len(DL_TASKS) <= DL_MAX_TASKS:
            break
        DL_TASKS.pop(tid, None)


def _dl_worker(task_id, url, host, port, ips, dest_dir, filename, max_bytes, timeout):
    tmp = os.path.join(dest_dir, filename + ".dlpart")
    final = os.path.join(dest_dir, filename)
    started = time.time()

    def canceled():
        with DL_LOCK:
            return bool(DL_TASKS.get(task_id, {}).get("cancel_requested"))

    def clean_tmp():
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except Exception:
            pass

    try:
        # 排队期间就被取消的任务：不要「先下载再丢弃」，白耗带宽与磁盘
        if canceled():
            raise InterruptedError("__canceled__")
        _dl_update(task_id, status="downloading", started=started, tmp=tmp)
        conn, resp = _pinned_open(url, host, port, ips, timeout)
        try:
            ctype = resp.headers.get("Content-Type", "")
            if "text/html" in ctype:
                raise ValueError("目标返回的是网页而非文件，已拒绝")
            total = 0
            try:
                total = int(resp.headers.get("Content-Length") or 0)
            except (ValueError, TypeError):
                total = 0
            if total > max_bytes:
                raise ValueError("文件超过 %d MB 上限" % (max_bytes // 1048576))
            _dl_update(task_id, total=total)
            done = 0
            last_report = 0.0
            last_done = 0
            with open(tmp, "wb") as fp:
                while True:
                    if canceled():
                        raise InterruptedError("__canceled__")
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    fp.write(chunk)
                    done += len(chunk)
                    if done > max_bytes:
                        raise ValueError("文件超过 %d MB 上限，已中止" % (max_bytes // 1048576))
                    now = time.time()
                    if now - last_report >= 0.4:
                        # 相邻采样窗口的实时速度 + 已持续秒数
                        dt = now - last_report
                        speed = (done - last_done) / dt if dt > 0 else 0.0
                        _dl_update(task_id, downloaded=done, speed=round(speed, 1),
                                   elapsed=max(0, int(now - started)))
                        last_report = now
                        last_done = done
        finally:
            try:
                resp.close()
            except Exception:
                pass
            try:
                conn.close()
            except Exception:
                pass
        if canceled():
            raise InterruptedError("__canceled__")
        finished = time.time()
        if os.path.exists(final):
            raise ValueError("同名文件已存在")
        os.replace(tmp, final)
        _dl_update(task_id, status="done", downloaded=done,
                   name=filename, size=done,
                   elapsed=max(0, int(finished - started)),
                   path=os.path.relpath(final, ROOT).replace(os.sep, "/"))
    except InterruptedError:
        # 用户取消：删除 .dlpart 缓存并从任务表移除，队列不再显示该任务
        clean_tmp()
        with DL_LOCK:
            DL_TASKS.pop(task_id, None)
    except Exception as e:
        clean_tmp()
        _dl_update(task_id, status="error", error=_err_text(e),
                   elapsed=max(0, int(time.time() - started)), tmp="")


@app.route("/api/remote_download", methods=["POST"])
@require_auth
def api_remote_download():
    body = request.get_json(silent=True) or {}
    url = (body.get("url") or "").strip()
    rel = body.get("path", "")
    try:
        safe_url, host, port, url_path, ips = _validate_remote_url(url)
        # H2：目标目录必须已存在，并拒绝应用源码/隐藏目录
        d = upload_dir(rel)
        if not os.path.isdir(d):
            return err("目标目录不存在")
        custom = (body.get("name") or "").strip()
        filename = safe_name(custom) if custom else _name_from_url(safe_url, url_path)
    except ValueError as e:
        return err(e)
    task_id = uuid.uuid4().hex
    with DL_LOCK:
        DL_TASKS[task_id] = {
            "status": "pending", "total": 0, "downloaded": 0,
            "speed": 0.0, "elapsed": 0, "started": 0,
            "name": filename, "size": 0, "path": "", "error": "",
            "url": url, "tmp": "", "cancel_requested": False,
            "created": time.time(),
        }
        _dl_evict_locked()
    # 任务启动时取当前配置快照，保证本次下载全程使用同一组参数
    cfg = _remote_cfg_snapshot()
    max_bytes = cfg["max_mb"] * 1048576
    timeout = cfg["timeout"]
    try:
        DL_POOL.submit(_dl_worker, task_id, safe_url, host, port, ips, d, filename,
                       max_bytes, timeout)
    except RuntimeError:           # 解释器退出中，池已关闭
        with DL_LOCK:
            DL_TASKS.pop(task_id, None)
        return err("服务正在关闭，无法开始下载")
    return ok(id=task_id, name=filename)


@app.route("/api/remote_config", methods=["GET", "POST"])
@require_auth
def api_remote_config():
    """读取/修改远程下载参数（需登录）。修改后立即对新任务生效并持久化。"""
    if request.method == "GET":
        cfg = _remote_cfg_snapshot()
        return ok(max_mb=cfg["max_mb"], timeout=cfg["timeout"], limits=REMOTE_LIMITS)
    body = request.get_json(silent=True) or {}
    try:
        mb = int(body.get("max_mb", 0))
        to = int(body.get("timeout", 0))
    except (ValueError, TypeError):
        return err("参数必须是整数")
    try:
        new = _save_remote_config(mb, to)
    except ValueError as e:
        return err(e)
    return ok(max_mb=new["max_mb"], timeout=new["timeout"])


@app.route("/api/remote_download_status")
@require_auth
def api_remote_download_status():
    task_id = request.args.get("id", "")
    with DL_LOCK:
        info = DL_TASKS.get(task_id)
        if not info:
            return err("任务不存在")
        d = dict(info)
    d.pop("tmp", None)
    d.pop("cancel_requested", None)
    return ok(**d)


def _dl_public(info, task_id):
    """对外暴露的任务快照，剔除内部字段。"""
    d = dict(info)
    d["id"] = task_id
    d.pop("tmp", None)
    d.pop("cancel_requested", None)
    return d


@app.route("/api/remote_list")
@require_auth
def api_remote_list():
    """列出远程下载任务（进行中+历史），供页面刷新/断网重连后恢复队列。

    已取消的任务不再对外返回：worker 完成取消后已将其从任务表移除；
    这里额外过滤 status=canceled 作为兜底，确保刷新/重连后不再显示。
    """
    with DL_LOCK:
        items = [_dl_public(info, tid) for tid, info in DL_TASKS.items()
                 if info.get("status") != "canceled"]
    items.sort(key=lambda x: x.get("created", 0), reverse=True)
    return ok(tasks=items)


@app.route("/api/remote_cancel", methods=["POST"])
@require_auth
def api_remote_cancel():
    """取消下载任务：只置取消标志并标记 canceled，不在这里删临时文件。

    原实现在接口里 os.remove(tmp)，与 worker 的写入构成竞态：worker 已打开的
    fd 会继续往同一个 inode 写，删掉路径并不阻止落盘，反而可能让 worker 在
    文件已消失的情况下继续写入、最后丢掉一块空间。删除只由 worker 的
    clean_tmp() 在退出循环后统一做。
    """
    task_id = request.args.get("id", "") or (request.get_json(silent=True) or {}).get("id", "")
    with DL_LOCK:
        info = DL_TASKS.get(task_id)
        if not info:
            return err("任务不存在")
        if info["status"] in ("done", "error", "canceled"):
            return ok(status=info["status"], note="任务已结束，无需取消")
        info["cancel_requested"] = True
        info["status"] = "canceled"
        info["speed"] = 0.0
        info["error"] = ""
    return ok(status="canceled")


# ---------- 前端页面：服务端按会话决定返回哪个页面 ----------
@app.route("/")
def index():
    if auth.valid_session(request):
        return nocache(send_file(os.path.join(TPL, "index.html")))
    return nocache(send_file(os.path.join(TPL, "login.html")))


@app.errorhandler(413)
def _413(e):
    # 请求体超过 MAX_CONTENT_LENGTH（或 nginx client_max_body_size）时统一回 JSON
    return jsonify({"ok": False, "error": "请求体超过单文件上限 %s" % _limit_text()}), 413


@app.errorhandler(404)
def _404(e):
    # 不泄露任何服务端信息
    return jsonify({"ok": False, "error": "not found"}), 404


@app.errorhandler(500)
def _500(e):
    return jsonify({"ok": False, "error": "server error"}), 500


if __name__ == "__main__":
    # 默认只监听回环：单文件版由前置 nginx 反代，内网端口一旦对外可达，
    # 就能绕过 nginx 的 TLS、点文件拒绝与安全头（直连明文 + 无 CSP）。
    BIND = os.environ.get("FB_BIND", "127.0.0.1")
    print("文件浏览器已启动: http://%s:%d  (ROOT=%s)" % (BIND, PORT, ROOT), flush=True)
    app.run(host=BIND, port=PORT, threaded=True)
