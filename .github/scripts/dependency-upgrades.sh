#!/usr/bin/env bash
# Daily dependency bump for the ax25 packages and what they need. Runs a preferred attempt
# (newest published constraints for ax25, modem_host and ax25_ble) when those constraints change,
# falling back to a within-constraint upgrade. Commits to master only when checks pass.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

DRY_RUN="${DRY_RUN:-0}"
export NO_COLOR=1

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MANAGED=(ax25 modem_host ax25_ble)
UPGRADE_PACKAGES=(ax25 modem_host ax25_ble ax25sdl)
declare -A LATEST=()
MOVED=()
BLOCKED_PKGS=()
declare -A BLOCKED_LOG=()
declare -A BLOCKED_STEP=()
declare -A BLOCKED_LOCK=()
FAILED_STEP=""
ORIGINAL_CONSTRAINTS=""

FILES=(pubspec.yaml pubspec.lock packages/mail_core/pubspec.yaml)
WIDE_LOG="$TMP/wide.log"
NARROW_LOG="$TMP/narrow.log"
: > "$WIDE_LOG"
: > "$NARROW_LOG"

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
changed = False
for i, line in enumerate(lines):
    m = pat.match(line)
    if m and line.rstrip('\r\n') != f"{m.group(1)}{pkg}: ^{version}":
        lines[i] = f"{m.group(1)}{pkg}: ^{version}\n"
        changed = True
if changed:
    with open(path, 'w') as f:
        f.writelines(lines)
    print("changed")
PY
}

apply_newest_constraints() {
  MOVED=()
  local pkg file moved
  for pkg in "${MANAGED[@]}"; do
    moved=0
    for file in pubspec.yaml packages/mail_core/pubspec.yaml; do
      if [ "$(set_constraint "$file" "$pkg" "${LATEST[$pkg]}")" = "changed" ]; then
        moved=1
      fi
    done
    if [ "$moved" = "1" ]; then
      MOVED+=("$pkg")
    fi
  done
}

apply_constraint_for_pkg() {
  local pkg="$1" file
  for file in pubspec.yaml packages/mail_core/pubspec.yaml; do
    set_constraint "$file" "$pkg" "${LATEST[$pkg]}" > /dev/null
  done
}

pub_upgrade() {
  local log="$1"
  echo "== flutter pub upgrade ${UPGRADE_PACKAGES[*]} (root) ==" >> "$log"
  if ! (cd "$ROOT" && flutter pub upgrade "${UPGRADE_PACKAGES[@]}") >> "$log" 2>&1; then
    FAILED_STEP="flutter pub upgrade ${UPGRADE_PACKAGES[*]} (root)"
    return 1
  fi
  echo "== flutter pub upgrade ${UPGRADE_PACKAGES[*]} (packages/mail_core) ==" >> "$log"
  if ! (cd "$ROOT/packages/mail_core" && flutter pub upgrade "${UPGRADE_PACKAGES[@]}") >> "$log" 2>&1; then
    FAILED_STEP="flutter pub upgrade ${UPGRADE_PACKAGES[*]} (packages/mail_core)"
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
  if ! check_step "flutter build apk --debug" "$ROOT" "$log" flutter build apk --debug; then
    FAILED_STEP="flutter build apk --debug"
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
pat = re.compile(r'^\s*' + re.escape(pkg) + r':[ \t]*(.*)$', re.M)
m = pat.search(text)
if not m:
    print("absent")
else:
    value = m.group(1).strip()
    if value[:1] in ('"', "'"):
        quote = value[0]
        end = value.find(quote, 1)
        value = value[1:end] if end != -1 else value[1:]
    else:
        value = re.split(r'\s+#', value, maxsplit=1)[0].strip()
    print(value if value else "absent")
PY
}

tried_new_constraints() {
  printf 'ax25 ^%s, modem_host ^%s, ax25_ble ^%s' \
    "${LATEST[ax25]}" "${LATEST[modem_host]}" "${LATEST[ax25_ble]}"
}

