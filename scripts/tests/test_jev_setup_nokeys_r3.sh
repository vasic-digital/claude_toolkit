#!/usr/bin/env bash
# test_jev_setup_nokeys_r3.sh - review round 3, class E: jev-setup registrations carry base URLs only, never key VALUES.
# A pre-existing registration that bakes a (fabricated) key from an older version is flagged by --check and scrubbed by a re-run;
# after an install no key value appears anywhere under the sandbox HOME. UNCONFIRMED: whether any MCP client needs the key in the
# registration env (the shipped gate/MCP resolve key values by variable name themselves). EVIDENCE CLASS: GATE-LOGIC (sandbox files).
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
export CMA_JEV_ALLOW_HTTP=1
SETUP="$SCRIPTS_DIR/jev-setup.sh"
KEYB="Kb_fabricated-0123456789abcdefghijklmnopqrstuv"
make_account acct1
mkdir -p "$HOME/.kimi-code-1" "$SHARED_DIR" "$HOME/.config/opencode"
printf 'default_model = "k1"\n' > "$HOME/.kimi-code-1/config.toml"
# stale registrations from an older version, baking the key value
jq -n --arg k "$KEYB" '{mcpServers:{jev:{command:"python3",args:["/x/jev_mcp.py"],env:{TYPESAFE_BASE_URL:"https://api.typesafe.ai",TYPESAFE_API_KEY:$k,JEV_BASE_URL:"https://api.typesafe.ai",JEV_API_KEY:$k}}}}' > "$HOME/.claude-acct1/.mcp.json"
cp "$HOME/.claude-acct1/.mcp.json" "$HOME/.kimi-code-1/mcp.json"
jq -n --arg k "$KEYB" '{mcp:{jev:{type:"local",command:["python3","/x/jev_mcp.py"],environment:{TYPESAFE_API_KEY:$k,JEV_API_KEY:$k}}}}' > "$HOME/.config/opencode/opencode.json"

it "E1. --check flags a registration that still bakes a key value (and never prints the value)"
OUT=$(bash "$SETUP" --check 2>&1); rc=$?
[ "$rc" -ne 0 ] && _pass "--check exits non-zero ($rc)" || _fail "--check passed with baked keys"
case "$OUT" in *BAKES*) _pass "--check names the baked registration" ;; *) _fail "no BAKES finding" "$OUT" ;; esac
case "$OUT" in *"$KEYB"*) _fail "--check printed the key value" ;; *) _pass "--check never prints the value" ;; esac

it "E2. an install (with the key present in the environment) replaces the entries: no key value anywhere under HOME"
JEV_API_KEY="$KEYB" TYPESAFE_API_KEY="$KEYB" bash "$SETUP" --quiet --yes; rc=$?
assert_eq 0 "$rc" "install exits 0"
# *.prejev.* are the mandated byte-for-byte backups of the PRE-change file (they legitimately hold the old baked value; the operator may delete them)
hits=$(grep -rlF "$KEYB" "$HOME" 2>/dev/null | grep -v "\.prejev\." | head -5)
[ -z "$hits" ] && _pass "key value absent from every live file under HOME (backups excluded)" || _fail "key value present in: $hits"
for f in "$HOME/.claude-acct1/.mcp.json" "$HOME/.kimi-code-1/mcp.json"; do
  assert_jq "$f" '.mcpServers.jev.env | has("TYPESAFE_API_KEY") or has("JEV_API_KEY")' false "no key fields in $(basename "$(dirname "$f")")/$(basename "$f")"
  assert_jq "$f" '.mcpServers.jev.env | has("JEV_BASE_URL")' true "base URL var kept in $(basename "$(dirname "$f")")"
done
assert_jq "$HOME/.config/opencode/opencode.json" '.mcp.jev.environment | has("TYPESAFE_API_KEY") or has("JEV_API_KEY")' false "opencode: no key fields"

it "E3. --check agrees afterwards, and a second run is byte-identical (idempotent)"
bash "$SETUP" --check >/dev/null 2>&1; assert_eq 0 "$?" "--check clean"
a=$(cat "$HOME/.claude-acct1/.mcp.json" "$HOME/.kimi-code-1/mcp.json" "$HOME/.config/opencode/opencode.json" | sha256sum)
JEV_API_KEY="$KEYB" bash "$SETUP" --quiet --yes
b=$(cat "$HOME/.claude-acct1/.mcp.json" "$HOME/.kimi-code-1/mcp.json" "$HOME/.config/opencode/opencode.json" | sha256sum)
assert_eq "$a" "$b" "registrations byte-identical after a re-run"
summary
