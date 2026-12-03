#!/usr/bin/env bash
# test_jev_gate_failover.sh - J-02/J-03: HTTP outcome classification, ranked-endpoint cascade, per-endpoint cooldown +
# auto-recovery, calibration sampling, and jev_mcp.py cascade.
# EVIDENCE CLASS (constitution 11.4.289): sections 1-8 are GATE-LOGIC tests (curl stub / fixtures/jev_failover_server.py are
# test doubles; they prove the gate DECIDES correctly, never that a real endpoint works). Section 9 is the LIVE test against
# the real api.typesafe.ai (SKIPPED with reason when TYPESAFE_API_KEY is absent).
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
REAL_HOME="$HOME"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
GATE="$SCRIPTS_DIR/jev-gate.sh"; MCP="$SCRIPTS_DIR/jev_mcp.py"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR"
KEYA="Ka_fabricated-0123456789abcdefghijklmnopqrstuv"; KEYB="Kb_fabricated-0123456789abcdefghijklmnopqrstuv"
printf 'OPENROUTER_API_KEY=%s\nTYPESAFE_API_KEY=%s\n' "$KEYA" "$KEYB" > "$HOME/keys.env"; chmod 600 "$HOME/keys.env"
# curl stub (gate-logic double): scenario file lines "<url-substring> <code|rc:N>"; logs "url" and the full arg list.
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="" w=0; for a in "$@"; do case "$a" in http*) url="$a" ;; -w) w=1 ;; esac; done
printf '%s\n' "$url" >> "$STUB_LOG"; printf '%s\n' "$*" >> "$STUB_ARGS"
code=200
while read -r sub c; do [ -n "$sub" ] && case "$url" in *"$sub"*) code="$c"; break ;; esac; done < "$STUB_SCENARIO"
case "$code" in rc:*) exit "${code#rc:}" ;; esac
if [ "$code" = 200 ]; then body='{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'
else body='{"error":{"message":"stub"}}'; fi
printf '%s' "$body"; [ "$w" = 1 ] && printf '\n%s' "$code"; exit 0
STUB
chmod +x "$HOME/bin/curl"
export STUB_LOG="$HOME/stub.log" STUB_ARGS="$HOME/stub.args" STUB_SCENARIO="$HOME/scenario"
cat > "$HOME/prov/jev-endpoints.json" <<'J'
{"version":1,"endpoints":[
 {"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-openrouter","base_url":"https://openrouter.ai/api","model":"typesafe/jev-1.13","key_var":"OPENROUTER_API_KEY","ca_file":"","priority":8}]}
