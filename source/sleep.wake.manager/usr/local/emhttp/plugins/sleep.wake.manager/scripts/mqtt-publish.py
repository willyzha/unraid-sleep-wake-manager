#!/usr/bin/env python3
"""Minimal dependency-free MQTT 3.1.1 publisher for Sleep & Wake Manager.

Reads optional MQTT password from the SWM_MQTT_PASS environment variable so it
never appears in process listings. Publishes retained state (and optional Home
Assistant MQTT Discovery payloads) and exits non-zero only on connection/auth
errors during --phase test (daemon callers ignore failures).
"""

import argparse
import datetime
import json
import os
import re
import socket
import struct
import sys
from pathlib import Path

DEVICE_INFO = {
    "identifiers": ["unraid_power_management"],
    "name": "Unraid",
    "manufacturer": "Unraid",
}

DISCOVERY_STATUS_TOPIC = "homeassistant/sensor/unraid_sleep/status/config"
DISCOVERY_SUMMARY_TOPIC = "homeassistant/sensor/unraid_sleep/summary/config"

# Display priority when multiple checks are blocking simultaneously.
CHECK_PRIORITY = (
    "inhibit",
    "parity",
    "pools",
    "mover",
    "media",
    "custom",
    "process",
    "smb",
    "sessions",
    "vms",
    "disks",
    "network",
    "hosts",
    "schedule",
)


def _enc_str(s: str) -> bytes:
    b = s.encode("utf-8")
    return struct.pack("!H", len(b)) + b


def _enc_varint(n: int) -> bytes:
    out = bytearray()
    while True:
        byte = n & 0x7F
        n >>= 7
        if n:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def _mqtt_connect(client_id: str, username: str = "", password: str = "") -> bytes:
    flags = 0x02  # clean session
    payload = _enc_str(client_id)
    if username:
        flags |= 0x80
        payload += _enc_str(username)
        if password:
            flags |= 0x40
            payload += _enc_str(password)
    var_header = _enc_str("MQTT") + bytes([4, flags]) + struct.pack("!H", 15)
    return bytes([0x10]) + _enc_varint(len(var_header) + len(payload)) + var_header + payload


def _mqtt_publish(topic: str, payload: str, retain: bool = True) -> bytes:
    var_header = _enc_str(topic)
    body = payload.encode("utf-8")
    header = 0x30 | (0x01 if retain else 0x00)
    return bytes([header]) + _enc_varint(len(var_header) + len(body)) + var_header + body


def _mqtt_disconnect() -> bytes:
    return b"\xe0\x00"


def _connack_error(code: int) -> str:
    return {
        1: "unacceptable protocol version",
        2: "client identifier rejected",
        3: "broker unavailable",
        4: "bad username or password",
        5: "not authorized",
    }.get(code, f"broker rejected connection (code {code})")


def _fmt_ts(raw) -> str | None:
    try:
        val = int(str(raw).strip())
        if val > 0:
            return datetime.datetime.fromtimestamp(val, datetime.timezone.utc).isoformat(timespec="seconds")
    except (ValueError, TypeError, OSError):
        pass
    return None


def _extract_vm_name(reason: str) -> str:
    m = re.search(r"'([^']+)'", reason)
    if m:
        return m.group(1).strip()
    return reason.strip() or "VM"


def _is_wake_holdoff(check: dict) -> bool:
    return (
        str(check.get("name") or "") == "inhibit"
        and "settling after waking" in str(check.get("reason") or "").lower()
    )


def _format_check_label(name: str, reason: str) -> str:
    r = reason.strip()
    rl = r.lower()
    if name == "media":
        for srv in ("Plex", "Emby", "Jellyfin"):
            if r.startswith(srv):
                return f"{srv} playing"
        return "Media playing"
    if name == "custom":
        return r or "Custom gate"
    if name == "process":
        if "backup.php" in rl:
            return "Backup running"
        if "jellyfin-ffmpeg" in rl:
            return "Jellyfin transcode"
        if "cannot check for" in rl:
            return "Invalid process rule"
        m = re.search(r"'([^']+)'", r)
        if m:
            proc = os.path.basename(m.group(1).strip()) or m.group(1).strip()
            if len(proc) > 16:
                proc = proc[:15] + "…"
            return f"Running {proc}"
        return "Process active"
    if name == "inhibit":
        m = re.search(r"(\d+)\s*min", rl)
        mins = f" ({m.group(1)}m)" if m else ""
        if "settling after waking" in rl:
            return f"Just woke up{mins}"
        return f"Sleep paused{mins}"
    if name == "vms":
        return f"Waiting on {_extract_vm_name(r)}"
    if name == "mover":
        return "Mover running"
    if name == "parity":
        return "Parity check"
    if name == "pools":
        return "Pool issue"
    if name == "smb":
        return "File share in use"
    if name == "sessions":
        if "local console" in rl:
            return "Local console active"
        return "SSH session open"
    if name == "disks":
        return "Disks active"
    if name == "network":
        return "Network busy"
    if name == "hosts":
        return "Host online"
    if name == "schedule":
        return "Outside sleep window"
    return r or name or "Blocked"