tried_current_constraints() {
  printf 'ax25 %s, modem_host %s, ax25_ble %s' \
    "$(constraint_version packages/mail_core/pubspec.yaml ax25)" \
    "$(constraint_version packages/mail_core/pubspec.yaml modem_host)" \
    "$(constraint_version pubspec.yaml ax25_ble)"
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

list_open_issues() {
  gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/issues?state=open&per_page=100" |
    python3 -c '
import json, sys
pages = json.load(sys.stdin)
for page in pages:
    for issue in page:
        if "pull_request" not in issue:
            print(json.dumps({"number": issue["number"], "title": issue["title"]}))
'
}

find_open_issue() {
  local title="$1"
  list_open_issues | python3 -c '
import json, sys
wanted = sys.argv[1]
for line in sys.stdin:
    issue = json.loads(line)
    if issue["title"] == wanted:
        print(issue["number"])
        break
' "$title"
}

find_open_issues_matching() {
  local pattern="$1" exclude_title="$2"
  list_open_issues | python3 -c '
import json, re, sys
pat = re.compile(sys.argv[1])
exclude = sys.argv[2]
for line in sys.stdin:
    issue = json.loads(line)
    if issue["title"] != exclude and pat.match(issue["title"]):
        print(issue["number"])
' "$pattern" "$exclude_title"
}

upsert_issue() {
  local title="$1" body="$2"
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN: would create or update the open issue \"$title\":"
    cat "$body"
    return
  fi
  local num
  num="$(find_open_issue "$title")"
  if [ -n "$num" ]; then
    gh issue edit "$num" -R "$GITHUB_REPOSITORY" --body-file "$body"
    echo "Updated issue #$num ($title)."
  else
    gh issue create -R "$GITHUB_REPOSITORY" --title "$title" --body-file "$body"
    echo "Opened issue \"$title\"."
  fi
}

report_general_issue() {
  local body="$TMP/general-issue.md"
  {
    echo "The daily dependency upgrade failed, so nothing was committed."
    echo
    if [ -n "${RUN_URL:-}" ]; then
      echo "Run: $RUN_URL"
      echo
    fi
    if [ "$WIDE_RAN" = "1" ]; then
      echo "Preferred attempt (constraints moved to the newest published versions):"
      echo "- Tried constraints: $(tried_new_constraints)"
      echo "- Resolved: $(lock_versions "$TMP/wide.lock")"
      echo "- Failed step: $WIDE_FAILED_STEP"
      echo
    else
      echo "Preferred attempt skipped: constraints already at the newest published versions."
      echo
    fi
    echo "Within-constraint attempt (existing constraints only):"
    echo "- Tried constraints: $ORIGINAL_CONSTRAINTS"
    echo "- Resolved: $(lock_versions "$TMP/narrow.lock")"
    echo "- Failed step: $NARROW_FAILED_STEP"
    echo
    if [ "$WIDE_RAN" = "1" ]; then
      echo "Preferred attempt output (last 100 lines):"
      echo
      tail -n 100 "$WIDE_LOG" | sed 's/^/    /'
      echo
    fi
    echo "Within-constraint attempt output (last 100 lines):"
    echo
    tail -n 100 "$NARROW_LOG" | sed 's/^/    /'
  } > "$body"
  upsert_issue "Dependency upgrade failing" "$body"
}

identify_blocked_issues() {
  local pkg log ok failed
  BLOCKED_PKGS=()
  if [ "${#MOVED[@]}" -le 1 ]; then
    pkg="${MOVED[0]}"
    BLOCKED_PKGS=("$pkg")
    BLOCKED_LOG[$pkg]="$WIDE_LOG"
    BLOCKED_STEP[$pkg]="$WIDE_FAILED_STEP"
    BLOCKED_LOCK[$pkg]="$TMP/wide.lock"
    return
  fi
  for pkg in "${MOVED[@]}"; do
    reset_files
    apply_constraint_for_pkg "$pkg"
    log="$TMP/single-$pkg.log"
    : > "$log"
    FAILED_STEP=""
    ok=1
    if ! pub_upgrade "$log"; then
      ok=0
    elif ! run_checks "$log"; then
      ok=0
    fi
    failed="$FAILED_STEP"
    cp pubspec.lock "$TMP/single-$pkg.lock"
    if [ "$ok" = "1" ]; then
      echo "Moving $pkg alone passed."
    else
      echo "Moving $pkg alone failed at: $failed"
      BLOCKED_PKGS+=("$pkg")
      BLOCKED_LOG[$pkg]="$log"
      BLOCKED_STEP[$pkg]="$failed"
      BLOCKED_LOCK[$pkg]="$TMP/single-$pkg.lock"
    fi
  done
  reset_files
  if [ "${#BLOCKED_PKGS[@]}" -eq 0 ]; then
    echo "Each moved package passed alone; the combined move failed."
    for pkg in "${MOVED[@]}"; do
      BLOCKED_PKGS+=("$pkg")
      BLOCKED_LOG[$pkg]="$WIDE_LOG"
      BLOCKED_STEP[$pkg]="$WIDE_FAILED_STEP"
      BLOCKED_LOCK[$pkg]="$TMP/wide.lock"
    done
  fi
}

close_other_blocked_issues() {
  local pkg="$1" title="$2"
  local pattern="^${pkg} .* needs work$"
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN: would close other open \"$pkg ... needs work\" issues before \"$title\"."
    return
  fi
  local nums num
  nums="$(find_open_issues_matching "$pattern" "$title")"
  for num in $nums; do
    gh issue close "$num" -R "$GITHUB_REPOSITORY" \
      --comment "Superseded by \"$title\". Run: ${RUN_URL:-unknown}."
    echo "Closed issue #$num."
  done
}

report_blocked_issues() {
  local pkg version title body log failed lock
  for pkg in "${BLOCKED_PKGS[@]}"; do
    version="${LATEST[$pkg]}"
    title="$pkg $version needs work"
    log="${BLOCKED_LOG[$pkg]}"
    failed="${BLOCKED_STEP[$pkg]}"
    lock="${BLOCKED_LOCK[$pkg]}"
    close_other_blocked_issues "$pkg" "$title"
    body="$TMP/blocked-$pkg.md"
    {
      echo "Moving $pkg to $version failed, while the within-constraint upgrade passed."
      echo
      if [ -n "${RUN_URL:-}" ]; then
        echo "Run: $RUN_URL"
        echo
      fi
      echo "- Package: $pkg $version"
      echo "- Constraints tried: $(tried_new_constraints)"
      echo "- Resolved: $(lock_versions "$lock")"
      echo "- Failed step: $failed"
      if [ "${#MOVED[@]}" -gt 1 ]; then
        echo "- Found by retrying each moved package alone."
      fi
      echo
      echo "Failure output (last 50 lines):"
      echo
      tail -n 50 "$log" | sed 's/^/    /'
    } > "$body"
    upsert_issue "$title" "$body"
  done
}

report_push_failure() {
  local failed_step="$1" log="$2"
  local body="$TMP/push-issue.md"
  {
    echo "The dependency upgrade passed its checks but could not be pushed to master."
    echo
    if [ -n "${RUN_URL:-}" ]; then
      echo "Run: $RUN_URL"
      echo
    fi
    echo "- Failed step: $failed_step"
    if [ "$WIDE_RAN" = "1" ]; then
      echo "- Versions tried (preferred): $(tried_new_constraints)"
    fi
    if [ "$NARROW_RAN" = "1" ]; then
      echo "- Versions tried (within constraints): $ORIGINAL_CONSTRAINTS"
    fi
    echo "- Resolved: $(lock_versions "$ROOT/pubspec.lock")"
    echo
    echo "Push output (last 50 lines):"
    echo
    tail -n 50 "$log" | sed 's/^/    /'
  } > "$body"
  upsert_issue "Dependency upgrade failing" "$body"
}

close_general_issue() {
  local title="Dependency upgrade failing"
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN: would close any open issue \"$title\"."
    return
  fi
  local num
  num="$(find_open_issue "$title")"
  if [ -n "$num" ]; then
    gh issue close "$num" -R "$GITHUB_REPOSITORY" \
      --comment "Dependency upgrade passes again in run ${RUN_URL:-unknown}."
    echo "Closed issue #$num."
  fi
}

close_blocked_issues() {
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN: would close any open issues named \"<package> <version> needs work\"."
    return
  fi
  local nums num
  nums="$(find_open_issues_matching '^(ax25|modem_host|ax25_ble) .* needs work$' "")"
  for num in $nums; do
    gh issue close "$num" -R "$GITHUB_REPOSITORY" \
      --comment "Dependency upgrade to this version now passes in run ${RUN_URL:-unknown}."
    echo "Closed issue #$num."
  done
}

for pkg in "${MANAGED[@]}"; do
  LATEST[$pkg]="$(latest_version "$pkg")"
  echo "Newest $pkg: ${LATEST[$pkg]}"
done

WIDE_RAN=0
WIDE_FAILED=0
WIDE_FAILED_STEP=""
NARROW_RAN=0
NARROW_FAILED_STEP=""
FINAL_OK=0
ATTEMPT=""

# Preferred attempt: newest published constraints, only when the constraints change.
reset_files
ORIGINAL_CONSTRAINTS="$(tried_current_constraints)"
apply_newest_constraints
if [ "${#MOVED[@]}" -eq 0 ]; then
  echo "Preferred attempt skipped: constraints unchanged."
else
  WIDE_RAN=1
  FAILED_STEP=""
  WIDE_OK=1
  if ! pub_upgrade "$WIDE_LOG"; then
    WIDE_OK=0
  elif ! run_checks "$WIDE_LOG"; then
    WIDE_OK=0
  fi
  WIDE_FAILED_STEP="$FAILED_STEP"
  cp pubspec.lock "$TMP/wide.lock"
  if [ "$WIDE_OK" = "1" ]; then
    echo "Preferred attempt passed."
    FINAL_OK=1
    ATTEMPT="preferred"
  else
    echo "Preferred attempt failed at: $WIDE_FAILED_STEP"
    WIDE_FAILED=1
  fi
fi

if [ "$FINAL_OK" != "1" ]; then
  if [ "$WIDE_RAN" = "1" ]; then
    reset_files
  fi
  NARROW_RAN=1
  FAILED_STEP=""
  NARROW_OK=1
  if ! pub_upgrade "$NARROW_LOG"; then
    NARROW_OK=0
  elif ! run_checks "$NARROW_LOG"; then
    NARROW_OK=0
  fi
  NARROW_FAILED_STEP="$FAILED_STEP"
  cp pubspec.lock "$TMP/narrow.lock"
  if [ "$NARROW_OK" = "1" ]; then
    echo "Within-constraint attempt passed."
    FINAL_OK=1
    ATTEMPT="within-constraint"
  else
    echo "Within-constraint attempt failed at: $NARROW_FAILED_STEP"
    reset_files
    report_general_issue
    exit 1
  fi
fi

echo "Passing attempt: $ATTEMPT"

changed="$(git status --porcelain -- "${FILES[@]}")"
if [ -n "$changed" ]; then
  if git diff -- pubspec.yaml | grep -Eq '^[+-][[:space:]]*version:'; then
    echo "Refusing to commit: the app version in pubspec.yaml changed."
    exit 1
  fi
  commit_message "$TMP/commit-msg.txt"
  echo "Changes to commit:"
  cat "$TMP/commit-msg.txt"
  git diff --stat -- "${FILES[@]}"
else
  echo "Nothing changed."
fi

PUSH_LOG="$TMP/push.log"
: > "$PUSH_LOG"

if [ "$DRY_RUN" = "1" ]; then
  reset_files
  echo "DRY RUN: restored files; not committing or pushing."
else
  if [ -n "$changed" ]; then
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git add -- "${FILES[@]}"
    git commit --file "$TMP/commit-msg.txt"
    if ! check_step "git pull --rebase origin master" "$ROOT" "$PUSH_LOG" \
      git pull --rebase origin master; then
      echo "git pull --rebase origin master failed."
      report_push_failure "git pull --rebase origin master" "$PUSH_LOG"
      exit 1
    fi
    if ! check_step "git push origin HEAD:master" "$ROOT" "$PUSH_LOG" \
      git push origin HEAD:master; then
      echo "git push origin HEAD:master failed."
      report_push_failure "git push origin HEAD:master" "$PUSH_LOG"
      exit 1
    fi
  fi
fi

if [ "$WIDE_FAILED" = "1" ]; then
  identify_blocked_issues
  report_blocked_issues
else
  close_blocked_issues
fi
close_general_issue