J
HOOK='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
run() { # run <primary_base> <primary_keyvar> [env...]
  local base="$1" kv="$2"; shift 2
  OUT=$(printf '%s' "$HOOK" | env PATH="$HOME/bin:$PATH" CMA_JEV_KEY_FILES="$HOME/keys.env" CMA_KEYS_FILE=/nonexistent JEV_BASE_URL="$base" JEV_KEY_VAR="$kv" \
    JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$GATE" 2>/dev/null); RC=$?
}
last() { tail -n1 "$JEV_STATE_DIR/decisions.jsonl" | jq -r "$1"; }
reset() { : > "$STUB_LOG"; : > "$STUB_ARGS"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json"; }
OR="https://openrouter.ai/api"; TS="https://api.typesafe.ai"

it "1. HTTP classification (single endpoint, no cache fallback available)"
mv "$HOME/prov/jev-endpoints.json" "$HOME/prov/cache.bak"
for pair in "402 out_of_credits" "429 rate_limited" "500 server_error" "503 server_error" "401 auth_rejected" "403 auth_rejected" "404 endpoint_error" "rc:28 timeout" "rc:7 unreachable" "rc:60 tls_untrusted"; do
  set -- $pair; reset; echo "openrouter $1" > "$STUB_SCENARIO"
  run "$OR" OPENROUTER_API_KEY; assert_eq "$2" "$(last '.fallback')" "code $1 -> $2"
done
reset; echo "x 200" > "$STUB_SCENARIO"; run "$OR" OPENROUTER_API_KEY; assert_eq null "$(last '.fallback')" "200 -> no fallback"
mv "$HOME/prov/cache.bak" "$HOME/prov/jev-endpoints.json"

it "2. cascade: primary 402 -> next ranked endpoint answers; chain + endpoint id logged"
reset; echo "openrouter 402" > "$STUB_SCENARIO"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
assert_eq 0 "$RC" "exit 0"
assert_eq jev-typesafe "$(last '.endpoint')" "answering endpoint id logged"
assert_eq null "$(last '.fallback')" "final outcome is an answer"
assert_eq "jev-openrouter:out_of_credits,jev-typesafe:ok" "$(last '.chain|join(",")')" "chain recorded"
assert_eq 2 "$(wc -l < "$STUB_LOG")" "exactly two requests made"
it "2b. keys never on a command line"
if grep -q -e "$KEYA" -e "$KEYB" "$STUB_ARGS"; then _fail "key leaked in curl args"; else _pass "no key in curl args"; fi

it "3. cooldown state: 0600, no secrets, second run skips the dead endpoint without a request"
H="$JEV_STATE_DIR/endpoint-health.json"
assert_eq 600 "$(stat -c %a "$H")" "health file mode"
if grep -q -e "$KEYA" -e "$KEYB" "$H"; then _fail "secret in health file"; else _pass "no secrets in health file"; fi
assert_eq out_of_credits "$(jq -r '."jev-openrouter".reason' "$H")" "reason stored"
: > "$STUB_LOG"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
if grep -q openrouter "$STUB_LOG"; then _fail "cooling endpoint was called"; else _pass "cooling endpoint skipped"; fi
assert_eq jev-typesafe "$(last '.endpoint')" "still answered by next"
assert_eq "jev-openrouter:cooldown,jev-typesafe:ok" "$(last '.chain|join(",")')" "cooldown skip recorded"

it "4. auto-recovery after cooldown expiry; success clears the entry; repeated 402 grows the cooldown"
jq '."jev-openrouter".until = 1' "$H" > "$H.t" && mv "$H.t" "$H"
echo "x 200" > "$STUB_SCENARIO"; : > "$STUB_LOG"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
assert_eq jev-openrouter "$(last '.endpoint')" "primary retried after expiry and used"
assert_eq null "$(jq -r '."jev-openrouter" // null' "$H")" "entry cleared on success"
echo "openrouter 402" > "$STUB_SCENARIO"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
d1=$(jq '."jev-openrouter" | .until - .since' "$H")
jq '."jev-openrouter".until = 1' "$H" > "$H.t" && mv "$H.t" "$H"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
d2=$(jq '."jev-openrouter" | .until - .since' "$H")
[ "$d2" -gt "$d1" ] && _pass "cooldown grows ($d1 -> $d2)" || _fail "cooldown did not grow" "$d1 $d2"
assert_eq 300 "$d1" "first out_of_credits cooldown is 5 minutes"

it "4b. a cooldown is bound to the key it was earned with: a rotated key retries immediately"
reset; echo "openrouter 402" > "$STUB_SCENARIO"
run "$OR" OPENROUTER_API_KEY JEV_CASCADE=off CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
assert_eq out_of_credits "$(last '.fallback')" "first call classified"
: > "$STUB_LOG"
run "$OR" OPENROUTER_API_KEY JEV_CASCADE=off CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
assert_eq 0 "$(wc -l < "$STUB_LOG")" "same key: no request while cooling"
assert_eq out_of_credits "$(last '.fallback')" "cooling endpoint still reports its classified reason"
run "$OR" OPENROUTER_API_KEY JEV_CASCADE=off OPENROUTER_API_KEY="Kc_rotated-0123456789abcdefghijklmnopqrstuvwx" CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
assert_eq 1 "$(wc -l < "$STUB_LOG")" "rotated key: request made despite cooldown"

it "5. origin pinning still gates every key release on a cascade hop"
reset; echo "openrouter 402" > "$STUB_SCENARIO"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY" CMA_JEV_PINS_FILE=/dev/null
jq '.endpoints[0].base_url="https://evil.example.com"' "$HOME/prov/jev-endpoints.json" > "$HOME/prov/e.json"
cp "$HOME/prov/jev-endpoints.json" "$HOME/prov/orig.json"; mv "$HOME/prov/e.json" "$HOME/prov/jev-endpoints.json"
reset; run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
if grep -q evil.example.com "$STUB_LOG"; then _fail "key sent to unpinned cache origin"; else _pass "unpinned cache endpoint never contacted"; fi
case "$(last '.chain|join(",")')" in *jev-typesafe:key_unpinned*) _pass "key_unpinned in chain" ;; *) _fail "chain" "$(last '.chain|join(",")')" ;; esac
mv "$HOME/prov/orig.json" "$HOME/prov/jev-endpoints.json"

