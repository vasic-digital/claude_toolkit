#!/usr/bin/env bash
# test_jev_gate_r3_table.sh - review round 3, class A: the ONE decision table of jev-gate.sh, ENUMERATED (not sampled) against the
# REAL gate. Inputs: mode x floor x answer source x answer x fail policy. Oracle is encoded here independently of the gate.
#   shadow : never blocks.
#   enforce: source local  -> deny answer blocks; allow answer gives the floor result (ask when floor=ask, else pass)
#            source hosted -> an ANSWER never blocks (logged shadow): floor ask -> ask, else pass
#            source none   -> floor ask -> ask; else fail policy closed -> deny, open -> pass
# Also: cascade-order independence and mutant N13 (fail-closed no-answer clamp removed) in a mktemp copy.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC tests; the curl stub is a test double. All key values are fabricated.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
GATE="$SCRIPTS_DIR/jev-gate.sh"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR" "$HOME/cwd"
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"; KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
KEYP="Kp_fabricated-0123456789abcdefghijklmnopqrstuv"
# curl stub: logs "url<TAB>auth-header<TAB>cacert<TAB>model". Scenario lines "<url-substring> <code|rc:N> [allow|ask|deny]".
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); url="" auth="" ca="" model="" w=0
for ((i=0;i<${#args[@]};i++)); do a="${args[$i]}"
  case "$a" in
    http*) url="$a" ;;
    -H) h="${args[$((i+1))]}"; case "$h" in @*) auth=$(cat "${h#@}" 2>/dev/null) ;; esac ;;
    --cacert) ca="${args[$((i+1))]}" ;;
    -d) model=$(printf '%s' "${args[$((i+1))]}" | jq -r .model 2>/dev/null) ;;
    -w) w=1 ;;
  esac
done
printf '%s\t%s\t%s\t%s\n' "$url" "$auth" "$ca" "$model" >> "$STUB_LOG"
code=200 choice=allow
while read -r sub c ch; do [ -n "$sub" ] && case "$url" in *"$sub"*) code="$c"; choice="${ch:-allow}"; break ;; esac; done < "$STUB_SCENARIO"
case "$code" in rc:*) exit "${code#rc:}" ;; esac
risky=0.1; [ "$choice" = deny ] && risky=0.95
if [ "$code" = 200 ]; then body="{\"answers\":{\"gate\":{\"type\":\"choice\",\"choice\":\"$choice\",\"confidence\":0.9},\"risky\":{\"type\":\"noul\",\"noul\":$risky}}}"
else body='{"error":{"message":"stub"}}'; fi
printf '%s' "$body"; [ "$w" = 1 ] && printf '\n%s' "$code"; exit 0
STUB
chmod +x "$HOME/bin/curl"
export STUB_LOG="$HOME/stub.log" STUB_SCENARIO="$HOME/scenario"
HOOK='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
HOOK_RM='{"tool_name":"Bash","tool_input":{"command":"rm -rf /"}}'
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"
reset() { : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json" "$JEV_STATE_DIR/calibration-samples.jsonl"; }
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
gate() { # <gate-script> <hook-json> [env...] -> OUT RC
  local g="$1" hook="$2"; shift 2
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$g" 2>/dev/null); RC=$?
}
outcome() { if [ "$RC" = 2 ]; then echo deny; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"ask"'; then echo ask; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"allow"'; then echo allow; else echo pass; fi; }
oracle() { # mode floor src ans pol
  local mode="$1" floor="$2" src="$3" ans="$4" pol="$5"
  [ "$mode" = enforce ] || { echo pass; return; }
  case "$src" in
    local)  if [ "$ans" = deny ]; then echo deny; elif [ "$floor" = ask ]; then echo ask; else echo allow; fi ;;
    hosted) if [ "$floor" = ask ]; then echo ask; else echo pass; fi ;;
    none)   if [ "$floor" = ask ]; then echo ask; elif [ "$pol" = closed ]; then echo deny; else echo pass; fi ;;
  esac
}
run_cell() { # gate mode floor src ans pol -> prints outcome
  local g="$1" mode="$2" floor="$3" src="$4" ans="$5" pol="$6" hook="$HOOK" base
  [ "$floor" = ask ] && hook="$HOOK_RM"
  cache '{"version":1,"endpoints":[]}'; reset
  case "$src" in
    local)  base="http://127.0.0.1:9"; echo "127.0.0.1 200 $ans" > "$STUB_SCENARIO" ;;
    hosted) base="https://api.typesafe.ai"; echo "typesafe 200 $ans" > "$STUB_SCENARIO" ;;
    none)   base="http://127.0.0.1:9"; echo "127.0.0.1 rc:7" > "$STUB_SCENARIO" ;;
  esac
  gate "$g" "$hook" JEV_BASE_URL="$base" JEV_API_KEY="$KEYO" JEV_MODE="$mode" JEV_GATE_FAIL="$pol"
  outcome
}
table() { # gate label -> number of mismatches (prints each)
  local g="$1" bad=0 n=0 mode floor src ans pol got want
  for mode in shadow enforce; do for floor in none ask; do for pol in open closed; do
    for src in local hosted none; do
      for ans in allow deny; do
        [ "$src" = none ] && [ "$ans" = deny ] && continue
        got=$(run_cell "$g" "$mode" "$floor" "$src" "$ans" "$pol"); want=$(oracle "$mode" "$floor" "$src" "$ans" "$pol"); n=$((n+1))
        if [ "$got" != "$want" ]; then bad=$((bad+1)); echo "    MISMATCH mode=$mode floor=$floor src=$src ans=$ans pol=$pol want=$want got=$got" >&2; fi
      done
    done
  done; done; done
  TABLE_N=$n; return $bad
}
it "A1. decision table: every cell of mode x floor x source x answer x policy against the REAL gate"
table "$GATE"; bad=$?
assert_eq 0 "$bad" "mismatching cells (of $TABLE_N enumerated)"
assert_eq 40 "$TABLE_N" "cells enumerated (8 mode,floor,policy combos x 5 source,answer pairs)"

