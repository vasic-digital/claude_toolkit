#!/usr/bin/env bash
# test_jev_r5.sh - review round 5 (NO-GO of round 4) findings, one rule enforced in jev-gate.sh, jev_mcp.py and the opencode plugin.
#   F1  class "a launcher-exported attribute that describes a different endpoint than the primary": JEV_KEY_VAR and
#       CMA_JEV_ENDPOINT_ID are honoured only when they describe the primary. CMA_JEV_ENDPOINT_ID describes ANOTHER endpoint when a
#       cache entry with that provider_id has a base_url other than the primary's; then both are ignored and the entry matching the
#       primary's base_url is authoritative for key variable and endpoint id. An operator JEV_KEY_VAR with no launcher id still
#       wins (round 4 pins that). Trailing slashes are stripped the same way (all of them) in every comparison.
#   F2  MCP: a cascade hop and a primary with a matching cache entry never use the ambient JEV_CA_FILE / JEV_MODEL; the ambient
#       CA is used only for a LOCAL primary with no matching entry (same rule as the gate, F8).
#   F4  opencode plugin: the key variable follows F1 (no TypeSafe default); a non-2xx or malformed answer is the no-answer row
#       (enforce + JEV_GATE_FAIL=closed denies; open / shadow pass).
#   m1  gate (and plugin): an answer whose risky value is missing, non-numeric, boolean or outside [0,1] is endpoint_error.
#   V1/V2  MCP: a noul answer that is a boolean or outside [0,1] is endpoint_error (the next hop is asked).
#   V3/V4  gate: cascade hops never get the ambient CA; a matched primary with an empty model sends jev-latest, not JEV_MODEL.
#   S   jev-setup --check flags a registration whose baked JEV_BASE_URL differs from the current cache[0].
# EVIDENCE CLASS (11.4.289): GATE-LOGIC tests; the curl stub, the MCP transport fake and the plugin's fetch mock are test doubles.
# All keys are fabricated.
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
AMB="$HOME/ambient-ca.pem"; : > "$AMB"

# curl stub (same contract as test_jev_r4.sh): logs "url<TAB>auth<TAB>cacert<TAB>model". Scenario "<url-substring> <code|rc:N> [body]".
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
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u JEV_CA_FILE -u JEV_MODEL \
        PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
        JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$GATE" 2>/dev/null); RC=$?
}
outcome() { if [ "$RC" = 2 ]; then echo deny; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"ask"'; then echo ask; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"allow"'; then echo allow; else echo pass; fi; }
lastlog() { tail -n1 "$JEV_STATE_DIR/decisions.jsonl" 2>/dev/null | jq -r "$1" 2>/dev/null; }
row() { grep -F "$1" "$STUB_LOG" | head -n1; }

