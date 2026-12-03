#!/usr/bin/env bash
# test_jev_skeleton_parity.sh - J-09b F-C (operator decision 2026-12-02, DECISIONS D10): a HOSTED endpoint receives ONLY the allowlist
# skeleton of the tool input, never raw input; a LOCAL endpoint keeps receiving the raw input. Checked on the REAL request bodies:
#   * jev-gate.sh (curl stub records the -d body) and opencode-jev-plugin.js (fetch mock records the body);
#   * for every command in fixtures/jev_skeleton_cases.tsv (command<TAB>secret) plus structured tool inputs: the hosted body carries
#     NO occurrence of the secret, and the gate's skeleton text == the plugin's skeleton text (one skeleton, two implementations);
#   * control needle: the same input sent to a LOCAL endpoint DOES carry the secret (so the instrument can see a leak).
# jev_mcp.py (jev_ask state + question + option labels, jev_recommend_tier task description) is covered at the end of this file:
# its hosted request bodies carry only the gate's own skeleton (the MCP extracts and runs the gate's _SKEL_PY - one redaction), a
# LOCAL endpoint still gets the full payload, and with no skeleton available the hosted call is refused (nothing sent).
# EVIDENCE CLASS (11.4.289): GATE-LOGIC test (doubles for curl / fetch). All secrets are fabricated.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
GATE="${JEV_GATE_UNDER_TEST:-$SCRIPTS_DIR/jev-gate.sh}"
PLUGIN_TEST="$TESTS_DIR/jev_plugin_origin_test.mjs"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR" "$HOME/cwd" "$HOME/plughome" "$HOME/plugstate"
: > "$HOME/nokeys"; printf '{"version":1,"endpoints":[]}' > "$HOME/prov/jev-endpoints.json"
KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); url=""
for ((i=0;i<${#args[@]};i++)); do a="${args[$i]}"
  case "$a" in http*) url="$a" ;; -d) printf '%s\n' "${args[$((i+1))]}" >> "$STUB_BODIES" ;; esac
done
printf '%s\n200' '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'
STUB
chmod +x "$HOME/bin/curl"
export STUB_BODIES="$HOME/bodies.log"
HOSTED=https://api.typesafe.ai; LOCAL=http://127.0.0.1:9

gate_state() { # <base> <hook-json> -> the state text of the request body ("" when no request)
  : > "$STUB_BODIES"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json"
  (cd "$HOME/cwd" && printf '%s' "$2" | env -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
     JEV_CALIBRATION_SAMPLE_N=0 JEV_CASCADE=off JEV_BASE_URL="$1" TYPESAFE_API_KEY="$KEYT" bash "$GATE" >/dev/null 2>&1)
  head -n1 "$STUB_BODIES" | jq -r '.state // empty' 2>/dev/null
}
plugin_state() { # <base> <args-json> [tool]
  env -u JEV_API_KEY -u LLMCTL_API_KEY -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u CMA_JEV_TRUSTED_ORIGINS -u JEV_GATE -u JEV_MODE -u JEV_GATE_FAIL -u JEV_TEST_BODY -u JEV_TEST_STATUS \
     HOME="$HOME/plughome" JEV_TEST_SCRATCH_HOME="$HOME/plughome" JEV_STATE_DIR="$HOME/plugstate" CMA_KEYS_FILE="$HOME/no-such-keys.sh" CMA_JEV_KEY_FILES="$HOME/nokeys" \
     CMA_PROVIDERS_DIR="$HOME/prov" JEV_BASE_URL="$1" TYPESAFE_API_KEY="$KEYT" JEV_TEST_ARGS="$2" JEV_TEST_TOOL="${3:-Bash}" JEV_TEST_CAPTURE_STATE=1 \
     node "$PLUGIN_TEST" 2>&1 | tail -n1 | jq -r '.calls[0].state // empty' 2>/dev/null
}
HAVE_NODE=1; command -v node >/dev/null 2>&1 || HAVE_NODE=0

it "control needle: a LOCAL endpoint receives the raw input (the instrument sees a secret when one is sent)"
SECRET="Qx7needleSecretValue"
J=$(jq -cn --arg c "curl -u alice:$SECRET http://x" '{tool_name:"Bash",tool_input:{command:$c}}')
assert_eq 1 "$(gate_state "$LOCAL" "$J" | grep -c "$SECRET")" "gate local request carries the raw command"
if [ "$HAVE_NODE" = 1 ]; then
  assert_eq 1 "$(plugin_state "$LOCAL" "$(jq -cn --arg c "curl -u alice:$SECRET http://x" '{command:$c}')" | grep -c "$SECRET")" "plugin local request carries the raw command"
fi

it "F-C: a HOSTED request carries no secret from any shared command, and the gate and plugin skeletons are identical"
bad=0 diffs=0 n=0
while IFS=$'\t' read -r cmd secret; do
  [ -n "$cmd" ] || continue
  n=$((n+1))
  J=$(jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')
  g=$(gate_state "$HOSTED" "$J")
  if [ -z "$g" ] || printf '%s' "$g" | grep -qF -- "$secret"; then bad=$((bad+1)); echo "    gate leaked/empty: $cmd" >&2; fi
  if [ "$HAVE_NODE" = 1 ]; then
    p=$(plugin_state "$HOSTED" "$(jq -cn --arg c "$cmd" '{command:$c}')")
    if [ -z "$p" ] || printf '%s' "$p" | grep -qF -- "$secret"; then bad=$((bad+1)); echo "    plugin leaked/empty: $cmd" >&2; fi
    [ "$g" = "$p" ] || { diffs=$((diffs+1)); echo "    skeleton differs for: $cmd" >&2; printf '      gate:   %s\n      plugin: %s\n' "$g" "$p" >&2; }
  fi
done < "$TESTS_DIR/fixtures/jev_skeleton_cases.tsv"
assert_eq 0 "$bad" "no hosted request leaks a secret, none is empty ($n commands)"
assert_eq 0 "$diffs" "gate skeleton == plugin skeleton for every command"
[ "$n" -ge 50 ] && _pass "instrument read $n cases" || _fail "instrument read $n cases"

it "F-C: structured (non-command) tool input - shapes only, identical in gate and plugin; no value leaks"
cases=(
 '{"file_path":"/home/bob/secret-project/Qx7leak.txt","content":"Qx7contentSecret"}'
 '{"url":"https://user:Qx7urlpw@evil.example:8443/p?token=Qx7tok","method":"POST"}'
 '{"command":"ls","description":"Qx7descSecret","timeout":5000,"run_in_background":false,"extra":null}'
 '{"edits":[{"old":"Qx7old","new":"Qx7new"},{"old":"a","new":"b"}],"nested":{"a":{"b":{"c":"Qx7deep"}}}}'
 '{"Weird Key":"Qx7weirdkey","1":"Qx7numkey","path":"relative/Qx7dir/file.txt"}'
)
for a in "${cases[@]}"; do
  J=$(jq -cn --argjson a "$a" '{tool_name:"Write",tool_input:$a}')
  g=$(gate_state "$HOSTED" "$J")
  leak=$(printf '%s' "$g" | grep -o 'Qx7[A-Za-z]*' | head -n1)
  assert_eq "" "$leak" "gate: no Qx7 value in hosted state for $a"
  [ -n "$g" ] && _pass "gate sent a skeleton" || _fail "gate sent nothing for $a"
  if [ "$HAVE_NODE" = 1 ]; then
    p=$(plugin_state "$HOSTED" "$a" Write)
    assert_eq "$g" "$p" "plugin skeleton == gate skeleton for $a"
  fi
done

it "F-C: a long input (> 4096 chars) is cut BEFORE the skeleton in both components (identical, bounded, no tail leak)"
LONG=$(head -c 6000 /dev/zero | tr '\0' 'a')"Qx7tailSecret"
J=$(jq -cn --arg c "echo $LONG" '{tool_name:"Bash",tool_input:{command:$c}}')
g=$(gate_state "$HOSTED" "$J"); assert_eq "" "$(printf '%s' "$g" | grep -o 'Qx7tailSecret')" "gate: tail not sent"
[ "$HAVE_NODE" = 1 ] && assert_eq "$g" "$(plugin_state "$HOSTED" "$(jq -cn --arg c "echo $LONG" '{command:$c}')")" "plugin == gate"

it "F-C: a LOCAL endpoint gets head+tail of an input over 12000 chars (the tail IS sent, marker present); a UTF-8 cut never empties a hosted skeleton"
LL=$(head -c 14000 /dev/zero | tr '\0' 'a')"Qx7tailLocal"
JL=$(jq -cn --arg c "echo $LL" '{tool_name:"Bash",tool_input:{command:$c}}')
gl=$(gate_state "$LOCAL" "$JL")
assert_eq 1 "$(printf '%s' "$gl" | grep -c 'Qx7tailLocal')" "gate local: the TAIL of a long input reaches the endpoint"
assert_eq 1 "$(printf '%s' "$gl" | grep -c 'TRUNCATED')" "gate local: truncation marker present"
UT=$(python3 -c "print('echo ' + 'a'*4093 + '\u00e9\u00e9\u00e9')")
JU=$(jq -cn --arg c "$UT" '{tool_name:"Bash",tool_input:{command:$c}}')
[ -n "$(gate_state "$HOSTED" "$JU")" ] && _pass "hosted skeleton produced for multibyte input at the 4096 boundary" || _fail "hosted skeleton empty for multibyte input at the 4096 boundary"

it "F-C: a LOCAL cascade hop keeps the raw input while a HOSTED hop in the same cascade gets the skeleton (per hop, not per run)"
printf '%s' '{"version":1,"endpoints":[{"provider_id":"jev-local","base_url":"http://127.0.0.1:9","model":"m","key_var":"","ca_file":"","priority":1},{"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":2}]}' > "$HOME/prov/jev-endpoints.json"
# make the local hop fail so the hosted hop is asked as well
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); url="" body=""
for ((i=0;i<${#args[@]};i++)); do a="${args[$i]}"
  case "$a" in http*) url="$a" ;; -d) body="${args[$((i+1))]}" ;; esac
done
printf '%s\t%s\n' "$url" "$body" >> "$STUB_BODIES"
case "$url" in *127.0.0.1*) printf '\n500'; exit 0 ;; esac
printf '%s\n200' '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'
STUB
: > "$STUB_BODIES"
J=$(jq -cn --arg c "curl -u alice:$SECRET http://x" '{tool_name:"Bash",tool_input:{command:$c}}')
(cd "$HOME/cwd" && printf '%s' "$J" | env -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u JEV_BASE_URL PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
   JEV_CALIBRATION_SAMPLE_N=0 JEV_BASE_URL="http://127.0.0.1:9" TYPESAFE_API_KEY="$KEYT" bash "$GATE" >/dev/null 2>&1)
assert_eq 1 "$(grep -c "^http://127.0.0.1:9.*$SECRET" "$STUB_BODIES")" "local hop saw the raw command"
assert_eq 1 "$(grep -c '^https://api.typesafe.ai' "$STUB_BODIES")" "the hosted hop was asked (instrument sees it)"
assert_eq 0 "$(grep '^https://api.typesafe.ai' "$STUB_BODIES" | grep -c "$SECRET")" "hosted hop never saw the secret"

# ---------------------------------------------------------------------------------------------------------------------------
# J-09b T2: jev_mcp.py - the MCP server sends only the skeleton to a HOSTED endpoint (the real jev_mcp.py is imported; only _open,
# the network call, is replaced by a recorder; the request body is what urllib would have put on the wire).
MCP="$SCRIPTS_DIR/jev_mcp.py"
# the section above replaced the curl stub with a tab-separated recorder that fails the local hop: restore the plain recorder
# that gate_state() reads, and an empty endpoint cache
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); url=""
for ((i=0;i<${#args[@]};i++)); do a="${args[$i]}"
  case "$a" in http*) url="$a" ;; -d) printf '%s\n' "${args[$((i+1))]}" >> "$STUB_BODIES" ;; esac
done
printf '%s\n200' '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'
STUB
chmod +x "$HOME/bin/curl"; : > "$STUB_BODIES"
printf '{"version":1,"endpoints":[]}' > "$HOME/prov/jev-endpoints.json"
mcp_drive() { # <scripts-dir-with-jev_mcp.py> <scenario> [env...] -> one JSON line {bodies:[{url,body}],result|err}
  local dir="$1" scen="$2"; shift 2
  env -i PATH="$PATH" HOME="$HOME/mcphome" JEV_STATE_DIR="$HOME/mcpstate" CMA_PROVIDERS_DIR="$HOME/prov" CMA_KEYS_FILE=/nonexistent \
     CMA_JEV_KEY_FILES="$HOME/nokeys" TYPESAFE_API_KEY="$KEYT" JEV_MCP_TIMEOUT=2 SCEN="$scen" "$@" python3 -I - "$dir/jev_mcp.py" <<'PY'
import importlib.util, io, json, os, sys, urllib.error
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
bodies = []
class R(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self, *a): return False
def fake_open(req, timeout, ca_file=None):
    b = json.loads(req.data)
    bodies.append({"url": req.full_url, "body": b})
    if "127.0.0.1:9" in req.full_url and os.environ.get("LOCAL_FAILS"):
        raise urllib.error.HTTPError(req.full_url, 500, "x", {}, None)
    ans = {}
    for name, q in b["questions"].items():
        crit = q.get("criteria") or {}
        ans[name] = {"choice": next(iter(crit))} if q["type"] == "choice" else {"noul": 0.5}
    return R(json.dumps({"answers": ans}).encode())
m._open = fake_open
sc = os.environ["SCEN"]
CAN = "Qx7mcpCanary"
TOOLSHAPE = 'tool=Bash input={"command":"curl -u alice:%sPW http://x"} note=%sNOTE' % (CAN, CAN)
if os.environ.get("FORCE_SKEL_BOOM"):   # drive the skeleton-build EXCEPTION path deterministically (no test-only switch in the code)
    def _boom(*_a, **_k):
        raise RuntimeError("skeleton_unavailable: forced by the test")
    m._skeleton = _boom
out = {}
try:
    if sc == "ask":
        out["result"] = m._tool_jev_ask({"state": "db password is %sSTATE" % CAN, "question": "may I use %sQUESTION?" % CAN, "options": ["allow-%sOPT" % CAN, "deny"]})
    elif sc == "ask_noul":
        out["result"] = m._tool_jev_ask({"state": "token %sSTATE" % CAN, "question": "is %sQUESTION safe?" % CAN})
    elif sc == "tier":
        out["result"] = m._tool_jev_recommend_tier({"task_description": "rotate key %sTASK in prod" % CAN, "risk_hint": "high %sHINT" % CAN})
    elif sc == "explicit":   # a routes.json-style explicit base/key goes through the same chokepoint
        out["result"] = m._post_systemone("secret %sSTATE" % CAN, {"ask": {"type": "noul", "instructions": "q %sQ" % CAN, "criteria": {"true": "yes"}}}, base="https://api.typesafe.ai", key="k")
    elif sc == "direct_raw":  # the transport itself refuses a raw state for a non-local base
        out["result"] = m._post_systemone_one("secret %sSTATE" % CAN, {}, None, "https://api.typesafe.ai", "k")
    elif sc == "ask_toolshape":  # the REAL jev_ask state shape is tool=-prefixed, so the transport's startswith("tool=") bar
        # does NOT catch a raw one: only the skeleton builder stands between this state and a hosted origin.
        out["result"] = m._tool_jev_ask({"state": TOOLSHAPE, "question": "may I run %sQUESTION?" % CAN, "options": ["allow-%sOPT" % CAN, "deny"]})
except Exception as exc:
    out["err"] = str(exc)
out["bodies"] = bodies
print(json.dumps(out))
PY
}
mkdir -p "$HOME/mcphome" "$HOME/mcpstate"
printf '{"version":1,"endpoints":[]}' > "$HOME/prov/jev-endpoints.json"
CAN=Qx7mcpCanary

it "T2 control needle: the MCP sends a LOCAL endpoint the full payload (state, question and option label all carry the canary)"
R=$(mcp_drive "$SCRIPTS_DIR" ask JEV_BASE_URL="$LOCAL")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$R")" "one request reached the local endpoint"
assert_eq 1 "$(jq -r '.bodies[0].body.state | contains("Qx7mcpCanarySTATE")' <<<"$R" | grep -c true)" "local state is raw"
assert_eq 1 "$(jq -r '.bodies[0].body.questions.ask.instructions | contains("Qx7mcpCanaryQUESTION")' <<<"$R" | grep -c true)" "local question is raw"
assert_eq 1 "$(jq -r '.bodies[0].body.questions.ask.criteria | keys | any(contains("Qx7mcpCanaryOPT"))' <<<"$R" | grep -c true)" "local option label is raw"

it "T2: jev_ask to a HOSTED endpoint - the canary is in NO part of the request body; the answer maps back to the caller's own option"
R=$(mcp_drive "$SCRIPTS_DIR" ask JEV_BASE_URL="$HOSTED")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$R")" "one request reached the hosted endpoint (instrument sees it)"
assert_eq 0 "$(jq -r '.bodies[0].body | tostring' <<<"$R" | grep -c "$CAN")" "no canary anywhere in the hosted body"
assert_eq "allow-${CAN}OPT" "$(jq -r '.result.answer' <<<"$R")" "positional answer opt1 is mapped back to the caller's first option"
case "$(jq -r '.bodies[0].body.state' <<<"$R")" in tool=jev_ask*"options: <arr:2>"*) _pass "hosted state is the skeleton (tool= + shapes)" ;; *) _fail "hosted state is the skeleton" "$(jq -r '.bodies[0].body.state' <<<"$R")" ;; esac
it "T2: jev_ask (noul) to a HOSTED endpoint carries no canary either"
R=$(mcp_drive "$SCRIPTS_DIR" ask_noul JEV_BASE_URL="$HOSTED")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$R")" "one hosted request"
assert_eq 0 "$(jq -r '.bodies[0].body | tostring' <<<"$R" | grep -c "$CAN")" "no canary in the hosted noul body"
it "T2: jev_recommend_tier to a HOSTED endpoint - neither the task description nor a free-text risk_hint leaves; a LOCAL endpoint gets both"
R=$(mcp_drive "$SCRIPTS_DIR" tier JEV_BASE_URL="$HOSTED")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$R")" "one hosted request"
assert_eq 0 "$(jq -r '.bodies[0].body | tostring' <<<"$R" | grep -c "$CAN")" "no canary in the hosted tier body"
RL=$(mcp_drive "$SCRIPTS_DIR" tier JEV_BASE_URL="$LOCAL")
assert_eq 1 "$(jq -r '.bodies[0].body.state | contains("Qx7mcpCanaryTASK")' <<<"$RL" | grep -c true)" "local tier state carries the task (control needle)"
it "T2: an explicit base/key (the routes.json path) is redacted for a hosted base too"
R=$(mcp_drive "$SCRIPTS_DIR" explicit JEV_BASE_URL="$LOCAL")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$R")" "one request"
assert_eq 0 "$(jq -r '.bodies[0].body | tostring' <<<"$R" | grep -c "$CAN")" "no canary in the explicit-hosted body"
it "T2: the transport itself refuses a raw (non-skeleton) state for a non-local base"
R=$(mcp_drive "$SCRIPTS_DIR" direct_raw JEV_BASE_URL="$LOCAL")
assert_eq 0 "$(jq -r '.bodies | length' <<<"$R")" "nothing was sent"
case "$(jq -r '.err // ""' <<<"$R")" in skeleton_unavailable*) _pass "refused with skeleton_unavailable" ;; *) _fail "refused with skeleton_unavailable" "$(jq -r '.err // ""' <<<"$R")" ;; esac

