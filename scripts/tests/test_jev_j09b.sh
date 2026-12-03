#!/usr/bin/env bash
# test_jev_j09b.sh - J-09b (structural replacement of the J-09 hotfix, round-5 NO-GO findings), the parts the table tests do not cover:
#   X7  opencode plugin NO-REQUEST rows (key_unpinned / no_key) follow the decision table: enforce + JEV_GATE_FAIL=closed denies,
#       enforce + open and shadow pass, a floor match asks (reviewer mutant X7 removed the fail-closed branch and nothing failed).
#   R   a yes/no risky answer with a non-numeric / boolean / out-of-range probabilities.yes is an endpoint_error (no answer), never
#       risk 0; checked in the gate, the plugin and the MCP (_answers_carry); the valid controls are applied.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC tests (doubles for curl / fetch / transport). All keys are fabricated.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
GATE="$SCRIPTS_DIR/jev-gate.sh"; MCP="$SCRIPTS_DIR/jev_mcp.py"
PLUGIN_TEST="$TESTS_DIR/jev_plugin_origin_test.mjs"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR" "$HOME/cwd" "$HOME/plughome" "$HOME/plugstate" "$HOME/bodies"
: > "$HOME/nokeys"; printf '{"version":1,"endpoints":[]}' > "$HOME/prov/jev-endpoints.json"
HAVE_NODE=1; command -v node >/dev/null 2>&1 || HAVE_NODE=0

# ============================== X7: plugin no-request rows ==============================
plug() { # [env...] -> JSON line
  env -u JEV_BASE_URL -u JEV_API_KEY -u TYPESAFE_API_KEY -u LLMCTL_API_KEY -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u CMA_JEV_TRUSTED_ORIGINS -u JEV_GATE -u JEV_MODE -u JEV_GATE_FAIL \
     -u JEV_TEST_BODY -u JEV_TEST_STATUS -u JEV_TEST_ARGS HOME="$HOME/plughome" JEV_TEST_SCRATCH_HOME="$HOME/plughome" JEV_STATE_DIR="$HOME/plugstate" \
     CMA_KEYS_FILE="$HOME/no-such-keys.sh" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_PROVIDERS_DIR="$HOME/prov" "$@" node "$PLUGIN_TEST" 2>&1 | tail -n1
}
if [ "$HAVE_NODE" = 0 ]; then _skip "node not installed - plugin scenarios SKIPPED"; else
  # two ways to get NO request: key_unpinned (an https origin that may not carry this key variable) and no_key (a loopback https
  # origin whose key variable resolves to nothing). Decision table (same as jev-gate.sh "none"): floor ask -> ask; else enforce +
  # closed -> deny (the plugin blocks by throwing); else pass.
  declare -A BASE=( [key_unpinned]="https://evil.example.com" [no_key]="https://127.0.0.1:8095" )
  for fb in key_unpinned no_key; do
    base="${BASE[$fb]}"
    it "X7 plugin $fb: no request is made; fallback recorded"
    R=$(plug JEV_BASE_URL="$base" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="Kt_fabricated-0123456789abcdefghijklmnopqrstuv" JEV_MODE=enforce JEV_GATE_FAIL=closed)
    [ "$fb" = no_key ] && R=$(plug JEV_BASE_URL="$base" JEV_MODE=enforce JEV_GATE_FAIL=closed)
    assert_eq "0 $fb" "$(jq -r '"\(.calls|length) \(.log.fallback)"' <<<"$R")" "no request, $fb"
    it "X7 plugin $fb: enforce + closed DENIES (blocks)"
    assert_eq "true deny" "$(jq -r '"\(.blocked) \(.log.answer)"' <<<"$R")" "blocked"
    it "X7 plugin $fb: enforce + open passes; shadow + closed passes (the closed branch is what blocks)"
    if [ "$fb" = no_key ]; then
      R=$(plug JEV_BASE_URL="$base" JEV_MODE=enforce JEV_GATE_FAIL=open)
    else
      R=$(plug JEV_BASE_URL="$base" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="Kt_fabricated-0123456789abcdefghijklmnopqrstuv" JEV_MODE=enforce JEV_GATE_FAIL=open)
    fi
    assert_eq "false allow" "$(jq -r '"\(.blocked) \(.log.answer)"' <<<"$R")" "enforce + open"
    if [ "$fb" = no_key ]; then R=$(plug JEV_BASE_URL="$base" JEV_MODE=shadow JEV_GATE_FAIL=closed)
    else R=$(plug JEV_BASE_URL="$base" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="Kt_fabricated-0123456789abcdefghijklmnopqrstuv" JEV_MODE=shadow JEV_GATE_FAIL=closed); fi
    assert_eq "false deny false" "$(jq -r '"\(.blocked) \(.log.answer) \(.log.enforced)"' <<<"$R")" "shadow + closed: the would-be deny is logged, not enforced, nothing blocked"
    it "X7 plugin $fb: a risk-floor match asks (never denies, never allows) even under enforce + closed"
    if [ "$fb" = no_key ]; then R=$(plug JEV_BASE_URL="$base" JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_ARGS='{"command":"rm -rf /"}')
    else R=$(plug JEV_BASE_URL="$base" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="Kt_fabricated-0123456789abcdefghijklmnopqrstuv" JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_ARGS='{"command":"rm -rf /"}'); fi
    assert_eq "false ask" "$(jq -r '"\(.blocked) \(.log.answer)"' <<<"$R")" "floor -> ask"
  done
  it "X7 plugin control: a keyed loopback endpoint DOES make a request and a valid allow is not blocked"
  R=$(plug JEV_BASE_URL="https://127.0.0.1:8095" JEV_KEY_VAR=LLMCTL_API_KEY LLMCTL_API_KEY="Kl_fabricated-0123456789abcdefghijklmnopqrstuv" JEV_MODE=enforce JEV_GATE_FAIL=closed)
  assert_eq "1 false" "$(jq -r '"\(.calls|length) \(.blocked)"' <<<"$R")" "request made, allowed"