def _build_state_payload(phase: str, data: dict, last_sleep_raw: str, last_wake_raw: str) -> dict:
    swm_state = str(data.get("state") or "")
    action = str(data.get("action") or "sleep")
    timer_raw = data.get("timer", 0)
    try:
        timer_min = int(timer_raw)
    except (ValueError, TypeError):
        timer_min = 0
    try:
        idle_thresh = int(data.get("idleMinutes", 0) or 0)
    except (ValueError, TypeError):
        idle_thresh = 0
    hold = str(data.get("hold") or "").strip()
    next_wake_label = str(data.get("nextWakeLabel") or "").strip()
    next_wake = _fmt_ts(data.get("nextWake"))

    checks = data.get("checks") or []
    bad = [c for c in checks if isinstance(c, dict) and c.get("state") != "ok"]
    blockers = ", ".join(
        f"{c.get('name', '')}: {c.get('reason', '')}" if c.get("reason") else str(c.get("name", ""))
        for c in bad
    ) or "none"

    if phase == "sleep":
        status = "SLEEPING"
        display_status = "Sleeping"
    elif phase == "shutdown":
        status = "SHUTTING_DOWN"
        display_status = "Shutting down…"
    elif phase == "waking":
        status = "WAKING"
        display_status = "Waking up…"
    else:
        if swm_state == "counting" and not bad:
            status = "IDLE"
            rem = max(timer_min, 1)
            if str(data.get("monitor") or "") == "yes":
                display_status = f"Monitor ({rem}m left)"
            elif action == "shutdown":
                display_status = f"Shutting down in {rem}m"
            else:
                display_status = f"Sleeping in {rem}m"
        elif len(bad) == 1 and bad[0].get("name") == "vms":
            status = "WAITING_VM"
            display_status = f"Waiting on {_extract_vm_name(str(bad[0].get('reason') or ''))}"
        elif bad:
            status = "BLOCKED"
            non_holdoff = [c for c in bad if not _is_wake_holdoff(c)]
            candidates = non_holdoff if non_holdoff else bad
            by_name = {str(c.get("name") or ""): c for c in candidates}
            chosen = None
            for prio in CHECK_PRIORITY:
                if prio in by_name:
                    chosen = by_name[prio]
                    break
            if chosen is None:
                chosen = candidates[0]
            display_status = _format_check_label(
                str(chosen.get("name") or ""),
                str(chosen.get("reason") or ""),
            )
        else:
            status = "BLOCKED" if hold else (swm_state.upper() or "ONLINE")
            display_status = hold or ("Online" if not swm_state else swm_state.capitalize())

    return {
        "status": status,
        "display_status": display_status,
        "swm_state": swm_state,
        "blockers": blockers,
        "timer_min": timer_min,
        "idle_threshold_min": idle_thresh,
        "action": action,
        "next_wake": next_wake,
        "next_wake_label": next_wake_label,
        "last_sleep": _fmt_ts(last_sleep_raw),
        "last_wake": _fmt_ts(last_wake_raw),
        "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    }


def _discovery_messages(topic: str) -> list[tuple[str, str]]:
    status_cfg = {
        "name": "Sleep Status",
        "default_entity_id": "sensor.unraid_sleep_status",
        "unique_id": "unraid_sleep_status",
        "state_topic": topic,
        "value_template": "{{ value_json.status }}",
        "json_attributes_topic": topic,
        "icon": "mdi:power-sleep",
        "device": DEVICE_INFO,
    }
    summary_cfg = {
        "name": "Status",
        "default_entity_id": "sensor.unraid_status",
        "unique_id": "unraid_status_summary",
        "state_topic": topic,
        "value_template": "{{ value_json.display_status }}",
        "json_attributes_topic": topic,
        "icon": "mdi:server",
        "device": DEVICE_INFO,
    }
    return [
        (DISCOVERY_STATUS_TOPIC, json.dumps(status_cfg)),
        (DISCOVERY_SUMMARY_TOPIC, json.dumps(summary_cfg)),
    ]


def _connect_and_send(host: str, port: int, user: str, password: str, timeout: float, messages: list[tuple[str, str]]) -> None:
    with socket.create_connection((host, port), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall(_mqtt_connect("sleep-wake-manager", user, password))
        connack = b""
        while len(connack) < 4:
            chunk = sock.recv(4 - len(connack))
            if not chunk:
                break
            connack += chunk
        if len(connack) < 4 or connack[0] != 0x20:
            raise RuntimeError("invalid MQTT CONNACK response")
        if connack[3] != 0:
            raise RuntimeError(_connack_error(connack[3]))
        for topic, payload in messages:
            sock.sendall(_mqtt_publish(topic, payload, retain=True))
        sock.sendall(_mqtt_disconnect())


def main() -> int:
    parser = argparse.ArgumentParser(description="Publish Sleep & Wake Manager status to MQTT")
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", type=int, default=1883)
    parser.add_argument("--user", default="")
    parser.add_argument("--topic", default="unraid/sleep/state")
    parser.add_argument("--discovery", default="yes")
    parser.add_argument("--phase", choices=("cycle", "sleep", "shutdown", "waking", "test"), default="cycle")
    parser.add_argument("--status-file", default="")
    parser.add_argument("--last-sleep", default="0")
    parser.add_argument("--last-wake", default="0")
    parser.add_argument("--timeout", type=float, default=2.0)
    args = parser.parse_args()

    password = os.environ.get("SWM_MQTT_PASS", "")
    topic = args.topic.strip() or "unraid/sleep/state"

    if args.phase == "test":
        try:
            _connect_and_send(args.host, args.port, args.user, password, args.timeout, [])
            print(json.dumps({"ok": True}))
            return 0
        except Exception as exc:
            print(json.dumps({"ok": False, "error": str(exc)}))
            return 1

    data = {}
    if args.status_file:
        p = Path(args.status_file)
        if p.is_file():
            try:
                loaded = json.loads(p.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    data = loaded
            except Exception:
                data = {}

    messages = []
    if args.discovery.lower() == "yes":
        messages.extend(_discovery_messages(topic))
    payload = _build_state_payload(args.phase, data, args.last_sleep, args.last_wake)
    messages.append((topic, json.dumps(payload)))

    try:
        _connect_and_send(args.host, args.port, args.user, password, args.timeout, messages)
        return 0
    except Exception as exc:
        print(f"mqtt-publish error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
