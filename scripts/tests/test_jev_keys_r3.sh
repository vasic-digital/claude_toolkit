#!/usr/bin/env bash
# test_jev_keys_r3.sh - review round 3, class B: key confinement as an ENUMERATED PRODUCT in BOTH jev-gate.sh and jev_mcp.py.
# Product: key source path {env var, keys file, key files} x primary {plain http, https} x mirrored registration env {no, yes}.
# Universal invariants checked after every run (from what the stub/recorder actually saw):
#   I1 no Authorization/bearer on any plain-http request     I2 the operator's JEV_API_KEY value never goes to a non-primary hop
#   I4 one key VALUE never goes to two different origins     I1b an http primary sends no bearer even when cache-derived variables hold a key (NEW-B)
# plus specific expectations (the distinct key from the named source reaches the hop, mirrored value does not), the keys-file
# subshell not inheriting the mirrored exported value (N8), the "local" placeholder, mutants N8/N6/N7/N9 and the hostile MCP
# health file (self-heal, 0600). EVIDENCE CLASS (11.4.289): GATE-LOGIC; stub curl / recorder transport; fabricated keys.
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
KEYO="Ko_fabricated-0123456789abcdefghijklmnopqrstuv"
reset() { : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json" "$JEV_STATE_DIR/calibration-samples.jsonl"; }
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
gate() { # <gate-script> <hook-json> [env...] -> OUT RC
  local g="$1" hook="$2"; shift 2
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$g" 2>/dev/null); RC=$?
}
outcome() { if [ "$RC" = 2 ]; then echo deny; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"ask"'; then echo ask; elif printf '%s' "$OUT" | grep -q '"permissionDecision":"allow"'; then echo allow; else echo pass; fi; }
KEYP="Kp_fabricated-0123456789abcdefghijklmnopqrstuv"; KEYT="Kt_fabricated-0123456789abcdefghijklmnopqrstuv"
reset() { : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$JEV_STATE_DIR/endpoint-health.json" "$JEV_STATE_DIR/calibration-samples.jsonl"; }
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
gate() { local g="$1" hook="$2"; shift 2
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hook" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_CALIBRATION_SAMPLE_N=0 "$@" bash "$g" 2>/dev/null); RC=$?; }
CACHE_TS='{"version":1,"endpoints":[{"provider_id":"jev-typesafe","base_url":"https://api.typesafe.ai","model":"jev-latest","key_var":"TYPESAFE_API_KEY","ca_file":"","priority":8}]}'
cache "$CACHE_TS"
# key sources for the HOP variable TYPESAFE_API_KEY holding KEYT
printf 'export TYPESAFE_API_KEY=%s\n' "$KEYT" > "$HOME/keysfile.sh"; chmod 600 "$HOME/keysfile.sh"
printf 'TYPESAFE_API_KEY=%s\n' "$KEYT" > "$HOME/keyfiles.env"; chmod 600 "$HOME/keyfiles.env"
: > "$HOME/nokeys"
# invariants over STUB_LOG lines "url<TAB>auth<TAB>ca<TAB>model"
inv_gate() { # -> prints violations
  awk -F'\t' -v ko="$KEYP" '
    { url=$1; auth=$2; tok=auth; sub(/.*Bearer /,"",tok); org=url; sub(/^(https?:\/\/[^\/]+).*/,"\\1",org)
      if (url ~ /^http:/ && tok != "") print "I1 bearer on plain http: " url
      if (tok != "") { if ((tok in seen) && seen[tok] != org) print "I4 key at two origins: " org " and " seen[tok]; seen[tok]=org }
      if (tok == ko && url !~ /openrouter|127\.0\.0\.1/) print "I2 JEV_API_KEY at non-primary: " url }' "$STUB_LOG"
}
it "B1. gate product: source path x primary x mirrored — invariants after EVERY run, plus the specific expectation"
n=0; bad=0
for path in env keysfile keyfiles; do for prim in http https; do for mir in no yes; do
  reset; n=$((n+1))
  if [ "$prim" = http ]; then base="http://127.0.0.1:9"; printf '127.0.0.1 rc:7\ntypesafe 200\n' > "$STUB_SCENARIO"
  else base="https://openrouter.ai/api"; printf 'openrouter 402\ntypesafe 200\n' > "$STUB_SCENARIO"; fi
  envs=(JEV_BASE_URL="$base" JEV_KEY_VAR=TYPESAFE_API_KEY CMA_JEV_KEY_FILES="$HOME/nokeys")
  [ "$prim" = https ] && envs+=(JEV_API_KEY="$KEYP" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai/api=OPENROUTER_API_KEY")
  [ "$mir" = yes ] && { envs+=(TYPESAFE_API_KEY="$KEYP"); [ "$prim" = http ] && envs+=(JEV_API_KEY="$KEYP"); }
  case "$path" in
    env) [ "$mir" = no ] && envs+=(TYPESAFE_API_KEY="$KEYT") ;;
    keysfile) envs+=(CMA_KEYS_FILE="$HOME/keysfile.sh") ;;
    keyfiles) envs+=(CMA_JEV_KEY_FILES="$HOME/keyfiles.env") ;;
  esac
  gate "$GATE" "$HOOK" "${envs[@]}"
  v=$(inv_gate); [ -z "$v" ] || { bad=$((bad+1)); echo "    path=$path prim=$prim mir=$mir: $v" >&2; }
  # specific: the hop gets KEYT iff a real distinct source exists (env path with a mirrored value has none)
  got=$(grep -F api.typesafe.ai "$STUB_LOG" | cut -f2 | grep -c "$KEYT")
  want=1; [ "$path" = env ] && [ "$mir" = yes ] && want=0
  [ "$got" = "$want" ] || { bad=$((bad+1)); echo "    path=$path prim=$prim mir=$mir: typesafe KEYT sends want=$want got=$got" >&2; }
  if grep -F api.typesafe.ai "$STUB_LOG" | cut -f2 | grep -qF "$KEYP"; then bad=$((bad+1)); echo "    path=$path prim=$prim mir=$mir: mirrored value reached typesafe" >&2; fi
  if [ "$prim" = http ] && [ "$mir" = no ] && grep -F 127.0.0.1 "$STUB_LOG" | cut -f2 | grep -q .; then bad=$((bad+1)); echo "    path=$path: http primary sent a bearer" >&2; fi
done; done; done
assert_eq 0 "$bad" "violations over $n product cells"
assert_eq 12 "$n" "cells enumerated"

it "B2. the 'local' registration placeholder as JEV_API_KEY on an https primary counts as absent: no request, no_key"
reset; echo "openrouter 200" > "$STUB_SCENARIO"; cache '{"version":1,"endpoints":[]}'
gate "$GATE" "$HOOK" JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY=local CMA_JEV_KEY_FILES="$HOME/nokeys"
assert_eq 0 "$(wc -l < "$STUB_LOG" | tr -d ' ')" "no request without a real key"
assert_eq "no_key" "$(jq -r '.fallback' "$JEV_STATE_DIR/decisions.jsonl" | tail -1 | sed 's/ .*//; s/:.*//')" "fallback classified no_key (single prefix)"
case "$(jq -r '.fallback' "$JEV_STATE_DIR/decisions.jsonl" | tail -1)" in *"no_key: no_key"*) _fail "doubled no_key prefix" ;; *) _pass "no doubled prefix" ;; esac

