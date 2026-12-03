#!/usr/bin/env bash
# test_jev_mcp_r1.sh - review round 1 of the J-02 hotfix for scripts/jev_mcp.py: F1 key VALUE bound to the first origin it is
# released to (the registration env that sets TYPESAFE_API_KEY == JEV_API_KEY == the OpenRouter key must not reach
# api.typesafe.ai), F9 an unresolved key on a hosted hop is no_key (nothing sent, no cooldown), F10 per-hop timeout capped
# by the 2x total budget.
# EVIDENCE CLASS (constitution 11.4.289): GATE-LOGIC tests. F1/F9 import the REAL jev_mcp.py and replace ONLY the transport
# (_post_systemone_one) with a recorder - they prove which (origin, key) pairs the cascade logic chooses, nothing about a real
# endpoint. F10 drives the REAL urllib transport against local loopback sockets that accept and never answer.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
MCP="$SCRIPTS_DIR/jev_mcp.py"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/prov" "$JEV_STATE_DIR"
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"; KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
: > "$HOME/nokeys"; printf 'TYPESAFE_API_KEY=%s\n' "$KEYT" > "$HOME/ts.env"; chmod 600 "$HOME/ts.env"
cat > "$HOME/prov/jev-endpoints.json" <<'J'
{"version":1,"endpoints":[
 {"provider_id":"jev-openrouter","base_url":"https://openrouter.ai/api","model":"m","key_var":"OPENROUTER_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":8}]}
J
# drive <env...> : runs the cascade with the transport replaced by a recorder; prints JSON {calls:[[base,key],..], err:"..."}
drive() {
  env CMA_KEYS_FILE=/nonexistent "$@" python3 - "$MCP" <<'PY'
import importlib.util, json, sys, urllib.error
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
calls = []
def fake(state, questions, model=None, base=None, key=None, ca_file=None, timeout=None):
    calls.append([base, key])
    if "openrouter" in (base or "") or "127.0.0.1" in (base or ""):
        raise urllib.error.HTTPError(base, 402, "x", {}, None)
    return {"answers": {}}
m._post_systemone_one = fake
err = ""
try:
    r = m._post_systemone("s", {"q": {}})
    err = "OK " + ",".join(r.get("_jev_chain", []))
except Exception as e:
    err = str(e)
print(json.dumps({"calls": calls, "err": err}))
PY
}
leaks() { jq -r --arg k "$2" '[.calls[] | select(.[0]|contains($ENV.ORIGIN)) | select(.[1]==$k)] | length' <<<"$1" ; }

it "F1. registration env (JEV_API_KEY == TYPESAFE_API_KEY == the OpenRouter key): OpenRouter key never reaches api.typesafe.ai"
R=$(drive JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY="$KEYO" TYPESAFE_API_KEY="$KEYO" CMA_JEV_KEY_FILES="$HOME/nokeys")
assert_eq 0 "$(jq -r --arg k "$KEYO" '[.calls[] | select(.[0]|contains("typesafe")) | select(.[1]==$k)] | length' <<<"$R")" "KEYO never sent to typesafe"
assert_eq 0 "$(jq -r '[.calls[] | select(.[0]|contains("typesafe"))] | length' <<<"$R")" "typesafe hop made no request at all"
case "$(jq -r .err <<<"$R")" in *"jev-typesafe:no_key"*) _pass "chain shows jev-typesafe:no_key" ;; *) _fail "chain" "$(jq -r .err <<<"$R")" ;; esac
assert_eq 1 "$(jq -r --arg k "$KEYO" '[.calls[] | select(.[0]|contains("openrouter")) | select(.[1]==$k)] | length' <<<"$R")" "primary used its JEV_API_KEY"
it "F1b. a distinct TYPESAFE key from a key file IS used (env mirror of JEV_API_KEY ignored)"
R=$(drive JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY="$KEYO" TYPESAFE_API_KEY="$KEYO" CMA_JEV_KEY_FILES="$HOME/ts.env")
assert_eq 1 "$(jq -r --arg k "$KEYT" '[.calls[] | select(.[0]|contains("typesafe")) | select(.[1]==$k)] | length' <<<"$R")" "typesafe got KEYT"
assert_eq 0 "$(jq -r --arg k "$KEYO" '[.calls[] | select(.[0]|contains("typesafe")) | select(.[1]==$k)] | length' <<<"$R")" "KEYO not at typesafe"
it "F1c. the same key VALUE found in a key file for a second origin is still refused"
printf 'TYPESAFE_API_KEY=%s\n' "$KEYO" > "$HOME/same.env"; chmod 600 "$HOME/same.env"
R=$(drive JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY="$KEYO" CMA_JEV_KEY_FILES="$HOME/same.env")
assert_eq 0 "$(jq -r '[.calls[] | select(.[0]|contains("typesafe"))] | length' <<<"$R")" "no request to the second origin"

it "F9. hosted hop with an unresolved key: no_key, nothing sent (no 'Bearer local'), no cooldown written"
rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive JEV_BASE_URL="http://127.0.0.1:9" CMA_JEV_KEY_FILES="$HOME/nokeys")
assert_eq 0 "$(jq -r '[.calls[] | select(.[0]|contains("typesafe") or contains("openrouter"))] | length' <<<"$R")" "no hosted request without a key"
case "$(jq -r .err <<<"$R")" in *"jev-typesafe:no_key"*) _pass "chain shows no_key" ;; *) _fail "chain" "$(jq -r .err <<<"$R")" ;; esac
if [ -e "$JEV_STATE_DIR/endpoint-health.json" ] && jq -e '."jev-typesafe" or ."jev-openrouter"' "$JEV_STATE_DIR/endpoint-health.json" >/dev/null 2>&1; then _fail "cooldown written for a keyless hop"; else _pass "no cooldown written"; fi

it "F10. per-hop timeout is capped by the 2x total budget (3 hanging loopback endpoints, t=1 => < 2.5s)"
python3 - "$MCP" <<'PY'
import importlib.util, json, os, socket, sys, threading, time, tempfile
d = os.environ["CMA_PROVIDERS_DIR"]
socks = []
for _ in range(3):
    s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(16); socks.append(s)
    def acc(s=s):
        held = []
        while True:
            try: held.append(s.accept()[0])
            except OSError: return
    threading.Thread(target=acc, daemon=True).start()
ports = [s.getsockname()[1] for s in socks]
json.dump({"version": 1, "endpoints": [
    {"provider_id": "h%d" % i, "base_url": "http://127.0.0.1:%d" % ports[i], "model": "m", "key_var": "", "ca_file": "", "priority": i}
    for i in (1, 2)]}, open(os.path.join(d, "jev-endpoints.json"), "w"))
os.environ.update(JEV_BASE_URL="http://127.0.0.1:%d" % ports[0], JEV_MCP_TIMEOUT="1", CMA_KEYS_FILE="/nonexistent")
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
t0 = time.time()
try: m._post_systemone("s", {"q": {}})
except Exception: pass
el = time.time() - t0
open(os.path.join(d, "elapsed"), "w").write("%.2f" % el)
PY
EL=$(cat "$HOME/prov/elapsed" 2>/dev/null || echo 99)
if awk -v e="$EL" 'BEGIN{exit !(e<2.5)}'; then _pass "elapsed ${EL}s < 2.5x t"; else _fail "elapsed ${EL}s >= 2.5x t (hop timeouts not capped by the budget)"; fi
summary
