#!/usr/bin/env bash
# test_jev_models_shape.sh - unit / gate-logic class (§11.4.289(C)): the jev_models MCP tool reads a /v1/models body.
#
# What it proves (and what it does NOT):
#   * It drives the REAL call site _tool_jev_models (and the MCP tools/call path through _handle), not only a helper:
#     the endpoint, key resolver, CA lookup and the HTTP opener are replaced IN-PROCESS by a canned-body opener.
#     That makes this a gate-logic test of the parser + call site. It is NOT evidence that the live endpoint serves
#     any particular shape: the live-shape record is produced by scripts/tests/live/jev_models_live_shape.sh (§11.4.289(D)).
#   * Recognised shapes: OpenAI {"data":[{"id":..}]} and TypeSafe {"models":[{"name":..}]}.
#   * An UNRECOGNISED body is an explicit error naming top-level key NAMES only (never values), never a silent []
#     (§11.4.201(6) false null). A recognised but empty list is the only way to get models == [].
#   * Both keys present: the first NON-EMPTY recognised list wins, the other key is reported as ignored.
#   * Non-string / empty / blank / over-long ids and non-object items are dropped and COUNTED.
#   * The number of ids is capped (a computed constant) and the truncation is COUNTED; an over-size body is an error.
#   * One end-to-end leg drives the real opener against the loopback fixture server (fixtures/jev_server.py) serving
#     the TypeSafe shape; that server is gate-logic class too (§11.4.289(I)).
# No network beyond 127.0.0.1, no key read, HOME never set, nothing written outside a mktemp -d directory.
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)" || exit 2
trap 'rm -rf -- "${T:?}"' EXIT
mkdir -p "$T/providers" "$T/state"

PORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
CMA_JEV_FIXTURE_MODELS="jev-latest,jev-preview" CMA_JEV_FIXTURE_MODELS_SHAPE=typesafe \
  python3 -I "$D/tests/fixtures/jev_server.py" "$PORT" >/dev/null 2>&1 &
FIX_PID=$!
trap 'kill "$FIX_PID" 2>/dev/null; rm -rf -- "${T:?}"' EXIT
for _ in $(seq 1 50); do
  python3 -I -c 'import sys,urllib.request; urllib.request.urlopen("http://127.0.0.1:%s/healthz" % sys.argv[1], timeout=1)' "$PORT" >/dev/null 2>&1 && break
  sleep 0.1
done

env -i PATH="$PATH" CMA_PROVIDERS_DIR="$T/providers" JEV_STATE_DIR="$T/state" FIXPORT="$PORT" \
  python3 -I - "$D" <<'PY'
