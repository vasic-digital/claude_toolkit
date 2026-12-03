#!/usr/bin/env bash
# test_jev_r4.sh - review round 4 (NO-GO of round 3) findings, enumerated in BOTH jev-gate.sh and jev_mcp.py.
#   F-A  class "a primary attribute not taken from its matching cache entry": the primary takes key_var, model and CA from the
#        cache entry whose base_url equals JEV_BASE_URL (explicit JEV_KEY_VAR wins; no matching entry -> no guessed key_var,
#        only a shipped hosted pin for that exact origin may name one).
#   F-B  class "an answer that does not carry the question asked": a 2xx whose gate choice (MCP: every typed question's answer)
#        is not valid is endpoint_error -> cascade continues, no cooldown set, no cooldown cleared; the no-answer row applies.
#   m2   a no-decision passthrough under enforce is logged enforced:false.
#   m4   MCP honours JEV_CASCADE=off (kills reviewer mutant R8).
#   m5   the cooldown fails counter restarts when the reason or the key fingerprint changes.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC tests; the curl stub and the MCP transport fake are test doubles. All keys are fabricated.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
GATE="$SCRIPTS_DIR/jev-gate.sh"
MCP="$SCRIPTS_DIR/jev_mcp.py"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR" "$HOME/cwd" "$HOME/bodies"
: > "$HOME/nokeys"
KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
KEYL="Kl_fabricated-0123456789abcdefghijklmnopqrstuv"
CAF="$HOME/local-ca.pem"; : > "$CAF"
kfp() { printf '%s' "$1" | sha256sum | cut -c1-8; }

