#!/usr/bin/env bash
# test_jev_resolution_table.sh - J-09b: ONE shared endpoint-resolution contract, checked by ONE table
# (fixtures/jev_resolution_cases.tsv) against all three components: scripts/jev-gate.sh (curl stub), scripts/jev_mcp.py (real
# _post_systemone, only _open faked) and scripts/opencode-jev-plugin.js (mocked fetch). Every case asserts the SAME decision for
# id, key, model, CA and origin in every component (the plugin has no CA setting: that column is not observable there).
# THE CONTRACT (R = the cache entry whose base_url equals the primary with trailing slashes stripped; cid = CMA_JEV_ENDPOINT_ID):
#   the launcher pair (id, JEV_KEY_VAR, JEV_MODEL, JEV_CA_FILE) is FOREIGN when R exists and R.provider_id != cid, or R does not
#   exist and some cache entry carries provider_id == cid. A foreign pair drops key_var + model + CA + id TOGETHER.
#   A free label (cid names no cache entry) is honoured only for an unmatched primary. R, when it exists, is authoritative for
#   id/model/CA; an operator JEV_KEY_VAR with no cid, or a pair naming R, still names the key variable.
#   JEV_MODEL / JEV_CA_FILE are ambient values that belong ONLY to an unmatched primary (CA: local/LAN only); a foreign pair
#   removes them too (model jev-latest, system CA store). No key variable and no shipped pin: no key and NO request.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC test; the curl stub, the MCP transport fake and the plugin's fetch mock are test doubles.
# All keys are fabricated; the plugin/MCP harnesses print only a label, never a value.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
GATE="$SCRIPTS_DIR/jev-gate.sh"; MCP="$SCRIPTS_DIR/jev_mcp.py"
export JEV_STATE_DIR="$HOME/.local/state/jev" CMA_PROVIDERS_DIR="$HOME/prov"
mkdir -p "$HOME/bin" "$HOME/prov" "$JEV_STATE_DIR" "$HOME/cwd" "$HOME/plughome" "$HOME/plugstate"
: > "$HOME/nokeys"
KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
KEYL="Kl_fabricated-0123456789abcdefghijklmnopqrstuv"
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"
CAF="$HOME/local-ca.pem"; : > "$CAF"
AMB="$HOME/ambient-ca.pem"; : > "$AMB"
KEYMAP="{\"TS\":\"$KEYT\",\"LL\":\"$KEYL\",\"OP\":\"$KEYO\"}"
label_of() { case "$1" in *"$KEYT"*) echo TS;; *"$KEYL"*) echo LL;; *"$KEYO"*) echo OP;; *) echo none;; esac; }
ca_label() { case "$1" in "") echo sys;; "$CAF") echo CAF;; "$AMB") echo AMB;; *) echo "other:$1";; esac; }

cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
args=("$@"); url="" auth="" ca="" model=""
for ((i=0;i<${#args[@]};i++)); do a="${args[$i]}"
  case "$a" in
    http*) url="$a" ;;
    -H) h="${args[$((i+1))]}"; case "$h" in @*) auth=$(cat "${h#@}" 2>/dev/null) ;; esac ;;
    --cacert) ca="${args[$((i+1))]}" ;;
    -d) model=$(printf '%s' "${args[$((i+1))]}" | jq -r .model 2>/dev/null) ;;
  esac
done
printf '%s\037%s\037%s\037%s\n' "$url" "$auth" "$ca" "$model" >> "$STUB_LOG"
printf '%s\n200' '{"answers":{"gate":{"type":"choice","choice":"allow","confidence":0.9},"risky":{"type":"noul","noul":0.1}}}'
STUB
chmod +x "$HOME/bin/curl"
export STUB_LOG="$HOME/stub.log"

