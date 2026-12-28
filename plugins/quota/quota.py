#!/usr/bin/python3
# -*- coding: utf-8 -*-
"""gcli（原 quota）— 套餐限额查询（buddy Launcher command mode 插件）。

数据流：stdin PluginInput JSON → 读 ~/.cc-switch/cc-switch.db（read-only）
→ 域名分类（kimi / GLM）→ (kind, token) 去重 + 可选本机 Antigravity CLI（agy usage --json）
→ 并发 fetch 各家 quota → 解析双窗（5h 滚动 / 周或月窗）→ stdout 文本 + BUDDY_OUTPUT_CARD。

协议语义 1:1 移植自 gcli（~/workspace/honeydo/packages/gcli/src/cli.ts:548-820）：
kimi  GET {domain}/coding/v1/usages            Authorization: Bearer <token>
glm   GET {domain}/api/monitor/usage/quota/limit  Authorization: <token>（裸）
agy   `agy usage --json`（remaining_fraction 转为已用百分比，与 kimi/GLM 语义对齐）

纪律：
- 恒 exit 0——所有失败走 stdout 降级文案（exit≠0 会走 pluginCrash，不可控）。
- token 只进 Authorization 头；stdout/stderr/异常消息永不包含 token。
- 畸形输入（DB 缺失 / 非 JSON / 响应畸形）一律降级不抛错（gcli 同款）。
- python3.9（/usr/bin/python3）stdlib-only，无第三方依赖。
"""

import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from urllib import request as _urlrequest

# 分级阈值（对齐 gcli QUOTA_HIGH / QUOTA_MID，statusline-sage 同源）
QUOTA_HIGH = 85
QUOTA_MID = 60

# 触发词（与 plugin.json keywords 同源）；query 剥词后非空才按名称过滤
TRIGGER_WORDS = ("gcli", "限额", "套餐", "用量")

REQUEST_TIMEOUT_S = 3.0   # per-request 超时（plugin timeout 15s 的内部自限）
AGY_TIMEOUT_S = 10.0      # agy usage --json 子进程超时（实测 2-6s，落在 15s 内）
MAX_WORKERS = 5           # 本机典型条目数 ≤4 + agy 子进程
MAX_BODY_BYTES = 1 << 20  # 响应体上限 1MiB

AGY_SEARCH_ALIASES = ("antigravity", "agy", "gemini", "claude", "gpt")

WARN_TEXT = "⚠️ 暂时无法获取"
DEGRADE_TEXT = "📶 套餐限额：查询出现问题，请稍后再试\n"

# JS Number(string) 仅在字符串形态走 float()；bool 显式拒（JS typeof 非 number）。
# 已知微小差异：JS Number("") === 0，python float("") 抛错 → 视为无效。
# 实际消费方（limit<=0 / percentage 缺失）两条路径下都等价于「窗口丢弃」。


# ---------------------------------------------------------------------------
# 协议纯函数（gcli cli.ts 移植，语义 1:1）
# ---------------------------------------------------------------------------

def build_quota_request(base_url, token):
    """域名 → (kind, url, auth_header)；不支持 / 信息缺失 → None（零请求）。"""
    if not isinstance(base_url, str) or base_url == "":
        return None
    if not isinstance(token, str) or token == "":
        return None
    m = re.match(r"^https?://[^/]+", base_url)
    if m is None:
        return None
    domain = m.group(0)
    if "kimi.com" in base_url or "moonshot" in base_url:
        return ("kimi", domain + "/coding/v1/usages", "Bearer " + token)
    if "bigmodel" in base_url or "z.ai" in base_url:
        # GLM 契约：裸 token（带 Bearer 前缀会 401）
        return ("glm", domain + "/api/monitor/usage/quota/limit", token)
    return None


def _to_num(v):
    """kimi/glm 数值字段（JSON 字符串形态常见）安全转 float；非法 → None。"""
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        n = float(v)
    elif isinstance(v, str):
        try:
            n = float(v)
        except ValueError:
            return None
    else:
        return None
    if not math.isfinite(n):
        return None
    return n


