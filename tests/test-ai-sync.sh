#!/usr/bin/env bash
#
# test-ai-sync.sh — exercises files/ai-sync against the real manifest in a
# mktemp home with a fake workspace repo. Self-contained; safe to run as-is.
#
# Covers the hub build, the link/import decision table (create, no-op, empty
# file, conflict), the scenario filter (MCP local-only, the session-start hook
# cloud-only), the session-start emitter, and --dry-run.

# check() evaluates its condition string when called: the single quotes are
# meant, and the variables it names are read there.
# shellcheck disable=SC2016,SC2034

set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-$2}"; fi; }

home="$tmp/home"
ws="$home/workspace"
hub="$home/.config/ai"
hook="/opt/setup/cloud.sh --session-start"

sync() {
  HOME="$home" python3 "$root/files/ai-sync" --manifest "$root/files/agent-map.json" \
    --workspace "$ws" "$@" 2>&1
}

reset() {
  rm -rf "$home"
  mkdir -p "$ws/ai/rules" "$home/.claude" "$home/.gemini"
  echo "# shared" > "$ws/ai/AGENTS.md"
  echo "# rule" > "$ws/ai/rules/shell.md"
  printf '{"mcpServers": {"demo": {"command": "demo-mcp"}}}\n' > "$ws/ai/mcp.json"
}

# ── Hub and link/import ──────────────────────────────────────────────────────
reset
out=$(sync); rc=$?
check "first run exits 0" '[ $rc -eq 0 ]' "$out"
check "hub links AGENTS.md into the workspace" \
  '[ "$(readlink "$hub/AGENTS.md")" = "$ws/ai/AGENTS.md" ]' "$out"
check "hub links rules/" '[ "$(readlink "$hub/rules")" = "$ws/ai/rules" ]' "$out"
check "hub skips sources the workspace lacks" '[ ! -e "$hub/commands" ] && [ ! -L "$hub/commands" ]'
check "CLAUDE.md is the @import stub" \
  '[ "$(cat "$home/.claude/CLAUDE.md")" = "@$hub/AGENTS.md" ]' "$(cat "$home/.claude/CLAUDE.md" 2>&1)"
check "no tool link to a source the hub lacks" '[ ! -L "$home/.claude/commands" ]'

out=$(sync); rc=$?
check "second run changes nothing" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "already in sync" && ! printf "%s" "$out" | grep -q changed:' "$out"

reset
: > "$home/.claude/CLAUDE.md"
out=$(sync)
check "an empty CLAUDE.md becomes the stub" \
  '[ "$(cat "$home/.claude/CLAUDE.md")" = "@$hub/AGENTS.md" ]' "$out"

reset
echo "my notes" > "$home/.claude/CLAUDE.md"
out=$(sync); rc=$?
check "CLAUDE.md with content is a wiring conflict (exit 2)" \
  '[ $rc -eq 2 ] && printf "%s" "$out" | grep -q "conflict: .*CLAUDE.md"' "$out"
check "the conflicting CLAUDE.md is untouched" '[ "$(cat "$home/.claude/CLAUDE.md")" = "my notes" ]'

reset
mkdir -p "$hub" && echo "local" > "$hub/AGENTS.md"
out=$(sync); rc=$?
check "a real file at a hub path is a wiring conflict (exit 2)" \
  '[ $rc -eq 2 ] && printf "%s" "$out" | grep -q "conflict: .*config/ai/AGENTS.md"' "$out"
check "the real hub file is untouched" '[ ! -L "$hub/AGENTS.md" ] && [ "$(cat "$hub/AGENTS.md")" = "local" ]'

reset
mkdir -p "$hub" && ln -s "$tmp/elsewhere" "$hub/AGENTS.md"
out=$(sync)
check "a hub symlink leading elsewhere is repointed" \
  '[ "$(readlink "$hub/AGENTS.md")" = "$ws/ai/AGENTS.md" ]' "$out"

# ── Scenarios ────────────────────────────────────────────────────────────────
reset
out=$(sync --scenario local --session-start-command "$hook")
check "local: MCP servers merged for a present tool" \
  'grep -q demo-mcp "$home/.gemini/settings.json" 2>/dev/null' "$out"