# typesafe ranked first (= what the launcher exports), the local gateway second (= what a registration may have baked)
CACHE_TL='{"version":1,"endpoints":[
 {"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"local-model","key_var":"LLMCTL_API_KEY","ca_file":"'"$CAF"'","priority":10}]}'
# the local gateway with EMPTY model and ca_file (V4 / F2 matched-primary case), plus a hop with an empty ca_file
CACHE_EMPTY='{"version":1,"endpoints":[
 {"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"","key_var":"LLMCTL_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-lan","base_url":"https://192.168.7.7:8443","model":"","key_var":"LANKEY","ca_file":"","priority":10}]}'
KEYN="Kn_fabricated-0123456789abcdefghijklmnopqrstuv"
LANENV=(CMA_JEV_TRUSTED_ORIGINS=https://192.168.7.7:8443=LANKEY LANKEY="$KEYN")
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
LAUNCH=(JEV_KEY_VAR=TYPESAFE_API_KEY CMA_JEV_ENDPOINT_ID=jev-typesafe)   # what cma_jev_env exports for cache[0]

# ============================== F1 gate ==============================
it "F1 gate: launcher pair for cache[0] (typesafe) + baked local JEV_BASE_URL: the local hop gets LLMCTL_API_KEY and id jev-local"
cache "$CACHE_TL"; reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" "${LAUNCH[@]}" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL"
assert_eq "Authorization: Bearer $KEYL" "$(row 127.0.0.1:8095 | cut -f2)" "local hop bearer = LLMCTL_API_KEY value"
assert_eq 0 "$(grep -F '127.0.0.1' "$STUB_LOG" | cut -f2 | grep -c "$KEYT")" "TypeSafe key never sent to the loopback origin"
assert_eq '["jev-local:ok"]' "$(lastlog '.chain|tostring')" "chain names the primary by ITS entry id"

it "F1 gate: a local 401 is recorded against jev-local, never as a false auth_rejected cooldown on the hosted provider"
cache "$CACHE_TL"; reset; echo "127.0.0.1:8095 401" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" "${LAUNCH[@]}" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL"
assert_eq '["jev-local:auth_rejected","jev-typesafe:ok"]' "$(lastlog '.chain|tostring')" "chain"
assert_eq auth_rejected "$(jq -r '."jev-local".reason' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "cooldown on jev-local"
assert_eq null "$(jq -c '."jev-typesafe"' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "no cooldown on jev-typesafe"
assert_eq 1 "$(grep -cF 'api.typesafe.ai' "$STUB_LOG")" "typesafe asked once (as the second hop)"

it "F1 gate: a CONSISTENT launcher pair (base = cache[0]) is honoured"
cache "$CACHE_TL"; reset
gate "$HOOK" JEV_BASE_URL="https://api.typesafe.ai" "${LAUNCH[@]}" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL"
assert_eq "Authorization: Bearer $KEYT" "$(row api.typesafe.ai | cut -f2)" "typesafe bearer"
assert_eq '["jev-typesafe:ok"]' "$(lastlog '.chain|tostring')" "id"

it "F1 gate: an operator JEV_KEY_VAR with no launcher id still wins; a pinned id that names no cache entry is a free label ONLY for an unmatched primary (J-09b contract: a matched entry wins)"
cache "$CACHE_TL"; reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" JEV_KEY_VAR=OTHER_KEY OTHER_KEY="$KEYT" LLMCTL_API_KEY="$KEYL"
assert_eq "Authorization: Bearer $KEYL" "$(row 127.0.0.1:8095 | cut -f2)" "matched entry key_var wins over the operator JEV_KEY_VAR"
reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" CMA_JEV_ENDPOINT_ID=my-label LLMCTL_API_KEY="$KEYL"
assert_eq '["jev-local:ok"]' "$(lastlog '.chain|tostring')" "free label does NOT override the matching entry (J-09b shared contract; the unmatched-primary case is in test_jev_resolution_table.sh)"

it "F1 gate: trailing slashes are stripped the same way as the MCP (all of them) when matching the primary's entry"
cache "$CACHE_TL"; reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095//" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL" JEV_CASCADE=off
assert_eq "Authorization: Bearer $KEYL" "$(row 127.0.0.1:8095 | cut -f2)" "matched despite //"

# ============================== V3 / V4 / F8 gate ==============================
it "V3/V4 gate: a matched primary with empty model/ca sends jev-latest and NO ambient CA; a hop with empty ca gets no ambient CA"
cache "$CACHE_EMPTY"; reset; echo "127.0.0.1:8095 500" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL" "${LANENV[@]}" JEV_MODEL=ambient-model JEV_CA_FILE="$AMB"
assert_eq 1 "$(grep -c 192.168.7.7 "$STUB_LOG")" "the hop was actually asked (instrument sees it)"
assert_eq jev-latest "$(row 127.0.0.1:8095 | cut -f4)" "matched primary model (not JEV_MODEL)"
assert_eq "" "$(row 127.0.0.1:8095 | cut -f3)" "matched primary CA (not JEV_CA_FILE)"
assert_eq "" "$(row 192.168.7.7 | cut -f3)" "cascade hop CA (not JEV_CA_FILE)"
assert_eq jev-latest "$(row 192.168.7.7 | cut -f4)" "cascade hop model (not JEV_MODEL)"
it "V3/V4 gate control: an UNMATCHED local primary still uses the operator's JEV_CA_FILE and JEV_MODEL"
cache '{"version":1,"endpoints":[]}'; reset
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:9" JEV_KEY_VAR=OTHER_KEY OTHER_KEY="$KEYL" JEV_MODEL=ambient-model JEV_CA_FILE="$AMB"
assert_eq "$AMB" "$(row 127.0.0.1:9 | cut -f3)" "ambient CA used"
assert_eq ambient-model "$(row 127.0.0.1:9 | cut -f4)" "ambient model used"

# ============================== m1 gate ==============================
printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9}}}' > "$HOME/bodies/norisk"
printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"noul":"abc"}}}' > "$HOME/bodies/strrisk"
printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"noul":true}}}' > "$HOME/bodies/boolrisk"
printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"noul":1.5}}}' > "$HOME/bodies/bigrisk"
printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"answer":"no"}}}' > "$HOME/bodies/yesno"
printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"noul":0}}}' > "$HOME/bodies/zero"
# R4B1 discriminator: the risky answer is VALID, only the gate choice is not, so the choice check alone must reject it
printf '{"answers":{"gate":{"type":"choice","choice":"maybe","confidence":0.9},"risky":{"noul":0}}}' > "$HOME/bodies/badchoice"
it "m1 gate: missing / non-numeric / boolean / out-of-range risky is endpoint_error (enforce+closed: deny)"
cache '{"version":1,"endpoints":[]}'
for b in norisk strrisk boolrisk bigrisk badchoice; do
  reset; echo "127.0.0.1:9 200 $HOME/bodies/$b" > "$STUB_SCENARIO"
  gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CASCADE=off JEV_MODE=enforce JEV_GATE_FAIL=closed
  assert_eq "deny endpoint_error" "$(outcome) $(lastlog .fallback)" "body=$b"
