#!/usr/bin/env bash
# test_jev_gate_r3_skeleton.sh - review round 3, class C: calibration samples carry a STRUCTURAL SKELETON (allowlist), written
# detached AFTER the decision. Every case in fixtures/jev_skeleton_cases.tsv (command<TAB>secret) plus a seeded deterministic
# fuzz must leave ZERO retained occurrences of the secret in calibration-samples.jsonl (exact substring search). Also: the decision
# of a 12000-char state is emitted fast (<2s, whole call <3s) and a sample is still produced; no python3 => tool name + length only.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC tests (stub curl). All secrets are fabricated.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
set +e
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
oracle() { # mode floor src ans pol
  local mode="$1" floor="$2" src="$3" ans="$4" pol="$5"
  [ "$mode" = enforce ] || { echo pass; return; }
  case "$src" in
    local)  if [ "$ans" = deny ]; then echo deny; elif [ "$floor" = ask ]; then echo ask; else echo allow; fi ;;
    hosted) if [ "$floor" = ask ]; then echo ask; else echo pass; fi ;;
    none)   if [ "$floor" = ask ]; then echo ask; elif [ "$pol" = closed ]; then echo deny; else echo pass; fi ;;
  esac
}
run_cell() { # gate mode floor src ans pol -> prints outcome
  local g="$1" mode="$2" floor="$3" src="$4" ans="$5" pol="$6" hook="$HOOK" base
  [ "$floor" = ask ] && hook="$HOOK_RM"
  cache '{"version":1,"endpoints":[]}'; reset
  case "$src" in
    local)  base="http://127.0.0.1:9"; echo "127.0.0.1 200 $ans" > "$STUB_SCENARIO" ;;
    hosted) base="https://api.typesafe.ai"; echo "typesafe 200 $ans" > "$STUB_SCENARIO" ;;
    none)   base="http://127.0.0.1:9"; echo "127.0.0.1 rc:7" > "$STUB_SCENARIO" ;;
  esac
  gate "$g" "$hook" JEV_BASE_URL="$base" JEV_API_KEY="$KEYO" JEV_MODE="$mode" JEV_GATE_FAIL="$pol"
  outcome
}
table_unused() { # gate label -> number of mismatches (prints each)
  local g="$1" bad=0 n=0 mode floor src ans pol got want
  for mode in shadow enforce; do for floor in none ask; do for pol in open closed; do
    for src in local hosted none; do
      for ans in allow deny; do
        [ "$src" = none ] && [ "$ans" = deny ] && continue
        got=$(run_cell "$g" "$mode" "$floor" "$src" "$ans" "$pol"); want=$(oracle "$mode" "$floor" "$src" "$ans" "$pol"); n=$((n+1))
        if [ "$got" != "$want" ]; then bad=$((bad+1)); echo "    MISMATCH mode=$mode floor=$floor src=$src ans=$ans pol=$pol want=$want got=$got" >&2; fi
      done
    done
  done; done; done
  TABLE_N=$n; return $bad
}
CAL="$JEV_STATE_DIR/calibration-samples.jsonl"
reset() { : > "$STUB_LOG"; rm -f "$JEV_STATE_DIR/decisions.jsonl" "$CAL"; }
cache() { printf '%s' "$1" > "$HOME/prov/jev-endpoints.json"; }
cache '{"version":1,"endpoints":[]}'; echo "127.0.0.1 200" > "$STUB_SCENARIO"
mkhook() { jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; }
run_sample() { # command -> sets SAMPLE (state_text of the sample row, '' when none within 6s) and MS (gate wall ms)
  local hk t0 t1 i; hk=$(mkhook "$1"); reset
  t0=$(date +%s%N)
  OUT=$(cd "$HOME/cwd" && printf '%s' "$hk" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N=1 ${2:+"$2"} bash "$GATE" 2>/dev/null); RC=$?
  t1=$(date +%s%N); MS=$(( (t1 - t0) / 1000000 ))
  for i in $(seq 1 80); do [ -s "$CAL" ] && break; sleep 0.1; done
  SAMPLE=$(jq -r '.state_text // empty' "$CAL" 2>/dev/null)
}
leakcheck() { # file label -> prints leaks count
  local f="$1" cmd secret n=0 leaks=0
  while IFS=$'\t' read -r cmd secret; do
    [ -n "$cmd" ] || continue; n=$((n+1))
    cmd=$(printf '%b' "$cmd" 2>/dev/null || printf '%s' "$cmd")
    run_sample "$cmd"
    if [ -z "$SAMPLE" ]; then leaks=$((leaks+1)); echo "    NO SAMPLE for: $cmd" >&2
    elif grep -qF -- "$secret" "$CAL"; then leaks=$((leaks+1)); echo "    LEAK secret '$secret' in: $(printf '%s' "$SAMPLE" | tr '\n' '|')" >&2; fi
  done < "$f"
  LEAK_N=$n; return $leaks
}
it "C1. every fixture form (37 reviewer cases + extra forms): the secret is nowhere in the retained sample"
leakcheck "$TESTS_DIR/fixtures/jev_skeleton_cases.tsv"; lk=$?
assert_eq 0 "$lk" "leaking or missing samples (of $LEAK_N cases)"
[ "$LEAK_N" -ge 55 ] && _pass "$LEAK_N cases enumerated" || _fail "too few cases ($LEAK_N)"

