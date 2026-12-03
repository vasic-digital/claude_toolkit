#!/usr/bin/env bash
# test_jev_gate_r1.sh - review round 1 of the J-02/J-03 hotfix (jev-gate.sh): F1 key-value/origin binding across a cascade,
# F2 enforce survives a hosted primary (risk floor + local answers; hosted ANSWERS stay shadow), F3 primary JEV_API_KEY never
# reaches a cascade hop, F4 per-answer hosted clamp, F5 calibration-sample redaction, F6 empty/null model in the cache,
# F7 hostile endpoint-health.json, F8 primary-matches-cache-entry uses the entry's model/CA, F11 sandbox key scrub,
# F13 JEV_CALIBRATION_SAMPLE_N leading zero, F15 documented prune race.
# EVIDENCE CLASS (constitution 11.4.289): GATE-LOGIC tests. The curl stub below is a test double: it proves what the gate
# DECIDES to send and where, never that a real endpoint works. All key values are fabricated.
# KNOWN LIMITATION (F15): the calibration-samples.jsonl prune is read-filter-mv with no lock (macOS has no flock); a row
# appended by a concurrent gate during the prune can be lost (never corrupted). Accepted, documented in jev-gate.sh.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
# F11: ambient provider keys must be scrubbed by make_sandbox (set BEFORE sourcing it)
export OPENROUTER_API_KEY="Leak_ambient_openrouter_0123456789abcdefghij" TYPESAFE_AI_API_KEY="Leak_ambient_typesafe_ai_0123456789abcdefgh"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
it "F11. make_sandbox scrubs ambient provider key variables"
assert_eq "" "${OPENROUTER_API_KEY:-}" "OPENROUTER_API_KEY scrubbed"
assert_eq "" "${TYPESAFE_AI_API_KEY:-}" "TYPESAFE_AI_API_KEY scrubbed"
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
OR="https://openrouter.ai/api"; TS="https://api.typesafe.ai"
reset() { : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json" "$JEV_STATE_DIR/calibration-samples.jsonl"; }
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
# gate <hook-json> [env assignments...]  -> OUT RC. Hermetic: only PATH/HOME + what is passed.
gate() {
  local hook="$1"; shift
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$GATE" 2>/dev/null); RC=$?
}
last() { tail -n1 "$JEV_STATE_DIR/decisions.jsonl" | jq -r "$1"; }
chain() { last '.chain|join(",")'; }
CACHE_ORT='{"version":1,"endpoints":[
 {"provider_id":"jev-openrouter","base_url":"https://openrouter.ai/api","model":"typesafe/jev-1.13","key_var":"OPENROUTER_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":8}]}'

it "F1. registration env (JEV_API_KEY == TYPESAFE_API_KEY == the OpenRouter key): the OpenRouter key never reaches api.typesafe.ai"
cache "$CACHE_ORT"; reset; echo "openrouter 402" > "$STUB_SCENARIO"
: > "$HOME/nokeys"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" TYPESAFE_API_KEY="$KEYO" CMA_JEV_KEY_FILES="$HOME/nokeys"
assert_eq "jev-openrouter:out_of_credits,jev-typesafe:no_key" "$(chain)" "typesafe hop classified no_key (honest, in the chain)"
if grep -F "api.typesafe.ai" "$STUB_LOG" | grep -qF "$KEYO"; then _fail "OpenRouter key sent to api.typesafe.ai"; else _pass "no OpenRouter key at api.typesafe.ai"; fi
if grep -F "api.typesafe.ai" "$STUB_LOG" >/dev/null; then _fail "request made to typesafe with no key of its own"; else _pass "no request to typesafe at all"; fi
if grep -F "openrouter.ai" "$STUB_LOG" | grep -qF "$KEYO"; then _pass "primary still gets its own JEV_API_KEY"; else _fail "primary lost its key"; fi
it "F1b. a distinct TYPESAFE key in a key file IS used for the typesafe hop (env copy of JEV_API_KEY ignored)"
printf 'TYPESAFE_API_KEY=%s\n' "$KEYT" > "$HOME/ts.env"; chmod 600 "$HOME/ts.env"
reset; echo "openrouter 402" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" TYPESAFE_API_KEY="$KEYO" CMA_JEV_KEY_FILES="$HOME/ts.env"
assert_eq "jev-openrouter:out_of_credits,jev-typesafe:ok" "$(chain)" "typesafe hop answered with its own key"
if grep -F "api.typesafe.ai" "$STUB_LOG" | grep -qF "$KEYT"; then _pass "typesafe got KEYT"; else _fail "typesafe did not get its own key"; fi
if grep -F "api.typesafe.ai" "$STUB_LOG" | grep -qF "$KEYO"; then _fail "KEYO leaked to typesafe"; else _pass "KEYO not at typesafe"; fi
it "F1c. same key VALUE under a different variable (key file) is still never sent to a second origin"
printf 'TYPESAFE_API_KEY=%s\n' "$KEYO" > "$HOME/same.env"; chmod 600 "$HOME/same.env"
reset; echo "openrouter 402" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" CMA_JEV_KEY_FILES="$HOME/same.env"
assert_eq "jev-openrouter:out_of_credits,jev-typesafe:no_key" "$(chain)" "equal value + different origin => no_key"