# curl stub: logs "url<TAB>auth<TAB>cacert<TAB>model". Scenario lines "<url-substring> <code|rc:N> [bodyfile]".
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
code=200 bodyf=""
while read -r sub c bf; do [ -n "$sub" ] && case "$url" in *"$sub"*) code="$c"; bodyf="$bf"; break ;; esac; done < "$STUB_SCENARIO"
case "$code" in rc:*) exit "${code#rc:}" ;; esac
if [ -n "$bodyf" ]; then body=$(cat "$bodyf")
elif [ "$code" = 200 ]; then body='{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'
else body='{"error":{"message":"stub"}}'; fi
printf '%s' "$body"; [ "$w" = 1 ] && printf '\n%s' "$code"; exit 0
STUB
chmod +x "$HOME/bin/curl"
export STUB_LOG="$HOME/stub.log" STUB_SCENARIO="$HOME/scenario"
HOOK='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
reset() { : > "$STUB_LOG"; : > "$STUB_SCENARIO"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json"; }
gate() { # <hook> [env...] -> OUT RC
  local hook="$1"; shift
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
        JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$GATE" 2>/dev/null); RC=$?
}
outcome() { if [ "$RC" = 2 ]; then echo deny; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"ask"'; then echo ask; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"allow"'; then echo allow; else echo pass; fi; }
lastlog() { tail -n1 "$JEV_STATE_DIR/decisions.jsonl" 2>/dev/null | jq -r "$1" 2>/dev/null; }

# typesafe first (priority 5), the local gateway second (priority 10): the primary (local) is cache[1]
CACHE_TL='{"version":1,"endpoints":[
 {"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"local-model","key_var":"LLMCTL_API_KEY","ca_file":"'"$CAF"'","priority":10}]}'
printf '%s' "$CACHE_TL" > "$HOME/prov/jev-endpoints.json"

# ---------------- F-A gate ----------------------------------------------------------------------------------------------
it "F-A gate: primary = cache[1] (local): the local hop gets LLMCTL_API_KEY, its own model and CA; the TypeSafe key never reaches loopback"
reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL" JEV_MODE=enforce
L=$(grep -F '127.0.0.1:8095' "$STUB_LOG" | head -n1)
assert_eq "Authorization: Bearer $KEYL" "$(cut -f2 <<<"$L")" "local hop bearer = LLMCTL_API_KEY value"
assert_eq "$CAF" "$(cut -f3 <<<"$L")" "local hop CA = the matching entry's ca_file"
assert_eq "local-model" "$(cut -f4 <<<"$L")" "local hop model = the matching entry's model"
assert_eq 0 "$(grep -F '127.0.0.1' "$STUB_LOG" | cut -f2 | grep -c "$KEYT")" "TypeSafe key never sent to the loopback origin"

it "F-A gate: the matching entry's key_var wins over an explicit JEV_KEY_VAR (J-09b contract)"
reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" JEV_KEY_VAR=OTHER_KEY OTHER_KEY="$KEYT" LLMCTL_API_KEY="$KEYL"
assert_eq "Authorization: Bearer $KEYL" "$(grep -F '127.0.0.1:8095' "$STUB_LOG" | head -n1 | cut -f2)" "matched entry key_var wins over JEV_KEY_VAR"

it "F-A gate: a loopback primary with NO matching entry gets no guessed key variable (TypeSafe key not sent; no request = no_key)"
reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:9443" JEV_CASCADE=off TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL"
assert_eq 0 "$(grep -c '127.0.0.1:9443' "$STUB_LOG")" "no request to the unmatched loopback primary"
assert_eq "no_key" "$(lastlog .fallback)" "classified no_key"

it "F-A gate: a hosted primary with no cache entry still gets the key variable its SHIPPED pin names (attested, not guessed)"
reset; printf '{"version":1,"endpoints":[]}' > "$HOME/prov/jev-endpoints.json"
gate "$HOOK" JEV_BASE_URL="https://api.typesafe.ai" TYPESAFE_API_KEY="$KEYT"
assert_eq "Authorization: Bearer $KEYT" "$(grep -F 'api.typesafe.ai' "$STUB_LOG" | head -n1 | cut -f2)" "pinned key variable used"
printf '%s' "$CACHE_TL" > "$HOME/prov/jev-endpoints.json"

# ---------------- F-B gate ----------------------------------------------------------------------------------------------
printf '<html>ok</html>' > "$HOME/bodies/html"
printf '{}' > "$HOME/bodies/empty"
printf '{"error":"boom"}' > "$HOME/bodies/err"
printf '{"answers":{"gate":{"value":"deny"}}}' > "$HOME/bodies/value"
printf '{"answers":{"gate":{"type":"choice","choice":"maybe","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}' > "$HOME/bodies/badchoice"
DENYB='{"answers":{"gate":{"type":"choice","choice":"deny","confidence":0.9},"risky":{"type":"noul","noul":0.95}}}'
printf '%s' "$DENYB" > "$HOME/bodies/deny"
it "F-B gate: a malformed 2xx is endpoint_error; the no-answer row applies (enforce+closed deny, enforce+open pass, shadow pass)"
bad=0; n=0
for b in html empty err value badchoice; do
  for cell in "enforce closed deny" "enforce open pass" "shadow closed pass"; do
    read -r mode pol want <<<"$cell"; n=$((n+1)); reset
    echo "127.0.0.1:9 200 $HOME/bodies/$b" > "$STUB_SCENARIO"
    gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CASCADE=off JEV_MODE="$mode" JEV_GATE_FAIL="$pol"
    got=$(outcome); fb=$(lastlog .fallback)
    if [ "$got" != "$want" ] || [ "$fb" != endpoint_error ]; then bad=$((bad+1)); echo "    body=$b $mode/$pol: got=$got want=$want fallback=$fb" >&2; fi
  done
done
assert_eq 0 "$bad" "malformed-2xx cells that are not the no-answer row ($n cells)"

it "F-B gate: a malformed 2xx continues the cascade (a valid local deny from the next hop is applied) and touches no cooldown"
reset; printf '{"version":1,"endpoints":[{"provider_id":"jev-b","base_url":"http://127.0.0.2:9","model":"m","key_var":"","ca_file":"","priority":20}]}' > "$HOME/prov/jev-endpoints.json"
printf '127.0.0.1:9 200 %s\n127.0.0.2:9 200 %s\n' "$HOME/bodies/html" "$HOME/bodies/deny" > "$STUB_SCENARIO"
# an EXPIRED entry for the primary: a malformed answer must neither clear nor extend it
printf '{"127.0.0.1:9":{"reason":"rate_limited","fails":2,"since":1,"until":2,"kfp":""}}' > "$JEV_STATE_DIR/endpoint-health.json"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_MODE=enforce
assert_eq deny "$(outcome)" "second hop's deny applied"
assert_eq '["127.0.0.1:9:endpoint_error","jev-b:ok"]' "$(lastlog '.chain|tostring')" "chain"
assert_eq 2 "$(jq -r '."127.0.0.1:9".until' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "primary health entry neither cleared nor extended"
printf '%s' "$CACHE_TL" > "$HOME/prov/jev-endpoints.json"

# ---------------- m2 enforced flag --------------------------------------------------------------------------------------
it "m2 gate: a no-decision passthrough under enforce (fail-open) is logged enforced:false; an applied decision enforced:true"
reset; echo "127.0.0.1:9 rc:7" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CASCADE=off JEV_MODE=enforce JEV_GATE_FAIL=open
assert_eq pass "$(outcome)" "passthrough"
assert_eq false "$(lastlog .enforced)" "enforced:false when no decision was applied"
reset; echo "127.0.0.1:9 200 $HOME/bodies/deny" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CASCADE=off JEV_MODE=enforce
assert_eq true "$(lastlog .enforced)" "enforced:true for an applied deny"

# ---------------- m5 fails counter --------------------------------------------------------------------------------------
it "m5 gate: the fails counter restarts when the reason or the key fingerprint changes"
FP=$(kfp "$KEYL")
for cell in "rate_limited $FP 1" "out_of_credits deadbeef 1" "out_of_credits $FP 4"; do
  read -r r0 k0 want <<<"$cell"; reset
  printf '{"jev-local":{"reason":"%s","fails":3,"since":1,"until":2,"kfp":"%s"}}' "$r0" "$k0" > "$JEV_STATE_DIR/endpoint-health.json"
  echo "127.0.0.1:8095 402" > "$STUB_SCENARIO"
  gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" JEV_CASCADE=off LLMCTL_API_KEY="$KEYL"
  assert_eq "$want" "$(jq -r '."jev-local".fails' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "prior $r0/$k0 -> fails"
done
# N11 guard: the m5 restart must not hide _num_or_zero. A hostile non-numeric fails value with the SAME reason and kfp (so no
# restart) must be read as 0, never reach bash arithmetic as text: the gate still records fails=1.
for badf in '"abc"' '"x[0]"' '"12a"'; do
  reset
  printf '{"jev-local":{"reason":"out_of_credits","fails":%s,"since":1,"until":2,"kfp":"%s"}}' "$badf" "$FP" > "$JEV_STATE_DIR/endpoint-health.json"
  echo "127.0.0.1:8095 402" > "$STUB_SCENARIO"
  gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" JEV_CASCADE=off LLMCTL_API_KEY="$KEYL"
  assert_eq 1 "$(jq -r '."jev-local".fails' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "hostile fails $badf (same reason+kfp) -> read as 0 -> fails 1"
done

# ---------------- MCP ---------------------------------------------------------------------------------------------------
# drive <scenario-json> <env...>: runs m.<call> with the transport replaced; scenario {"<base substring>": <response|code>}
drive() {
  local sc="$1"; shift
  env CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" SCEN="$sc" "$@" python3 - "$MCP" <<'PY'
import importlib.util, json, os, sys, urllib.error
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
sc = json.loads(os.environ["SCEN"]); calls = []
def fake(state, questions, model=None, base=None, key=None, ca_file=None, timeout=None):
    calls.append([base, key, model, ca_file])
    for sub, r in sc.items():
        if sub in (base or ""):
            if isinstance(r, int):
                raise urllib.error.HTTPError(base, r, "x", {}, None)
            if isinstance(r, str):
                raise ValueError("not json: " + r)
            return r
    return {"answers": {"ask": {"type": "choice", "choice": "allow", "confidence": 0.9}}}
m._post_systemone_one = fake
Q = {"ask": {"type": "choice", "instructions": "x", "criteria": {"allow": "a", "deny": "d"}}}
out = {"calls": calls}
try:
    if os.environ.get("CALL") == "tool":
        out["r"] = m._tool_jev_ask({"question": "x", "options": ["allow", "deny"]})
    else:
        r = m._post_systemone("s", Q); out["chain"] = r.get("_jev_chain"); out["kvar"] = m._primary_kvar()
except Exception as e:
    out["err"] = str(e)
print(json.dumps(out))
PY
}
it "F-A MCP: primary = cache[1] (local): LLMCTL key, the entry's model and CA; TypeSafe key never at loopback; _primary_kvar matches"
rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive '{}' JEV_BASE_URL="https://127.0.0.1:8095" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL")
assert_eq "$KEYL" "$(jq -r '[.calls[]|select(.[0]|contains("127.0.0.1:8095"))][0][1]' <<<"$R")" "local hop key"
assert_eq "local-model" "$(jq -r '[.calls[]|select(.[0]|contains("127.0.0.1:8095"))][0][2]' <<<"$R")" "local hop model"
assert_eq "$CAF" "$(jq -r '[.calls[]|select(.[0]|contains("127.0.0.1:8095"))][0][3]' <<<"$R")" "local hop CA"
assert_eq 0 "$(jq -r --arg k "$KEYT" '[.calls[]|select(.[0]|contains("127.0.0.1"))|select(.[1]==$k)]|length' <<<"$R")" "TypeSafe key never at loopback"
assert_eq LLMCTL_API_KEY "$(jq -r .kvar <<<"$R")" "_primary_kvar is the matching entry's key_var"
it "F-A MCP: an unmatched loopback primary gets no guessed key variable (no_key, nothing sent)"
R=$(drive '{}' JEV_BASE_URL="https://127.0.0.1:9443" JEV_CASCADE=off TYPESAFE_API_KEY="$KEYT")
assert_eq 0 "$(jq -r '.calls|length' <<<"$R")" "no request"
case "$(jq -r .err <<<"$R")" in no_key*) _pass "no_key" ;; *) _fail "no_key" "$R" ;; esac