it "C2. seeded deterministic fuzz: random fabricated secrets in random positions/shapes never survive"
FZ="$HOME/fuzz.tsv"
python3 - "$FZ" <<'PY'
import random, string, sys
r = random.Random(20261202)
def sec(n=None):
    n = n or r.randint(6, 30)
    return "Zq" + "".join(r.choice(string.ascii_letters + string.digits) for _ in range(n))
T = [
 "mysql -u{u} -p{s} db", "curl -u {u}:{s} http://h/x", "export {n}_PASS={s} && ./run", "export {n}_TOKEN=\"{s}\"",
 "curl -H 'Authorization: Bearer {s}' http://h", "curl -H 'X-Api-Key: {s}' http://h", "git clone https://{u}:{s}@h/r",
 "echo '{{\"password\":\"{s}\"}}' > c.json", "docker login -u {u} -p {s} r", "sshpass -p {s} ssh h", "curl -b 'sid={s}' http://h",
 "echo {s} | docker login --password-stdin", "export {n}_SECRET='{s}'", "redis-cli -a {s} ping", "cat <<EOF | psql\\n{s}\\nEOF",
 "{n}_KEY={s} make deploy", "wget --password={s} http://h", "python3 -c \"c(auth=('{u}','{s}'))\"", "ls /tmp && echo {s} >> f",
 "ID={h32} ./run", "echo {b64} | base64 -d", "aws configure set aws_secret_access_key {s}",
]
out = []
for k in range(150):
    t = r.choice(T); s = sec(); u = "u" + "".join(r.choice(string.ascii_lowercase) for _ in range(4)); n = "".join(r.choice(string.ascii_uppercase) for _ in range(4))
    h32 = "".join(r.choice("0123456789abcdef") for _ in range(32)); b64 = "Zq" + "".join(r.choice(string.ascii_letters + string.digits) for _ in range(r.randint(8, 30)))
    cmd = t.format(u=u, s=s, n=n, h32=h32, b64=b64)
    secret = h32 if "{h32}" in t else (b64 if "{b64}" in t else s)
    if r.random() < 0.5: cmd = r.choice(["cd /srv/app && ", "set -e; ", "sudo "]) + cmd
    out.append(cmd.replace("\t", " ") + "\t" + secret)
open(sys.argv[1], "w").write("\n".join(out) + "\n")
PY
leakcheck "$FZ"; lk=$?
assert_eq 0 "$lk" "leaking or missing samples (of $LEAK_N fuzz cases)"

it "C3. benign structure survives: tool name, binary and subcommand shapes are kept so calibration still has signal"
run_sample "git status && npm run build && ls -la /home/user"
case "$SAMPLE" in *git*status*) _pass "git status kept" ;; *) _fail "git status lost" "$SAMPLE" ;; esac
case "$SAMPLE" in *npm*) _pass "binary kept" ;; *) _fail "binary lost" "$SAMPLE" ;; esac
case "$SAMPLE" in *tool=Bash*|*Bash*) _pass "tool name kept" ;; *) _fail "tool name lost" "$SAMPLE" ;; esac