it "6. hosted fallback never enforces (clamp holds after cascade)"
reset; echo "openrouter 402" > "$STUB_SCENARIO"
sed -i 's/"choice":"allow","confidence":0.9/"choice":"deny","confidence":0.99/; s/"noul":0.1/"noul":0.95/' "$HOME/bin/curl"
run "$OR" OPENROUTER_API_KEY CMA_JEV_ENDPOINT_ID=jev-openrouter CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY" JEV_MODE=enforce
assert_eq 0 "$RC" "hosted deny does not block"
assert_eq shadow "$(last '.mode')" "mode clamped to shadow"
assert_eq deny "$(last '.answer')" "answer still recorded"
sed -i 's/"choice":"deny","confidence":0.99/"choice":"allow","confidence":0.9/; s/"noul":0.95/"noul":0.1/' "$HOME/bin/curl"

await_file() { local i; for i in $(seq 1 60); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }  # the sample is written detached AFTER the decision
it "7. calibration sampling (J-03): redacted, truncated, 0600, opt-out, retention"
C="$JEV_STATE_DIR/calibration-samples.jsonl"; rm -f "$C"; reset; echo "x 200" > "$STUB_SCENARIO"
BIG=$(printf "xy %.0s" $(seq 1 1500))
HOOKS=$(jq -cn --arg c "curl -H 'Authorization: Bearer abcdef0123456789abcdef' --password=hunter2 api_key=sk-ABCDEFGHIJKLMNOPQRSTUV1234 $BIG" '{tool_name:"Bash",tool_input:{command:$c}}')
printf '%s' "$HOOKS" | env PATH="$HOME/bin:$PATH" CMA_JEV_KEY_FILES="$HOME/keys.env" JEV_BASE_URL="$OR" JEV_KEY_VAR=OPENROUTER_API_KEY CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY" JEV_CALIBRATION_SAMPLE_N=1 bash "$GATE" >/dev/null 2>&1
await_file "$C"
assert_eq 1 "$(wc -l < "$C")" "one sample row"
assert_eq 600 "$(stat -c %a "$C")" "mode 0600"
assert_eq true "$(jq -r '(.state_text|length) <= 2100' "$C")" "state_text truncated"
for s in abcdef0123456789abcdef hunter2 sk-ABCDEFGHIJKLMNOPQRSTUV1234; do
  if grep -q "$s" "$C"; then _fail "secret $s present in samples"; else _pass "redacted $s"; fi
done
for f in question criteria state_text answer confidence endpoint ts; do assert_eq true "$(jq -r "has(\"$f\")" "$C")" "field $f"; done
if grep -q state_text "$JEV_STATE_DIR/decisions.jsonl"; then _fail "decisions.jsonl must stay hashed-only"; else _pass "decisions.jsonl hashed-only"; fi
rm -f "$C"; printf '%s' "$HOOK" | env PATH="$HOME/bin:$PATH" CMA_JEV_KEY_FILES="$HOME/keys.env" JEV_BASE_URL="$OR" JEV_KEY_VAR=OPENROUTER_API_KEY CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY" JEV_CALIBRATION_SAMPLE_N=0 bash "$GATE" >/dev/null 2>&1; sleep 0.5
[ -e "$C" ] && _fail "N=0 must write nothing" || _pass "N=0 off"
printf '{"ts":1000,"question":"old"}\n' > "$C"
printf '%s' "$HOOK" | env PATH="$HOME/bin:$PATH" CMA_JEV_KEY_FILES="$HOME/keys.env" JEV_BASE_URL="$OR" JEV_KEY_VAR=OPENROUTER_API_KEY CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY" JEV_CALIBRATION_SAMPLE_N=1 bash "$GATE" >/dev/null 2>&1
for _ in $(seq 1 60); do grep -q '"old"' "$C" 2>/dev/null || break; sleep 0.1; done
if grep -q '"old"' "$C"; then _fail "7-day retention did not prune"; else _pass "old rows pruned"; fi

