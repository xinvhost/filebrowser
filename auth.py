#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
应用层认证模块 v2：密码校验（服务端存储）+ 会话令牌 + 失败锁定 + 全局防爆破。

安全要点：
- 密码用 PBKDF2-HMAC-SHA256（20 万轮）加盐存储；兼容旧版 salted SHA-256 并在
  首次成功登录后自动升级，旧密码不失效。
- 会话令牌随机生成，服务端保存，HttpOnly + SameSite=Lax Cookie 携带；
  修改密码后除当前会话外全部失效。
- 连续输错 MAX_FAILS 次锁定来源 IP LOCK_SECONDS 秒。IP 提取只信任平台网关
  「从右侧追加」的可信片段：取 XFF 中从右数第 2 个公网 IP，位于客户端可伪造的
  左侧前缀之外，因此伪造 X-Forwarded-For 无法绕过锁定。
- 全局失败滑窗：短时间内全网失败次数过多时对所有登录请求施加递增延迟，
  即使攻击者轮换 IP 也无法高速爆破。

认证数据放在 /workspace 之外（默认 /root/.fb_auth），免密文件接口无法读取。
"""
import os
import json
import time
import hmac
import hashlib
import secrets
import threading
import ipaddress
from collections import deque

DATA_DIR = os.environ.get("AUTH_DATA_DIR", "/root/.fb_auth")
AUTH_FILE = os.path.join(DATA_DIR, "auth.json")
INIT_PWD_FILE = os.path.join(DATA_DIR, "initial_password.txt")

MAX_FAILS = 4
LOCK_SECONDS = 24 * 3600
SESSION_TTL = 7 * 24 * 3600
COOKIE = "fb_session"
PBKDF2_ROUNDS = 200000
GLOBAL_WINDOW = 600          # 全局失败统计窗口（秒）
GLOBAL_SOFT_LIMIT = 8        # 超过该失败数开始全局递增延迟

_lock = threading.Lock()
_fail_clock = threading.Lock()
_fail_times = deque()        # 全局失败时间戳


# ---------- 存储 ----------
def _init_store():
    os.makedirs(DATA_DIR, exist_ok=True)
    if not os.path.exists(AUTH_FILE):
        store = {"salt": secrets.token_hex(16), "hash": "", "algo": "pbkdf2",
                 "sessions": {}, "fails": {}}
        _write(store)
        return store
    return _read()


def _read():
    try:
        with open(AUTH_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {"salt": secrets.token_hex(16), "hash": "", "algo": "pbkdf2",
                "sessions": {}, "fails": {}}


def _write(store):
    tmp = AUTH_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(store, f)
    os.replace(tmp, AUTH_FILE)


def _hash_pbkdf2(salt, password):
    return hashlib.pbkdf2_hmac("sha256", (password or "").encode("utf-8"),
                               salt.encode("utf-8"), PBKDF2_ROUNDS).hex()


def _hash_legacy(salt, password):
    return hashlib.sha256((salt + "|" + (password or "")).encode("utf-8")).hexdigest()


def _verify(store, password):
    algo = store.get("algo", "")
    salt = store.get("salt", "")
    if algo == "pbkdf2":
        calc = _hash_pbkdf2(salt, password)
    else:
        calc = _hash_legacy(salt, password)
    return hmac.compare_digest(calc, store.get("hash", ""))


def ensure_password():
    """确保已设置密码；首次运行生成随机初始密码并写入受保护目录。"""
    with _lock:
        store = _init_store()
        if not store.get("hash"):
            pwd = secrets.token_urlsafe(9)
            store["salt"] = secrets.token_hex(16)
            store["algo"] = "pbkdf2"
            store["hash"] = _hash_pbkdf2(store["salt"], pwd)
            _write(store)
            try:
                with open(INIT_PWD_FILE, "w", encoding="utf-8") as f:
                    f.write(pwd + "\n")
            except Exception:
                pass
            print("[auth] 初始密码已生成: %s  (写入 %s)" % (pwd, INIT_PWD_FILE), flush=True)
            return pwd
        return None


# ---------- 客户端标识 ----------
def _is_public(ipstr):
    try:
        ip = ipaddress.ip_address(ipstr)
        return (ip.is_global and not ip.is_loopback and not ip.is_link_local
                and not ip.is_private and not ip.is_reserved and not ip.is_multicast
                and not ip.is_unspecified)
    except Exception:
        return False


def client_ip(request):
    """
    取真实访客 IP。平台网关注入链追加在客户端可伪造的 XFF 前缀之后，结构自右向左为：
      [内网网关 10.x] -> [平台 LB 公网IP 变化] -> [访客真实IP] -> [访客真实IP] -> [客户端伪造前缀...]
    因此取「从右数第 2 个公网 IP」——位于客户端伪造前缀之外，无法被伪造绕过。
    本地直连（无网关）时回落到 remote_addr。
    """
    xff = request.headers.get("X-Forwarded-For", "")
    parts = [p.strip() for p in xff.split(",") if p.strip()]
    pubs = [p for p in reversed(parts) if _is_public(p)]
    if len(pubs) >= 2:
        return pubs[1]
    if pubs:
        return pubs[0]
    return request.remote_addr or "unknown"


def _global_fail_hit():
    now = time.time()
    with _fail_clock:
        _fail_times.append(now)
        while _fail_times and now - _fail_times[0] > GLOBAL_WINDOW:
            _fail_times.popleft()
        n = len(_fail_times)


def brute_penalty():
    """返回当前应施加的全局登录延迟秒数（防轮换 IP 爆破）。"""
    now = time.time()
    with _fail_clock:
        while _fail_times and now - _fail_times[0] > GLOBAL_WINDOW:
            _fail_times.popleft()
        n = len(_fail_times)
    if n > GLOBAL_SOFT_LIMIT:
        return min(20, (n - GLOBAL_SOFT_LIMIT) * 2)
    return 0


# ---------- 会话 ----------
def _cleanup(store):
    now = time.time()
    store["sessions"] = {t: e for t, e in store.get("sessions", {}).items() if e > now}
    for ip, rec in list(store.get("fails", {}).items()):
        until = rec.get("locked_until", 0)
        if until and until <= now:
            store["fails"].pop(ip, None)


def valid_session(request):
    token = request.cookies.get(COOKIE, "")
    if not token or len(token) < 20:
        return False
    with _lock:
        store = _init_store()
        exp = store.get("sessions", {}).get(token, 0)
        return exp > time.time()


def state(request):
    """返回供登录页展示的最小状态：authed / locked / remaining。"""
    with _lock:
        store = _init_store()
        _cleanup(store)
        _write(store)
        token = request.cookies.get(COOKIE, "")
        authed = token in store.get("sessions", {})
        rec = store.get("fails", {}).get(client_ip(request), {})
        remaining = max(0, int(rec.get("locked_until", 0) - time.time()))
        return {"authed": authed, "locked": remaining > 0, "remaining": remaining}


def login(request, password):
    """校验密码。返回 (成功?, info)；info 含 token / attempts_left / locked / remaining。"""
    ip = client_ip(request)
    with _lock:
        store = _init_store()
        _cleanup(store)
        rec = store.get("fails", {}).get(ip, {})
        until = rec.get("locked_until", 0)
        if until > time.time():
            return False, {"locked": True, "remaining": int(until - time.time())}

        if _verify(store, password):
            # 旧哈希自动升级为 PBKDF2，密码本身不变
            if store.get("algo") != "pbkdf2":
                store["salt"] = secrets.token_hex(16)
                store["hash"] = _hash_pbkdf2(store["salt"], password or "")
                store["algo"] = "pbkdf2"
            store.get("fails", {}).pop(ip, None)       # 成功清零该 IP 记录
            token = secrets.token_urlsafe(32)
            store.setdefault("sessions", {})[token] = time.time() + SESSION_TTL
            _write(store)
            return True, {"token": token, "ip": ip}

        # 失败
        _global_fail_hit()
        cnt = int(rec.get("count", 0)) + 1
        info = {"attempts_left": max(0, MAX_FAILS - cnt), "count": cnt, "ip": ip}
        if cnt >= MAX_FAILS:
            store.setdefault("fails", {})[ip] = {
                "count": cnt, "locked_until": time.time() + LOCK_SECONDS}
            info["locked"] = True
            info["remaining"] = LOCK_SECONDS
        else:
            store.setdefault("fails", {})[ip] = {"count": cnt, "locked_until": 0}
        _write(store)
        return False, info


def logout(request):
    token = request.cookies.get(COOKIE, "")
    with _lock:
        store = _init_store()
        store.get("sessions", {}).pop(token, None)
        _write(store)


def change_password(request, old_pwd, new_pwd):
    """登录后修改密码；成功后除当前会话外全部失效。"""
    if not valid_session(request):
        return False, "未登录"
    with _lock:
        store = _init_store()
        if not _verify(store, old_pwd):
            return False, "原密码错误"
        if not new_pwd or len(new_pwd) < 4:
            return False, "新密码至少 4 位"
        store["salt"] = secrets.token_hex(16)
        store["algo"] = "pbkdf2"
        store["hash"] = _hash_pbkdf2(store["salt"], new_pwd)
        # 保留当前会话，踢掉其他所有设备
        cur = request.cookies.get(COOKIE, "")
        sessions = store.get("sessions", {})
        keep = {cur: sessions[cur]} if cur in sessions and sessions[cur] > time.time() else {}
        store["sessions"] = keep
        _write(store)
        return True, "密码已修改，其他设备已退出登录"