def _to_reset_iso(v):
    """重置时间规整：字符串（ISO）原样透传；正的有限数按 epoch-ms 转 ISO。

    gcli parity：非法字符串原样返回，解析失败推迟到 format_reset（→ 省略 ↻）。
    """
    if isinstance(v, str) and v != "":
        return v
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)) and math.isfinite(v) and v > 0:
        total_ms = int(v)  # JS Date(v) 截断小数 ms
        secs, ms = divmod(total_ms, 1000)
        dt = datetime.fromtimestamp(secs, tz=timezone.utc)
        return dt.strftime("%Y-%m-%dT%H:%M:%S") + ".%03dZ" % ms
    return None


_ISO_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[Tt ](\d{2}:\d{2}:\d{2})(?:\.(\d+))?"
    r"\s*(Z|z|[+-]\d{2}:?\d{2})?$"
)


def _parse_iso_ms(s):
    """ISO8601 → epoch-ms；解析失败 → None（3.9 无 fromisoformat 的 Z 支持，手动归一）。"""
    txt = s.strip()
    m = _ISO_RE.match(txt)
    if m is not None:
        date, hms, frac, tz = m.groups()
        if frac:
            frac = frac[:6].ljust(6, "0")
        if tz is None:
            tz = ""
        elif tz in ("Z", "z"):
            tz = "+00:00"
        elif ":" not in tz:
            tz = tz[:3] + ":" + tz[3:]
        txt = date + "T" + hms + (("." + frac) if frac else "") + tz
    try:
        dt = datetime.fromisoformat(txt)
    except ValueError:
        return None
    return int(dt.timestamp() * 1000)


def _kimi_window(detail):
    """单个 kimi 用量窗口：used/limit 字符串；used 缺失用 limit−remaining 兜底。

    任一环节畸形 → None（整窗丢弃，绝不抛错）。pct = floor(used/limit*100)。
    """
    if not isinstance(detail, dict):
        return None
    limit = _to_num(detail.get("limit"))
    used = _to_num(detail.get("used"))
    if used is None:
        remaining = _to_num(detail.get("remaining"))
        if limit is not None and remaining is not None:
            used = limit - remaining
    if limit is None or used is None or limit <= 0:
        return None
    reset_iso = _to_reset_iso(detail.get("resetTime"))
    if reset_iso is None:
        return None
    return (int(math.floor(used / limit * 100)), reset_iso)


def _kimi_ratio_window(detail):
    """新套餐 ratio 窗口：used_ratio × 100 四舍五入；reset_time 为 ISO。"""
    if not isinstance(detail, dict):
        return None
    ratio = _to_num(detail.get("used_ratio"))
    reset_iso = _to_reset_iso(detail.get("reset_time"))
    if ratio is None or ratio < 0 or reset_iso is None:
        return None
    return (int(math.floor(ratio * 100 + 0.5)), reset_iso)


def parse_kimi_usages(body):
    """kimi /coding/v1/usages：新套餐优先 usages.limit_5h + limit_month_total；
    旧套餐回退 limits[] 300min + 顶层 usage 周窗。limit_month_code 仅为总池拆分。
    畸形 → 缺窗口。返回 {"short": (pct, iso)|缺, "monthly"/"weekly": ...}。
    """
    out = {}
    if not isinstance(body, dict):
        return out
    ratios = body.get("usages")
    if not isinstance(ratios, dict):
        ratios = {}
    short = _kimi_ratio_window(ratios.get("limit_5h"))
    if short is not None:
        out["short"] = short
    else:
        limits = body.get("limits")
        if not isinstance(limits, list):
            limits = []
        for item in limits:
            if not isinstance(item, dict):
                continue
            window = item.get("window")
            if not isinstance(window, dict):
                continue
            if _to_num(window.get("duration")) != 300:
                continue
            unit = window.get("timeUnit")
            if not isinstance(unit, str) or "MINUTE" not in unit:
                continue
            win = _kimi_window(item.get("detail"))
            if win is not None:
                out["short"] = win
    monthly = _kimi_ratio_window(ratios.get("limit_month_total"))
    if monthly is not None:
        out["monthly"] = monthly
    else:
        weekly = _kimi_window(body.get("usage"))
        if weekly is not None:
            out["weekly"] = weekly
    return out