it "8. jev_mcp.py cascade (gate-logic fixture server over loopback http)"
A_PORT="$HOME/a.port"; B_PORT="$HOME/b.port"; export JEV_FO_LOG="$HOME/fo.log"; : > "$JEV_FO_LOG"
JEV_FO_CODE=402 JEV_FO_TAG=A python3 "$TESTS_DIR/fixtures/jev_failover_server.py" "$A_PORT" & PA=$!
JEV_FO_CODE=200 JEV_FO_TAG=B python3 "$TESTS_DIR/fixtures/jev_failover_server.py" "$B_PORT" & PB=$!
trap 'kill "$PA" "$PB" 2>/dev/null; cleanup_sandbox' EXIT
for _ in $(seq 1 50); do [ -s "$A_PORT" ] && [ -s "$B_PORT" ] && break; sleep 0.1; done
PA_N=$(cat "$A_PORT"); PB_N=$(cat "$B_PORT")
cat > "$HOME/prov/jev-endpoints.json" <<J
{"version":1,"endpoints":[
 {"provider_id":"fo-a","base_url":"http://127.0.0.1:$PA_N","model":"m","key_var":"","ca_file":"","priority":5},
 {"provider_id":"fo-b","base_url":"http://127.0.0.1:$PB_N","model":"m","key_var":"","ca_file":"","priority":8}]}
J
rm -f "$H"
mcp_ask() { python3 - "$MCP" <<'PY'
import json, os, subprocess, sys
m=[{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}},{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"jev_ask","arguments":{"state":"ls","question":"ok?","options":["allow","deny"]}}}]
p=subprocess.run(["python3",sys.argv[1]],input=("\n".join(json.dumps(x) for x in m)+"\n").encode(),capture_output=True,timeout=30)
for l in p.stdout.decode().splitlines():
    d=json.loads(l)
    if d.get("id")==3: print(d["result"]["content"][0]["text"]); print("ERR=%s"%d["result"].get("isError",False))
PY
}
OUT=$(JEV_BASE_URL="http://127.0.0.1:$PA_N" JEV_MCP_TIMEOUT=3 mcp_ask)
case "$OUT" in *'"answer": "allow"'*|*'"answer":"allow"'*) _pass "mcp answered via fallback endpoint" ;; *) _fail "mcp no answer" "$OUT" ;; esac
case "$OUT" in *fo-b*) _pass "mcp reports endpoint id fo-b" ;; *) _fail "mcp endpoint id" "$OUT" ;; esac
assert_eq out_of_credits "$(jq -r '."fo-a".reason' "$H")" "mcp wrote cooldown for fo-a"
: > "$JEV_FO_LOG"; JEV_BASE_URL="http://127.0.0.1:$PA_N" JEV_MCP_TIMEOUT=3 mcp_ask >/dev/null
if grep -q '^A ' "$JEV_FO_LOG"; then _fail "mcp called cooling endpoint"; else _pass "mcp skips cooling endpoint"; fi

it "9. LIVE (11.4.289): real api.typesafe.ai, ONE minimal request via the gate"
if [ -z "$(bash -c 'source "$1" >/dev/null 2>&1; printf %s "${TYPESAFE_API_KEY:-}"' _ "$REAL_HOME/api_keys.sh" 2>/dev/null)" ]; then
  _skip "LIVE test skipped: TYPESAFE_API_KEY absent in ~/api_keys.sh"
else
  reset; rm -f "$H"
  printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | env CMA_KEYS_FILE="$REAL_HOME/api_keys.sh" CMA_PROVIDERS_DIR="$HOME/nocache" JEV_BASE_URL="$TS" JEV_KEY_VAR=TYPESAFE_API_KEY JEV_GATE_TIMEOUT=8 JEV_CALIBRATION_SAMPLE_N=0 bash "$GATE" >/dev/null 2>&1
  assert_eq null "$(last '.fallback')" "live: no fallback (real answer)"
  case "$(last '.answer')" in allow|ask|deny) _pass "live: real choice answer $(last '.answer')" ;; *) _fail "live answer" ;; esac
  rid="$(last '.request_id // empty')"
  case "$rid" in req_*) _pass "live: request id recorded ($rid)" ;; *) _fail "live: request id missing" "$rid" ;; esac
fi
summary