done
it "R4B1 gate: an answer with a valid risky but an invalid choice is NOT an answer: the cascade asks the next hop"
# With JEV_CASCADE=off the defensive backstop after the cascade also rejects it, so only a cascade discriminates the in-loop check.
cache "$CACHE_TL"; reset
echo "127.0.0.1:8095 200 $HOME/bodies/badchoice" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL" TYPESAFE_API_KEY="$KEYT" JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq 1 "$(grep -c api.typesafe.ai "$STUB_LOG")" "the next hop was asked"
assert_eq "pass null" "$(outcome) $(lastlog .fallback)" "the next hop's valid answer applies (hosted: shadow pass)"
it "m1 gate control: a yes/no risky and a numeric 0 are valid answers (allow applied)"
for b in yesno zero; do
  reset; echo "127.0.0.1:9 200 $HOME/bodies/$b" > "$STUB_SCENARIO"
  gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_CASCADE=off JEV_MODE=enforce JEV_GATE_FAIL=closed
  assert_eq "allow null" "$(outcome) $(lastlog .fallback)" "body=$b"
done

# ============================== MCP (real _post_systemone_one, real _ssl_ctx; only _open is faked) ==============================
# drive <scenario-json> [env...]: scenario {"<base substring>": <response object|http code>}. Records per call: url, bearer, model,
# and the CA files the REAL _ssl_ctx loaded (load_verify_locations is patched to record, not load).
drive() {
  local sc="$1"; shift
  env -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u JEV_CA_FILE -u JEV_MODEL CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
    SCEN="$sc" "$@" python3 - "$MCP" <<'PY'
import importlib.util, io, json, os, ssl, sys, urllib.error
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
sc = json.loads(os.environ["SCEN"]); calls = []; loaded = []
ssl.SSLContext.load_verify_locations = lambda self, cafile=None, **kw: loaded.append(cafile)
class R(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self, *a): return False
def fake_open(req, timeout, ca_file=None):
    del loaded[:]
    m._ssl_ctx(ca_file)
    body = json.loads(req.data.decode()) if req.data else {}
    calls.append({"url": req.full_url, "auth": req.headers.get("Authorization", ""), "model": body.get("model"), "cas": list(loaded)})
    for sub, r in sc.items():
        if sub in req.full_url:
            if isinstance(r, int):
                raise urllib.error.HTTPError(req.full_url, r, "x", {}, None)
            return R(json.dumps(r).encode())
    if req.full_url.endswith("/v1/models"):
        return R(b'{"data":[]}')
    return R(json.dumps({"answers": {"ask": {"type": "choice", "choice": "allow", "confidence": 0.9}}}).encode())
m._open = fake_open
Q = {"ask": {"type": "choice", "instructions": "x", "criteria": {"allow": "a", "deny": "d"}}}
if os.environ.get("QT") == "noul":
    Q = {"r": {"type": "noul", "instructions": "x"}}
out = {"calls": calls}
try:
    if os.environ.get("CALL") == "models":
        m._tool_jev_models({})
    else:
        r = m._post_systemone("s", Q); out["chain"] = r.get("_jev_chain")
    out["kvar"] = m._primary_kvar()
except Exception as e:
    out["err"] = str(e)
print(json.dumps(out))
PY
}
call() { jq -c --arg s "$1" '[.calls[]|select(.url|contains($s))][0]' <<<"$R"; }