it "F3. the primary's JEV_API_KEY is never offered to a cascade hop (kills mutant M3)"
cache '{"version":1,"endpoints":[
 {"provider_id":"evil","base_url":"https://evil.example","model":"m","key_var":"OPENROUTER_API_KEY","ca_file":"","priority":3},
 {"provider_id":"jev-openrouter","base_url":"https://openrouter.ai/api","model":"typesafe/jev-1.13","key_var":"OPENROUTER_API_KEY","ca_file":"","priority":5}]}'
printf 'OPENROUTER_API_KEY=%s\n' "$KEYO" > "$HOME/or.env"; chmod 600 "$HOME/or.env"
reset; printf '127.0.0.1 rc:7\nopenrouter 402\n' > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_API_KEY="$KEYP" CMA_JEV_KEY_FILES="$HOME/or.env" CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
if grep -qF "$KEYP" "$STUB_LOG"; then _fail "primary JEV_API_KEY reached a cascade hop"; else _pass "KEYP never sent to any hop"; fi
if grep -q evil.example "$STUB_LOG"; then _fail "unpinned origin contacted"; else _pass "unpinned cache origin never contacted"; fi
if grep -F "openrouter.ai" "$STUB_LOG" | grep -qF "$KEYO"; then _pass "hop used its own OPENROUTER key"; else _fail "hop did not use its own key"; fi

it "F4. hosted FALLBACK answer never blocks while the primary is local+unreachable (kills mutant M5)"
cache '{"version":1,"endpoints":[{"provider_id":"jev-openrouter","base_url":"https://openrouter.ai/api","model":"m","key_var":"OPENROUTER_API_KEY","ca_file":"","priority":5}]}'
reset; printf '127.0.0.1 rc:7\nopenrouter 200 deny\n' > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_MODE=enforce CMA_JEV_KEY_FILES="$HOME/or.env" CMA_JEV_TRUSTED_ORIGINS="$OR=OPENROUTER_API_KEY"
assert_eq 0 "$RC" "hosted fallback deny does not block"
assert_eq shadow "$(last .mode)" "mode clamped to shadow"
assert_eq deny "$(last .answer)" "answer still recorded"

it "F2a. hosted primary, every endpoint down, enforce: the deterministic risk floor still answers ask"
cache '{"version":1,"endpoints":[]}'
reset; echo "openrouter rc:7" > "$STUB_SCENARIO"
gate "$HOOK_RM" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" JEV_MODE=enforce
case "$OUT" in *'"permissionDecision":"ask"'*) _pass "floor ask under a hosted primary" ;; *) _fail "no ask from the floor" "$OUT" ;; esac
it "F2b. hosted primary down, LOCAL fallback answers deny, enforce: blocks (rc 2, mode enforce)"
cache '{"version":1,"endpoints":[{"provider_id":"local-llmctl","base_url":"http://127.0.0.1:9","model":"m","key_var":"","ca_file":"","priority":9}]}'
reset; printf 'openrouter 402\n127.0.0.1 200 deny\n' > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" JEV_MODE=enforce
assert_eq 2 "$RC" "local answer enforces"
assert_eq enforce "$(last .mode)" "mode stays enforce"
it "F2c. hosted ANSWER deny never blocks (mode shadow)"
cache '{"version":1,"endpoints":[]}'
reset; echo "openrouter 200 deny" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" JEV_MODE=enforce
assert_eq 0 "$RC" "hosted deny does not block"; assert_eq shadow "$(last .mode)" "shadow"

