#!/usr/bin/env bash
# test_jev_docs_consistency.sh - the data-disclosure docs must say what the code does (J-09b, conductor audit note).
# Code facts are READ FROM THE CODE (truncation limits, hosted skeleton in gate, plugin and MCP); the docs are then grepped for the
# claims that contradict them (stale "no redaction" / "untruncated") and for the claims that must be present. Every grep is
# control-needled (11.4.273): a known-present phrase must hit, a fabricated phrase must not.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC (static doc/code consistency; proves nothing about runtime behaviour).
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"; ROOT="$(cd "$SCRIPTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
DOCS=("$ROOT/docs/jev/Jev_User_Guide.md" "$ROOT/docs/jev/Jev_FAQ.md" "$ROOT/CLAUDE.md" "$ROOT/AGENTS.md" "$ROOT/QWEN.md" "$ROOT/GEMINI.md")
hits() { grep -c -i -E -- "$1" "$2" 2>/dev/null; }   # count of matching lines

it "code facts (read from the code, not assumed)"
G_LIM="$(grep -oE '"\$\{#_state\}" -gt [0-9]+' "$SCRIPTS_DIR/jev-gate.sh" | grep -oE '[0-9]+$' | head -1)"
M_STATE="$(grep -oE 'args.get\("state", ""\)\)\[:[0-9]+\]' "$SCRIPTS_DIR/jev_mcp.py" | grep -oE '[0-9]+' | tail -1)"
M_TASK="$(grep -oE 'args.get\("task_description", ""\)\)\[:[0-9]+\]' "$SCRIPTS_DIR/jev_mcp.py" | grep -oE '[0-9]+' | tail -1)"
P_LIM="$(grep -oE '\.slice\(0, [0-9]+\)' "$SCRIPTS_DIR/opencode-jev-plugin.js" | grep -oE '[0-9]+\)' | tr -d ')' | sort -n | tail -1)"
assert_eq 12000 "$G_LIM" "gate truncation limit"
assert_eq 12000 "$M_STATE" "MCP jev_ask state limit"
assert_eq 4000 "$M_TASK" "MCP jev_recommend_tier task_description limit"
assert_eq 12000 "$P_LIM" "plugin input limit"
grep -q 'skeleton' "$SCRIPTS_DIR/jev-gate.sh" && grep -q 'skeletonOf' "$SCRIPTS_DIR/opencode-jev-plugin.js" && _pass "hosted skeleton exists in gate and plugin" || _fail "skeleton missing in code"
grep -q '_skeleton' "$SCRIPTS_DIR/jev_mcp.py" && _pass "MCP skeletonises for hosted endpoints (J-09b T2; the docs must say so)" || _fail "MCP lost its hosted skeleton"

it "control needles for the doc greps"
assert_eq 1 "$([ "$(hits 'allowlist skeleton' "${DOCS[0]}")" -ge 1 ] && echo 1 || echo 0)" "positive control: a known-present phrase is found in the guide"
assert_eq 0 "$(hits 'zz-fabricated-phrase-qq' "${DOCS[0]}")" "negative control: a fabricated phrase is not found"

it "no stale claim survives in any disclosure doc"
for d in "${DOCS[@]}"; do
  [ -f "$d" ] || { _fail "missing doc $d"; continue; }
  b="$(basename "$d")"
  assert_eq 0 "$(hits 'no redaction|without redaction|redaction is a pending|whether to add one is|pending operator decision' "$d")" "$b: no 'no redaction / pending decision' claim"
  assert_eq 0 "$(hits 'jev_ask`?,? untruncated|passes to `?jev_ask`?,? untruncated|untruncated, whenever|text the agent passes, untruncated' "$d")" "$b: no 'untruncated' claim"
  assert_eq 0 "$(tr '\n' ' ' < "$d" | grep -c -i -E 'not skeletonised|NOT skeletonised|Neither is skeletonised')" "$b: no 'MCP is not skeletonised' claim (J-09b T2)"
done

it "every disclosure doc states the real behaviour"
for d in "${DOCS[@]}"; do
  b="$(basename "$d")"
  for needle in "skeleton" "12000" "4000" "jev_recommend_tier"; do
    [ "$(hits "$needle" "$d")" -ge 1 ] && _pass "$b mentions $needle" || _fail "$b lacks $needle"
  done
done
it "J-09b review round 1 (F10): the changelog and the guide state the shipped resolution contract, not the superseded one"
CL="$ROOT/CHANGELOG.md"; GD="$ROOT/docs/jev/Jev_User_Guide.md"; KP="$ROOT/docs/jev/Jev_Key_Send_Paths.md"
assert_eq 1 "$([ "$(hits 'J-09b: one shared resolution contract' "$CL")" -ge 1 ] && echo 1 || echo 0)" "CHANGELOG has the J-09b entry (control: positive)"
assert_eq 0 "$(hits 'zz-fabricated-phrase-qq' "$CL")" "CHANGELOG negative control"
assert_eq 0 "$(hits 'operator .JEV_KEY_VAR. without a launcher id still wins' "$CL")" "CHANGELOG: no 'operator JEV_KEY_VAR still wins' claim (matched entry key_var wins)"
assert_eq 0 "$(hits 'payload is unchanged \(redaction is still a pending' "$CL")" "CHANGELOG: no 'payload unchanged / redaction pending' claim"
assert_eq 0 "$(hits 'the env var named by .JEV_KEY_VAR. > the keys' "$GD")" "Guide: the precedence line no longer ranks JEV_KEY_VAR above the matched entry"
assert_eq 1 "$([ "$(hits "matching cache entry's .key_var." "$GD")" -ge 1 ] && echo 1 || echo 0)" "Guide: the precedence line names the matching entry's key_var"
assert_eq 1 "$([ "$(hits 'only for an unmatched primary' "$GD")" -ge 1 ] && echo 1 || echo 0)" "Guide: JEV_KEY_VAR is documented as unmatched-primary only"
assert_eq 1 "$([ "$(hits 'JEV_API_KEY. override' "$KP")" -ge 2 ] && echo 1 || echo 0)" "Key_Send_Paths: the JEV_API_KEY override is stated for the gate and the plugin rows too"
summary
