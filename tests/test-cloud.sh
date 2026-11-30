#!/usr/bin/env bash
#
# test-cloud.sh — exercises cloud.sh in a mktemp home beside a directory of
# repo checkouts, as the platform lays out the repos attached to a session, so
# no network is used. Self-contained; safe to run as-is.
#
# Covers the expected-variable check (missing, present, a committed value, an
# invalid line) with no value ever in the output, the session-start JSON, the
# registered hook, finding the attached workspace by its workspace.repos, and
# the refusals that keep other content untouched.

# check() evaluates its condition string when called: the single quotes are
# meant, and the variables it names are read there.
# shellcheck disable=SC2016,SC2034

set -uo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# cloud.sh runs in place from a copy with no upstream, so its session-start
# runs neither fetch nor fast-forward the working copy under test.
cp -a "$src" "$tmp/setup"
git -C "$tmp/setup" branch --unset-upstream 2>/dev/null
root="$tmp/setup"

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-$2}"; fi; }

home="$tmp/home"
# The checkouts' directory; the workspace repo's name is not "workspace", since
# only its workspace.repos marks it.
repos="$tmp/repos"
ws="$repos/projects"
secret="s3cr3t-value-never-shown"
present="pr3sent-value-never-shown"
identity=(GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@example.invalid
          GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@example.invalid)

# checkout DIR — an attached repo's checkout with one commit.
checkout() {
  mkdir -p "$1"
  git -C "$1" init --quiet -b main
  git -C "$1" -c user.name=t -c user.email=t@example.invalid \
    commit --quiet --allow-empty -m init
}

reset() {
  rm -rf "$home" "$repos"
  mkdir -p "$home/.claude"
  checkout "$repos/other"
  checkout "$ws"
  touch "$ws/workspace.repos"
  mkdir -p "$ws/ai"
  echo "# shared" > "$ws/ai/AGENTS.md"
  cat > "$ws/.env.example" <<EOF
# demo service API (read-only token)
DEMO_TOKEN=

export PRESENT_TOKEN=
not a declaration
LEAKED=$secret
QUOTED=""
EOF
}

# cloud [ENV=VALUE...] -- [ARGS...] — run cloud.sh in place with a clean
# environment plus the given variables, from the checkouts' directory as the
# platform's setup script starts (or from $from, as a session-start hook does).
cloud() {
  local vars=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do vars+=("$1"); shift; done
  shift
  (cd "${from:-$repos}" && env -i PATH="$PATH" HOME="$home" "${vars[@]}" bash "$root/cloud.sh" "$@" 2>&1)
}

# ── Build run ────────────────────────────────────────────────────────────────
reset
out=$(cloud "${identity[@]}" PRESENT_TOKEN="$present" --); rc=$?
check "exits 0" '[ $rc -eq 0 ]' "$out"
check "names a missing declared variable with its purpose" \
  'printf "%s" "$out" | grep -q "! missing environment variable DEMO_TOKEN — demo service API (read-only token)"' "$out"
check "a set variable is not reported missing" \
  '! printf "%s" "$out" | grep -q "missing environment variable PRESENT_TOKEN"' "$out"
check "a quoted empty value counts as a declaration" \
  'printf "%s" "$out" | grep -q "missing environment variable QUOTED — declared in .env.example"' "$out"
check "a committed value is an error" \
  'printf "%s" "$out" | grep -q "✗ .*declares LEAKED with a value"' "$out"
check "the committed value is never shown" '! printf "%s" "$out" | grep -q "$secret"' "$out"
check "an invalid line is reported and skipped" \
  'printf "%s" "$out" | grep -q "is not a NAME= declaration; skipped"' "$out"
check "the identity variables are not reported missing when set" \
  '! printf "%s" "$out" | grep -q "missing environment variable GIT_"' "$out"
check "the summary is the one last line, naming what loaded" \
  '[ "$(printf "%s\n" "$out" | grep -c "^→ loaded: ")" -eq 1 ] \
   && printf "%s\n" "$out" | tail -n 1 | grep -q "^→ loaded: $root [^;]*; $ws [0-9a-f]*; tools: claude-code; env: GIT_AUTHOR_NAME, GIT_AUTHOR_EMAIL, GIT_COMMITTER_NAME, GIT_COMMITTER_EMAIL, PRESENT_TOKEN$"' "$out"
check "no report line repeats, and ai-sync's tools line stays internal" \
  '[ -z "$(printf "%s\n" "$out" | sort | uniq -d)" ] && ! printf "%s\n" "$out" | grep -q "^tools: "' "$out"
check "no variable value appears in the output" '! printf "%s" "$out" | grep -q "$present"' "$out"
check "the workspace is wired (CLAUDE.md stub)" \
  '[ "$(cat "$home/.claude/CLAUDE.md" 2>/dev/null)" = "@$home/.config/ai/AGENTS.md" ]' "$out"
check "the hub links the attached workspace checkout" \
  '[ "$(readlink "$home/.config/ai/AGENTS.md")" = "$ws/ai/AGENTS.md" ]' "$out"
check "the refresh hook re-runs this clone" \
  'grep -q "\"$root/cloud.sh --session-start\"" "$home/.claude/settings.json"' \
  "$(cat "$home/.claude/settings.json" 2>&1)"

out=$(cloud --)
check "unset identity variables are each named" \
  '[ "$(printf "%s" "$out" | grep -c "missing environment variable GIT_")" -eq 4 ]' "$out"