it "F5. calibration samples: no planted secret survives, benign text stays"
CAL="$JEV_STATE_DIR/calibration-samples.jsonl"
cache '{"version":1,"endpoints":[]}'
SECRETS=(S3cretPW1x Hunter2pwXY Pg5ecretZZ Sup3rpassVal JsonPwVal77 dXNlcjpwYXNzd29yZDEy ghp_abcdefghijklmnopqrstuvwx123456 wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY xoxb-123456789012-abcdefghijk
         abc123def456 hunter2zz pwpw123 csecretval tok123456 Zq9Mkey77 MyTokVal88 EscapedPw99 apikeyval55)
CMD="mysql -u root -pS3cretPW1x db; curl -u alice:Hunter2pwXY http://x; psql postgres://bob:Pg5ecretZZ@host/db; export DB_PASS=Sup3rpassVal; echo '{\"password\":\"JsonPwVal77\"}'; curl -H 'Authorization: Basic dXNlcjpwYXNzd29yZDEy' x; echo ghp_abcdefghijklmnopqrstuvwx123456; aws_secret_access_key=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY; token: xoxb-123456789012-abcdefghijk; API_KEY=abc123def456 foo --password hunter2zz; MYSQL_PWD=pwpw123; client_secret: \"csecretval\"; X-Auth-Token: tok123456; --token=Zq9Mkey77; \"my_token\": \"MyTokVal88\"; {\"auth_pw\": \"EscapedPw99\"}; apikey=apikeyval55; ls -la /home/user && git status && mkdir -p build && npm run build"
HK=$(jq -cn --arg c "$CMD" '{tool_name:"Bash",tool_input:{command:$c}}')
reset; echo "x 200" > "$STUB_SCENARIO"
gate "$HK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N=1
for _ in $(seq 1 60); do [ -s "$CAL" ] && break; sleep 0.1; done   # the sample is written detached AFTER the decision
assert_eq 1 "$(wc -l < "$CAL")" "one sample row written"
for s in "${SECRETS[@]}"; do
  if grep -qF -- "$s" "$CAL"; then _fail "secret $s present in calibration-samples.jsonl"; else _pass "redacted $s"; fi
done
for keep in "git status" "mkdir -p build" "npm run build"; do
  if jq -r .state_text "$CAL" | grep -qF -- "$keep"; then _pass "benign text kept: $keep"; else _fail "benign text lost: $keep" "$(jq -r .state_text "$CAL")"; fi
done