it "B3. N8: the keys-file subshell does not inherit the mirrored exported value (a file WITHOUT the variable must not resurrect it)"
printf 'export SOMETHING_ELSE=1\n' > "$HOME/otherkeys.sh"; chmod 600 "$HOME/otherkeys.sh"
cache "$CACHE_TS"; reset; printf 'openrouter 402\ntypesafe 200\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY="$KEYP" TYPESAFE_API_KEY="$KEYP" CMA_KEYS_FILE="$HOME/otherkeys.sh" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai/api=OPENROUTER_API_KEY"
assert_eq 0 "$(grep -c api.typesafe.ai "$STUB_LOG")" "no request to typesafe (the only candidate is the mirrored value)"

it "B3b. N16: the keys-file subshell starts with the variable UNSET — a file defaulting it ('\${VAR:-fallback}') yields the fallback, never the mirrored ambient value"
printf 'export TYPESAFE_API_KEY="${TYPESAFE_API_KEY:-%s}"\n' "$KEYT" > "$HOME/defaultkeys.sh"; chmod 600 "$HOME/defaultkeys.sh"
cache "$CACHE_TS"; reset; printf 'openrouter 402\ntypesafe 200\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY="$KEYP" TYPESAFE_API_KEY="$KEYP" CMA_KEYS_FILE="$HOME/defaultkeys.sh" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai/api=OPENROUTER_API_KEY"
assert_eq 1 "$(grep -F api.typesafe.ai "$STUB_LOG" | cut -f2 | grep -c "$KEYT")" "the file's own fallback value reaches typesafe (the mirrored value was not inherited)"
assert_eq 0 "$(grep -F api.typesafe.ai "$STUB_LOG" | cut -f2 | grep -c "$KEYP")" "the mirrored value never reaches typesafe"