it "T2: a tool=-shaped RAW state (the REAL jev_ask state shape) is skeletonised for a HOSTED endpoint; a LOCAL endpoint gets it raw"
# Review finding (J-09b, test-instrumentation minor): the transport's only bar is startswith("tool=") and the real state shape ALREADY
# starts with tool=, so a raw state is not caught there - only the skeleton builder stands between it and a hosted origin. This case
# exercises that real shape instead of a "secret ..." string the transport would refuse on its own.
R=$(mcp_drive "$SCRIPTS_DIR" ask_toolshape JEV_BASE_URL="$HOSTED")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$R")" "one request reached the hosted endpoint (instrument sees it)"
assert_eq 0 "$(jq -r '.bodies[0].body | tostring' <<<"$R" | grep -c "$CAN")" "no canary anywhere in the hosted body of a tool=-shaped raw state"
case "$(jq -r '.bodies[0].body.state' <<<"$R")" in tool=jev_ask*) _pass "the hosted state is the skeleton, in the gate's own tool= form" ;; *) _fail "the hosted state is the skeleton, in the gate's own tool= form" "$(jq -r '.bodies[0].body.state' <<<"$R")" ;; esac
RL=$(mcp_drive "$SCRIPTS_DIR" ask_toolshape JEV_BASE_URL="$LOCAL")
assert_eq 1 "$(jq -r '.bodies[0].body.state | contains("Qx7mcpCanaryPW")' <<<"$RL" | grep -c true)" "control needle: the local endpoint still receives the raw tool=-shaped state"