it "F-B MCP: a malformed 2xx answer is endpoint_error, the cascade continues, the primary's health entry is untouched"
bad=0
for body in '{}' '{"error":"x"}' '{"answers":{"ask":{"value":"deny"}}}' '{"answers":{"ask":{"type":"choice","choice":"maybe"}}}' '[1]' '"html"'; do
  printf '{"jev-local":{"reason":"rate_limited","fails":2,"since":1,"until":2,"kfp":""}}' > "$JEV_STATE_DIR/endpoint-health.json"
  R=$(drive "{\"127.0.0.1:8095\": $body}" JEV_BASE_URL="https://127.0.0.1:8095" CMA_JEV_ENDPOINT_ID=jev-local LLMCTL_API_KEY="$KEYL" TYPESAFE_API_KEY="$KEYT")
  ch=$(jq -r '.chain|tostring' <<<"$R"); u=$(jq -r '."jev-local".until' "$JEV_STATE_DIR/endpoint-health.json")
  [ "$ch" = '["jev-local:endpoint_error","jev-typesafe:ok"]' ] && [ "$u" = 2 ] || { bad=$((bad+1)); echo "    body=$body chain=$ch until=$u $(jq -r .err <<<"$R")" >&2; }
done
assert_eq 0 "$bad" "malformed bodies not handled as endpoint_error"
it "F-B MCP: jev_ask with an answer outside the asked options fails (endpoint_error), never returns it"
R=$(drive '{"127.0.0.1:8095": {"answers":{"ask":{"type":"choice","choice":"zzz"}}}}' CALL=tool JEV_BASE_URL="https://127.0.0.1:8095" JEV_CASCADE=off LLMCTL_API_KEY="$KEYL")
case "$(jq -r .err <<<"$R")" in endpoint_error*) _pass "refused" ;; *) _fail "refused" "$R" ;; esac

