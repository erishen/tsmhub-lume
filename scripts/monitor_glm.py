#!/usr/bin/env python3
"""tsm-hub glm 免费额度守护 + 自动收编。

glm 平台有两档：
  - glm-4-flash  永久免费模型（实测可用，本脚本主盯这个）
  - glm-5.3-flash 付费档，此前长期 HTTP 429 限频（仅在恢复后才作深兜底）

本脚本做两件事：
  1. 探测免费的 glm-4-flash 是否可用；可用则确保它已收编进主兜底链
     （prio 97，排在 sensenova 96 之后、gemini 98 之前）；若因配置漂移被移除则自动补回。
  2. 探测付费 glm-5.3-flash 是否脱离限频；恢复后自动以 prio 100 收编为最后兜底
     （排在 kimi 99 之后，纯冗余，非免费）。

用法：
    python3 monitor_glm.py            # 立即探一次
    # 已挂 crontab（每 6 小时自动探，目标是 tsmhub-lume 的 :19070）：
    #   0 */6 * * * cd <repo-root> && /usr/bin/python3 scripts/monitor_glm.py >> /tmp/monitor_glm.log 2>&1

依赖：仅标准库（urllib/json），无第三方包。
网关：tsmhub-lume（GET/POST /api/routes），写操作需 ?role=agent_operator 过 execute 闸门；
provider 的 api_key 若为 env:VAR 引用，自动从进程环境或仓库根 .env 解析。
"""
import base64
import hashlib
import hmac
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

# 本脚本随仓库移动过（根目录 -> scripts/），config 与 GW 一律按“仓库根目录”定位，
# 不再依赖脚本自身所在目录，避免挪位置后 data/config.json 解析错位。
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CFG = os.path.join(REPO_ROOT, "data", "config.json")
GW = "http://127.0.0.1:19070"
ROUTE_KEYS = ["", "agnes-2.0-flash", "chat", "fast", "deepseek-v4-flash"]
# 上次探测结果，用于「仅在状态翻转时通知」，避免每 6 小时刷群。
STATE_FILE = os.path.join(REPO_ROOT, "data", ".monitor_glm_state.json")