it "A2. cascade order does not change the result: the same answerer yields the same outcome wherever it sits in the chain"
mk() { printf '{"version":1,"endpoints":[%s]}' "$1"; }
LOC='{"provider_id":"loc","base_url":"http://127.0.0.1:9","model":"m","key_var":"","ca_file":"","priority":9}'
HOS='{"provider_id":"hos","base_url":"https://api.typesafe.ai","model":"m","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":5}'
# order 1: hosted primary DOWN, local cache answers deny ; order 2: local primary DOWN-then-answer is not possible, so use local first answering deny with hosted behind it
cache "$(mk "$LOC")"; reset; printf 'typesafe rc:7\n127.0.0.1 200 deny\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="https://api.typesafe.ai" JEV_API_KEY="$KEYO" JEV_MODE=enforce
o1=$(outcome)
cache "$(mk "$HOS")"; reset; printf '127.0.0.1 200 deny\ntypesafe 200 allow\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_MODE=enforce
o2=$(outcome)
assert_eq deny "$o1" "local deny answer behind a dead hosted primary blocks"
assert_eq deny "$o2" "local deny answer in front of a hosted hop blocks"
cache "$(mk "$LOC")"; reset; printf 'typesafe 200 deny\n127.0.0.1 rc:7\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="https://api.typesafe.ai" JEV_API_KEY="$KEYO" JEV_MODE=enforce
o3=$(outcome)
cache "$(mk "$HOS")"; reset; printf '127.0.0.1 rc:7\ntypesafe 200 deny\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_MODE=enforce JEV_API_KEY="$KEYO" CMA_JEV_TRUSTED_ORIGINS="https://api.typesafe.ai=TYPESAFE_API_KEY" TYPESAFE_API_KEY="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
o4=$(outcome)
assert_eq pass "$o3" "hosted deny answer (primary) never blocks"
assert_eq pass "$o4" "hosted deny answer (fallback) never blocks"

it "A3. mutant N13: removing the fail-closed no-answer row is killed by the table (mktemp copy)"
MD=$(mktemp -d); cp "$GATE" "$MD/jev-gate.sh"
python3 - "$MD/jev-gate.sh" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='elif [ "$pol" = closed ]; then _log_ans=deny; _final=deny'
assert old in s, "anchor"
open(p,'w').write(s.replace(old,'elif false; then _log_ans=deny; _final=deny'))
PY
table "$MD/jev-gate.sh" 2>/dev/null; mb=$?
if [ "$mb" -gt 0 ]; then _pass "N13 killed ($mb cells differ)"; else _fail "N13 survived"; fi
python3 - "$MD/jev-gate.sh" "$GATE" <<'PY'
import sys
p,orig=sys.argv[1],sys.argv[2]; s=open(orig).read()
old='[ "$_floor" = ask ]; then _log_ans=ask; _final=ask\n            else _log_ans="$ans"; _final=pass; _log_mode=shadow; fi'
assert old in s, "anchor2"
open(p,'w').write(s.replace(old,'[ "$_floor" = ask ]; then _log_ans=ask; _final=ask\n            else _log_ans="$ans"; _final="$ans"; _log_mode=shadow; fi'))
PY
table "$MD/jev-gate.sh" 2>/dev/null; mb=$?
if [ "$mb" -gt 0 ]; then _pass "hosted-answer-blocks mutant killed ($mb cells differ)"; else _fail "hosted-answer-blocks mutant survived"; fi
find "$MD" -mindepth 1 -delete; rmdir "$MD"
summary
