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
- 认证库损坏（JSON 解析失败）视为致命错误：启动即退出，绝不返回空库，
  否则下一次写盘会把密码哈希永久覆盖掉。每次写盘前保留上一版 .bak。
- 新设密码只约束长度（4–64 位），不限制字符构成（纯数字/字母/符号/中文皆可）；
  策略仅作用于「设置」环节，登录侧不校验，避免把历史上更短的老密码用户挡在门外。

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
MIN_PASSWORD_LEN = 4         # 只约束「新设置」的密码，旧短密码仍可登录
MAX_PASSWORD_LEN = 64        # 上限防止超长输入拖慢 PBKDF2（每轮都要处理整串）
FAIL_RECORD_TTL = 24 * 3600  # 未触发锁定的失败计数记录保留时长

_lock = threading.Lock()
_fail_clock = threading.Lock()
_fail_times = deque()        # 全局失败记录 (时间戳, 来源IP)


# ---------- 存储 ----------
def _empty_store():
    return {"salt": secrets.token_hex(16), "hash": "", "algo": "pbkdf2",
            "sessions": {}, "fails": {}}


def _init_store():
    os.makedirs(DATA_DIR, mode=0o700, exist_ok=True)
    try:
        os.chmod(DATA_DIR, 0o700)          # 修正历史遗留的 0755
    except OSError:
        pass
    if not os.path.exists(AUTH_FILE):
        store = _empty_store()
        _write(store)
        return store
    return _read()