it "B3c. N6: I4 in the gate — one key VALUE (primary's own variable == the cascade hop's variable) is released to ONE origin only"
cache "$CACHE_TS"; reset; printf 'openrouter 402\ntypesafe 200\n' > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="https://openrouter.ai/api" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai=TYPESAFE_API_KEY"
assert_eq 1 "$(grep -F openrouter.ai "$STUB_LOG" | cut -f2 | grep -c "$KEYT")" "the key goes to the primary origin"
assert_eq 0 "$(grep -F api.typesafe.ai "$STUB_LOG" | wc -l | tr -d ' ')" "the same value is NOT sent to the second origin (no request: no_key)"

# ---------------- MCP -----------------------------------------------------------------------------------------------
drive() { # env... -> JSON {calls:[[base,key]...], err}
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
    r = m._post_systemone("s", {"q": {}}); err = "OK " + ",".join(r.get("_jev_chain", []))
except Exception as e:
    err = str(e)
print(json.dumps({"calls": calls, "err": err}))
PY
}
inv_mcp() { # json -> violations
  jq -r --arg ko "$KEYP" '
    ([.calls[] | select(.[0]|startswith("http:")) | select((.[1]//"") != "")] | map("I1 bearer on plain http: " + .[0]) ) +
    ([.calls[] | select((.[1]//"") != "") | {o:(.[0]|capture("^(?<o>https?://[^/]+)").o), k:.[1]}] | group_by(.k) | map(select((map(.o)|unique|length) > 1) | "I4 key at two origins") ) +
    ([.calls[] | select(.[1]==$ko) | select(.[0]|contains("typesafe"))] | map("I2 JEV_API_KEY at non-primary: " + .[0])) | .[]' <<<"$1"
}
it "B4. MCP product: source path x primary x mirrored — same invariants and expectations as the gate"
n=0; bad=0
for path in env keysfile keyfiles; do for prim in http https; do for mir in no yes; do
  n=$((n+1))
  if [ "$prim" = http ]; then base="http://127.0.0.1:9"; else base="https://openrouter.ai/api"; fi
  envs=(JEV_BASE_URL="$base" JEV_KEY_VAR=TYPESAFE_API_KEY CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai/api=OPENROUTER_API_KEY")
  [ "$prim" = https ] && envs+=(JEV_API_KEY="$KEYP")
  [ "$mir" = yes ] && { envs+=(TYPESAFE_API_KEY="$KEYP"); [ "$prim" = http ] && envs+=(JEV_API_KEY="$KEYP"); }
  case "$path" in
    env) [ "$mir" = no ] && envs+=(TYPESAFE_API_KEY="$KEYT") ;;
    keysfile) envs+=(CMA_KEYS_FILE="$HOME/keysfile.sh") ;;
    keyfiles) envs+=(CMA_JEV_KEY_FILES="$HOME/keyfiles.env") ;;
  esac
  R=$(drive "${envs[@]}"); v=$(inv_mcp "$R")
  [ -z "$v" ] || { bad=$((bad+1)); echo "    path=$path prim=$prim mir=$mir: $v" >&2; }
  got=$(jq -r --arg k "$KEYT" '[.calls[] | select(.[0]|contains("typesafe")) | select(.[1]==$k)] | length' <<<"$R")
  want=1; [ "$path" = env ] && [ "$mir" = yes ] && want=0
  [ "$got" = "$want" ] || { bad=$((bad+1)); echo "    path=$path prim=$prim mir=$mir: typesafe KEYT sends want=$want got=$got" >&2; }
  if [ "$prim" = http ] && [ "$mir" = no ]; then
    pk=$(jq -r '[.calls[] | select(.[0]|contains("127.0.0.1")) | .[1]] | .[0] // ""' <<<"$R"); [ -z "$pk" ] || { bad=$((bad+1)); echo "    path=$path: http primary got key '$pk'" >&2; }
  fi
done; done; done
assert_eq 0 "$bad" "violations over $n product cells"
assert_eq 12 "$n" "cells enumerated"

it "B5. MCP: doubled 'no_key:' prefix is gone and the 'local' placeholder is absent"
R=$(drive JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY=local CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai/api=OPENROUTER_API_KEY")
assert_eq 0 "$(jq -r '.calls|length' <<<"$R")" "nothing sent with the placeholder"
case "$(jq -r .err <<<"$R")" in *"no_key: no_key"*) _fail "doubled prefix" "$(jq -r .err <<<"$R")" ;; *) _pass "no doubled prefix" ;; esac

it "B6. MCP: hostile endpoint-health.json self-heals (TypeError/ValueError/AttributeError) and the next write is 0600"
for bad in '{"jev-typesafe":"str"}' '{"jev-typesafe":[1,2]}' '{"jev-typesafe":{"until":"x","fails":1}}' '{"jev-typesafe":{"until":null,"fails":{}}}' '[1,2,3]' '"s"' 'null' '{"jev-typesafe":{"until":1e999,"fails":1}}'; do
  printf '%s' "$bad" > "$JEV_STATE_DIR/endpoint-health.json"
  R=$(drive JEV_BASE_URL="http://127.0.0.1:9" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys")
  case "$(jq -r .err <<<"$R")" in OK*) _pass "survived hostile health file: $bad" ;; *) _fail "died on health file $bad" "$(jq -r .err <<<"$R" | head -c 200)" ;; esac
done
rm -f "$JEV_STATE_DIR/endpoint-health.json"
drive JEV_BASE_URL="http://127.0.0.1:9" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys" >/dev/null
assert_eq 600 "$(stat -c %a "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "N14: health file mode 0600"
it "B7. N8: I4 in the MCP — one key VALUE used by the primary origin is not released to a cascade hop at another origin"
cache "$CACHE_TS"
R=$(drive JEV_BASE_URL="https://openrouter.ai/api" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai=TYPESAFE_API_KEY")
assert_eq 1 "$(jq -r --arg k "$KEYT" '[.calls[] | select(.[0]|contains("openrouter")) | select(.[1]==$k)] | length' <<<"$R")" "the key goes to the primary origin"
assert_eq 0 "$(jq -r --arg k "$KEYT" '[.calls[] | select(.[0]|contains("typesafe")) | select(.[1]==$k)] | length' <<<"$R")" "the same value never goes to the second origin"

it "B8. N19: a hostile non-dict entry in endpoint-health.json must not discard a VALID cooldown entry next to it"
KFP=$(printf '%s' "$KEYT" | sha256sum | cut -c1-8); UNTIL=$(( $(date +%s) + 3600 ))
printf '{"jev-junk":"str","jev-typesafe":{"reason":"rate_limited","fails":1,"since":1,"until":%s,"kfp":"%s"}}' "$UNTIL" "$KFP" > "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive JEV_BASE_URL="http://127.0.0.1:9" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys")
assert_eq 0 "$(jq -r '[.calls[] | select(.[0]|contains("typesafe"))] | length' <<<"$R")" "the cooled hop is skipped although a hostile sibling entry exists"
rm -f "$JEV_STATE_DIR/endpoint-health.json"
R=$(drive JEV_BASE_URL="http://127.0.0.1:9" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys")
assert_eq 1 "$(jq -r '[.calls[] | select(.[0]|contains("typesafe"))] | length' <<<"$R")" "control: without the health file the same hop IS attempted"

it "B9. N5: the GATE's endpoint-health.json is written 0600 (and the directory file survives a hostile umask)"
reset; cache "$CACHE_TS"; printf 'openrouter 402\ntypesafe 200\n' > "$STUB_SCENARIO"
( umask 000; gate "$GATE" "$HOOK" JEV_BASE_URL="https://openrouter.ai/api" JEV_API_KEY="$KEYP" CMA_JEV_TRUSTED_ORIGINS="https://openrouter.ai/api=OPENROUTER_API_KEY" )
assert_eq 600 "$(stat -c %a "$JEV_STATE_DIR/endpoint-health.json" 2>/dev/null)" "gate health file mode 0600"
it "B10. M4: origin pinning — an env key for a NON-pinned https origin is never sent (gate and MCP); the same origin once trusted receives it"
reset; cache '{"version":1,"endpoints":[]}'; echo "evil.example 200" > "$STUB_SCENARIO"
gate "$GATE" "$HOOK" JEV_BASE_URL="https://evil.example" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys"
assert_eq 0 "$(grep -c evil.example "$STUB_LOG")" "gate: no request (no bearer) to an unpinned origin"
reset; gate "$GATE" "$HOOK" JEV_BASE_URL="https://evil.example" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys" CMA_JEV_TRUSTED_ORIGINS="https://evil.example=TYPESAFE_API_KEY"
assert_eq 1 "$(grep -F evil.example "$STUB_LOG" | cut -f2 | grep -c "$KEYT")" "control: once trusted the same origin gets the key"
R=$(drive JEV_BASE_URL="https://evil.example" JEV_KEY_VAR=TYPESAFE_API_KEY TYPESAFE_API_KEY="$KEYT" CMA_JEV_KEY_FILES="$HOME/nokeys")
assert_eq 0 "$(jq -r --arg k "$KEYT" '[.calls[] | select(.[0]|contains("evil")) | select(.[1]==$k)] | length' <<<"$R")" "MCP: unpinned origin never receives the key"
summary