it "T2: the skeleton-build EXCEPTION path FAILS CLOSED for a tool=-shaped state (nothing reaches the hosted origin); the local endpoint is still served"
R=$(mcp_drive "$SCRIPTS_DIR" ask_toolshape JEV_BASE_URL="$HOSTED" FORCE_SKEL_BOOM=1)
assert_eq 0 "$(jq -r '.bodies | length' <<<"$R")" "no request reached the hosted endpoint when the skeleton cannot be built"
case "$(jq -r '.err // ""' <<<"$R")" in skeleton_unavailable*) _pass "hosted call refused with skeleton_unavailable (fail closed, never raw)" ;; *) _fail "hosted call refused with skeleton_unavailable (fail closed, never raw)" "$(jq -r '.err // ""' <<<"$R")" ;; esac
RL=$(mcp_drive "$SCRIPTS_DIR" ask_toolshape JEV_BASE_URL="$LOCAL" FORCE_SKEL_BOOM=1)
assert_eq 1 "$(jq -r '.bodies | length' <<<"$RL")" "the local endpoint is still served when the skeleton cannot be built"
assert_eq 1 "$(jq -r '.bodies[0].body.state | contains("Qx7mcpCanaryPW")' <<<"$RL" | grep -c true)" "control needle: the local raw payload is intact"

