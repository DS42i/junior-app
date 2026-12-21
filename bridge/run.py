"""Junior Bridge: Home Assistant <-> Junior. Polls OUT to Junior (no open port), whitelist-only, refuses on Shabbat."""
import json, os, time, urllib.request, datetime, zoneinfo

OPT = json.load(open("/data/options.json"))
HA = "http://supervisor/core/api"
HA_TOKEN = os.environ.get("SUPERVISOR_TOKEN", "")
ALLOW = set(OPT.get("allow", []))
ALERT_ON = set(OPT.get("alert_on", []))
URGENT = set(OPT.get("urgent", []))
TZ = zoneinfo.ZoneInfo("Asia/Jerusalem")

def http(method, url, body=None, headers=None, timeout=20):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"content-type": "application/json", **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        txt = r.read().decode()
        return json.loads(txt) if txt else None

def ha(method, path, body=None):
    return http(method, HA + path, body, {"Authorization": f"Bearer {HA_TOKEN}"})

def fallback_shabbat():
    """Own window if Junior can't say: Friday 14:00 -> Saturday 21:00 Israel time."""
    n = datetime.datetime.now(TZ)
    return (n.weekday() == 4 and n.hour >= 14) or (n.weekday() == 5 and n.hour < 21)

ACTIONS = {
    "on": lambda d, e, v: ("homeassistant", "turn_on", {"entity_id": e}),
    "off": lambda d, e, v: ("homeassistant", "turn_off", {"entity_id": e}),
    "toggle": lambda d, e, v: ("homeassistant", "toggle", {"entity_id": e}),
    "set_temp": lambda d, e, v: ("climate", "set_temperature", {"entity_id": e, "temperature": float(v)}),
    "ir_learn": lambda d, e, v: ("remote", "learn_command", {"entity_id": e, "device": "junior", "command": v, "timeout": 30}),
    "ir_send": lambda d, e, v: ("remote", "send_command", {"entity_id": e, "device": "junior", "command": v}),
    "scene": lambda d, e, v: ("scene", "turn_on", {"entity_id": e}),
}

def run(cmd, shabbat):
    e, a, v = cmd.get("entity", ""), cmd.get("action", ""), cmd.get("value", "")
    if shabbat or fallback_shabbat():
        return "shabbat"
    if e not in ALLOW:
        return "not allowed"
    if a not in ACTIONS:
        return "unknown action"
    dom, svc, data = ACTIONS[a](e.split(".")[0], e, v)
    ha("POST", f"/services/{dom}/{svc}", data)
    return None

def main():
    last = {}
    shabbat = True   # until Junior says otherwise
    results = []
    while True:
        try:
            states, events = [], []
            for s in ha("GET", "/states") or []:
                eid = s["entity_id"]
                if eid not in ALLOW and eid not in ALERT_ON:
                    continue
                st = s["state"]
                if eid in ALLOW:
                    states.append({"id": eid, "name": s["attributes"].get("friendly_name", eid), "state": st,
                                   "unit": s["attributes"].get("unit_of_measurement"), "at": s.get("last_changed")})
                if eid in ALERT_ON and last.get(eid) not in (None, st) and st in ("on", "open", "detected", "wet", "pressed"):
                    events.append({"text": f"{s['attributes'].get('friendly_name', eid)}: {st}", "urgent": eid in URGENT})
                last[eid] = st
            resp = http("POST", OPT["junior_url"], {"states": states, "events": events, "results": results},
                        {"x-bridge-token": OPT["bridge_token"]})
            results = []
            shabbat = bool(resp.get("shabbat", True))
            for c in resp.get("cmds", []):
                try:
                    err = run(c, shabbat)
                except Exception as ex:  # noqa
                    err = str(ex)[:150]
                results.append({"cid": c.get("cid"), "ok": err is None, "error": err})
        except Exception as ex:  # network down etc.: keep going
            print("bridge:", ex)
        time.sleep(OPT.get("poll_seconds", 3))

if __name__ == "__main__":
    main()