it "m4 MCP: JEV_CASCADE=off - a failing primary is NOT followed by the cache hops"
R=$(drive '{"127.0.0.1:8095": 402}' JEV_BASE_URL="https://127.0.0.1:8095" JEV_CASCADE=off LLMCTL_API_KEY="$KEYL" TYPESAFE_API_KEY="$KEYT")
assert_eq 0 "$(jq -r '[.calls[]|select(.[0]|contains("typesafe"))]|length' <<<"$R")" "no typesafe hop"
assert_eq 1 "$(jq -r '.calls|length' <<<"$R")" "exactly one call"

it "m5 MCP: the fails counter restarts when the reason or the key fingerprint changes"
for cell in "rate_limited $FP 1" "out_of_credits deadbeef 1" "out_of_credits $FP 4"; do
  read -r r0 k0 want <<<"$cell"
  printf '{"jev-local":{"reason":"%s","fails":3,"since":1,"until":2,"kfp":"%s"}}' "$r0" "$k0" > "$JEV_STATE_DIR/endpoint-health.json"
  drive '{"127.0.0.1:8095": 402}' JEV_BASE_URL="https://127.0.0.1:8095" JEV_CASCADE=off LLMCTL_API_KEY="$KEYL" >/dev/null
  assert_eq "$want" "$(jq -r '."jev-local".fails' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "prior $r0/$k0 -> fails"
done
it "m3 jev-setup: the MCP registration reads NO key value (base URL only; the value it read was ignored by every caller)"
assert_eq 0 "$(sed -n '/^_jev_endpoint_env()/,/^}/p' "$SCRIPTS_DIR/jev-setup.sh" | grep -cE 'source|CMA_KEYS_FILE|api_keys|key_var')" "secret-reading constructs in _jev_endpoint_env"
assert_eq 0 "$(grep -c 'ep_key' "$SCRIPTS_DIR/jev-setup.sh")" "no ep_key variable left"
summary
