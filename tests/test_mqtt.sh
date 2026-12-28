#!/bin/bash
# Coverage for optional MQTT / Home Assistant status publishing.
source "$(dirname "$0")/harness.sh"
PLUG="$(cd "$(dirname "$0")/../source/sleep.wake.manager/usr/local/emhttp/plugins/sleep.wake.manager" && pwd)"
BIN="$PLUG/scripts/sleepwake"
PUB="$PLUG/scripts/mqtt-publish.py"

export SWM_CFG="$TMP/cfg" SWM_RUN="$TMP/run" SWM_PROC="$TMP/proc" SWM_DISKS_INI="$TMP/disks.ini" SWM_SYS="$TMP/sys" SWM_LOCK="$TMP/lck" SWM_SCRIPTS="$PLUG/scripts"
mkdir -p "$SWM_RUN" "$SWM_PROC/net" "$SWM_SYS"
chmod +x "$PUB"
bash -n "$BIN" || exit 1
python3 -m py_compile "$PUB" || exit 1

python3 - "$PUB" "$TMP" <<'PY'
import json, os, socket, struct, subprocess, sys, threading, time
from pathlib import Path

pub, tmp = sys.argv[1], Path(sys.argv[2])

def read_exact(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf

def read_varint(conn):
    mul = 1
    val = 0
    while True:
        b = read_exact(conn, 1)
        if b is None:
            return None
        byte = b[0]
        val += (byte & 0x7F) * mul
        if not (byte & 0x80):
            return val
        mul *= 128

def read_str(data, off):
    slen = struct.unpack("!H", data[off:off+2])[0]
    return data[off+2:off+2+slen].decode("utf-8"), off + 2 + slen

class MockBroker:
    def __init__(self, require_auth=None):
        self.require_auth = require_auth  # (user, pass) or None
        self.messages = []
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.sock.settimeout(0.2)
        self.port = self.sock.getsockname()[1]
        self.stop = False
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self.stop:
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self._handle(conn)

    def _handle(self, conn):
        with conn:
            conn.settimeout(1.0)
            hdr = read_exact(conn, 1)
            if not hdr or hdr[0] != 0x10:
                return
            rlen = read_varint(conn)
            body = read_exact(conn, rlen)
            proto, off = read_str(body, 0)
            level, flags, _keep = struct.unpack("!BBH", body[off:off+4])
            off += 4
            _cid, off = read_str(body, off)
            user = pwd = ""
            if flags & 0x80:
                user, off = read_str(body, off)
            if flags & 0x40:
                pwd, off = read_str(body, off)
            if self.require_auth is not None and (user, pwd) != self.require_auth:
                conn.sendall(bytes([0x20, 0x02, 0x00, 0x04]))  # bad user/pass
                return
            conn.sendall(bytes([0x20, 0x02, 0x00, 0x00]))  # accepted
            while True:
                h = read_exact(conn, 1)
                if not h:
                    break
                ptype = h[0] >> 4
                retain = bool(h[0] & 0x01)
                mlen = read_varint(conn)
                if mlen is None:
                    break
                mbody = read_exact(conn, mlen) if mlen else b""
                if ptype == 3:
                    topic, moff = read_str(mbody, 0)
                    payload = mbody[moff:].decode("utf-8")
                    self.messages.append((topic, payload, retain))
                elif ptype == 14:
                    break

    def close(self):
        self.stop = True
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=2)

def run_pub(port, phase, status_obj=None, user="", pwd="", discovery="yes", topic="unraid/sleep/state"):
    sf = tmp / "status.json"
    if status_obj is not None:
        sf.write_text(json.dumps(status_obj), encoding="utf-8")
    env = dict(os.environ)
    env["SWM_MQTT_PASS"] = pwd
    return subprocess.run(
        [
            "python3", str(pub),
            "--host", "127.0.0.1",
            "--port", str(port),
            "--user", user,
            "--topic", topic,
            "--discovery", discovery,
            "--phase", phase,
            "--status-file", str(sf),
            "--last-sleep", "1798300000",
            "--last-wake", "1798301000",
        ],
        env=env,
        capture_output=True,
        text=True,
    )

def last_state(broker, topic="unraid/sleep/state"):
    for t, p, retain in reversed(broker.messages):
        if t == topic:
            assert retain is True, "state must be retained"
            return json.loads(p)
    raise AssertionError(f"no message on {topic}")