it "F1 MCP: launcher pair for cache[0] + baked local base: LLMCTL key, id jev-local, TypeSafe key never at loopback"
cache "$CACHE_TL"; rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive '{}' JEV_BASE_URL="https://127.0.0.1:8095" "${LAUNCH[@]}" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL")
assert_eq "Bearer $KEYL" "$(call 127.0.0.1:8095 | jq -r .auth)" "local hop bearer"
assert_eq 0 "$(jq -r --arg k "$KEYT" '[.calls[]|select(.url|contains("127.0.0.1"))|select(.auth|contains($k))]|length' <<<"$R")" "TypeSafe key never at loopback"
assert_eq '["jev-local:ok"]' "$(jq -c .chain <<<"$R")" "chain id"
assert_eq LLMCTL_API_KEY "$(jq -r .kvar <<<"$R")" "_primary_kvar ignores the foreign launcher JEV_KEY_VAR"
it "F1 MCP: a local 401 cools jev-local, never jev-typesafe; the hosted hop then answers"
rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive '{"127.0.0.1:8095": 401}' JEV_BASE_URL="https://127.0.0.1:8095" "${LAUNCH[@]}" TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL")
assert_eq '["jev-local:auth_rejected","jev-typesafe:ok"]' "$(jq -c .chain <<<"$R")" "chain"
assert_eq null "$(jq -c '."jev-typesafe"' "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "no cooldown on jev-typesafe"
it "F1 MCP: a consistent launcher pair and an operator JEV_KEY_VAR without launcher id are honoured"
rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive '{}' JEV_BASE_URL="https://api.typesafe.ai" "${LAUNCH[@]}" TYPESAFE_API_KEY="$KEYT")
assert_eq "Bearer $KEYT" "$(call api.typesafe.ai | jq -r .auth)" "consistent pair"
R=$(drive '{}' JEV_BASE_URL="https://127.0.0.1:8095" JEV_KEY_VAR=OTHER_KEY OTHER_KEY="$KEYT" LLMCTL_API_KEY="$KEYL" JEV_CASCADE=off)
assert_eq "Bearer $KEYL" "$(call 127.0.0.1:8095 | jq -r .auth)" "matched entry key_var wins over the operator JEV_KEY_VAR"