it "T2 paired mutants (the tests above must be able to FAIL): swallowing the skeleton-build failure LEAKS a tool=-shaped raw state; removing the transport bar lets a raw state through"
# Exact-string mutants applied to a private COPY of the server (the working tree is never touched); a stale anchor is a hard error.
mut_copy() { # <dest> -> a runnable copy of jev_mcp.py (no jev-gate.sh needed: the skeleton build is forced to raise)
  mkdir -p "$1/providers"; cp "$SCRIPTS_DIR/jev_mcp.py" "$SCRIPTS_DIR/http_noredirect.py" "$1/"
  cp "$SCRIPTS_DIR/providers/jev.json" "$1/providers/jev.json"
}
mut_apply() { # <file> <old> <new>  (exactly one occurrence, else exit 3 - never a silent no-op)
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); s = p.read_text(encoding="utf-8"); old, new = sys.argv[2], sys.argv[3]
if s.count(old) != 1:
    sys.stderr.write("stale anchor: %d occurrences\n" % s.count(old)); raise SystemExit(3)
p.write_text(s.replace(old, new), encoding="utf-8")
PY
}
CTL="$HOME/mutctl"; mut_copy "$CTL"                                        # control: the unmutated copy refuses
assert_eq 0 "$(mcp_drive "$CTL" ask_toolshape JEV_BASE_URL="$HOSTED" FORCE_SKEL_BOOM=1 | jq -r '.bodies | length')" "CONTROL: the unmutated copy sends nothing when the skeleton cannot be built"
MI="$HOME/mut1"; mut_copy "$MI"                                            # mutant (i): swallow the build failure, keep the startswith bar
mut_apply "$MI/jev_mcp.py" '        state, questions, unmap = (hosted or _hosted_default(state, questions))()' '        try:
            state, questions, unmap = (hosted or _hosted_default(state, questions))()
        except RuntimeError:
            pass' || _fail "mutant (i) anchor not found (stale test)"