def parse_glm_quota(body):
    """GLM /api/monitor/usage/quota/limit：data.limits[] 取 TOKENS_LIMIT /
    CREDIT_LIMIT（percentage + nextResetTime epoch-ms），按重置时间升序——
    首个 = 5h 短窗，末个 = 周窗。畸形 → 缺窗口。
    """
    out = {}
    if not isinstance(body, dict):
        return out
    data = body.get("data")
    if not isinstance(data, dict):
        return out
    limits = data.get("limits")
    if not isinstance(limits, list):
        limits = []
    wins = []
    for item in limits:
        if not isinstance(item, dict):
            continue
        if item.get("type") not in ("TOKENS_LIMIT", "CREDIT_LIMIT"):
            continue
        pct = _to_num(item.get("percentage"))
        if pct is None:
            continue
        reset_iso = _to_reset_iso(item.get("nextResetTime"))
        if reset_iso is None:
            continue
        wins.append((int(math.floor(pct)), reset_iso))
    wins.sort(key=lambda w: w[1])  # ISO 字符串序 = 时间序
    if wins:
        out["short"] = wins[0]
    if len(wins) > 1:
        out["weekly"] = wins[-1]
    return out


def _agy_group_meta(group_name):
    """Antigravity group.name → (展示名, 检索别名列表)。"""
    raw = group_name.strip() if isinstance(group_name, str) else ""
    low = raw.lower()
    if "gemini" in low:
        return ("Antigravity · Gemini",
                ["Antigravity · Gemini", "antigravity", "agy", "gemini"])
    if "claude" in low or "gpt" in low:
        return ("Antigravity · Claude/GPT",
                ["Antigravity · Claude/GPT", "antigravity", "agy", "claude", "gpt"])
    label = ("Antigravity · %s" % raw) if raw else "Antigravity"
    names = [label, "antigravity", "agy"]
    if raw:
        names.append(raw)
    return (label, names)


def parse_agy_usage(body):
    """解析 `agy usage --json` 输出 → 条目结果列表。

    - 仅 status=="SUCCESS" 时解析 command.data.groups[]；畸形/非对象 → []。
    - remaining_fraction（剩余比例 0..1）转换为已用百分比 round((1 - rem) * 100)，
      clamp 到 [0, 100]，与 kimi/GLM 及红黄绿阈值语义一致。
    - 未使用窗口（如 remaining_fraction==1 缺 reset_time）reset_iso 为 ""，
      渲染层自动省略 ↻。
    """
    if not isinstance(body, dict) or body.get("status") != "SUCCESS":
        return []
    cmd = body.get("command")
    if not isinstance(cmd, dict):
        return []
    data = cmd.get("data")
    if not isinstance(data, dict):
        return []
    groups = data.get("groups")
    if not isinstance(groups, list):
        return []

    results = []
    for grp in groups:
        if not isinstance(grp, dict):
            continue
        buckets = grp.get("buckets")
        if not isinstance(buckets, list):
            continue
        wins = {}
        for b in buckets:
            if not isinstance(b, dict):
                continue
            rem = _to_num(b.get("remaining_fraction"))
            if rem is None:
                continue
            used_pct = int(max(0, min(100, round((1.0 - rem) * 100.0))))
            reset_iso = _to_reset_iso(b.get("reset_time")) or ""
            win_kind = b.get("window")
            bid = b.get("id")
            win_low = win_kind.lower() if isinstance(win_kind, str) else ""
            bid_low = bid.lower() if isinstance(bid, str) else ""
            if win_low == "5h" or bid_low.endswith("-5h"):
                wins["short"] = (used_pct, reset_iso)
            elif win_low == "weekly" or bid_low.endswith("-weekly"):
                wins["weekly"] = (used_pct, reset_iso)
        if not wins:
            continue
        dname, names = _agy_group_meta(grp.get("name"))
        results.append({
            "display_name": dname,
            "names": names,
            "is_current": False,
            "kind": "antigravity",
            "windows": wins,
            "error": False,
        })
    return results