check "local: no session-start hook" '! grep -q SessionStart "$home/.claude/settings.json"' "$out"
check "local: efficiency settings added" \
  'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))[\"promptCacheTtl\"]==\"1h\"" "$home/.claude/settings.json"' "$out"

reset
out=$(sync --scenario cloud --session-start-command "$hook"); rc=$?
check "cloud: exits 0" '[ $rc -eq 0 ]' "$out"
check "cloud: no MCP servers" '[ ! -e "$home/.gemini/settings.json" ]' "$out"
check "cloud: SessionStart hook registered for startup and resume" \
  'python3 -c "
import json,sys
d=json.load(open(sys.argv[1]))
g=d[\"hooks\"][\"SessionStart\"][0]
assert g[\"matcher\"]==\"startup|resume\" and g[\"hooks\"][0][\"command\"]==sys.argv[2]
" "$home/.claude/settings.json" "$hook"' "$out"

out=$(sync --scenario cloud --session-start-command "$hook")
check "cloud: the hook is not added twice" \
  '[ "$(grep -c session-start "$home/.claude/settings.json")" -eq 1 ] && ! printf "%s" "$out" | grep -q changed:' "$out"

reset
printf '{"model": "x", "hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "/old/cloud.sh --session-start"}]}]}}\n' \
  > "$home/.claude/settings.json"
before=$(cat "$home/.claude/settings.json")
out=$(sync --scenario cloud --session-start-command "$hook"); rc=$?
check "cloud: an earlier registration is reported, exit 0" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "conflict: .*SessionStart runs /old/cloud.sh"' "$out"
check "cloud: the earlier registration is untouched" \
  'python3 -c "
import json,sys
a=json.loads(sys.argv[1]); b=json.load(open(sys.argv[2]))
assert a[\"hooks\"]==b[\"hooks\"] and b[\"model\"]==\"x\"
" "$before" "$home/.claude/settings.json"'

reset
printf '{"model": "x"}\n' > "$home/.claude/settings.json"
out=$(sync --scenario cloud --session-start-command "$hook")
check "cloud: other settings are kept when the hook is merged in" \
  'python3 -c "
import json,sys
d=json.load(open(sys.argv[1])); assert d[\"model\"]==\"x\" and d[\"hooks\"][\"SessionStart\"]
" "$home/.claude/settings.json"' "$out"

reset
printf '{"name": "Säkäri ✓"}\n' > "$home/.claude/settings.json"
out=$(sync --scenario cloud --session-start-command "$hook")
check "cloud: non-ASCII settings text is kept as written, not escaped" \
  'grep -q "Säkäri ✓" "$home/.claude/settings.json"' "$(cat "$home/.claude/settings.json")"

# ── Efficiency settings (json-keys) ─────────────────────────────────────────
reset
printf '{"promptCacheTtl": "5m", "model": "x"}\n' > "$home/.claude/settings.json"
before=$(cat "$home/.claude/settings.json")
out=$(sync --scenario local); rc=$?
check "efficiency: an operator value is reported, exit 0" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "conflict: .*promptCacheTtl is \"5m\", not \"1h\""' "$out"
check "efficiency: the operator value is untouched" \
  '[ "$(cat "$home/.claude/settings.json")" = "$before" ]'

python3 - "$root/files/agent-map.json" "$tmp/bool-map.json" <<'EOF'
import json, sys
m = json.load(open(sys.argv[1]))
m["entries"]["distribute"] = [{"tool": "claude-code", "scope": "user", "class": "efficiency",
    "path": "~/.claude/settings.json", "sync": "generate", "format": "json-keys", "set": {"flag": True}}]
json.dump(m, open(sys.argv[2], "w"))
EOF
reset
printf '{"flag": 1}\n' > "$home/.claude/settings.json"
out=$(HOME="$home" python3 "$root/files/ai-sync" --manifest "$tmp/bool-map.json" 2>&1)
check "efficiency: JSON 1 is not taken for true" \
  'printf "%s" "$out" | grep -q "conflict: .*flag is 1, not true"' "$out"

reset
: > "$home/.claude/settings.json"
out=$(sync --scenario local)
check "efficiency: an empty settings file is treated as {}" \
  'grep -q "\"promptCacheTtl\": \"1h\"" "$home/.claude/settings.json"' "$out"
out=$(sync --scenario local)
check "efficiency: a second run changes nothing" \
  '! printf "%s" "$out" | grep -q "settings.json (+"' "$out"

reset
echo '[1]' > "$home/.claude/settings.json"
out=$(sync --scenario local)
check "efficiency: a non-object settings file is skipped untouched" \
  '[ "$(cat "$home/.claude/settings.json")" = "[1]" ] && printf "%s" "$out" | grep -q "skip .*top level is not an object"' "$out"

reset
echo '{bad' > "$home/.claude/settings.json"
out=$(sync --scenario local)
check "efficiency: invalid JSON is reported and left untouched" \
  '[ "$(cat "$home/.claude/settings.json")" = "{bad" ] && printf "%s" "$out" | grep -q "cannot read"' "$out"

# ── Reported tools ───────────────────────────────────────────────────────────
reset
out=$(sync --scenario cloud --session-start-command "$hook" --report-tools)
check "report-tools: cloud names each wired tool, last" \
  '[ "$(printf "%s\n" "$out" | tail -n 1)" = "tools: claude-code, gemini-cli" ]' "$out"

reset
out=$(sync --scenario local --report-tools)
check "report-tools: local names each wired tool in manifest order" \
  '[ "$(printf "%s\n" "$out" | tail -n 1)" = "tools: claude-code, gemini-cli" ]' "$out"

reset
echo "my notes" > "$home/.claude/CLAUDE.md"
printf '{"promptCacheTtl": "5m"}\n' > "$home/.claude/settings.json"
out=$(sync --scenario local --report-tools)
check "report-tools: a tool with only a conflict is not named" \
  '[ "$(printf "%s\n" "$out" | tail -n 1)" = "tools: gemini-cli" ]' "$out"

out=$(sync --scenario local)
check "without --report-tools there is no tools line" '! printf "%s\n" "$out" | grep -q "^tools: "' "$out"

# ── Mistral Vibe (mcp-toml-array) ────────────────────────────────────────────
reset
mkdir -p "$home/.vibe"
out=$(sync --scenario local); rc=$?
check "vibe: AGENTS.md is linked into ~/.vibe" \
  '[ "$(readlink "$home/.vibe/AGENTS.md")" = "$hub/AGENTS.md" ]' "$out"
check "vibe: no skills link while the workspace has no skills" '[ ! -e "$home/.vibe/skills" ] && [ ! -L "$home/.vibe/skills" ]'

reset
mkdir -p "$home/.vibe" "$ws/ai/skills"
out=$(sync --scenario local)
check "vibe: skills are linked to the hub when the workspace provides them" \
  '[ "$(readlink "$home/.vibe/skills")" = "$hub/skills" ]' "$out"

reset
mkdir -p "$home/.vibe"
printf 'active_model = "devstral"\n\n[tools.bash]\npermission = "ask"\n' > "$home/.vibe/config.toml"
printf '{"mcpServers": {"demo": {"command": "demo-mcp", "args": ["-x", "a b"], "env": {"K": "v"}, "cwd": "/srv/x"}, "web": {"url": "https://example.test/mcp", "headers": {"X-API-Key": "k"}}, "old": {"type": "sse", "url": "https://example.test/sse"}}}\n' \
  > "$ws/ai/mcp.json"
out=$(sync --scenario local); rc=$?
check "vibe: a stdio server is appended as an [[mcp_servers]] entry" \
  'grep -q "^\[\[mcp_servers\]\]" "$home/.vibe/config.toml" && grep -q "^name = \"demo\"" "$home/.vibe/config.toml" && grep -q "^transport = \"stdio\"" "$home/.vibe/config.toml" && grep -q "^args = \[\"-x\", \"a b\"\]" "$home/.vibe/config.toml" && grep -q "^env = { K = \"v\" }" "$home/.vibe/config.toml"' \
  "$out$(cat "$home/.vibe/config.toml")"
check "vibe: existing settings are kept" \
  'grep -q "^active_model = \"devstral\"" "$home/.vibe/config.toml" && grep -q "^permission = \"ask\"" "$home/.vibe/config.toml"' \
  "$(cat "$home/.vibe/config.toml")"
check "vibe: an sse server is reported and left out, exit 0" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "conflict: .*old cannot be rendered" && ! grep -q "example.test/sse" "$home/.vibe/config.toml"' "$out"
check "vibe: an http server is written as streamable-http with its headers as static auth" \
  'grep -q "^transport = \"streamable-http\"" "$home/.vibe/config.toml" && grep -q "^\[mcp_servers.auth\]" "$home/.vibe/config.toml" && grep -q "^type = \"static\"" "$home/.vibe/config.toml" && grep -q "^headers = { \"X-API-Key\" = \"k\" }" "$home/.vibe/config.toml"' \
  "$(cat "$home/.vibe/config.toml")"
if command -v python3 >/dev/null && python3 -c "import tomllib" 2>/dev/null; then
  check "vibe: the merged config.toml parses as TOML" \
    'python3 -c "
import sys, tomllib
d = tomllib.load(open(sys.argv[1], \"rb\"))
s = d[\"mcp_servers\"][0]
w = d[\"mcp_servers\"][1]
assert s[\"name\"] == \"demo\" and s[\"env\"] == {\"K\": \"v\"} and s[\"cwd\"] == \"/srv/x\" and d[\"tools\"][\"bash\"][\"permission\"] == \"ask\"
assert w[\"name\"] == \"web\" and w[\"auth\"] == {\"type\": \"static\", \"headers\": {\"X-API-Key\": \"k\"}}
" "$home/.vibe/config.toml"' "$(cat "$home/.vibe/config.toml")"
fi
after=$(cat "$home/.vibe/config.toml")
out=$(sync --scenario local)
check "vibe: a second run adds nothing" \
  '[ "$(cat "$home/.vibe/config.toml")" = "$after" ] && ! printf "%s" "$out" | grep -q "config.toml (+"' "$out"

reset
mkdir -p "$home/.vibe"
printf '[[mcp_servers]]\ntransport = "stdio"\nname = "demo"  # mine\ncommand = "other"\n' > "$home/.vibe/config.toml"
before=$(cat "$home/.vibe/config.toml")
out=$(sync --scenario local)
check "vibe: a server already named in config.toml is left as-is" \
  '[ "$(cat "$home/.vibe/config.toml")" = "$before" ]' "$out"

reset
mkdir -p "$home/.vibe"
printf '{"mcpServers": {"demo": {"command": "demo-mcp"}}}\n' > "$ws/ai/mcp.json"
out=$(sync --scenario cloud)
check "vibe: cloud writes no MCP servers" '[ ! -e "$home/.vibe/config.toml" ]' "$out"
out=$(sync --scenario local)
check "vibe: a missing config.toml is created" 'grep -q "^name = \"demo\"" "$home/.vibe/config.toml"' "$out"

# As Vibe saves its settings when it has no servers.
printf 'active_model = "x"\nmcp_servers = []\n\n[tools.bash]\npermission = "ask"\n' > "$home/.vibe/config.toml"
out=$(sync --scenario local)
check "vibe: the blocks replace an empty mcp_servers list" \
  '! grep -q "^mcp_servers =" "$home/.vibe/config.toml" && grep -q "^\[\[mcp_servers\]\]" "$home/.vibe/config.toml" && grep -q "^active_model" "$home/.vibe/config.toml" && grep -q "^\[tools.bash\]" "$home/.vibe/config.toml"' \
  "$(cat "$home/.vibe/config.toml")"

printf 'mcp_servers = [\n  { name = "mine", transport = "stdio", command = "x" },\n]\n' > "$home/.vibe/config.toml"
before=$(cat "$home/.vibe/config.toml")
out=$(sync --scenario local)
check "vibe: an inline list of servers is reported and left as-is" \
  '[ "$(cat "$home/.vibe/config.toml")" = "$before" ] && printf "%s" "$out" | grep -q "conflict: .*inline list"' "$out"

# ── Dry run ──────────────────────────────────────────────────────────────────
reset
out=$(sync --dry-run); rc=$?
check "dry run reports what would change" \
  '[ $rc -eq 0 ] && printf "%s" "$out" | grep -q "would change: .*config/ai/AGENTS.md"' "$out"
check "dry run writes nothing" '[ ! -e "$hub" ] && [ ! -e "$home/.claude/CLAUDE.md" ]'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
