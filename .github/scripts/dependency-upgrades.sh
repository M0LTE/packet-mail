#!/usr/bin/env bash
# Daily dependency bump for pub.dev packages. Runs the preferred attempt (newest published
# constraints for ax25, modem_host and ax25_ble) and falls back to a within-constraint upgrade.
# Commits to master only when the tests pass and something changed; otherwise reports one issue.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

DRY_RUN="${DRY_RUN:-0}"
export NO_COLOR=1

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MANAGED=(ax25 modem_host ax25_ble)
declare -A LATEST=()

FILES=(pubspec.yaml pubspec.lock packages/mail_core/pubspec.yaml)
FAILED_STEP=""

reset_files() {
  git checkout -- "${FILES[@]}"
}

latest_version() {
  curl --retry 3 --retry-delay 2 -fsSL "https://pub.dev/api/packages/$1" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["latest"]["version"])'
}

set_constraint() {
  local file="$1" pkg="$2" version="$3"
  python3 - "$file" "$pkg" "$version" <<'PY'
import re, sys

path, pkg, version = sys.argv[1:4]
with open(path) as f:
    lines = f.readlines()
pat = re.compile(r'^(\s*)' + re.escape(pkg) + r':[^\r\n]*')
changed = 0
for i, line in enumerate(lines):
    m = pat.match(line)
    if m:
        lines[i] = f"{m.group(1)}{pkg}: ^{version}\n"
        changed = 1
if changed:
    with open(path, 'w') as f:
        f.writelines(lines)
PY
}

apply_newest_constraints() {
  for pkg in "${MANAGED[@]}"; do
    for file in pubspec.yaml packages/mail_core/pubspec.yaml; do
      set_constraint "$file" "$pkg" "${LATEST[$pkg]}"
    done
  done
}

pub_upgrade() {
  local log="$1"
  echo "== flutter pub upgrade (root) ==" >> "$log"
  if ! (cd "$ROOT" && flutter pub upgrade) >> "$log" 2>&1; then
    FAILED_STEP="flutter pub upgrade (root)"
    return 1
  fi
  echo "== flutter pub upgrade (packages/mail_core) ==" >> "$log"
  if ! (cd "$ROOT/packages/mail_core" && flutter pub upgrade) >> "$log" 2>&1; then
    FAILED_STEP="flutter pub upgrade (packages/mail_core)"
    return 1
  fi
}

check_step() {
  local name="$1" dir="$2" log="$3"
  shift 3
  {
    echo "== $name =="
    (cd "$dir" && "$@")
  } >> "$log" 2>&1
}

run_checks() {
  local log="$1"
  if ! check_step "flutter analyze" "$ROOT" "$log" flutter analyze; then
    FAILED_STEP="flutter analyze"
    return 1
  fi
  if ! check_step "flutter test" "$ROOT" "$log" flutter test; then
    FAILED_STEP="flutter test"
    return 1
  fi
  if ! check_step "cd packages/mail_core && dart test" "$ROOT/packages/mail_core" "$log" dart test; then
    FAILED_STEP="cd packages/mail_core && dart test"
    return 1
  fi
}

lock_versions() {
  local lock="$1"
  python3 - "$lock" <<'PY'
import re, sys
versions = {}
pkg = None
with open(sys.argv[1]) as f:
    for line in f:
        m = re.match(r'^  ([A-Za-z0-9_]+):\s*$', line)
        if m:
            pkg = m.group(1)
            continue
        m = re.match(r'^    version: "([^"]+)"\s*$', line)
        if m and pkg:
            versions[pkg] = m.group(1)
            pkg = None
print(" ".join(f"{k}={versions.get(k, 'absent')}" for k in ("ax25", "modem_host", "ax25_ble")))
PY
}

constraint_version() {
  local ref_file="$1" pkg="$2"
  python3 - "$ref_file" "$pkg" <<'PY'
import re, subprocess, sys
path, pkg = sys.argv[1:3]
if path.startswith("HEAD:"):
    text = subprocess.check_output(["git", "show", path], text=True)
else:
    text = open(path).read()
pat = re.compile(r'^\s*' + re.escape(pkg) + r':[ \t]*([^\s#]+)', re.M)
m = pat.search(text)
print(m.group(1) if m else "absent")
PY
}

commit_message() {
  local out="$1"
  git show HEAD:pubspec.lock > "$TMP/base.lock"
  python3 - "$TMP/base.lock" "$ROOT/pubspec.lock" > "$TMP/resolved.txt" <<'PY'
import re, sys

def parse(path):
    versions = {}
    pkg = None
    with open(path) as f:
        for line in f:
            m = re.match(r'^  ([A-Za-z0-9_]+):\s*$', line)
            if m:
                pkg = m.group(1)
                continue
            m = re.match(r'^    version: "([^"]+)"\s*$', line)
            if m and pkg:
                versions[pkg] = m.group(1)
                pkg = None
    return versions

old, new = parse(sys.argv[1]), parse(sys.argv[2])
for name in sorted(set(old) | set(new)):
    if old.get(name) != new.get(name):
        print(f"- {name}: {old.get(name, 'absent')} -> {new.get(name, 'absent')}")
PY
  : > "$TMP/constraints.txt"
  for file in pubspec.yaml packages/mail_core/pubspec.yaml; do
    for pkg in "${MANAGED[@]}"; do
      old_c="$(constraint_version "HEAD:$file" "$pkg")"
      new_c="$(constraint_version "$file" "$pkg")"
      if [ "$old_c" != "$new_c" ]; then
        echo "- $pkg ($file): $old_c -> $new_c" >> "$TMP/constraints.txt"
      fi
    done
  done
  {
    echo "Daily dependency upgrade"
    echo
    if [ -s "$TMP/resolved.txt" ]; then
      echo "Resolved versions:"
      cat "$TMP/resolved.txt"
      echo
    fi
    if [ -s "$TMP/constraints.txt" ]; then
      echo "Constraints:"
      cat "$TMP/constraints.txt"
    fi
  } > "$out"
}