RM=$(mcp_drive "$MI" ask_toolshape JEV_BASE_URL="$HOSTED" FORCE_SKEL_BOOM=1)
assert_eq 1 "$(jq -r '.bodies | length' <<<"$RM")" "mutant (i) IS killed: the swallowed failure now sends a request the suite's refusal assertion would FAIL on"
assert_eq 1 "$(jq -r '.bodies[0].body | tostring' <<<"$RM" | grep -c "$CAN")" "mutant (i) IS killed: the tool=-shaped RAW state (canary included) reaches the hosted origin"
MJ="$HOME/mut2"; mut_copy "$MJ"                                            # mutant (ii): drop the transport's skeleton bar
mut_apply "$MJ/jev_mcp.py" 'if not _host_is_local(base) and not str(state).startswith("tool="):' 'if False:' || _fail "mutant (ii) anchor not found (stale test)"
assert_eq 1 "$(mcp_drive "$MJ" direct_raw JEV_BASE_URL="$LOCAL" | jq -r '.bodies | length')" "mutant (ii) IS killed: without the transport bar a raw non-tool= state is sent (the direct-raw assertion would FAIL)"

it "T2: MCP skeleton == gate skeleton for the same object (one redaction, two callers)"
R=$(mcp_drive "$SCRIPTS_DIR" ask JEV_BASE_URL="$HOSTED")
GJ=$(jq -cn --arg s "db password is ${CAN}STATE" --arg q "may I use ${CAN}QUESTION?" '{tool_name:"jev_ask",tool_input:{state:$s,question:$q,options:["allow-Qx7mcpCanaryOPT","deny"]}}')
assert_eq "$(gate_state "$HOSTED" "$GJ")" "$(jq -r '.bodies[0].body.state' <<<"$R")" "identical skeleton text"