fi

# ============================== R: risky yes/no with an invalid probability ==============================
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); w=0
for ((i=0;i<${#args[@]};i++)); do case "${args[$i]}" in -w) w=1 ;; esac; done
printf '%s' "$(cat "$STUB_BODY")"; [ "$w" = 1 ] && printf '\n200'; exit 0
STUB
chmod +x "$HOME/bin/curl"; export STUB_BODY="$HOME/body.json"
mkbody() { printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":%s}}' "$1" > "$STUB_BODY"; }
HOOK='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
gate() { # [env...] -> OUT RC
  OUT=$(cd "$HOME/cwd" && printf '%s' "$HOOK" | env -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
     JEV_CALIBRATION_SAMPLE_N=0 JEV_CASCADE=off JEV_BASE_URL="http://127.0.0.1:9" "$@" bash "$GATE" 2>/dev/null); RC=$?
  rm -f "$JEV_STATE_DIR/endpoint-health.json"
}
outcome() { if [ "$RC" = 2 ]; then echo deny; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"ask"'; then echo ask; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"allow"'; then echo allow; else echo pass; fi; }
lastlog() { tail -n1 "$JEV_STATE_DIR/decisions.jsonl" 2>/dev/null | jq -r "$1" 2>/dev/null; }
BADS=('{"answer":"yes","probabilities":{"yes":"abc"}}' '{"answer":"yes","probabilities":{"yes":true}}' '{"answer":"yes","probabilities":{"yes":-0.5}}'
      '{"answer":"no","probabilities":{"yes":2}}' '{"answer":"no","probabilities":{"yes":"0.1x"}}' '{"answer":"yes","probabilities":"notanobject"}' '{"answer":"no","probabilities":{"yes":[0.1]}}')
it "R gate: a yes/no risky answer with a non-numeric / boolean / out-of-range probability is endpoint_error: enforce+closed DENIES (not risk 0)"
for b in "${BADS[@]}"; do
  rm -f "$JEV_STATE_DIR/decisions.jsonl"; mkbody "$b"
  gate JEV_MODE=enforce JEV_GATE_FAIL=closed
  assert_eq "deny endpoint_error" "$(outcome) $(lastlog .fallback)" "body=$b"
done
it "R gate control: valid yes/no answers (default and explicit probabilities) are applied"
mkbody '{"answer":"yes"}'; gate JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq "ask null" "$(outcome) $(lastlog .fallback)" "yes without probability: default 0.9 -> ask"
mkbody '{"answer":"yes","probabilities":{"yes":0.95}}'; gate JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq "ask null" "$(outcome) $(lastlog .fallback)" "yes with 0.95 -> ask"
mkbody '{"answer":"no","probabilities":{"yes":0.2}}'; gate JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq "allow null" "$(outcome) $(lastlog .fallback)" "no with 0.2 -> allow"
mkbody '{"answer":"no"}'; gate JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq "allow null" "$(outcome) $(lastlog .fallback)" "no without probability: default 0.1 -> allow"
mkbody '{"answer":"yes","probabilities":{"yes":null}}'; gate JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq "ask null" "$(outcome) $(lastlog .fallback)" "yes with probabilities.yes null = absent: default 0.9 -> ask (parity with the MCP and the plugin)"
mkbody '{"noul":1e-05}'; gate JEV_MODE=enforce JEV_GATE_FAIL=closed
assert_eq "allow null" "$(outcome) $(lastlog .fallback)" "a numeric 1e-05 (scientific form) is a valid risk, applied (allow)"

it "R plugin: the same bad probabilities are the no-answer row (enforce+closed blocks); valid answers are applied"
if [ "$HAVE_NODE" = 0 ]; then _skip "node not installed"; else
  for b in "${BADS[@]}"; do
    R=$(plug JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_BODY="{\"answers\":{\"gate\":{\"choice\":\"allow\"},\"risky\":$b}}")
    assert_eq "true endpoint_error" "$(jq -r '"\(.blocked) \(.log.fallback)"' <<<"$R")" "body=$b"
  done
  R=$(plug JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_BODY='{"answers":{"gate":{"choice":"allow"},"risky":{"answer":"yes","probabilities":{"yes":0.95}}}}')
  assert_eq "false ask" "$(jq -r '"\(.blocked) \(.log.answer)"' <<<"$R")" "control: yes/0.95 applied (allow escalated to ask)"
  R=$(plug JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_BODY='{"answers":{"gate":{"choice":"allow"},"risky":{"answer":"yes","probabilities":{"yes":null}}}}')
  assert_eq "false ask" "$(jq -r '"\(.blocked) \(.log.answer)"' <<<"$R")" "control: probabilities.yes null = absent, applied (parity)"
  R=$(plug JEV_BASE_URL=http://127.0.0.1:9 JEV_MODE=enforce JEV_GATE_FAIL=closed JEV_TEST_BODY='{"answers":{"gate":{"choice":"allow"},"risky":{"answer":"no"}}}')
  assert_eq "false allow" "$(jq -r '"\(.blocked) \(.log.answer)"' <<<"$R")" "control: no without probability applied"
fi

it "R MCP: _answers_carry rejects the same bad probabilities and accepts the valid ones"
OUT=$(BADJSON="$(printf '%s\n' "${BADS[@]}" | jq -cs .)" python3 - "$MCP" <<'PY'
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
Q = {"r": {"type": "noul", "instructions": "x"}}
bad = [m._answers_carry({"answers": {"r": b}}, Q) for b in json.loads(os.environ["BADJSON"])]
good = [m._answers_carry({"answers": {"r": g}}, Q) for g in ({"answer": "yes"}, {"answer": "yes", "probabilities": {"yes": 0.95}}, {"answer": "yes", "probabilities": {"yes": None}}, {"answer": "no", "probabilities": {"yes": 0.0}}, {"noul": 0.3})]
print(json.dumps({"bad": bad, "good": good}))
PY
)
assert_eq "false" "$(jq -r '[.bad[]]|any|tostring' <<<"$OUT")" "no bad probability accepted ($(jq -c .bad <<<"$OUT"))"
assert_eq "true" "$(jq -r '[.good[]]|all|tostring' <<<"$OUT")" "all valid answers accepted ($(jq -c .good <<<"$OUT"))"
it "J4 MCP: a FOREIGN launcher pair on an unmatched local primary drops the ambient JEV_CA_FILE (_primary_ca == ''); a non-foreign free label keeps it"
OUT=$(python3 - "$MCP" "$HOME" <<'PY'
import importlib.util, json, os, sys
home = sys.argv[2]
prov = os.path.join(home, "prov-j4"); os.makedirs(prov, exist_ok=True)
json.dump({"version": 1, "endpoints": [{"provider_id": "other-ep", "base_url": "https://10.9.9.9:8095", "key_var": "X"}]}, open(os.path.join(prov, "jev-endpoints.json"), "w"))
os.environ.update({"CMA_PROVIDERS_DIR": prov, "JEV_BASE_URL": "https://127.0.0.1:8095", "JEV_CA_FILE": "/nonexistent/ambient-ca.pem", "JEV_STATE_DIR": os.path.join(home, "st-j4")})
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
r = {}
os.environ["CMA_JEV_ENDPOINT_ID"] = "other-ep"; r["foreign"] = m._primary_ca()
os.environ["CMA_JEV_ENDPOINT_ID"] = "free-label"; r["free"] = m._primary_ca()
print(json.dumps(r))
PY
)
assert_eq "|null" "$(jq -r '"\(.foreign)|\(.free)"' <<<"$OUT")" "foreign drops the CA (""), free label leaves it to the ambient (null) ($OUT)"
summary