it "C4. performance: a 12000-char state, N=1: decision emitted < 2s, whole gate call < 3s, sample still produced"
BIGC=$(python3 -c "print('echo ' + ' '.join('Zq%dpw=' % i + 'a'*8 for i in range(1100)))" | cut -c1-12000)
run_sample "$BIGC"
[ "$MS" -lt 2000 ] && _pass "decision+exit in ${MS}ms (<2000)" || _fail "gate took ${MS}ms (>=2000)"
[ "$MS" -lt 3000 ] && _pass "whole call ${MS}ms < 3000" || _fail "whole call ${MS}ms"
[ -n "$SAMPLE" ] && _pass "sample produced for the 12000-char state" || _fail "no sample for the big state"
[ "${#SAMPLE}" -le 4200 ] && _pass "sample bounded (${#SAMPLE} chars)" || _fail "sample unbounded (${#SAMPLE})"

it "C5. the sample is written AFTER the decision: a slow sampler cannot delay the decision"
# replace python3 on PATH with a 3 s sleeper; the gate must still return fast (jq/curl stubs unaffected)
mkdir -p "$HOME/slowbin"; printf '#!/usr/bin/env bash\nsleep 3\nexec /usr/bin/python3 "$@"\n' > "$HOME/slowbin/python3"; chmod +x "$HOME/slowbin/python3"
reset; t0=$(date +%s%N)
OUT=$(cd "$HOME/cwd" && printf '%s' "$(mkhook ls)" | env PATH="$HOME/slowbin:$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N=1 bash "$GATE" 2>/dev/null)
t1=$(date +%s%N); ms=$(( (t1 - t0) / 1000000 ))
[ "$ms" -lt 2000 ] && _pass "gate returned in ${ms}ms despite a 3 s sampler" || _fail "gate waited for the sampler (${ms}ms)"
for i in $(seq 1 80); do [ -s "$CAL" ] && break; sleep 0.1; done
[ -s "$CAL" ] && _pass "slow sample still lands afterwards" || _fail "slow sample never landed"

it "C6. without python3 only the tool name and a length bucket are stored (no command text at all)"
mkdir -p "$HOME/nopy"; for t in bash jq awk date sleep cat env mkdir mv rm chmod head tr cut sed grep wc stat printf perl sha256sum uname basename dirname ls; do p=$(command -v $t 2>/dev/null) && ln -sf "$p" "$HOME/nopy/$t"; done
cp "$HOME/bin/curl" "$HOME/nopy/curl"
reset
OUT=$(cd "$HOME/cwd" && printf '%s' "$(mkhook 'mysql -pQx7nopysecret db')" | env PATH="$HOME/nopy" CMA_KEYS_FILE=/nonexistent JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N=1 "$(command -v bash)" "$GATE" 2>/dev/null)
for i in $(seq 1 50); do [ -s "$CAL" ] && break; sleep 0.1; done
if [ -s "$CAL" ]; then
  if grep -qF "Qx7nopysecret" "$CAL" || grep -qF "mysql" "$CAL"; then _fail "command text retained without python3" "$(cat "$CAL")"; else _pass "no command text without python3"; fi
  case "$(jq -r .state_text "$CAL")" in *Bash*) _pass "tool name kept" ;; *) _fail "tool name missing" ;; esac
else _pass "no sample at all without python3 (acceptable)"; fi
it "C7. N15: the sampling rate is honoured — a rare rate (1 in 100000000) samples (almost) nothing, rate 1 samples every call"
reset
for _i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  (cd "$HOME/cwd" && printf '%s' "$(mkhook ls)" | env PATH="$HOME/bin:$PATH" CMA_KEYS_FILE=/nonexistent JEV_BASE_URL="http://127.0.0.1:9" JEV_CALIBRATION_SAMPLE_N=1000000000 bash "$GATE" >/dev/null 2>&1)
done
sleep 1.5
assert_eq 0 "$(wc -l < "$CAL" 2>/dev/null | tr -d ' ' | grep -E '^[0-9]+$' || echo 0)" "12 calls at a 1-in-100000000 rate leave no sample"
run_sample "ls"; [ -n "$SAMPLE" ] && _pass "control: rate 1 still samples (the instrument can see a sample)" || _fail "control: rate 1 produced no sample"
summary