CACHE_TL='{"version":1,"endpoints":[
 {"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"local-model","key_var":"LLMCTL_API_KEY","ca_file":"'"$CAF"'","priority":10}]}'
CACHE_EMPTY='{"version":1,"endpoints":[
 {"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"","key_var":"LLMCTL_API_KEY","ca_file":"","priority":5}]}'
CACHE_LOCALONLY='{"version":1,"endpoints":[
 {"provider_id":"jev-local","base_url":"https://127.0.0.1:8095","model":"local-model","key_var":"LLMCTL_API_KEY","ca_file":"'"$CAF"'","priority":10}]}'
# J-09b F3 (review round 1): duplicate base_url (first by priority wins; file order breaks ties), malformed entries, no/empty cache
CACHE_DUPSORT='{"version":1,"endpoints":[
 {"provider_id":"jev-dup-b","base_url":"https://127.0.0.1:8095","model":"m-b","key_var":"LLMCTL_API_KEY","ca_file":"","priority":10},
 {"provider_id":"jev-dup-a","base_url":"https://127.0.0.1:8095/","model":"m-a","key_var":"OTHER_KEY","ca_file":"","priority":5}]}'
CACHE_DUPTIE='{"version":1,"endpoints":[
 {"provider_id":"jev-dup-b","base_url":"https://127.0.0.1:8095","model":"m-b","key_var":"LLMCTL_API_KEY","ca_file":"","priority":5},
 {"provider_id":"jev-dup-a","base_url":"https://127.0.0.1:8095","model":"m-a","key_var":"OTHER_KEY","ca_file":"","priority":5}]}'
CACHE_MALFORMED='{"version":1,"endpoints":["junk",{"provider_id":9,"base_url":5},{"base_url":null},
 {"provider_id":7,"base_url":"https://127.0.0.1:8095","model":3,"key_var":"LLMCTL_API_KEY","ca_file":null,"priority":"high"}]}'
CACHE_UPPER='{"version":1,"endpoints":[
 {"provider_id":"jev-up","base_url":"HTTPS://127.0.0.1:8095","model":"m-up","key_var":"LLMCTL_API_KEY","ca_file":"","priority":5}]}'
CACHE_NOEPS='{"version":1,"endpoints":[]}'
cache_for() { case "$1" in DUPSORT) printf '%s' "$CACHE_DUPSORT";; DUPTIE) printf '%s' "$CACHE_DUPTIE";; MALFORMED) printf '%s' "$CACHE_MALFORMED";; UPPER) printf '%s' "$CACHE_UPPER";; NOEPS) printf '%s' "$CACHE_NOEPS";; NOFILE) printf '';; TL) printf '%s' "$CACHE_TL";; EMPTY) printf '%s' "$CACHE_EMPTY";; LOCALONLY) printf '%s' "$CACHE_LOCALONLY";; *) echo BADCACHE;; esac; }
KEYS=(TYPESAFE_API_KEY="$KEYT" LLMCTL_API_KEY="$KEYL" OTHER_KEY="$KEYO")
CLEAN=(-u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u JEV_CA_FILE -u JEV_MODEL -u JEV_BASE_URL -u TYPESAFE_BASE_URL -u JEV_API_KEY -u CMA_JEV_TRUSTED_ORIGINS)
HOOK='{"tool_name":"Bash","tool_input":{"command":"ls"}}'