find_open_issue() {
  gh issue list -R "$GITHUB_REPOSITORY" --state open --limit 100 --json number,title \
    --jq ".[] | select(.title == \"Dependency upgrade failing\") | .number" | head -n 1
}

report_issue() {
  local wide_log="$1" narrow_log="$2" wide_lock="$3" narrow_lock="$4"
  local body="$TMP/issue.md"
  {
    echo "The daily dependency upgrade failed, so nothing was committed."
    echo
    if [ -n "${RUN_URL:-}" ]; then
      echo "Run: $RUN_URL"
      echo
    fi
    echo "Preferred attempt (constraints moved to the newest published versions):"
    echo "- Tried constraints: ax25 ^${LATEST[ax25]}, modem_host ^${LATEST[modem_host]}, ax25_ble ^${LATEST[ax25_ble]}"
    echo "- Resolved: $(lock_versions "$wide_lock")"
    echo "- Failed step: $5"
    echo
    echo "Within-constraint attempt (existing constraints only):"
    echo "- Tried constraints: ax25 $(constraint_version "HEAD:packages/mail_core/pubspec.yaml" ax25), modem_host $(constraint_version "HEAD:packages/mail_core/pubspec.yaml" modem_host), ax25_ble $(constraint_version "HEAD:pubspec.yaml" ax25_ble)"
    echo "- Resolved: $(lock_versions "$narrow_lock")"
    echo "- Failed step: $6"
    echo
    echo "Preferred attempt output (last 100 lines):"
    echo
    tail -n 100 "$wide_log" | sed 's/^/    /'
    echo
    echo "Within-constraint attempt output (last 100 lines):"
    echo
    tail -n 100 "$narrow_log" | sed 's/^/    /'
  } > "$body"

  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN: would create or update the open issue \"Dependency upgrade failing\":"
    cat "$body"
    return
  fi

  local num
  num="$(find_open_issue)"
  if [ -n "$num" ]; then
    gh issue edit "$num" -R "$GITHUB_REPOSITORY" --body-file "$body"
    echo "Updated issue #$num."
  else
    gh issue create -R "$GITHUB_REPOSITORY" --title "Dependency upgrade failing" --body-file "$body"
    echo "Opened issue \"Dependency upgrade failing\"."
  fi
}

close_fixed_issue() {
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN: would close any open issue \"Dependency upgrade failing\"."
    return
  fi
  local num
  num="$(find_open_issue)"
  if [ -n "$num" ]; then
    local note="Dependency upgrade passes again in run ${RUN_URL:-unknown}."
    gh issue close "$num" -R "$GITHUB_REPOSITORY" --comment "$note"
    echo "Closed issue #$num."
  fi
}

for pkg in "${MANAGED[@]}"; do
  LATEST[$pkg]="$(latest_version "$pkg")"
  echo "Newest $pkg: ${LATEST[$pkg]}"
done

WIDE_LOG="$TMP/wide.log"
NARROW_LOG="$TMP/narrow.log"
: > "$WIDE_LOG"
: > "$NARROW_LOG"

# Preferred attempt: newest published constraints for the ax25 family, plus within-constraint upgrades.
reset_files
apply_newest_constraints
WIDE_OK=1
if ! pub_upgrade "$WIDE_LOG"; then
  WIDE_OK=0
elif ! run_checks "$WIDE_LOG"; then
  WIDE_OK=0
fi
WIDE_FAILED="$FAILED_STEP"
cp pubspec.lock "$TMP/wide.lock"

if [ "$WIDE_OK" = "1" ]; then
  echo "Preferred attempt passed."
else
  echo "Preferred attempt failed at: $WIDE_FAILED"
  reset_files
  NARROW_OK=1
  if ! pub_upgrade "$NARROW_LOG"; then
    NARROW_OK=0
  elif ! run_checks "$NARROW_LOG"; then
    NARROW_OK=0
  fi
  NARROW_FAILED="$FAILED_STEP"
  cp pubspec.lock "$TMP/narrow.lock"

  if [ "$NARROW_OK" = "1" ]; then
    echo "Within-constraint attempt passed."
  else
    echo "Within-constraint attempt failed at: $NARROW_FAILED"
    reset_files
    report_issue "$WIDE_LOG" "$NARROW_LOG" "$TMP/wide.lock" "$TMP/narrow.lock" "$WIDE_FAILED" "$NARROW_FAILED"
    exit 1
  fi
fi

changed="$(git status --porcelain -- "${FILES[@]}")"
if [ -z "$changed" ]; then
  echo "Nothing changed."
  close_fixed_issue
  exit 0
fi

if git diff -- pubspec.yaml | grep -Eq '^[+-][[:space:]]*version:'; then
  echo "Refusing to commit: the app version in pubspec.yaml changed."
  exit 1
fi

commit_message "$TMP/commit-msg.txt"
echo "Changes to commit:"
cat "$TMP/commit-msg.txt"
git diff --stat -- "${FILES[@]}"

if [ "$DRY_RUN" = "1" ]; then
  echo "DRY RUN: not committing or pushing."
  exit 0
fi

git add -- "${FILES[@]}"
git -c user.name="github-actions[bot]" \
  -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
  commit --file "$TMP/commit-msg.txt"
git push origin HEAD:master
close_fixed_issue
