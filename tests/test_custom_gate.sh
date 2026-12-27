#!/bin/bash
# Coverage for the custom sleep gate script (swm_gate_custom, gate-test,
# update.sleepwake.php normalization, and summary.php masking).
source "$(dirname "$0")/harness.sh"
PLUG="$(cd "$(dirname "$0")/../source/sleep.wake.manager/usr/local/emhttp/plugins/sleep.wake.manager" && pwd)"
BIN="$PLUG/scripts/sleepwake"

export SWM_CFG="$TMP/cfg" SWM_RUN="$TMP/run" SWM_EXEC="$TMP/exec"
export SWM_PROC="$TMP/proc" SWM_DISKS_INI="$TMP/disks.ini" SWM_SYS="$TMP/sys" SWM_LOCK="$TMP/lck"
mkdir -p "$SWM_RUN" "$SWM_EXEC" "$SWM_PROC/net" "$SWM_SYS"
printf 'mdState=STARTED\nmdResync=0\n' >"$SWM_PROC/mdstat"
: >"$SWM_DISKS_INI"

bash -n "$BIN" || exit 1
SWM_LIB=1 source "$BIN" || exit 1
swm_defaults

# Empty script: no-op, touches nothing in SWM_EXEC
out=$(swm_gate_custom); rc=$?
assert_eq 0 "$rc" "empty gateScript allows sleep"
assert_eq "" "$out" "empty gateScript emits no reason"
assert_eq "" "$(ls -A "$SWM_EXEC")" "empty gateScript stages no files"

# Script exiting 0 allows sleep even if it prints to stdout
swm_gateScript="echo%20all%20quiet%0Aexit%200"
out=$(swm_gate_custom); rc=$?
assert_eq 0 "$rc" "exit 0 allows sleep"
assert_eq "" "$out" "exit 0 emits no blocking reason"
assert_eq "" "$(ls -A "$SWM_EXEC")" "staged files cleaned up after open run"

# Script exiting non-zero blocks sleep with first non-empty trimmed stdout line, ignoring stderr
swm_gateScript="echo%20warning%20noise%20%3E%262%0Aprintf%20%27%5Cn%20%20comma_streaming%20%283%20queued%29%20%20%5Cnsecond%20line%5Cn%27%0Aexit%201"
out=$(swm_gate_custom); rc=$?
assert_eq 1 "$rc" "non-zero exit blocks sleep"
assert_eq "comma_streaming (3 queued)" "$out" "first non-empty trimmed stdout line is used as reason"
assert_eq "" "$(ls -A "$SWM_EXEC")" "staged files cleaned up after blocked run"

# Script exiting non-zero with empty stdout falls back to generic reason with exit code
swm_gateScript="exit%203"
out=$(swm_gate_custom); rc=$?
assert_eq 1 "$rc" "silent non-zero exit blocks sleep"
assert_eq "custom sleep gate blocked (rc 3)" "$out" "silent failure reports exit code"

# Script exceeding gateTimeout is terminated and fails closed
swm_gateTimeout=1
swm_gateScript="sleep%2010%0Aexit%200"
out=$(swm_gate_custom); rc=$?
assert_eq 1 "$rc" "timed-out gate script fails closed"
assert_eq "custom sleep gate timed out (1s)" "$out" "timeout reports configured limit"
assert_eq "" "$(ls -A "$SWM_EXEC")" "staged files cleaned up after timeout"

# Integration with `sleepwake check` (observe mode leaves SWM_RUN untouched)
cat >"$SWM_CFG" <<'EOF'
service="1"
checkArray="no"
checkMover="no"
checkSSH="no"
checkTTY="no"
checkSMB="no"
vmMode="ignore"
gateScript="echo%20gpu_worker_active%0Aexit%201"
gateTimeout="5"
EOF
out=$(bash "$BIN" check)
assert_rc 0 "check reports blocked:true when custom gate blocks" grep -q '"blocked":true' <<<"$out"
assert_rc 0 "check includes custom gate name, kind, state and reason" \
  grep -q '"name":"custom","kind":"gate","state":"blocked","reason":"gpu_worker_active"' <<<"$out"
assert_eq "" "$(ls -A "$SWM_RUN")" "check leaves SWM_RUN untouched"
assert_eq "" "$(ls -A "$SWM_EXEC")" "check leaves SWM_EXEC clean"

# Integration with `sleepwake gate-test`
out=$(bash "$BIN" gate-test "echo%20qbit_downloading%0Aexit%201" 5)
assert_eq '{"ok":true,"blocked":true,"reason":"qbit_downloading"}' "$out" "gate-test reports blocked JSON"
out=$(bash "$BIN" gate-test "exit%200" 5)
assert_eq '{"ok":true,"blocked":false,"reason":""}' "$out" "gate-test reports open JSON"

if command -v php >/dev/null 2>&1; then
  export PLUG
  got=$(php -r '$_POST=["gateScript"=>"   \r\n  \t  ","gateTimeout"=>"0"]; require getenv("PLUG")."/include/update.sleepwake.php"; echo $_POST["gateScript"]."|".$_POST["gateTimeout"];')
  assert_eq "|15" "$got" "update.php collapses whitespace-only gateScript and clamps low timeout to 15"

  got=$(php -r '$_POST=["gateScript"=>"echo hi\r\nexit 1","gateTimeout"=>"999"]; require getenv("PLUG")."/include/update.sleepwake.php"; echo $_POST["gateScript"]."|".$_POST["gateTimeout"];')
  assert_eq "echo+hi%0Aexit+1|60" "$got" "update.php urlencodes gateScript without CR and clamps high timeout to 60"

  got=$(php -r '$_POST=[]; require getenv("PLUG")."/include/update.sleepwake.php"; echo (isset($_POST["gateScript"])?"y":"n")."|".(isset($_POST["gateTimeout"])?"y":"n");')
  assert_eq "n|n" "$got" "partial POST does not inject missing gate keys"

  sum=$(php -r '
    require getenv("PLUG")."/include/summary.php";
    $d = parse_ini_file(getenv("PLUG")."/default.cfg");
    $c = $d;
    $c["gateScript"] = urlencode("echo secret_check\nexit 1");
    $c["gateTimeout"] = "10";
    echo swm_summary_text(swm_summary_build($c, $d), "9.9.9");
  ')
  assert_rc 0 "summary reports line count and timeout for custom gate script" \
    grep -q 'Custom sleep gate script:.*set, 2 lines, timeout 10s' <<<"$sum"
  assert_rc 1 "summary never leaks custom gate script body" \
    grep -q 'secret_check' <<<"$sum"
else
  echo "PHP custom gate checks: SKIPPED (php not installed)"
fi

finish