# ---- observers: each prints "id|key|model|ca|origin" (model/ca "-" when not observable or no request) ----
obs_gate() { # <base> <envwords...>
  local base="$1"; shift
  : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json"
  (cd "$HOME/cwd" && printf '%s' "$HOOK" | env "${CLEAN[@]}" PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" \
     JEV_CALIBRATION_SAMPLE_N=0 JEV_CASCADE=off JEV_BASE_URL="$base" "${KEYS[@]}" "$@" bash "$GATE" >/dev/null 2>&1)
  local id; id=$(tail -n1 "$JEV_STATE_DIR/decisions.jsonl" 2>/dev/null | jq -r '(.chain[0] // .endpoint) | sub(":[a-z_]+$";"")' 2>/dev/null)
  local row; row=$(head -n1 "$STUB_LOG")
  if [ -z "$row" ]; then echo "$id|none|-|-|none"; return; fi
  local url auth ca model; IFS=$'\037' read -r url auth ca model <<<"$row"
  echo "$id|$(label_of "$auth")|$model|$(ca_label "$ca")|base"
}
obs_mcp() {
  local base="$1"; shift
  rm -f "$JEV_STATE_DIR/endpoint-health.json"
  local out; out=$(env "${CLEAN[@]}" CMA_KEYS_FILE=/nonexistent CMA_JEV_KEY_FILES="$HOME/nokeys" JEV_CASCADE=off JEV_BASE_URL="$base" "${KEYS[@]}" "$@" \
    KEYMAP="$KEYMAP" python3 - "$MCP" <<'PY'
import importlib.util, io, json, os, ssl, sys
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
km = json.loads(os.environ["KEYMAP"]); calls = []; loaded = []
ssl.SSLContext.load_verify_locations = lambda self, cafile=None, **kw: loaded.append(cafile)
class R(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self, *a): return False
def fake_open(req, timeout, ca_file=None):
    del loaded[:]; m._ssl_ctx(ca_file)
    body = json.loads(req.data.decode()); a = req.headers.get("Authorization", "")
    lab = next((k for k, v in km.items() if v and v in a), "none")
    calls.append({"key": lab, "model": body.get("model"), "ca": loaded[0] if loaded else "", "url": req.full_url})
    return R(json.dumps({"answers": {"ask": {"type": "choice", "choice": "allow", "confidence": 0.9}}}).encode())
m._open = fake_open
Q = {"ask": {"type": "choice", "instructions": "x", "criteria": {"allow": "a", "deny": "d"}}}
out = {"calls": calls}
try:
    r = m._post_systemone("s", Q); out["chain"] = r.get("_jev_chain")
except Exception as e:
    out["err"] = str(e)
    import re
    mm = re.search(r"\(chain ([^)]*)\)", str(e)); out["chain_err"] = mm.group(1).split(",") if mm else []
print(json.dumps(out))
PY
)
  local id n; n=$(jq '.calls|length' <<<"$out")
  id=$(jq -r '((.chain // [])[0] // "") | sub(":[a-z_]+$";"")' <<<"$out")
  if [ "$n" = 0 ]; then
    # no request: the id is the hop the failure is recorded against (health file / chain of the error)
    [ -n "$id" ] || id=$(jq -r '(.chain_err[0] // "") | sub(":[a-z_]+$";"")' <<<"$out")
    echo "$id|none|-|-|none"; return
  fi
  echo "$id|$(jq -r '.calls[0].key' <<<"$out")|$(jq -r '.calls[0].model' <<<"$out")|$(ca_label "$(jq -r '.calls[0].ca' <<<"$out")")|base"
}
obs_plugin() {
  local base="$1"; shift
  rm -f "$HOME/plugstate/decisions.jsonl"
  local R; R=$(env -u JEV_API_KEY -u TYPESAFE_API_KEY -u LLMCTL_API_KEY -u JEV_KEY_VAR -u CMA_JEV_ENDPOINT_ID -u CMA_JEV_TRUSTED_ORIGINS -u JEV_GATE -u JEV_MODE -u JEV_GATE_FAIL \
     -u JEV_TEST_BODY -u JEV_TEST_STATUS -u JEV_CA_FILE -u JEV_MODEL -u JEV_BASE_URL HOME="$HOME/plughome" JEV_TEST_SCRATCH_HOME="$HOME/plughome" JEV_TEST_KEYMAP="$KEYMAP" \
     JEV_STATE_DIR="$HOME/plugstate" CMA_KEYS_FILE="$HOME/no-such-keys.sh" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_PROVIDERS_DIR="$HOME/prov" JEV_BASE_URL="$base" "${KEYS[@]}" "$@" \
     node "$TESTS_DIR/jev_plugin_origin_test.mjs" 2>&1 | tail -n1)
  local n; n=$(jq '.calls|length' <<<"$R" 2>/dev/null || echo ERR)
  local id; id=$(jq -r '.log.endpoint' <<<"$R" 2>/dev/null)
  if [ "$n" = 0 ]; then echo "$id|none|-|-|none"; return; fi
  echo "$id|$(jq -r '.calls[0].auth_label // "none"' <<<"$R")|$(jq -r '.calls[0].model' <<<"$R")|-|base"
}

# CONTROL NEEDLES (the instruments can see every attribute): the matched baseline case must differ from the foreign-dropped case in
# every attribute, in every component, or the table below would pass vacuously.
printf '%s' "$CACHE_TL" > "$HOME/prov/jev-endpoints.json"
HAVE_NODE=1; command -v node >/dev/null 2>&1 || HAVE_NODE=0
for comp in gate mcp plugin; do
  [ "$comp" = plugin ] && [ "$HAVE_NODE" = 0 ] && continue
  it "control needle $comp: a matched local primary shows id/key/model/origin (and CA where observable); an unkeyed https primary shows none"
  A=$(obs_$comp https://127.0.0.1:8095)
  IFS='|' read -r a_id a_key a_model a_ca a_org <<<"$A"
  assert_eq jev-local "$a_id" "positive id"; assert_eq LL "$a_key" "positive key label"; assert_eq local-model "$a_model" "positive model"; assert_eq base "$a_org" "positive origin"
  [ "$comp" = plugin ] || assert_eq CAF "$a_ca" "positive CA"
  B=$(obs_$comp https://127.0.0.1:9)
  assert_eq "127.0.0.1:9|none|-|-|none" "$B" "negative control: unmatched, no key variable: no key, no request"
done

IFS=$'\t'
while read -r name cache base envs expect; do
  case "$name" in ''|'#'*) continue;; esac
  unset IFS
  if [ "$cache" = NOFILE ]; then rm -f "$HOME/prov/jev-endpoints.json"; else printf '%s' "$(cache_for "$cache")" > "$HOME/prov/jev-endpoints.json"; fi
  words=(); if [ "$envs" != "-" ]; then for w in $envs; do w="${w//@CAF/$CAF}"; w="${w//@AMB/$AMB}"; w="${w//@KEYO/$KEYO}"; words+=("$w"); done; fi
  host="${base#*://}"
  want="${expect//HOST/$host}"
  for comp in gate mcp plugin; do
    [ "$comp" = plugin ] && [ "$HAVE_NODE" = 0 ] && continue
    it "table[$name] $comp"
    got=$(obs_$comp "$base" "${words[@]}")
    w="$want"
    if [ "$comp" = plugin ]; then   # no CA setting in the plugin
      w=$(awk -F'|' '{print $1"|"$2"|"$3"|-|"$5}' <<<"$want"); got=$(awk -F'|' '{print $1"|"$2"|"$3"|-|"$5}' <<<"$got")
    fi
    # "~" in the expectation = field not comparable for this case (e.g. no TLS context for plain http)
    w=$(awk -F'|' -v g="$got" 'BEGIN{n=split(g,G,"|")}{OFS="|"; for(i=1;i<=NF;i++) if($i=="~") $i="~"; print}' <<<"$w")
    got=$(awk -F'|' -v w="$w" 'BEGIN{split(w,W,"|")}{OFS="|"; for(i=1;i<=NF;i++) if(W[i]=="~") $i="~"; print}' <<<"$got")
    assert_eq "$w" "$got" "id|key|model|ca|origin"
  done
  IFS=$'\t'
done < "$TESTS_DIR/fixtures/jev_resolution_cases.tsv"
unset IFS
summary