def _env(name, default=""):
    """读环境变量，回落到仓库根 .env（cron 启动时环境极简，拿不到 compose 的变量）。"""
    val = os.environ.get(name)
    if val:
        return val
    env_path = os.path.join(REPO_ROOT, ".env")
    if os.path.exists(env_path):
        with open(env_path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                if k.strip() == name:
                    return v.strip().strip('"').strip("'")
    return default


def notify(title, text):
    """推钉钉群：复用 .env 里的 DINGTALK_*，和 dingtalk-bridge 共用同一个机器人（含加签）。"""
    if not text.startswith("【运维告警】"):
        text = "【运维告警】" + text
    url = _env("DINGTALK_WEBHOOK_URL")
    if not url:
        print("  [notify] 未配置 DINGTALK_WEBHOOK_URL，跳过推送")
        return False
    if _env("DINGTALK_DRY_RUN", "0").lower() not in ("0", "false", ""):
        print(f"  [notify:dry-run] {title}")
        return True
    secret = _env("DINGTALK_WEBHOOK_SECRET")
    if secret:
        ts = str(int(time.time() * 1000))
        sign = base64.b64encode(hmac.new(
            secret.encode(), f"{ts}\n{secret}".encode(), hashlib.sha256
        ).digest()).decode()
        url += ("&" if "?" in url else "?") + urllib.parse.urlencode(
            {"timestamp": ts, "sign": sign})
    body = json.dumps({"msgtype": "markdown",
                       "markdown": {"title": title, "text": text}}).encode()
    req = urllib.request.Request(url, data=body,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            d = json.load(r)
        if d.get("errcode") == 0:
            print(f"  [notify] 已推送：{title}")
            return True
        print(f"  [notify] 推送失败 errcode={d.get('errcode')} {d.get('errmsg')}")
        return False
    except Exception as e:  # noqa: BLE001
        print(f"  [notify] 推送异常 {type(e).__name__}: {str(e)[:60]}")
        return False


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(state):
    try:
        os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
        with open(STATE_FILE, "w") as f:
            json.dump(state, f)
    except OSError:
        pass



def load_cfg():
    with open(CFG) as f:
        return json.load(f)


def resolve_key(raw):
    """解析 provider 的 api_key：支持 env:VAR 引用（优先进程环境，其次仓库根 .env）。"""
    if not raw or not raw.startswith("env:"):
        return raw
    return _env(raw[4:], raw)


def probe(glm, model):
    base = glm["base_url"].rstrip("/") + "/chat/completions"
    body = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": "reply: ok"}],
        "max_tokens": 8,
    }).encode()
    req = urllib.request.Request(
        base, data=body,
        headers={"Authorization": f"Bearer {resolve_key(glm.get('api_key', ''))}",
                 "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            json.load(r)
            return True, None
    except urllib.error.HTTPError as e:
        return False, f"HTTP {e.code}"
    except Exception as e:  # noqa: BLE001
        return False, str(e)[:80]


def admin_get(token, path, retries=3):
    """读网关 JSON。偶发 socket.timeout 不该让整脚本崩（原实现无 try/except，
    一次超时就抛 traceback 退出 1）。这里短重试，最终失败返回 None 由调用方处理。"""
    last = None
    for i in range(retries):
        try:
            req = urllib.request.Request(GW + path, headers={"X-Admin-Token": token})
            with urllib.request.urlopen(req, timeout=15) as r:
                return json.load(r)
        except Exception as e:  # noqa: BLE001
            last = e
            print(f"  [admin_get] 第{i + 1}/{retries} 次读取 {path} 失败：{type(e).__name__}: {str(e)[:60]}")
            if i < retries - 1:
                time.sleep(2)
    print(f"  [admin_get] 重试 {retries} 次仍失败，放弃：{type(last).__name__}")
    return None


def admin_upsert_route(token, route):
    req = urllib.request.Request(
        GW + "/api/routes?role=agent_operator", data=json.dumps(route).encode(),
        headers={"X-Admin-Token": token, "Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=10) as r:
        return r.status


def ensure_target(routes, token, key, provider_id, model, priority):
    rt = routes.get(key)
    if not rt:
        print(f"  路由 {key!r} 不存在，跳过")
        return
    targets = rt.get("targets", [])
    if any(t.get("provider_id") == provider_id and t.get("model") == model for t in targets):
        return  # 已存在
    targets.append({"provider_id": provider_id, "model": model,
                    "priority": priority, "weight": 1})
    rt["targets"] = targets
    st = admin_upsert_route(token, rt)
    print(f"  路由 {key!r} 补回 {provider_id}/{model} @prio{priority} -> HTTP {st}")


def main():
    if "--notify-test" in sys.argv[1:]:
        notify("GLM 守护通知测试",
               "## GLM 守护通知测试\n\n"
               "- 这是一条连通性测试消息，证明 GLM 守护定时任务能推钉钉群\n"
               "- 机器人：与 dingtalk-bridge 共用同一个（含加签）\n")
        return

    cfg = load_cfg()
    token = cfg.get("settings", {}).get("admin_token") or cfg.get("admin_token")
    glm = next((p for p in cfg["providers"] if p["name"] == "glm"), None)
    if not glm:
        print("glm provider not found in config")
        sys.exit(1)

    routes = admin_get(token, "/api/routes")
    if routes is None:
        print("[!] 网关 /api/routes 重试后仍不可达（可能正忙或未起），本次跳过，退出码 2")
        sys.exit(2)
    if isinstance(routes, dict) and "routes" in routes:  # tsmhub-lume: {"routes":[...]}
        routes = routes["routes"]
    if isinstance(routes, list):  # 兼容 list / dict 两种返回
        routes = {r.get("model") or r.get("key") or "": r for r in routes}

    prev = load_state()
    now = time.strftime("%Y-%m-%d %H:%M:%S")

    # 1) 免费 glm-4-flash：可用则守护其位于 prio 97
    ok4, err4 = probe(glm, "glm-4-flash")
    cur4 = "up" if ok4 else "down"
    if ok4:
        print("glm-4-flash（免费）可用，守护主兜底链 prio97…")
        try:
            for key in ROUTE_KEYS:
                ensure_target(routes, token, key, "glm", "glm-4-flash", 97)
            print("完成：免费 glm-4-flash 已在兜底链（sensenova 96 之后、gemini 98 之前）。")
        except Exception as e:  # noqa: BLE001
            print(f"补写路由失败：{type(e).__name__}: {str(e)[:80]}")
            notify("GLM 兜底链维护失败告警",
                   f"## GLM 兜底链维护失败告警\n\n"
                   f"- 操作：补回 glm-4-flash @prio97\n"
                   f"- 错误：{type(e).__name__}\n"
                   f"- 时间：{now}\n")
    else:
        print(f"glm-4-flash（免费）暂不可用（{err4}），跳过。")

    prev4 = prev.get("glm-4-flash", "")
    if prev4 and prev4 != cur4:  # 仅在状态翻转时通知；首次运行只记基线，不刷群
        if cur4 == "down":
            notify("GLM 免费模型掉线告警",
                   f"## GLM 免费模型掉线告警\n\n"
                   f"- 模型：glm-4-flash（免费）\n"
                   f"- 原因：{err4}\n"
                   f"- 影响：主兜底链 prio97 位缺席，少一层免费兜底\n"
                   f"- 时间：{now}\n")
        else:
            notify("GLM 免费模型恢复告警",
                   f"## GLM 免费模型恢复告警\n\n"
                   f"- 模型：glm-4-flash（免费）已恢复可用\n"
                   f"- 已守护：主兜底链 prio97\n"
                   f"- 时间：{now}\n")

    # 2) 付费 glm-5.3-flash：脱离限频才收编为 prio100 深兜底（非免费）
    ok5, err5 = probe(glm, "glm-5.3-flash")
    cur5 = "ok" if ok5 else "limited"
    if ok5:
        print("glm-5.3-flash（付费）已脱离限频，收编为 prio100 深兜底…")
        try:
            for key in ROUTE_KEYS:
                ensure_target(routes, token, key, "glm", "glm-5.3-flash", 100)
            print("完成：付费 glm-5.3-flash 已作为最后兜底进入兜底链。")
        except Exception as e:  # noqa: BLE001
            print(f"补写路由失败：{type(e).__name__}: {str(e)[:80]}")
    else:
        print(f"glm-5.3-flash（付费）仍限频（{err5}），暂不收编。")

    prev5 = prev.get("glm-5.3-flash", "")
    if prev5 and prev5 != cur5 and cur5 == "ok":
        notify("GLM 付费模型可收编告警",
               f"## GLM 付费模型可收编告警\n\n"
               f"- 模型：glm-5.3-flash 已脱离限频\n"
               f"- 动作：已收编为 prio100 最后兜底（非免费）\n"
               f"- 时间：{now}\n")

    save_state({"glm-4-flash": cur4, "glm-5.3-flash": cur5, "checked_at": now})


if __name__ == "__main__":
    main()
