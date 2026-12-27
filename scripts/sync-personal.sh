#!/usr/bin/env bash
# Sync upstream/main + local PR branches onto `personal`, run tests, rebuild the
# Unraid .txz/.plg package, and push to origin/personal.
#
# Usage:
#   ./scripts/sync-personal.sh [--no-push] [--skip-tests] [--version YYYY.MM.DD.HHMM]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

OWNER="willyzha"
REPO_NAME="unraid-sleep-wake-manager"
BRANCH="personal"
FEATURE_BRANCHES=(
  "fix/jellyfin-auth-header"
  "feat/custom-gate-script"
  "feat/mqtt-status"
)

PUSH=1
RUN_TESTS=1
VER="$(date +%Y.%m.%d.%H%M)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-push) PUSH=0; shift ;;
    --skip-tests) RUN_TESTS=0; shift ;;
    --version) VER="${2:?missing version}"; shift 2 ;;
    -h|--help)
      sed -n '2,7p' "$0"
      exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2 ;;
  esac
done

GIT_ID=()
if [[ -z "$(git config user.name || true)" ]]; then
  GIT_ID=(-c user.name="Willy Zhang" -c user.email="willyzha@gmail.com")
fi

if [[ -n "$(git status --porcelain)" ]]; then
  echo "ERROR: working tree has uncommitted changes; commit or stash first." >&2
  exit 1
fi

echo "==> Fetching upstream and origin..."
git fetch upstream
git fetch origin

echo "==> Switching to ${BRANCH}..."
git checkout "$BRANCH"

echo "==> Merging upstream/main..."
git "${GIT_ID[@]}" merge --no-edit upstream/main

for fb in "${FEATURE_BRANCHES[@]}"; do
  if git show-ref --verify --quiet "refs/heads/$fb"; then
    echo "==> Merging feature branch ${fb}..."
    git "${GIT_ID[@]}" merge --no-edit "$fb"
  elif git show-ref --verify --quiet "refs/remotes/origin/$fb"; then
    echo "==> Merging origin/${fb}..."
    git "${GIT_ID[@]}" merge --no-edit "origin/$fb"
  else
    echo "WARN: branch $fb not found; skipping."
  fi
done

if (( RUN_TESTS == 1 )); then
  echo "==> Running core bash test suites..."
  bash tests/test_media.sh
  bash tests/test_custom_gate.sh
  bash tests/test_mqtt.sh
  bash tests/test_pages.sh
  bash tests/test_check.sh
  bash tests/test_safety_defaults.sh

  if command -v php >/dev/null 2>&1; then
    echo "==> Running PHP tests locally..."
    bash tests/test_custom_gate.sh
    bash tests/test_summary_php.sh
    bash tests/test_update_php.sh
    bash tests/test_export_php.sh
    bash tests/test_safety_defaults.sh
  elif command -v docker >/dev/null 2>&1; then
    echo "==> Running PHP tests via Docker..."
    docker run --rm -v "$REPO_ROOT:/work:ro" -w /work php:8.2-cli bash -c \
      'bash tests/test_custom_gate.sh && bash tests/test_summary_php.sh && bash tests/test_update_php.sh && bash tests/test_export_php.sh && bash tests/test_safety_defaults.sh'
  fi

  if command -v node >/dev/null 2>&1; then
    echo "==> Running JS tests locally..."
    bash tests/test_settings_js.sh
  elif command -v docker >/dev/null 2>&1; then
    echo "==> Running JS tests via Docker..."
    docker run --rm -v "$REPO_ROOT:/work:ro" -w /work node:20-bookworm-slim bash -c \
      'bash tests/test_settings_js.sh'
  fi
fi

echo "==> Packaging sleep.wake.manager-${VER}-x86_64.txz..."
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -a source/sleep.wake.manager/usr "$STAGE/"
printf '%s\n' "$VER" > "$STAGE/usr/local/emhttp/plugins/sleep.wake.manager/VERSION"

rm -f packages/pluginmain/sleep.wake.manager-*.txz
TXZ="packages/pluginmain/sleep.wake.manager-${VER}-x86_64.txz"
tar --owner=0 --group=0 -cJf "$TXZ" -C "$STAGE" usr
MD5="$(md5sum "$TXZ" | awk '{print $1}')"

UPSTREAM_SHA="$(git rev-parse --short upstream/main)"
FEATURES_STR="$(IFS=', '; echo "${FEATURE_BRANCHES[*]}")"

python3 - "$VER" "$MD5" "$OWNER" "$REPO_NAME" "$BRANCH" "$UPSTREAM_SHA" "$FEATURES_STR" <<'PY'
import re, sys
from pathlib import Path

ver, md5, owner, repo, branch, upstream_sha, features = sys.argv[1:8]
p = Path("unraid-plugin/sleep.wake.manager.plg")
txt = p.read_text(encoding="utf-8")
txt = re.sub(r'(<!ENTITY version\s+")[^"]+(")', rf'\g<1>{ver}\g<2>', txt, count=1)
txt = re.sub(
    r'(<!ENTITY repo\s+")[^"]+(")',
    rf'\g<1>https://raw.githubusercontent.com/{owner}/{repo}/{branch}\g<2>',
    txt,
    count=1,
)
txt = re.sub(r'(<!ENTITY MD5\s+")[^"]+(")', rf'\g<1>{md5}\g<2>', txt, count=1)

heading = f"###{ver}\n"
if heading not in txt:
    entry = (
        f"###{ver}\n"
        f"- Personal fork build (`{owner}/{repo}` `{branch}`, upstream `{upstream_sha}` + `{features}`).\n\n"
    )
    txt = txt.replace("##Sleep &amp; Wake Manager\n\n", "##Sleep &amp; Wake Manager\n\n" + entry, 1)

p.write_text(txt, encoding="utf-8")
PY

PLG_MD5="$(sed -n 's/.*<!ENTITY MD5[[:space:]]*"\([^"]*\)".*/\1/p' unraid-plugin/sleep.wake.manager.plg)"
if [[ "$PLG_MD5" != "$MD5" ]]; then
  echo "ERROR: MD5 mismatch in .plg ($PLG_MD5 vs $MD5)" >&2
  exit 1
fi
echo "==> MD5 verified: ${MD5}"

git add -A packages/pluginmain unraid-plugin/sleep.wake.manager.plg
if ! git diff --cached --quiet; then
  git "${GIT_ID[@]}" commit -m "chore(personal): release ${VER}"
fi

if (( PUSH == 1 )); then
  echo "==> Pushing ${BRANCH} to origin..."
  git push -u origin "$BRANCH"
fi

echo "==> Done! Unraid plugin URL:"
echo "    https://raw.githubusercontent.com/${OWNER}/${REPO_NAME}/${BRANCH}/unraid-plugin/sleep.wake.manager.plg"
