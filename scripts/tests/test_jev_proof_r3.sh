#!/usr/bin/env bash
# test_jev_proof_r3.sh - review round 3, class D: the proof-of-batch behaviours that earlier mutants showed were unguarded:
#   N2 a 429 is cooled down (60 s first step) and the cooling endpoint is skipped next call
#   N4 the gate's per-hop curl -m never exceeds what is left of the 2x total budget (asserted on the -m values the stub receives)
#   N10 the same for the MCP cascade (asserted on the timeout argument the recorder receives)
#   N12/N2-MCP 402 classified out_of_credits and 429 cooled in the MCP cascade; JEV_GATE_TIMEOUT clamp (hook timeout 5 => <= 2.4)
# EVIDENCE CLASS (11.4.289): GATE-LOGIC; stub curl / recorder transport; no real endpoint is contacted.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
MCP="$SCRIPTS_DIR/jev_mcp.py"
GATE="$SCRIPTS_DIR/jev-gate.sh"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR" "$HOME/cwd"
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"; KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
KEYP="Kp_fabricated-0123456789abcdefghijklmnopqrstuv"
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); url="" m=""
for ((i=0;i<${#args[@]};i++)); do a="${args[$i]}"; case "$a" in http*) url="$a" ;; -m) m="${args[$((i+1))]}" ;; esac; done
printf '%s\t%s\n' "$url" "$m" >> "$STUB_LOG"
code=200 sl=0
while read -r sub c ch s; do [ -n "$sub" ] && case "$url" in *"$sub"*) code="$c"; sl="${s:-0}"; break ;; esac; done < "$STUB_SCENARIO"
[ "$sl" != 0 ] && sleep "$sl"
case "$code" in rc:*) exit "${code#rc:}" ;; esac
if [ "$code" = 200 ]; then printf '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'; else printf '{"error":{"message":"stub"}}'; fi
[ "$(printf '%s ' "$@" | grep -c -- ' -w ')" -gt 0 ] && printf '\n%s' "$code"
exit 0
STUB
chmod +x "$HOME/bin/curl"
export STUB_LOG="$HOME/stub.log" STUB_SCENARIO="$HOME/scenario"
HOOK='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"
reset() { : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json" "$JEV_STATE_DIR/calibration-samples.jsonl"; }
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
gate() { local hook="$1"; shift
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$GATE" 2>/dev/null); RC=$?; }
LOCEPS='{"version":1,"endpoints":[
 {"provider_id":"l2","base_url":"http://127.0.0.2:9","model":"m","key_var":"","ca_file":"","priority":6},
 {"provider_id":"l3","base_url":"http://127.0.0.3:9","model":"m","key_var":"","ca_file":"","priority":7}]}'

it "P1 (N2). a 429 is classified rate_limited, cooled for the first step (60 s), and the cooling endpoint is skipped on the next call"
cache '{"version":1,"endpoints":[]}'; reset; echo "127.0.0.1 429" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" CMA_JEV_ENDPOINT_ID=prim
H="$JEV_STATE_DIR/endpoint-health.json"
assert_eq rate_limited "$(jq -r '.prim.reason // empty' "$H" 2>/dev/null)" "reason recorded"
d=$(( $(jq -r '.prim.until // 0' "$H" 2>/dev/null) - $(date +%s) ))
[ "$d" -ge 40 ] && [ "$d" -le 70 ] && _pass "cooldown ~60 s (${d}s)" || _fail "cooldown not ~60 s (${d}s)"
: > "$STUB_LOG"; gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" CMA_JEV_ENDPOINT_ID=prim
assert_eq 0 "$(wc -l < "$STUB_LOG" | tr -d ' ')" "cooling endpoint made no request"

it "P2 (N4). the per-hop curl -m is capped by what is left of the 2x budget (3 slow endpoints, JEV_GATE_TIMEOUT=2)"
cache "$LOCEPS"; reset; printf '127.0.0.1 rc:7 x 1.5\n127.0.0.2 rc:7 x 1.5\n127.0.0.3 rc:7 x 0\n' > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_GATE_TIMEOUT=2
lastm=$(awk -F'\t' '$1 ~ /127\.0\.0\.3/ {print $2}' "$STUB_LOG" | tail -1)
[ -n "$lastm" ] && awk -v m="$lastm" 'BEGIN{exit !(m+0 <= 1.4)}' && _pass "third hop -m=$lastm <= 1.4 (budget-capped)" || _fail "third hop -m=$lastm not budget-capped"
firstm=$(awk -F'\t' '$1 ~ /127\.0\.0\.1/ {print $2}' "$STUB_LOG" | head -1)
awk -v m="$firstm" 'BEGIN{exit !(m+0 >= 1.9 && m+0 <= 2.0)}' && _pass "first hop -m=$firstm (full per-hop timeout)" || _fail "first hop -m=$firstm"

it "P3. JEV_GATE_TIMEOUT is clamped to (hook timeout - 0.2)/2: 30 => <= 2.4 on every request; an explicit larger hook timeout lifts the clamp"
cache '{"version":1,"endpoints":[]}'; reset; echo "127.0.0.1 rc:7" > "$STUB_SCENARIO"
gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_GATE_TIMEOUT=30
m=$(cut -f2 "$STUB_LOG" | head -1); awk -v m="$m" 'BEGIN{exit !(m+0 <= 2.4001 && m+0 > 2.3)}' && _pass "clamped to $m" || _fail "-m=$m not clamped to 2.4"
reset; gate "$HOOK" JEV_BASE_URL="http://127.0.0.1:9" JEV_GATE_TIMEOUT=8 JEV_GATE_HOOK_TIMEOUT=30
m=$(cut -f2 "$STUB_LOG" | head -1); awk -v m="$m" 'BEGIN{exit !(m+0 >= 7.9)}' && _pass "hook timeout 30 allows 8 ($m)" || _fail "-m=$m"

drive() { env CMA_KEYS_FILE=/nonexistent "$@" python3 - "$MCP" <<'PY'
import importlib.util, json, sys, time, socket, urllib.error
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
calls = []
codes = {"127.0.0.1": 402, "127.0.0.2": 429, "127.0.0.3": 0}
def fake(state, questions, model=None, base=None, key=None, ca_file=None, timeout=None):
    calls.append([base, timeout])
    for h, c in codes.items():
        if h in (base or ""):
            time.sleep(float(__import__("os").environ.get("FAKE_SLEEP", "0")))
            if c: raise urllib.error.HTTPError(base, c, "x", {}, None)
            raise socket.timeout("t")
    return {"answers": {}}
m._post_systemone_one = fake
try:
    r = m._post_systemone("s", {"q": {}}); err = "OK " + ",".join(r.get("_jev_chain", []))
except Exception as e:
    err = str(e)
print(json.dumps({"calls": calls, "err": err}))
PY
}
it "P4 (N10). MCP per-hop timeout is capped by what is left of the 2x budget (3 slow hops, JEV_MCP_TIMEOUT=2)"
cache "$LOCEPS"; rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive JEV_BASE_URL="http://127.0.0.1:9" JEV_MCP_TIMEOUT=2 FAKE_SLEEP=1.8)
t3=$(jq -r '[.calls[] | select(.[0]|contains("127.0.0.3")) | .[1]] | .[0] // empty' <<<"$R")
[ -n "$t3" ] && awk -v m="$t3" 'BEGIN{exit !(m+0 <= 0.8)}' && _pass "third hop timeout=$t3 <= 0.8" || _fail "third hop timeout=$t3 ($(jq -r .err <<<"$R" | head -c 150))"
t1=$(jq -r '[.calls[] | select(.[0]|contains("127.0.0.1")) | .[1]] | .[0]' <<<"$R"); awk -v m="$t1" 'BEGIN{exit !(m+0 >= 1.9 && m+0 <= 2.0)}' && _pass "first hop timeout=$t1" || _fail "first hop timeout=$t1"

it "P5 (N12 + N2-MCP). MCP: 402 classified out_of_credits and 429 cooled with the first step (~60 s)"
rm -f "$JEV_STATE_DIR/endpoint-health.json"; R=$(drive JEV_BASE_URL="http://127.0.0.1:9" JEV_MCP_TIMEOUT=2 FAKE_SLEEP=0)
H="$JEV_STATE_DIR/endpoint-health.json"
assert_eq out_of_credits "$(jq -r '.[ "127.0.0.1:9" ].reason // empty' "$H" 2>/dev/null || true)" "402 reason (primary id is the host:port)"
d=$(( $(jq -r '.l2.until // 0' "$H" 2>/dev/null) - $(date +%s) ))
[ "$d" -ge 40 ] && [ "$d" -le 70 ] && _pass "429 cooldown ~60 s (${d}s)" || _fail "429 cooldown not ~60 s (${d}s) $(cat "$H" 2>/dev/null | head -c 200)"
summary