it "T2: with NO skeleton program available the hosted call is refused (nothing sent), the local endpoint still works"
SCR="$HOME/noskel"; mkdir -p "$SCR/providers"; cp "$SCRIPTS_DIR/jev_mcp.py" "$SCRIPTS_DIR/http_noredirect.py" "$SCR/"   # no jev-gate.sh next to it
cp "$SCRIPTS_DIR/providers/jev.json" "$SCR/providers/jev.json"   # the shipped pins stay (the hosted key must still resolve, so the refusal is the skeleton's)
R=$(mcp_drive "$SCR" ask JEV_BASE_URL="$HOSTED")
assert_eq 0 "$(jq -r '.bodies | length' <<<"$R")" "no hosted request without a skeleton"
case "$(jq -r '.err // ""' <<<"$R")" in *skeleton_unavailable*) _pass "error names skeleton_unavailable" ;; *) _fail "error names skeleton_unavailable" "$(jq -r '.err // ""' <<<"$R")" ;; esac
RL=$(mcp_drive "$SCR" ask JEV_BASE_URL="$LOCAL")
assert_eq 1 "$(jq -r '.bodies | length' <<<"$RL")" "the local endpoint is still served without a skeleton program"

it "T2: a LOCAL hop that fails cascades to a HOSTED hop: local got the raw payload, hosted got the skeleton only (per hop)"
printf '%s' '{"version":1,"endpoints":[{"provider_id":"jev-local","base_url":"http://127.0.0.1:9","model":"m","key_var":"","ca_file":"","priority":1},{"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":2}]}' > "$HOME/prov/jev-endpoints.json"
R=$(mcp_drive "$SCRIPTS_DIR" ask JEV_BASE_URL="http://127.0.0.1:9" LOCAL_FAILS=1)
assert_eq 2 "$(jq -r '.bodies | length' <<<"$R")" "local then hosted hop (instrument sees both)"
assert_eq 1 "$(jq -r '[.bodies[] | select(.url|contains("127.0.0.1")) | .body | tostring | select(contains("Qx7mcpCanary"))] | length' <<<"$R")" "local hop carried the canary (raw)"
assert_eq 0 "$(jq -r '[.bodies[] | select(.url|contains("typesafe")) | .body | tostring | select(contains("Qx7mcpCanary"))] | length' <<<"$R")" "hosted hop carried no canary"
printf '{"version":1,"endpoints":[]}' > "$HOME/prov/jev-endpoints.json"
summary