def find_agy_bin(home):
    """定位本机已初始化的 Antigravity CLI（agy）可执行路径；未安装或未初始化 → None。

    仅当 $HOME/.gemini/antigravity-cli 存在时视作已配置（既避免未登录机器白等超时，
    也保证隔离 HOME 的单测/验收测试零外部副作用）。
    """
    if not isinstance(home, str) or not home:
        return None
    if not os.path.isdir(os.path.join(home, ".gemini", "antigravity-cli")):
        return None
    local_bin = os.path.join(home, ".local", "bin", "agy")
    if os.path.isfile(local_bin) and os.access(local_bin, os.X_OK):
        return local_bin
    return shutil.which("agy")


def should_query_agy(query):
    """空 query 或命中任一 Antigravity 别名子串时才触发 agy 子进程查询。"""
    q = (query or "").strip().lower()
    if not q:
        return True
    return any(q in alias for alias in AGY_SEARCH_ALIASES)


def fetch_agy_usage_body(agy_bin):
    """调用 `agy usage --json`（无 tty、关 stdin）并解析 JSON 输出。"""
    proc = subprocess.run(
        [agy_bin, "usage", "--json"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=AGY_TIMEOUT_S,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError("agy exited %d" % proc.returncode)
    raw = proc.stdout[:MAX_BODY_BYTES]
    return json.loads(raw.decode("utf-8", "replace"))


def _agy_error_entry():
    return {
        "display_name": "Antigravity",
        "names": ["Antigravity"] + list(AGY_SEARCH_ALIASES),
        "is_current": False,
        "kind": "antigravity",
        "windows": {},
        "error": True,
    }


def format_reset(reset_iso, now_ms):
    """重置时刻 → 相对时长（3h20m / 2d4h）；<1m（已重置/将重置）或解析失败 → None。"""
    if not isinstance(reset_iso, str) or reset_iso == "":
        return None
    t = _parse_iso_ms(reset_iso)
    if t is None:
        return None
    minutes = int(math.floor((t - now_ms) / 60000.0))
    if minutes < 1:
        return None
    if minutes < 60:
        return "%dm" % minutes
    hours = minutes // 60
    rem_min = minutes % 60
    if hours < 24:
        return ("%dh%dm" % (hours, rem_min)) if rem_min else ("%dh" % hours)
    days = hours // 24
    rem_hours = hours % 24
    return ("%dd%dh" % (days, rem_hours)) if rem_hours else ("%dd" % days)


# ---------------------------------------------------------------------------
# cc-switch 数据源（read-only）
# ---------------------------------------------------------------------------

def read_provider_rows(db_path):
    """providers 表（app_type='claude'）→ [(name, base_url, token, is_current)]。

    read-only URI 打开（WAL 并发安全，不干扰 cc-switch 写入）；解析失败的
    条目降级为 env 空（build_quota_request 会跳过），表级失败向上抛由 run 兜底。
    """
    conn = sqlite3.connect("file:%s?mode=ro" % db_path, uri=True)
    try:
        cur = conn.execute(
            "SELECT name, settings_config, is_current "
            "FROM providers WHERE app_type='claude'")
        raw = cur.fetchall()
    finally:
        conn.close()
    rows = []
    for name, cfg_text, is_current in raw:
        cfg = {}
        if isinstance(cfg_text, str) and cfg_text:
            try:
                loaded = json.loads(cfg_text)
                if isinstance(loaded, dict):
                    cfg = loaded
            except ValueError:
                cfg = {}
        env = cfg.get("env")
        if not isinstance(env, dict):
            env = {}
        rows.append((
            name if isinstance(name, str) else "",
            env.get("ANTHROPIC_BASE_URL"),
            env.get("ANTHROPIC_AUTH_TOKEN"),
            bool(is_current),
        ))
    return rows


def collect_targets(rows):
    """域名分类 + (kind, token) 去重：同 token 条目合入一组（名取首个，
    is_current 按组内任一条目 OR）。不支持条目跳过。保持 DB 出现行序。"""
    groups = {}
    order = []
    for name, base_url, token, is_current in rows:
        req = build_quota_request(base_url, token)
        if req is None:
            continue
        kind, url, auth = req
        key = (kind, token)
        if key not in groups:
            groups[key] = {
                "kind": kind, "url": url, "auth": auth,
                "names": [], "is_current": False,
            }
            order.append(key)
        g = groups[key]
        g["names"].append(name)
        if is_current:
            g["is_current"] = True
    return [groups[k] for k in order]


def display_name(target):
    """展示名：组内首个条目名；多条目合并时附「（等 N 个条目）」。"""
    names = target.get("names") or [""]
    if len(names) > 1:
        return "%s（等 %d 个条目）" % (names[0], len(names))
    return names[0]


def filter_targets(targets, query):
    """query（已剥触发词）非空时按条目名子串过滤（大小写不敏感，任一名字命中即留）。"""
    q = (query or "").strip().lower()
    if not q:
        return list(targets)
    return [t for t in targets
            if any(q in n.lower() for n in t.get("names", []))]


# ---------------------------------------------------------------------------
# 网络 + 渲染
# ---------------------------------------------------------------------------

def fetch_quota_body(url, auth_header):
    """请求 quota 端点并解析 JSON body。token 只进 Authorization 头。"""
    req = _urlrequest.Request(url)
    req.add_header("Authorization", auth_header)
    with _urlrequest.urlopen(req, timeout=REQUEST_TIMEOUT_S) as resp:
        raw = resp.read(MAX_BODY_BYTES)
    return json.loads(raw.decode("utf-8", "replace"))


def windows_for(kind, body):
    if kind == "kimi":
        return parse_kimi_usages(body)
    return parse_glm_quota(body)


def fetch_all(targets, agy_bin=None):
    """并发 fetch（ThreadPoolExecutor）：HTTP 请求与可选 agy 子进程并行执行。

    单条目失败 → error 标记降级；返回 (cc_outcomes, agy_results)。
    仅传 targets 时保持旧调用方兼容（返回 cc_outcomes 列表）；传 agy_bin 时返回
    (cc_outcomes, agy_results) 由 run 消费。
    """

    def work_http(target):
        try:
            body = fetch_quota_body(target["url"], target["auth"])
            return {"windows": windows_for(target["kind"], body), "error": False}
        except Exception:
            return {"windows": {}, "error": True}

    def work_agy(bin_path):
        try:
            body = fetch_agy_usage_body(bin_path)
            parsed = parse_agy_usage(body)
            return parsed if parsed else [_agy_error_entry()]
        except Exception:
            return [_agy_error_entry()]

    total_jobs = len(targets) + (1 if agy_bin else 0)
    workers = min(MAX_WORKERS, max(1, total_jobs))
    with ThreadPoolExecutor(max_workers=workers) as ex:
        http_futures = [ex.submit(work_http, t) for t in targets]
        agy_future = ex.submit(work_agy, agy_bin) if agy_bin else None
        outcomes = []
        for f in http_futures:
            try:
                r = f.result(timeout=REQUEST_TIMEOUT_S * 3)
            except Exception:
                r = {"windows": {}, "error": True}
            outcomes.append(r)
        if agy_future is None:
            return outcomes
        try:
            agy_results = agy_future.result(timeout=AGY_TIMEOUT_S + 2.0)
        except Exception:
            agy_results = [_agy_error_entry()]
        return outcomes, agy_results


def _long_window(wins):
    """长窗统一出口：Kimi 新月度总池优先，其余provider/旧套餐用周窗。"""
    if wins.get("monthly") is not None:
        return ("月窗", wins["monthly"])
    return ("周窗", wins.get("weekly"))


def level_dot(pcts):
    """双窗最大 pct → 状态点：≥85 🔴 / ≥60 🟡 / 其余 🟢；无数据 🟡（未知）。"""
    if not pcts:
        return "🟡"
    m = max(pcts)
    if m >= QUOTA_HIGH:
        return "🔴"
    if m >= QUOTA_MID:
        return "🟡"
    return "🟢"


def format_segment(label, win, now_ms):
    """单窗段：`5h 12% ↻3h20m`；窗口缺失 → ⚠️；重置过期/缺失 → 省 ↻（gcli parity）。"""
    if win is None:
        return WARN_TEXT
    pct, reset_iso = win
    rel = format_reset(reset_iso, now_ms)
    if rel is None:
        return "%s %d%%" % (label, pct)
    return "%s %d%% ↻%s" % (label, pct, rel)


def render_report(results, now_ms):
    """渲染最终文本（纯文本 + emoji，无 ANSI，plain text 下同样可读）。"""
    lines = ["📶 gcli 套餐限额（%d 个）" % len(results), ""]
    for r in results:
        title = r.get("display_name", "")
        if r.get("is_current"):
            # 合并名以「）」结尾时省额外空格，避免「） · 」双分隔
            sep = "" if title.endswith("）") else " "
            title += sep + "· 当前使用中"
        if r.get("error"):
            dot = "🟡"
            detail = WARN_TEXT
        else:
            wins = r.get("windows") or {}
            long_label, long_win = _long_window(wins)
            pcts = [w[0] for w in (wins.get("short"), long_win)
                    if w is not None]
            dot = level_dot(pcts)
            detail = " ｜ ".join([
                format_segment("5h", wins.get("short"), now_ms),
                format_segment(long_label, long_win, now_ms),
            ])
        lines.append("%s %s" % (dot, title))
        lines.append("　 " + detail)
        lines.append("")
    return "\n".join(lines).rstrip("\n") + "\n"


def card_level(pcts):
    """双窗最大 pct → level 字符串（阈值沿用 level_dot：<60 ok / 60-85 warn / ≥85 danger；
    无数据 warn，与 🟡「未知」同语义）。"""
    if not pcts:
        return "warn"
    m = max(pcts)
    if m >= QUOTA_HIGH:
        return "danger"
    if m >= QUOTA_MID:
        return "warn"
    return "ok"


def render_card(report, now_ms=None):
    """渲染 card JSON dict（BUDDY_OUTPUT_CARD 通道，结构见 state.md ## 契约规约）。

    - now_ms 可选：单参形态 render_card(report) 即契约签名；测试可注入锚点固定 reset 相对时长
    - percent 产出前 clamp 到 [0,100]（双侧防御的插件侧；Swift 解码侧再 clamp）
    - title 含「gcli」字样（验收谓词 s1p3「stdout 或卡片 title 含 gcli」依赖此字样）
    - badge：is_current → 「使用中」，否则空串（字段恒序列化存在，可空）
    - 缺窗口条目不渲染该行（stdout 文本仍有 ⚠️ 兜底）
    - 字段语义通用（无 quota 专有名词），未来插件可复用
    """
    if now_ms is None:
        now_ms = int(time.time() * 1000)
    entries = []
    for r in report:
        wins = r.get("windows") or {}
        long_label, long_win = _long_window(wins)
        pcts = [w[0] for w in (wins.get("short"), long_win)
                if w is not None]
        windows = []
        for label, win in (("5h", wins.get("short")), (long_label, long_win)):
            if win is None:
                continue
            windows.append({
                "label": label,
                "percent": int(max(0, min(100, win[0]))),
                "reset": format_reset(win[1], now_ms) or "",
            })
        entries.append({
            "name": r.get("display_name", ""),
            "level": "warn" if r.get("error") else card_level(pcts),
            "badge": "使用中" if r.get("is_current") else "",
            "windows": windows,
        })
    return {"title": "gcli 套餐限额 · %d 个" % len(report), "entries": entries}


# ---------------------------------------------------------------------------
# stdin 侧容错
# ---------------------------------------------------------------------------

def parse_stdin(raw):
    """PluginInput JSON 容错解析：任何形态失败 → 空 query（显示全部）。"""
    data = {}
    if isinstance(raw, str) and raw.strip():
        try:
            loaded = json.loads(raw)
            if isinstance(loaded, dict):
                data = loaded
        except ValueError:
            data = {}
    query = data.get("query")
    return {"query": query if isinstance(query, str) else ""}


def strip_trigger(query):
    """剥掉 query 开头的触发词（大小写不敏感）；非空剩余部分作为过滤词。

    W2 新增：query 是任一触发词的非空真前缀（如 "gc" ⊂ "gcli"）→ 返回 ""
    （半截触发词 = 用户只输了触发词无参数，纵深防御：覆盖 AI 路由 extractedQuery
    旁支与直调场景，对齐 Swift stripKeywordPrefix 同款分支）。
    """
    if not isinstance(query, str):
        return ""
    q = query.strip()
    low = q.lower()
    for word in TRIGGER_WORDS:
        w = word.lower()
        if low == w:
            return ""
        if low.startswith(w + " "):
            return q[len(w):].strip()
    # 半截触发词前缀分支（空 query 不命中：startswith("") 恒真，需显式守卫）
    if low:
        for word in TRIGGER_WORDS:
            if word.lower().startswith(low):
                return ""
    return q


# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

def run(raw_input):
    """主流程。返回 (stdout 文本, card dict | None)——card 仅在成功渲染报告时产出；
    无匹配/DB 缺失等降级路径 card=None（让 stdout 文本走文本通道，不被卡片吞掉无匹配提示）。"""
    now_ms = int(time.time() * 1000)
    query = strip_trigger(parse_stdin(raw_input).get("query"))

    home = os.environ.get("HOME", "")
    db_path = os.path.join(home, ".cc-switch", "cc-switch.db") if home else ""
    agy_bin = find_agy_bin(home)

    db_missing = not db_path or not os.path.isfile(db_path)
    db_error = False
    cc_targets = []
    if not db_missing:
        try:
            cc_targets = collect_targets(read_provider_rows(db_path))
        except Exception:
            db_error = True

    # 无任何可用数据源时保留原有降级提示
    if not cc_targets and not agy_bin:
        if db_missing:
            return ("📶 套餐限额：未找到 cc-switch 数据库（~/.cc-switch/cc-switch.db）\n"
                    "装好并使用过 cc-switch（配置过任一 kimi / GLM 条目）后再来查询。\n", None)
        if db_error:
            return ("📶 套餐限额：cc-switch 数据库暂时读不了（可能正被占用）\n"
                    "稍后再试。\n", None)
        return ("📶 套餐限额：cc-switch 里没有可查询的 kimi / GLM 套餐条目\n"
                "目前仅支持 kimi（kimi.com / moonshot）、智谱 GLM"
                "（bigmodel / z.ai）与 Antigravity CLI（agy）。\n", None)

    filtered_cc = filter_targets(cc_targets, query)
    want_agy = bool(agy_bin) and should_query_agy(query)
    if not filtered_cc and not want_agy:
        return "📶 套餐限额：没有名称匹配「%s」的条目\n" % query, None

    if want_agy:
        cc_outcomes, agy_results = fetch_all(filtered_cc, agy_bin=agy_bin)
        agy_results = filter_targets(agy_results, query)
    else:
        cc_outcomes = fetch_all(filtered_cc)
        agy_results = []

    results = []
    for target, outcome in zip(filtered_cc, cc_outcomes):
        results.append({
            "display_name": display_name(target),
            "names": target["names"],
            "is_current": target["is_current"],
            "kind": target["kind"],
            "windows": outcome["windows"],
            "error": outcome["error"],
        })
    results.extend(agy_results)

    if not results:
        return "📶 套餐限额：没有名称匹配「%s」的条目\n" % query, None

    return render_report(results, now_ms), render_card(results, now_ms)


def main():
    try:
        raw = "" if sys.stdin.isatty() else sys.stdin.read()
    except Exception:
        raw = ""
    card = None
    try:
        output, card = run(raw)
    except Exception:
        # 灾难兜底：恒 exit 0（exit≠0 走 pluginCrash 展示 stderr，不可控）
        output = DEGRADE_TEXT
        card = None
    # 卡片通道（W3）：BUDDY_OUTPUT_CARD env 存在且 run 产出卡片时写 JSON 文件；
    # 写失败静默忽略（框架侧 readCardOutputSafely 读不到文件 → card=nil → stdout 兜底照常）。
    card_path = os.environ.get("BUDDY_OUTPUT_CARD")
    if card is not None and card_path:
        try:
            with open(card_path, "w", encoding="utf-8") as f:
                json.dump(card, f, ensure_ascii=False)
        except Exception:
            pass
    sys.stdout.write(output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