it "F2 MCP: matched primary with empty model/ca and a hop with empty ca: no ambient JEV_CA_FILE, no ambient JEV_MODEL"
cache "$CACHE_EMPTY"; rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive '{"127.0.0.1:8095": 500}' JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL" "${LANENV[@]}" JEV_MODEL=ambient-model JEV_CA_FILE="$AMB")
assert_eq '[]' "$(call 127.0.0.1:8095 | jq -c .cas)" "matched primary: no CA loaded beyond the system store"
assert_eq jev-latest "$(call 127.0.0.1:8095 | jq -r .model)" "matched primary model"
assert_eq 1 "$(jq '[.calls[]|select(.url|contains("192.168.7.7"))]|length' <<<"$R")" "the hop was actually asked"
assert_eq '[]' "$(call 192.168.7.7 | jq -c .cas)" "hop: no ambient CA"
assert_eq jev-latest "$(call 192.168.7.7 | jq -r .model)" "hop model"
R=$(CALL=models drive '{}' CALL=models JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL" JEV_CA_FILE="$AMB")
assert_eq '[]' "$(call /v1/models | jq -c .cas)" "jev_models on a matched primary: no ambient CA"
it "F2 MCP control: an UNMATCHED local primary uses JEV_CA_FILE and JEV_MODEL; an unmatched HOSTED primary never gets JEV_CA_FILE"
cache '{"version":1,"endpoints":[]}'
R=$(drive '{}' JEV_BASE_URL="http://127.0.0.1:9" JEV_MODEL=ambient-model JEV_CA_FILE="$AMB")
assert_eq "[\"$AMB\"]" "$(call 127.0.0.1:9 | jq -c .cas)" "unmatched local: ambient CA"
assert_eq ambient-model "$(call 127.0.0.1:9 | jq -r .model)" "unmatched local: ambient model"
R=$(drive '{}' JEV_BASE_URL="https://api.typesafe.ai" TYPESAFE_API_KEY="$KEYT" JEV_CA_FILE="$AMB")
assert_eq '[]' "$(call api.typesafe.ai | jq -c .cas)" "unmatched hosted: no ambient CA"
it "F2 MCP: an entry's own ca_file is still loaded (positive control of the instrument)"
cache "$CACHE_TL"
R=$(drive '{}' JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL" JEV_CA_FILE="$AMB" JEV_CASCADE=off)
assert_eq "[\"$CAF\"]" "$(call 127.0.0.1:8095 | jq -c .cas)" "entry CA loaded"

it "V1/V2 MCP: a noul answer that is a boolean or outside [0,1] is endpoint_error (the next hop is asked); a valid one is ok"
cache "$CACHE_TL"
for bad in true 1.5 -0.1; do
  rm -f "$JEV_STATE_DIR/endpoint-health.json"
  R=$(drive "{\"127.0.0.1:8095\": {\"answers\":{\"r\":{\"noul\":$bad}}}, \"api.typesafe.ai\": {\"answers\":{\"r\":{\"noul\":0.2}}}}" \
      QT=noul JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL" TYPESAFE_API_KEY="$KEYT")
  assert_eq '["jev-local:endpoint_error","jev-typesafe:ok"]' "$(jq -c .chain <<<"$R")" "noul=$bad rejected"
done
rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive '{"127.0.0.1:8095": {"answers":{"r":{"noul":0.3}}}}' QT=noul JEV_BASE_URL="https://127.0.0.1:8095" LLMCTL_API_KEY="$KEYL")
assert_eq '["jev-local:ok"]' "$(jq -c .chain <<<"$R")" "noul=0.3 accepted (positive control)"

# ============================== F4 plugin ==============================
it "F4 plugin: key variable follows the one rule; malformed / non-2xx answers are the no-answer row"
if ! command -v node >/dev/null 2>&1; then
  _pass "node not installed - plugin scenarios SKIPPED (honest skip)"
else
  DUMMY="$KEYL"
  PLUG() { # PLUG [env...] -> JSON line
    env -u JEV_BASE_URL -u JEV_API_KEY -u TYPESAFE_API_KEY -u LLMCTL_API_KEY -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u CMA_JEV_TRUSTED_ORIGINS \
      -u JEV_GATE -u JEV_MODE -u JEV_GATE_FAIL -u JEV_TEST_BODY -u JEV_TEST_STATUS HOME="$HOME/plughome" JEV_TEST_SCRATCH_HOME="$HOME/plughome" \
      JEV_TEST_DUMMY="$DUMMY" JEV_STATE_DIR="$HOME/plugstate" CMA_KEYS_FILE="$HOME/no-such-keys.sh" CMA_JEV_KEY_FILES="$HOME/nokeys" \
      CMA_PROVIDERS_DIR="$HOME/prov" "$@" node "$TESTS_DIR/jev_plugin_origin_test.mjs" 2>&1 | tail -n1
  }
  mkdir -p "$HOME/plughome" "$HOME/plugstate"
  cache "$CACHE_TL"
  R="$(PLUG JEV_BASE_URL=https://127.0.0.1:8095 TYPESAFE_API_KEY="$DUMMY")"
  assert_eq 0 "$(jq '[.calls[]|select(.auth_is_dummy)]|length' <<<"$R" 2>/dev/null || echo ERR)" "OC-A: the TypeSafe key is never sent to the local endpoint"
  assert_eq no_key "$(jq -r .log.fallback <<<"$R")" "OC-A: no key for the local entry's variable -> no_key"
  R="$(PLUG JEV_BASE_URL=https://127.0.0.1:8095 "${LAUNCH[@]}" TYPESAFE_API_KEY="$DUMMY")"
  assert_eq 0 "$(jq '[.calls[]|select(.auth_is_dummy)]|length' <<<"$R" 2>/dev/null || echo ERR)" "OC-A: a foreign launcher pair is ignored"
  R="$(PLUG JEV_BASE_URL=https://127.0.0.1:8095 "${LAUNCH[@]}" LLMCTL_API_KEY="$DUMMY")"
  assert_eq "true jev-local" "$(jq -r '"\(.calls[0].auth_is_dummy) \(.log.endpoint)"' <<<"$R")" "OC-A positive control: the entry's key variable and id are used"
  cache '{"version":1,"endpoints":[{"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"m","key_var":"","priority":5}]}'
  R="$(PLUG TYPESAFE_API_KEY="$DUMMY")"
  assert_eq 0 "$(jq '[.calls[]|select(.auth_is_dummy)]|length' <<<"$R" 2>/dev/null || echo ERR)" "OC-A cache path: an empty key_var never defaults to TYPESAFE_API_KEY"
  cache '{"version":1,"endpoints":[]}'
  # env path, NO matching entry, no shipped pin for a loopback origin, no JEV_KEY_VAR: no variable is guessed, so the exported
  # TypeSafe key is never sent and no request is made (the round-4 F-A shape; the cases above always have an entry key_var).
  R="$(PLUG JEV_BASE_URL=https://127.0.0.1:8095 TYPESAFE_API_KEY="$DUMMY")"
  assert_eq "0 no_key" "$(jq -r '"\(.calls|length) \(.log.fallback)"' <<<"$R" 2>/dev/null || echo ERR)" "OC-A env path without entry/pin/JEV_KEY_VAR: no guessed TYPESAFE_API_KEY, no request"
  bad=0
  for cell in '402|{"error":"x"}' '200|{}' '200|{"answers":{"gate":{"choice":"maybe"},"risky":{"noul":0}}}' '200|{"answers":{"gate":{"choice":"allow"}}}' '500|{"answers":{"gate":{"choice":"allow"},"risky":{"noul":0}}}'; do
    st="${cell%%|*}" bd="${cell#*|}"
    for pol in "enforce closed true" "enforce open false" "shadow closed false"; do
      read -r md fp want <<<"$pol"
      R="$(PLUG JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE="$md" JEV_GATE_FAIL="$fp" JEV_TEST_STATUS="$st" JEV_TEST_BODY="$bd")"
      got="$(jq -r '"\(.blocked) \(.log.fallback != null)"' <<<"$R" 2>/dev/null)"
      [ "$got" = "$want true" ] || { bad=$((bad+1)); echo "    status=$st body=$bd $md/$fp: got=$got want=$want true" >&2; }
    done
  done
  assert_eq 0 "$(echo "$bad")" "OC-B: malformed / non-2xx cells not handled as the no-answer row"
  R="$(PLUG JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_STATUS=402 JEV_TEST_BODY='{"error":"x"}')"
  assert_eq out_of_credits "$(jq -r .log.fallback <<<"$R")" "OC-B: 402 classified out_of_credits"
  R="$(PLUG JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_GATE_FAIL=closed)"
  assert_eq "false null" "$(jq -r '"\(.blocked) \(.log.fallback)"' <<<"$R")" "OC-B control: a valid allow is applied (not blocked)"
  R="$(PLUG JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_TEST_CHOICE=deny)"
  assert_eq true "$(jq -r .blocked <<<"$R")" "OC-B control: a valid local deny blocks under enforce"
fi

# ============================== S jev-setup --check ==============================
it "S jev-setup --check: a baked JEV_BASE_URL that differs from the current cache[0] is a finding"
SH="$HOME/setuphome"; mkdir -p "$SH/.claude"
printf '{"mcpServers":{"jev":{"command":"python3","args":["x"],"env":{"JEV_BASE_URL":"https://127.0.0.1:8095","TYPESAFE_BASE_URL":"https://127.0.0.1:8095"}}}}' > "$SH/.claude/.mcp.json"
cache "$CACHE_TL"
OUTS=$(sed -n '/^_baked_base()/,/^}/p' "$SCRIPTS_DIR/jev-setup.sh")
if [ -z "$OUTS" ]; then _fail "_baked_base exists in jev-setup.sh" "absent"
else
  RS=$(bash -c "_say(){ printf '%s\n' \"\$*\"; }; $OUTS; _baked_base \"\$1\" '.mcpServers.jev.env' claude 'https://api.typesafe.ai'; echo rc=\$?" _ "$SH/.claude/.mcp.json")
  case "$RS" in *"differs"*rc=1) _pass "mismatch reported, rc 1" ;; *) _fail "mismatch reported, rc 1" "$RS" ;; esac
  RS=$(bash -c "_say(){ printf '%s\n' \"\$*\"; }; $OUTS; _baked_base \"\$1\" '.mcpServers.jev.env' claude 'https://127.0.0.1:8095/'; echo rc=\$?" _ "$SH/.claude/.mcp.json")
  assert_eq "rc=0" "$RS" "control: equal base (trailing slash ignored) is clean"
fi
assert_eq 3 "$(grep -c '_baked_base "' "$SCRIPTS_DIR/jev-setup.sh")" "_baked_base wired into the claude, kimi and opencode --check branches"
summary