def _read():
    """读认证库。文件不存在 → 全新空库；存在但解析失败 → RuntimeError。

    绝不把「损坏」当成「空库」返回：登录失败分支会 _write() 落盘，空库覆盖
    auth.json 后 hash 与全部 sessions 蒸发，密码永久丢失且无任何提示
    （原实现的实际后果，只有 reset-password 能救回）。
    """
    if not os.path.exists(AUTH_FILE):
        return _empty_store()
    try:
        with open(AUTH_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        raise RuntimeError("认证数据文件损坏、无法解析（%s）：%s" % (AUTH_FILE, e))
    if not isinstance(data, dict):
        raise RuntimeError("认证数据文件结构异常（%s）：顶层不是 JSON 对象" % AUTH_FILE)
    return data


def _write(store):
    tmp = AUTH_FILE + ".tmp"
    # 显式 0600：文件内含 salt/hash 与全部会话令牌，不能受默认 umask 支配（实测曾为 0644）
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(store, f)
        f.flush()
        os.fsync(f.fileno())
    # 保留上一版：磁盘写满/进程被杀留下半截 JSON 时，还能从 .bak 捞回密码
    if os.path.exists(AUTH_FILE):
        try:
            os.replace(AUTH_FILE, AUTH_FILE + ".bak")
        except OSError:
            pass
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
    """确保已设置密码；首次运行生成随机初始密码并写入受保护目录。

    认证库损坏时直接终止启动：带着空库继续跑，任何一次写盘都会把密码覆盖掉。
    """
    with _lock:
        try:
            store = _init_store()
        except RuntimeError as e:
            print("[auth] 启动中止：%s" % e, flush=True)
            print("[auth] 恢复方式：先看 %s.bak 能否使用；否则把 %s 移走备份，"
                  "再执行 ./filebrowser reset-password 重新设置密码。"
                  % (AUTH_FILE, AUTH_FILE), flush=True)
            raise SystemExit(1)
        if not store.get("hash"):
            pwd = secrets.token_urlsafe(9)
            store["salt"] = secrets.token_hex(16)
            store["algo"] = "pbkdf2"
            store["hash"] = _hash_pbkdf2(store["salt"], pwd)
            _write(store)
            try:
                fd = os.open(INIT_PWD_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    f.write(pwd + "\n")
            except Exception:
                pass
            # 只打印路径，绝不把明文密码写进 service.log（该日志长期留存且常为 644）
            print("[auth] 初始密码已生成，请查看: %s" % INIT_PWD_FILE, flush=True)
            return pwd
        return None


def reset_password(new_pwd=""):
    """重置管理密码（供 ./filebrowser reset-password 调用）。

    与普通流程唯一的区别：认证库损坏时**允许**覆盖 —— 这正是要用它的场景。
    损坏的旧文件先改名留档（auth.json.corrupt-<时间戳>），不静默丢弃。
    返回最终生效的明文密码；显式传入的密码不符合策略时抛 ValueError。
    """
    if new_pwd:
        policy_err = check_password_policy(new_pwd)
        if policy_err:
            raise ValueError(policy_err)
    with _lock:
        os.makedirs(DATA_DIR, mode=0o700, exist_ok=True)
        try:
            store = _read()
        except RuntimeError:
            try:
                os.replace(AUTH_FILE, AUTH_FILE + ".corrupt-%d" % int(time.time()))
            except OSError:
                pass
            store = _empty_store()
        pwd = new_pwd or secrets.token_urlsafe(9)
        store["salt"] = secrets.token_hex(16)
        store["algo"] = "pbkdf2"
        store["hash"] = _hash_pbkdf2(store["salt"], pwd)
        store["sessions"] = {}
        store["fails"] = {}
        _write(store)
        try:
            fd = os.open(INIT_PWD_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(pwd + "\n")
        except Exception:
            pass
    return pwd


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
    取真实访客 IP。

    只信任「由我们自己的前置代理覆盖写入」的头：
      - 便携版：nginx 用 $remote_addr 覆盖写 X-Real-IP，launcher 导出 FB_TRUST_REAL_IP=1；
      - 无代理直连：一律用 remote_addr。

    绝不再从 X-Forwarded-For 里「数第 N 个」——该做法假设追加段数，而本项目 nginx
    只追加 1 段，于是「从右数第 2 个公网 IP」恰好落在客户端可伪造的前缀里，
    一条请求头即可让 4 次/24h 的 IP 锁定完全失效（已实测复现）。
    """
    if os.environ.get("FB_TRUST_REAL_IP") == "1":
        rip = (request.headers.get("X-Real-IP") or "").strip()
        if rip:
            try:
                ipaddress.ip_address(rip)
                return rip
            except ValueError:
                pass
    return request.remote_addr or "unknown"


def _global_fail_hit(ip=""):
    now = time.time()
    with _fail_clock:
        _fail_times.append((now, ip))
        while _fail_times and now - _fail_times[0][0] > GLOBAL_WINDOW:
            _fail_times.popleft()


def _global_reset(ip):
    """成功登录后撤销该来源 IP 在全局滑窗里的历史失败。

    否则「本人改错几次密码后登录成功」的历史失败会一直计入全局延迟，
    让已经通过认证的正当用户长期为全网贡献限速额度。
    """
    if not ip:
        return
    with _fail_clock:
        keep = [r for r in _fail_times if r[1] != ip]
        _fail_times.clear()
        _fail_times.extend(keep)


def brute_penalty():
    """返回当前应施加的全局登录延迟秒数（防轮换 IP 爆破）。"""
    now = time.time()
    with _fail_clock:
        while _fail_times and now - _fail_times[0][0] > GLOBAL_WINDOW:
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
        elif not until and now - rec.get("ts", 0) > FAIL_RECORD_TTL:
            # 未达锁定阈值的计数记录也必须按时间淘汰：否则攻击者用大量伪造来源 IP
            # 各失败一次，就能把 locked_until=0 的条目无限堆进 auth.json。
            # 历史遗留记录没有 ts 字段（取 0），下一轮即被淘汰。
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
    """返回供登录页展示的最小状态：authed / locked / remaining。

    只读不写盘：原实现在每次 /api/auth/state 都 _write() 一次，
    而该接口免鉴权，任何人都能靠循环请求放大磁盘写入并独占全局锁。
    """
    with _lock:
        store = _init_store()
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
            _global_reset(ip)                          # 并撤销其全局滑窗贡献
            token = secrets.token_urlsafe(32)
            store.setdefault("sessions", {})[token] = time.time() + SESSION_TTL
            _write(store)
            return True, {"token": token, "ip": ip}

        # 失败
        _global_fail_hit(ip)
        cnt = int(rec.get("count", 0)) + 1
        info = {"attempts_left": max(0, MAX_FAILS - cnt), "count": cnt, "ip": ip}
        now = time.time()
        if cnt >= MAX_FAILS:
            store.setdefault("fails", {})[ip] = {
                "count": cnt, "locked_until": now + LOCK_SECONDS, "ts": now}
            info["locked"] = True
            info["remaining"] = LOCK_SECONDS
        else:
            store.setdefault("fails", {})[ip] = {
                "count": cnt, "locked_until": 0, "ts": now}
        _write(store)
        return False, info


def logout(request):
    token = request.cookies.get(COOKIE, "")
    with _lock:
        store = _init_store()
        store.get("sessions", {}).pop(token, None)
        _write(store)


def check_password_policy(pwd):
    """新设密码策略：长度 4–64 个字符，不限制字符构成。

    纯数字、纯字母、全符号、中文都可以——策略只约束长度，不做复杂度/字典检查。
    仅作用于「设置密码」环节；登录侧不校验，历史短密码用户不会被挡在门外。
    返回错误文案；合规返回 None。
    """
    n = len(pwd or "")
    if n < MIN_PASSWORD_LEN:
        return "新密码至少 " + str(MIN_PASSWORD_LEN) + " 位字符"
    if n > MAX_PASSWORD_LEN:
        return "新密码最多 " + str(MAX_PASSWORD_LEN) + " 位字符"
    return None


def change_password(request, old_pwd, new_pwd):
    """登录后修改密码；成功后除当前会话外全部失效。

    密码强度只在此处约束（新设密码）：旧版本可能已经存在 4 位的短密码，
    若在登录侧强行校验，老用户会被直接关在门外。
    """
    if not valid_session(request):
        return False, "未登录"
    with _lock:
        store = _init_store()
        if not _verify(store, old_pwd):
            return False, "原密码错误"
        policy_err = check_password_policy(new_pwd)
        if policy_err:
            return False, policy_err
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