# 1. Anonymous publish with discovery + multiple cycle mappings
b = MockBroker()
try:
    r = run_pub(b.port, "cycle", {
        "state": "counting", "timer": 12, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "vms", "state": "ok", "reason": ""}],
    })
    assert r.returncode == 0, r.stderr
    topics = {t for t, _, _ in b.messages}
    assert "homeassistant/sensor/unraid_sleep/status/config" in topics
    assert "homeassistant/sensor/unraid_sleep/summary/config" in topics
    st = last_state(b)
    assert st["status"] == "IDLE" and st["display_status"] == "Sleeping in 12m", st
    assert st["last_sleep"].startswith("2026-") and st["last_wake"].startswith("2026-"), st

    # Shutdown countdown & Monitor mode
    run_pub(b.port, "cycle", {
        "state": "counting", "timer": 5, "idleMinutes": 15, "action": "shutdown",
        "checks": [],
    }, discovery="no")
    st = last_state(b)
    assert st["display_status"] == "Shutting down in 5m", st

    run_pub(b.port, "cycle", {
        "state": "counting", "timer": 7, "idleMinutes": 15, "action": "sleep", "monitor": "yes",
        "checks": [],
    }, discovery="no")
    st = last_state(b)
    assert st["display_status"] == "Monitor (7m left)", st

    # WAITING_VM
    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "vms", "state": "blocked", "reason": "VM 'Mint-XFCE' is running"}],
    }, discovery="no")
    st = last_state(b)
    assert st["status"] == "WAITING_VM" and st["display_status"] == "Waiting on Mint-XFCE", st

    # BLOCKED media
    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "media", "state": "blocked", "reason": "Jellyfin: 1 active stream(s)"}],
    }, discovery="no")
    st = last_state(b)
    assert st["status"] == "BLOCKED" and st["display_status"] == "Jellyfin playing", st

    # BLOCKED custom gate
    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "custom", "state": "blocked", "reason": "Downloading (qBit)"}],
    }, discovery="no")
    st = last_state(b)
    assert st["status"] == "BLOCKED" and st["display_status"] == "Downloading (qBit)", st

    # BLOCKED process (concise labels)
    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "process", "state": "blocked", "reason": "process 'jellyfin-ffmpeg' is running"}],
    }, discovery="no")
    assert last_state(b)["display_status"] == "Jellyfin transcode"

    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "process", "state": "blocked", "reason": "process '/usr/bin/HandBrakeCLI' is running"}],
    }, discovery="no")
    assert last_state(b)["display_status"] == "Running HandBrakeCLI"

    # BLOCKED sessions (local console vs SSH)
    run_pub(b.port, "cycle", {
        "state": "active", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "sessions", "state": "active", "reason": "local console session active"}],
    }, discovery="no")
    assert last_state(b)["display_status"] == "Local console active"

    run_pub(b.port, "cycle", {
        "state": "active", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "sessions", "state": "active", "reason": "remote SSH/telnet session active"}],
    }, discovery="no")
    assert last_state(b)["display_status"] == "SSH session open"

    # BLOCKED hosts (concise)
    run_pub(b.port, "cycle", {
        "state": "active", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "hosts", "state": "active", "reason": "host 192.0.2.5 is responding"}],
    }, discovery="no")
    assert last_state(b)["display_status"] == "Host online"

    # BLOCKED inhibit settling alone vs alongside active media
    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [{"name": "inhibit", "state": "blocked", "reason": "settling after waking - 9 min left"}],
    }, discovery="no")
    st = last_state(b)
    assert st["status"] == "BLOCKED" and st["display_status"] == "Just woke up (9m)", st

    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [
            {"name": "inhibit", "state": "blocked", "reason": "settling after waking - 9 min left"},
            {"name": "media", "state": "blocked", "reason": "Jellyfin: 1 active stream(s)"},
        ],
    }, discovery="no")
    assert last_state(b)["display_status"] == "Jellyfin playing"

    # Manual inhibit takes priority over media
    run_pub(b.port, "cycle", {
        "state": "blocked", "timer": 15, "idleMinutes": 15, "action": "sleep",
        "checks": [
            {"name": "inhibit", "state": "blocked", "reason": "sleep inhibited (45 min remaining)"},
            {"name": "media", "state": "blocked", "reason": "Jellyfin: 1 active stream(s)"},
        ],
    }, discovery="no")
    assert last_state(b)["display_status"] == "Sleep paused (45m)"

    # sleep and waking phases
    run_pub(b.port, "sleep", {}, discovery="no")
    st = last_state(b)
    assert st["status"] == "SLEEPING" and st["display_status"] == "Sleeping", st

    run_pub(b.port, "waking", {}, discovery="no")
    st = last_state(b)
    assert st["status"] == "WAKING" and st["display_status"] == "Waking up…", st

    # test phase ok
    r = run_pub(b.port, "test")
    assert r.returncode == 0 and json.loads(r.stdout) == {"ok": True}, r.stdout