import io, json, os, sys, subprocess, importlib.util
D = sys.argv[1]
spec = importlib.util.spec_from_file_location("jev_mcp", D + "/jev_mcp.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

class Resp(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self, *a): return False

BODY = {"b": b"{}"}
SEEN = []
def fake_open(req, timeout, ca=None):
    SEEN.append(req.full_url)
    return Resp(BODY["b"])
m._endpoint = lambda: "https://fixture.invalid"
m._resolve_hop_key = lambda *a, **k: ""
m._primary_kvar = lambda: ""
m._primary_ca = lambda: None
m._open = fake_open

fails = 0; passes = 0
def ok(cond, label, detail=""):
    global fails, passes
    if cond:
        passes += 1; print("PASS", label)
    else:
        fails += 1; print("FAIL", label, detail)

class Out(dict):
    def __missing__(self, k): return None   # a missing result field reads as None, so a RED is a FAIL line, not a crash

def call(body):
    BODY["b"] = body if isinstance(body, bytes) else json.dumps(body).encode()
    try:
        return Out(m._tool_jev_models({})), None
    except Exception as e:
        return None, str(e)

# --- recognised shapes, through the real call site ---------------------------------------------------------
out, err = call({"data": [{"id": "a"}, {"id": "b"}]})
ok(err is None and out["models"] == ["a", "b"] and out["shape"] == "data", "openai shape via _tool_jev_models", (out, err))
out, err = call({"models": [{"name": "jev-latest"}, {"name": "jev-preview"}]})
ok(err is None and out["models"] == ["jev-latest", "jev-preview"] and out["shape"] == "models", "typesafe shape via _tool_jev_models", (out, err))
ok(bool(SEEN) and SEEN[-1] == "https://fixture.invalid/v1/models", "the call site really requested /v1/models", SEEN[-1:])
out, err = call({"models": [{"id": "x"}]})
ok(err is None and out["models"] == ["x"], "models list with id items", (out, err))

# --- genuinely empty recognised list: the ONLY way to an empty model list ----------------------------------
out, err = call({"data": []})
ok(err is None and out["models"] == [] and out["shape"] == "data" and out["total"] == 0, "recognised empty list -> [] (no error)", (out, err))

# --- B-3: both keys present -----------------------------------------------------------------------------------
out, err = call({"data": [], "models": [{"name": "m"}]})
ok(err is None and out["models"] == ["m"] and out["shape"] == "models", "empty data does not shadow non-empty models", (out, err))
out, err = call({"data": [{"id": "a"}], "models": [{"name": "b"}]})
ok(err is None and out["models"] == ["a"] and out["ignored_keys"] == ["models"], "both non-empty: first (data) wins, models reported ignored", (out, err))
out, err = call({"data": "bad", "models": [{"name": "m"}]})
ok(err is None and out["models"] == ["m"], "non-list data + list models -> models", (out, err))
out, err = call({"data": None, "models": [{"name": "m"}]})
ok(err is None and out["models"] == ["m"], "null data + list models -> models", (out, err))

# --- B-2: unrecognised shapes are explicit errors, never a silent [] -------------------------------------------
for label, body in [("empty object", {}), ("data is a string", {"data": "bad"}), ("models is an object", {"models": {"a": 1}}),
                    ("data is null", {"data": None}), ("unknown key", {"items": [{"id": "a"}]})]:
    out, err = call(body)
    ok(out is None and err is not None and "unrecognised" in err, "unrecognised: " + label + " -> error", (out, err))
out, err = call({"items": [{"id": "a"}], "object": "list"})
ok(err is not None and "items" in err and "object" in err, "error names the top-level key names", err)
for label, body in [("top-level array", [{"id": "a"}]), ("top-level null", None), ("top-level string", "x"), ("top-level int", 3)]:
    out, err = call(body)
    ok(out is None and err is not None and "unrecognised" in err, "unrecognised: " + label + " -> error", (out, err))
SECRET = "sk-THISISAFAKESECRETVALUE0123456789abcdefXYZ"
out, err = call({"token": SECRET, "models": {SECRET: 1}, SECRET: "v"})
ok(err is not None and SECRET not in err and "token" in err and "models" in err, "error carries key names only, never values or long/odd key text", err)

# --- B-4: non-string / empty / non-object items dropped and counted ------------------------------------------
out, err = call({"data": [{"id": "a"}, None, "s", 3, {"name": "b"}, {}]})
ok(err is None and out["models"] == ["a", "b"] and out["dropped"] == 4 and out["total"] == 6, "mixed items: kept 2, dropped 4", (out, err))
out, err = call({"data": [{"id": 5}, {"id": {"k": 1}}, {"id": ["x"]}, {"id": True}, {"id": "z"}]})
ok(err is None and out["models"] == ["z"] and out["dropped"] == 4, "non-string ids dropped and counted", (out, err))
out, err = call({"data": [{"id": "", "name": ""}, {"id": "   "}, {"id": "", "name": "n"}, {"id": "x" * (getattr(m, "_MAX_ID_LEN", 256) + 1)}]})
ok(err is None and out["models"] == ["n"] and out["dropped"] == 3, "empty / blank / over-long ids dropped, empty id falls back to name", (out, err))
out, err = call({"data": [{"id": "ok", "api_key": SECRET}]})
ok(err is None and SECRET not in json.dumps(out), "no other item field leaks into the result", out)

# --- B-5: computed cap with a count; over-size body refused ----------------------------------------------------
cap = getattr(m, "_MAX_MODEL_IDS", 0)
ok(cap == getattr(m, "_MODELS_RESULT_BUDGET", -1) // (getattr(m, "_MAX_ID_LEN", 256) + 4) and 1 <= cap < 10000, "cap is the computed budget constant", cap)
n = 10000
out, err = call({"data": [{"id": "m%05d" % i} for i in range(n)]})
ok(err is None and len(out["models"] or []) == cap and out["truncated"] == n - cap and out["total"] == n
   and out["models"][0] == "m00000", "ids capped at %d, truncation counted" % cap, (err, out and len(out["models"]), out and out.get("truncated")))
out, err = call(b"{\"data\":[]}" + b" " * (getattr(m, "_MAX_MODELS_BODY", 8 << 20) + 1))
ok(out is None and err is not None and "too large" in err, "over-size body is an error", err)
out, err = call(b"not json")
ok(out is None and err is not None, "invalid JSON is an error", err)

# --- MCP tools/call path ---------------------------------------------------------------------------------------
BODY["b"] = json.dumps({"models": [{"name": "jev-latest"}]}).encode()
r = m._handle({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "jev_models", "arguments": {}}})
sc = r["result"].get("structuredContent") or {}
ok(not r["result"].get("isError") and sc.get("models") == ["jev-latest"], "MCP tools/call returns the typesafe ids", r)
BODY["b"] = json.dumps({"items": []}).encode()
r = m._handle({"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "jev_models", "arguments": {}}})
ok(r["result"].get("isError") is True and "unrecognised" in r["result"]["content"][0]["text"], "MCP tools/call: unrecognised shape -> isError", r)

# --- the fixture server really serves the TypeSafe shape (raw body, read with plain urllib) -------------------
import urllib.request
raw = json.loads(urllib.request.urlopen("http://127.0.0.1:%s/v1/models" % os.environ["FIXPORT"], timeout=5).read())
ok(isinstance(raw, dict) and sorted(raw) == ["models"] and raw["models"] == [{"name": "jev-latest"}, {"name": "jev-preview"}],
   "fixture server (CMA_JEV_FIXTURE_MODELS_SHAPE=typesafe) serves {models:[{name}]}", raw)

# --- end-to-end leg: REAL opener against the loopback fixture server serving the TypeSafe shape --------------
code = ("import sys,json,importlib.util;s=importlib.util.spec_from_file_location('j',sys.argv[1]+'/jev_mcp.py');"
        "m=importlib.util.module_from_spec(s);s.loader.exec_module(m);print(json.dumps(m._tool_jev_models({})))")
env = {"PATH": os.environ["PATH"], "CMA_PROVIDERS_DIR": os.environ["CMA_PROVIDERS_DIR"], "JEV_STATE_DIR": os.environ["JEV_STATE_DIR"],
       "JEV_BASE_URL": "http://127.0.0.1:%s" % os.environ["FIXPORT"], "JEV_CASCADE": "off"}
p = subprocess.run([sys.executable, "-I", "-c", code, D], env=env, capture_output=True, text=True, timeout=30)
try:
    e2e = Out(json.loads(p.stdout.strip().splitlines()[-1]))
except Exception:
    e2e = None
ok(e2e is not None and e2e["models"] == ["jev-latest", "jev-preview"] and e2e["shape"] == "models",
   "real opener + loopback fixture server (typesafe shape)", (p.returncode, p.stdout[-300:], p.stderr[-300:]))

print("RESULT", "PASS" if not fails else "FAILED", "%d passed, %d failed" % (passes, fails))
sys.exit(1 if fails else 0)
PY