rm "$ws/.env.example"
out=$(cloud "${identity[@]}" --)
check "all set: says so" 'printf "%s" "$out" | grep -q "all 4 expected environment variables are set"' "$out"

# ── Session start ────────────────────────────────────────────────────────────
reset
out=$(cloud "${identity[@]}" PRESENT_TOKEN="$present" -- --session-start); rc=$?
check "session start exits 0 with JSON only" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | python3 -c "import json,sys; json.load(sys.stdin)"' "$out"
check "session start gives the agent the summary, the missing names and the instruction" \
  'printf "%s" "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
c=d[\"hookSpecificOutput\"][\"additionalContext\"].split(\"\\n\")
assert d[\"hookSpecificOutput\"][\"hookEventName\"]==\"SessionStart\"
assert c[0].startswith(\"Cloud-session setup (setup/cloud.sh) at session start: loaded: $root \")
assert any(l.startswith(\"! missing environment variable DEMO_TOKEN\") for l in c)
assert not any(l.startswith(\"! missing environment variable PRESENT_TOKEN\") for l in c)
assert c[-1].startswith(\"Tell the operator about these\")
"' "$out"
check "session start never shows the committed value" '! printf "%s" "$out" | grep -q "$secret"' "$out"
check "session start never shows a variable value" '! printf "%s" "$out" | grep -q "$present"' "$out"
check "warning start: the operator sees the summary line, then the warnings" \
  'printf "%s" "$out" | python3 -c "
import json,sys
m=json.load(sys.stdin)[\"systemMessage\"].split(\"\\n\")
assert m[0].startswith(\"loaded: $root \") and \"PRESENT_TOKEN\" in m[0] and \"DEMO_TOKEN\" not in m[0]
assert any(l.startswith(\"! missing environment variable DEMO_TOKEN\") for l in m[1:])
"' "$out"

rm "$ws/.env.example"
out=$(cloud "${identity[@]}" -- --session-start)
check "clean start: the one summary line, for the operator and the agent" \
  'printf "%s" "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert sorted(d)==[\"hookSpecificOutput\", \"systemMessage\"], d
m=d[\"systemMessage\"]
assert \"\\n\" not in m and m.startswith(\"loaded: $root \") and \"; $ws \" in m
assert m.endswith(\"; tools: claude-code; env: GIT_AUTHOR_NAME, GIT_AUTHOR_EMAIL, GIT_COMMITTER_NAME, GIT_COMMITTER_EMAIL\"), m
c=d[\"hookSpecificOutput\"][\"additionalContext\"]
assert c==\"Cloud-session setup (setup/cloud.sh) at session start: \"+m, c
"' "$out"

# ── Inside a checkout ────────────────────────────────────────────────────────
reset
out=$(from="$repos/other" cloud "${identity[@]}" -- --session-start)
check "from inside another checkout: finds the workspace beside it" \
  'printf "%s" "$out" | python3 -c "
import json,sys
assert \"; $ws \" in json.load(sys.stdin)[\"systemMessage\"]
"' "$out"
mkdir -p "$ws/sub"
out=$(from="$ws/sub" cloud "${identity[@]}" --)
check "from a subdirectory of the workspace checkout: finds it" \
  'printf "%s" "$out" | grep -q "^→ loaded: .*; $ws [0-9a-f]*;"' "$out"

# ── No workspace attached ────────────────────────────────────────────────────
reset
rm -rf "$ws"
out=$(cloud "${identity[@]}" -- ignored-arg); rc=$?
check "not attached: exits 0 and says to attach it" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "✗ no repo in $repos has workspace.repos at its root; attach the workspace repo to the session"' "$out"
check "not attached: nothing is cloned" '[ ! -e "$home/projects" ] && [ ! -e "$home/ws" ] && [ ! -e "$ws" ]'
check "not attached: an old workspace argument is named as ignored" \
  'printf "%s" "$out" | grep -q "! argument .ignored-arg. ignored"' "$out"
check "not attached: the hook is registered, so session start retries" \
  'grep -q "\"$root/cloud.sh --session-start\"" "$home/.claude/settings.json"' \
  "$(cat "$home/.claude/settings.json" 2>&1)"
out=$(cloud "${identity[@]}" -- --session-start)
check "not attached: session start gives the agent the error" \
  'printf "%s" "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert \"attach the workspace repo\" in d[\"hookSpecificOutput\"][\"additionalContext\"]
assert \"; workspace not loaded; \" in d[\"systemMessage\"].split(\"\\n\")[0]
"' "$out"

# ── Refusals ─────────────────────────────────────────────────────────────────
reset
touch "$repos/other/workspace.repos"
out=$(cloud "${identity[@]}" --); rc=$?
check "two workspace repos attached: exit 0, both named" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "✗ several repos in $repos have workspace.repos at their root (other, projects); attach only one"' "$out"
check "nothing is wired from an ambiguous workspace" '[ ! -e "$home/.config/ai/AGENTS.md" ]'

reset
mkdir -p "$tmp/occupied" && echo keep > "$tmp/occupied/file"
out=$(cd "$root" && env -i PATH="$PATH" HOME="$home" SETUP_DIR="$tmp/occupied" \
  bash -c "$(cat "$root/cloud.sh")" 2>&1); rc=$?
check "piped: never runs in place from the working directory" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "✗ .*occupied exists but is not a setup working copy"' "$out"
check "piped: the occupied SETUP_DIR is untouched" \
  '[ "$(ls "$tmp/occupied")" = file ] && [ ! -e "$home/.config/ai" ]'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