finally:
    b.close()

# 2. discovery=no omits discovery topics
b2 = MockBroker()
try:
    r = run_pub(b2.port, "sleep", {}, discovery="no", topic="custom/topic")
    assert r.returncode == 0
    assert [t for t, _, _ in b2.messages] == ["custom/topic"], b2.messages
finally:
    b2.close()

# 3. Auth broker accepts valid creds and rejects bad password
b3 = MockBroker(require_auth=("alice", "s3cr3t"))
try:
    r_ok = run_pub(b3.port, "test", user="alice", pwd="s3cr3t")
    assert r_ok.returncode == 0 and json.loads(r_ok.stdout) == {"ok": True}, r_ok.stdout
    r_bad = run_pub(b3.port, "test", user="alice", pwd="wrong")
    assert r_bad.returncode != 0 and json.loads(r_bad.stdout)["ok"] is False, r_bad.stdout
finally:
    b3.close()

# 4. Unreachable broker returns error JSON on test
dead = socket.socket()
dead.bind(("127.0.0.1", 0))
dead_port = dead.getsockname()[1]
dead.close()
r_dead = run_pub(dead_port, "test")
assert r_dead.returncode != 0 and json.loads(r_dead.stdout)["ok"] is False, r_dead.stdout

print("PYTHON_MOCK_MQTT_OK")
PY
assert_eq 0 "$?" "mock MQTT broker tests passed"

# Unreachable broker must never break swm_write_status
SWM_LIB=1 source "$BIN" || exit 1
swm_defaults
swm_mqttEnable=yes
swm_mqttHost="127.0.0.1"
swm_mqttPort=1
SWM_STATE=counting SWM_TIMER=5 SWM_WIN_ACTION=sleep SWM_WIN_OPEN=yes SWM_WIN_IDLE=15 SWM_CHECKS_JSON="[]"
assert_rc 0 "swm_write_status succeeds even when MQTT broker is unreachable" swm_write_status
assert_rc 0 "status.json was still written" test -s "$SWM_RUN/status.json"

# CLI mqtt-test returns failure JSON for dead port
out=$(bash "$BIN" mqtt-test 127.0.0.1 1 "")
assert_rc 0 "mqtt-test returns JSON ok:false on unreachable broker" grep -q '"ok": false' <<<"$out"

if command -v php >/dev/null 2>&1; then
  export PLUG
  got=$(php -r '$_POST=["mqttEnable"=>"yes","mqttDiscovery"=>"no","mqttHost"=>"broker.local\"x","mqttPort"=>"99999","mqttTopic"=>""]; require getenv("PLUG")."/include/update.sleepwake.php"; echo $_POST["mqttEnable"]."|".$_POST["mqttDiscovery"]."|".$_POST["mqttHost"]."|".$_POST["mqttPort"]."|".$_POST["mqttTopic"];')
  assert_eq "yes|no|broker.localx|1883|unraid/sleep/state" "$got" "update.php normalizes MQTT settings and clamps port"

  sum=$(php -r '
    require getenv("PLUG")."/include/summary.php";
    $d = parse_ini_file(getenv("PLUG")."/default.cfg");
    $c = $d;
    $c["mqttEnable"] = "yes";
    $c["mqttHost"] = "192.0.2.9";
    $c["mqttPort"] = "1883";
    $c["mqttUser"] = "secret_user";
    $c["mqttPass"] = "secret_pass";
    echo swm_summary_text(swm_summary_build($c, $d, true), "9.9.9");
  ')
  assert_rc 0 "summary reports MQTT enabled with auth set" grep -q 'MQTT / Home Assistant:.*auth set' <<<"$sum"
  assert_rc 1 "summary never leaks mqttUser even with keepNames=true" grep -q 'secret_user' <<<"$sum"
  assert_rc 1 "summary never leaks mqttPass even with keepNames=true" grep -q 'secret_pass' <<<"$sum"
else
  echo "PHP MQTT checks: SKIPPED (php not installed)"
fi

finish