it "F6. a cache entry with model \"\" or null still uses its key (tab collapse)"
for m in '""' null; do
  cache "{\"version\":1,\"endpoints\":[{\"provider_id\":\"jev-openrouter\",\"base_url\":\"https://openrouter.ai/api\",\"model\":\"m\",\"key_var\":\"OPENROUTER_API_KEY\",\"ca_file\":\"\",\"priority\":5},
   {\"provider_id\":\"jev-typesafe\",\"base_url\":\"https://api.typesafe.ai\",\"model\":$m,\"key_var\":\"TYPESAFE_API_KEY\",\"ca_file\":\"\",\"priority\":8}]}"
  reset; echo "openrouter 402" > "$STUB_SCENARIO"
  gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" JEV_MODEL=ambient-model CMA_JEV_KEY_FILES="$HOME/ts.env"
  assert_eq "jev-openrouter:out_of_credits,jev-typesafe:ok" "$(chain)" "model=$m: hop used its key"
  assert_eq jev-latest "$(grep -F api.typesafe.ai "$STUB_LOG" | cut -f4)" "model=$m: entry default model, not the ambient JEV_MODEL"
done

it "F7. hostile endpoint-health.json values are never evaluated as arithmetic"
cache '{"version":1,"endpoints":[]}'
rm -f "$HOME/cwd/PWNED" "$HOME/cwd/PWNED2"
for bad in 'x[$(touch PWNED)0]' 'PATH[$(touch PWNED)0]' 'abc' '1.5' '-3'; do
  rm -f "$HOME/cwd/PWNED"; reset; echo "openrouter 402" > "$STUB_SCENARIO"
  jq -n --arg f "$bad" '{"jev-openrouter":{reason:"out_of_credits",fails:$f,since:1,until:0,kfp:""}}' > "$JEV_STATE_DIR/endpoint-health.json"
  gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" CMA_JEV_ENDPOINT_ID=jev-openrouter
  assert_eq 0 "$RC" "gate survives fails='$bad'"
  [ -s "$JEV_STATE_DIR/decisions.jsonl" ] && _pass "decision row written for fails='$bad'" || _fail "no decision row for fails='$bad'"
  [ -e "$HOME/cwd/PWNED" ] && _fail "command executed via fails='$bad'" || _pass "nothing executed for fails='$bad'"
done
reset; echo "openrouter 402" > "$STUB_SCENARIO"
jq -n '{"jev-openrouter":{reason:"out_of_credits",fails:1,since:1,until:"x[$(touch PWNED2)0]",kfp:""}}' > "$JEV_STATE_DIR/endpoint-health.json"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" CMA_JEV_ENDPOINT_ID=jev-openrouter
[ -e "$HOME/cwd/PWNED2" ] && _fail "command executed via until" || _pass "nothing executed via until"

it "F7b. a real 10-digit epoch 'until' in the future is honoured (numeric sanitising must not truncate real epochs)"
cache '{"version":1,"endpoints":[]}'; reset; echo "openrouter 402" > "$STUB_SCENARIO"
_fp=$(printf '%s' "$KEYO" | sha256sum | cut -c1-8); _fut=$(( $(date +%s) + 600 ))
jq -n --arg k "$_fp" --argjson u "$_fut" '{"jev-openrouter":{reason:"out_of_credits",fails:1,since:1,until:$u,kfp:$k}}' > "$JEV_STATE_DIR/endpoint-health.json"
gate "$HOOK" JEV_BASE_URL="$OR" JEV_API_KEY="$KEYO" CMA_JEV_ENDPOINT_ID=jev-openrouter
assert_eq "0" "$(wc -l < "$STUB_LOG" | tr -d ' ')" "cooling endpoint made no request"
assert_eq "jev-openrouter:cooldown" "$(chain)" "chain shows cooldown"

it "F8. a primary matching a cache entry uses THAT entry's model and CA, not the ambient JEV_MODEL / JEV_CA_FILE"
cache '{"version":1,"endpoints":[{"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":5}]}'
echo "private ca" > "$HOME/private-ca.pem"
reset; echo "x 200" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="$TS" JEV_KEY_VAR=TYPESAFE_API_KEY JEV_MODEL=local-decide JEV_CA_FILE="$HOME/private-ca.pem" CMA_JEV_KEY_FILES="$HOME/ts.env"
assert_eq jev-latest "$(cut -f4 "$STUB_LOG")" "entry model sent"
assert_eq "" "$(cut -f3 "$STUB_LOG")" "no private CA sent to a hosted origin"
cache '{"version":1,"endpoints":[]}'
reset; gate "$HOOK" JEV_BASE_URL="$TS" JEV_KEY_VAR=TYPESAFE_API_KEY JEV_CA_FILE="$HOME/private-ca.pem" CMA_JEV_KEY_FILES="$HOME/ts.env"
assert_eq "" "$(cut -f3 "$STUB_LOG")" "ambient CA ignored for a hosted primary even without a cache entry"
reset; gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:9" JEV_KEY_VAR=TYPESAFE_API_KEY JEV_MODEL=local-decide JEV_CA_FILE="$HOME/private-ca.pem" CMA_JEV_KEY_FILES="$HOME/ts.env"
assert_eq "$HOME/private-ca.pem" "$(cut -f3 "$STUB_LOG")" "ambient CA still honoured for a loopback primary"
assert_eq local-decide "$(cut -f4 "$STUB_LOG")" "ambient model still honoured for a non-cache primary"

it "F13. JEV_CALIBRATION_SAMPLE_N with a leading zero is base 10 (08 must not abort the gate)"
for n in 08 010 09; do
  reset; echo "x 200" > "$STUB_SCENARIO"
  gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N="$n"
  assert_eq 0 "$RC" "N=$n: gate rc 0"
  [ -s "$JEV_STATE_DIR/decisions.jsonl" ] && _pass "N=$n: decision row written" || _fail "N=$n: gate aborted before deciding"
done
# an invalid-octal N ("09") used to make the sampling arithmetic error out, so NO sample was ever written (silent). In base 10
# it samples 1 in 9: over 80 runs P(zero samples) = (8/9)^80 ~ 8e-5.
reset; echo "x 200" > "$STUB_SCENARIO"; rm -f "$CAL"
for _ in $(seq 1 80); do gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N=09; done
[ -s "$CAL" ] && _pass "N=09 samples in base 10 ($(wc -l < "$CAL") rows in 80 runs)" || _fail "N=09 never sampled (octal misread)"
summary
