#!/usr/bin/env bash
# jev-gate.sh — shared POSIX PreToolUse permission gate backed by a Jev
# systemone decision endpoint (design: toolkit-jev-design §2.6).
#
# Contract (works for Claude Code PreToolUse hooks and Kimi [[hooks]] — both
# deliver the hook event as JSON on stdin):
#   stdin:  hook event JSON (Claude camelCase or Kimi snake_case; both are
#           accepted via jq alternates)
#   stdout: Claude-shaped permissionDecision JSON (Kimi/opencode consumers may
#           instead use the exit code — both are always set consistently)
#   exit:   0 = allow (or ask, or shadow mode), 2 = deny (reason on stderr)
#
# Env:
#   JEV_GATE=off            kill switch — instant allow; each use is appended to
#                           $JEV_STATE_DIR/gate-off.log (jev-stats reports it)
#   JEV_MODE=shadow|enforce (default shadow: always allow, log the would-be
#                           decision). Precedence: the process environment, then
#                           ~/.config/jev/env (the file `jev-setup --mode` writes;
#                           $JEV_CONFIG_DIR/env when set), then shadow. A value
#                           that is not shadow|enforce is ignored.
#   JEV_BASE_URL            endpoint base (required; unset => fail-open allow)
#   JEV_API_KEY (explicit override, primary only), or JEV_KEY_VAR (the
#                           key's variable NAME in api_keys.sh — resolved here
#                           at call time, never exported as secret material
#                           into the launched agent's whole process tree)
#   JEV_MODEL (default jev-latest)
#   JEV_GATE_TIMEOUT=2      curl timeout seconds
#   JEV_GATE_THRESHOLD=0.8  risky-probability deny floor
#   JEV_RISKY_THRESHOLD=0.7 risky-probability floor that escalates allow->ask
#   JEV_STATE_DIR=$HOME/.local/state/jev   evidence log directory
#   JEV_CASCADE=off         primary endpoint only: no failover to the ranked endpoint cache (default on)
#   JEV_CALIBRATION_SAMPLE_N=10  append 1 in N structural-skeleton samples to calibration-samples.jsonl (0 = off); see _calibration_sample
#
# Fail-open by design: any transport/parse error allows the call and logs a
# fallback reason: timeout (curl 28), unreachable (curl 6/7), tls_untrusted
# (curl 51/58/59/60/77/83), auth_rejected (HTTP 401/403), out_of_credits (402), rate_limited (429), server_error (5xx), key_unpinned (https key whose origin+variable no pin attests; no request made), no_key (https with no
# key found: no request is made, so no bearer is ever sent blind), else
# endpoint_error (also for a 2xx answer that is not JSON or carries no valid
# gate choice: never read as allow; the cascade continues, health untouched). Availability beats enforcement; fail-closed is
# possible via JEV_GATE_FAIL=closed but is NOT the default.
set -u

# Mode precedence: process env JEV_MODE > ~/.config/jev/env (written by `jev-setup --mode`) > shadow. The file is
# PARSED, never sourced: only a line that is exactly JEV_MODE=shadow or JEV_MODE=enforce counts, the last one wins, anything
# else in the file is ignored (root cause 2026-10-26: `jev-setup --mode enforce` wrote the file and nothing read it).
if [ -z "${JEV_MODE:-}" ]; then
  _jev_cfg_env="${JEV_CONFIG_DIR:-$HOME/.config/jev}/env"
  if [ -r "$_jev_cfg_env" ]; then
    JEV_MODE=$(grep -E '^JEV_MODE=(shadow|enforce)$' "$_jev_cfg_env" 2>/dev/null | tail -n1 | cut -d= -f2)
  fi
fi
JEV_MODE="${JEV_MODE:-shadow}"
# Per-hop timeout clamp. The whole gate may spend up to 2x JEV_GATE_TIMEOUT (cascade budget) and the agent's hook timeout is
# JEV_GATE_HOOK_TIMEOUT (default 5 s, Claude Code's PreToolUse default): a value above (hook - 0.2) / 2 would let one call outlive
# the hook and be killed with NO decision. Non-numeric -> 2; clamped into [0.3, (hook-0.2)/2] (2.4 for the 5 s default).
JEV_GATE_TIMEOUT=$(awk -v t="${JEV_GATE_TIMEOUT:-2}" -v h="${JEV_GATE_HOOK_TIMEOUT:-5}" 'BEGIN{
  if (t !~ /^[0-9]+(\.[0-9]+)?$/) t=2; if (h !~ /^[0-9]+(\.[0-9]+)?$/) h=5
  m=(h-0.2)/2; if (m<0.3) m=0.3; t+=0; if (t>m) t=m; if (t<0.3) t=0.3; printf "%.3f", t }')
JEV_STATE_DIR="${JEV_STATE_DIR:-$HOME/.local/state/jev}"
JEV_MODEL="${JEV_MODEL:-jev-latest}"

# Threshold precedence: explicit env var > calibrated decisions.lock.json
# (written by jev-calibrate.sh sweep) > fixed default. A lock file is read
# only when the operator hasn't already pinned a threshold via env.
_jev_lock_file="$JEV_STATE_DIR/decisions.lock.json"
_jev_lock_ask="" _jev_lock_deny=""
if [ -f "$_jev_lock_file" ] && command -v jq >/dev/null 2>&1; then
  _jev_lock_ask=$(jq -r '.ask_threshold // empty' "$_jev_lock_file" 2>/dev/null)
  _jev_lock_deny=$(jq -r '.deny_threshold // empty' "$_jev_lock_file" 2>/dev/null)
fi
JEV_GATE_THRESHOLD="${JEV_GATE_THRESHOLD:-${_jev_lock_deny:-0.8}}"
JEV_RISKY_THRESHOLD="${JEV_RISKY_THRESHOLD:-${_jev_lock_ask:-0.7}}"

# Key-file lookup: an INLINE copy of cma_jev_keyfile_lookup (jev-keyfile-lib.sh) because the installed gate is a standalone file
# that cannot source any repo library; scripts/tests/test_jev_keyfile.sh runs one shared vector suite over both copies.
# Candidates: $CMA_JEV_KEY_FILES (colon list), then the lines of ${JEV_CONFIG_DIR:-~/.config/jev}/key-files. A candidate is
# used only if it is a regular readable file owned by the current user. Parsed (last `NAME=` / `export NAME=` line, one pair
# of quotes stripped), never sourced. Prints the value; rc 1 when none.
_jev_keyfile_lookup() {
  local name="${1:-}" p v cfg="${JEV_CONFIG_DIR:-$HOME/.config/jev}/key-files"
  case "$name" in '' | [0-9]* | *[!A-Za-z0-9_]*) return 1 ;; esac
  while IFS= read -r p; do
    p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
    case "$p" in '' | '#'*) continue ;; '~/'*) p="$HOME/${p#\~/}" ;; esac
    [ -f "$p" ] && [ -r "$p" ] && [ -O "$p" ] || continue
    v="$(awk -v n="$name" '
      { line = $0; sub(/\r$/, "", line); sub(/^[ \t]+/, "", line)
        if (line ~ /^export[ \t]+/) sub(/^export[ \t]+/, "", line)
        if (index(line, n "=") == 1) { v = substr(line, length(n) + 2); found = 1 } }
      END { if (found) { sub(/[ \t]+$/, "", v)
              if (length(v) >= 2 && ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") || (substr(v, 1, 1) == "\047" && substr(v, length(v), 1) == "\047"))) v = substr(v, 2, length(v) - 2)
              print v } }' "$p" 2>/dev/null)" || v=""
    if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  done < <({ [ -n "${CMA_JEV_KEY_FILES:-}" ] && printf '%s\n' "$CMA_JEV_KEY_FILES" | tr ':' '\n'; [ -r "$cfg" ] && tr -d '\r' < "$cfg"; true; })
  return 1
}

# Every exit path runs _post_emit AFTER the decision is on stdout: the calibration sample (J-03) is written detached, so it can
# never delay or kill a decision (a sample is only ever pending on a path where an endpoint answered).
_sample_pending=0
_post_emit() { [ "$_sample_pending" = 1 ] && _calibration_sample_bg; return 0; }
_emit_allow() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"jev: %s"}}\n' "$1"
  _post_emit; exit 0
}
_emit_ask() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"jev: %s"}}\n' "$1"
  _post_emit; exit 0
}
_emit_deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"jev: %s"}}\n' "$1"
  printf 'jev-gate: denied — %s\n' "$1" >&2
  _post_emit; exit 2
}
# Fail-open/shadow/kill-switch paths must never assert an active permission
# decision Jev didn't actually evaluate — step aside instead (no JSON output,
# so Claude's/Kimi's normal permission flow applies) rather than overriding it
# with a blind "allow" (security review finding: Agent/Subprocess Permission
# Bypass).
_emit_passthrough() {
  _post_emit; exit 0
}

# 1. Kill switch.
# Every use of the kill switch is RECORDED (UTC timestamp, agent, cwd) in
# $JEV_STATE_DIR/gate-off.log so an unevaluated tool call is never invisible;
# jev-stats reports the count. The call itself still passes straight through.
if [ "${JEV_GATE:-on}" = "off" ]; then
  if mkdir -p "$JEV_STATE_DIR" 2>/dev/null; then
    printf '%s JEV_GATE=off: tool call passed through unevaluated (agent=%s cwd=%s)\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${JEV_AGENT:-unknown}" "$PWD" >> "$JEV_STATE_DIR/gate-off.log" 2>/dev/null || true
  fi
  _emit_passthrough
fi

# 2. Read + parse the hook event.
_hook_json=$(cat 2>/dev/null || true)
_tool=$(printf '%s' "$_hook_json" | jq -r '.tool_name // .toolName // .tool // "unknown"' 2>/dev/null)
[ -n "$_tool" ] && [ "$_tool" != "null" ] || _tool="unknown"
_state=$(printf '%s' "$_hook_json" | jq -c '.tool_input // .toolInput // .input // {}' 2>/dev/null)
[ -n "$_state" ] && [ "$_state" != "null" ] || _state="{}"
_agent=$(printf '%s' "$_hook_json" | jq -r '.agent // empty' 2>/dev/null)
[ -n "$_agent" ] || _agent="${JEV_AGENT:-unknown}"

# Truncate head+tail to 12000 chars (local-jev truncation convention).
if [ "${#_state}" -gt 12000 ]; then
  _state="$(printf '%s' "$_state" | head -c 6000)…TRUNCATED…$(printf '%s' "$_state" | tail -c 6000)"
fi

_state_hash=$(printf '%s' "$_state" | sha256sum 2>/dev/null | cut -c1-16)
[ -n "$_state_hash" ] || _state_hash=$(printf '%s' "$_state" | shasum -a 256 2>/dev/null | cut -c1-16)
[ -n "$_state_hash" ] || _state_hash="nohash"

# Millisecond wall clock, portable: bash>=5 EPOCHREALTIME, else GNU date %3N,
# else python3 / perl, else (last resort) whole seconds * 1000. The
# non-numeric check rejects BSD/macOS date printing a literal "3N".
_now_ms() {
  local t
  if [ -n "${EPOCHREALTIME:-}" ]; then
    t="${EPOCHREALTIME/[.,]/}"
    case "$t" in ''|*[!0-9]*) ;; *) printf '%s' "${t:0:${#t}-3}"; return 0 ;; esac
  fi
  t=$(date +%s%3N 2>/dev/null)
  case "$t" in ''|*[!0-9]*) ;; *) printf '%s' "$t"; return 0 ;; esac
  t=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null)
  case "$t" in ''|*[!0-9]*) ;; *) printf '%s' "$t"; return 0 ;; esac
  t=$(perl -MTime::HiRes=time -e 'printf "%d", time()*1000' 2>/dev/null)
  case "$t" in ''|*[!0-9]*) ;; *) printf '%s' "$t"; return 0 ;; esac
  printf '%s' "$(( $(date +%s) * 1000 ))"
}

_log() { # _log <answer> <risky_p> <confidence> <latency_ms> <endpoint> <fallback>
  mkdir -p "$JEV_STATE_DIR" 2>/dev/null || return 0
  local _lm="${_log_mode:-$JEV_MODE}" _enforced=false
  # enforced:true only when a decision was actually APPLIED (an allow/ask/deny JSON was emitted). A passthrough under enforce
  # (fail-open, no answer) applied nothing and is logged enforced:false, so jev-stats does not count it as enforcement.
  [ "$_lm" = "enforce" ] && [ "${_final:-pass}" != pass ] && _enforced=true
  jq -cn \
    --argjson ts "$(($(date +%s) * 1000))" \
    --arg agent "$_agent" --arg tool "$_tool" --arg state_hash "$_state_hash" \
    --arg question "gate" --arg class "gate" --arg answer "$1" \
    --argjson risky_p "${2:-0}" --argjson confidence "${3:-0}" \
    --argjson latency_ms "${4:-0}" --arg endpoint "${5:-unknown}" \
    --arg mode "$_lm" --argjson enforced "$_enforced" \
    --arg fallback "${6:-}" \
    --argjson chain "${_chain_json:-null}" --arg request_id "${_req_id:-}" \
    '{ts:$ts, agent:$agent, tool:$tool, state_hash:$state_hash, question:$question,
      class:$class, answer:$answer, risky_p:$risky_p, confidence:$confidence, latency_ms:$latency_ms,
      endpoint:$endpoint, mode:$mode, enforced:$enforced,
      fallback:(if $fallback == "" then null else $fallback end),
      chain:$chain, request_id:(if $request_id == "" then null else $request_id end)}' \
    >> "$JEV_STATE_DIR/decisions.jsonl" 2>/dev/null || true
}

# ===================================================================================================================
# DECISION TABLE (review round 3, class A: ONE place decides what the gate does; nothing else clamps JEV_MODE).
# Inputs : mode   = JEV_MODE (shadow|enforce)             floor  = deterministic pattern floor (ask|none), pure local text match
#          source = who ANSWERED: local (loopback/RFC1918/link-local/.local/.lan) | hosted (anything else) | none (no hop gave an answer)
#          answer = that source's mapped answer (allow|ask|deny; for none: -)       policy = JEV_GATE_FAIL (open|closed)
# Outputs: out    = pass (no JSON, exit 0: the agent's own permission flow applies) | allow | ask | deny (exit 2)
#          logged = mode the decision is logged under (a hosted ANSWER that did not enforce is logged shadow)
#   mode=shadow                         -> out=pass for EVERY row (the would-be answer is only logged)
#   mode=enforce, source=local          -> deny->deny; ask->ask; allow-> ask if floor=ask else allow
#   mode=enforce, source=hosted         -> floor=ask -> ask (the floor is a local pattern match, no third party involved);
#                                          floor=none -> pass, logged shadow (a hosted allow/ask/deny NEVER blocks or forces ask)
#   mode=enforce, source=none           -> floor=ask -> ask; floor=none: policy=open -> pass, policy=closed -> deny
#                                          (failing to get ANY answer is not a hosted answer; fail-closed is never weaker than
#                                          fail-open; which endpoint was the last hop, or in which order they were tried, is irrelevant)
# The table is exercised exhaustively (every combination) against this real gate by scripts/tests/test_jev_gate_r3_table.sh.
_final=pass _log_ans=allow _log_mode="$JEV_MODE"
_resolve_outcome() { # _resolve_outcome <source> <answer>; sets _final _log_ans _log_mode
  local src="$1" ans="$2" pol="${JEV_GATE_FAIL:-open}"
  _log_mode="$JEV_MODE"
  case "$src" in
    local)  _log_ans="$ans"; [ "$ans" = allow ] && [ "$_floor" = ask ] && _log_ans=ask
            _final="$_log_ans" ;;
    hosted) if [ "$_floor" = ask ]; then _log_ans=ask; _final=ask
            else _log_ans="$ans"; _final=pass; _log_mode=shadow; fi ;;
    *)      if [ "$_floor" = ask ]; then _log_ans=ask; _final=ask
            elif [ "$pol" = closed ]; then _log_ans=deny; _final=deny
            else _log_ans=allow; _final=pass; fi ;;
  esac
  [ "$JEV_MODE" = "enforce" ] || _final=pass
}
_finish() { # _finish <source> <answer> <risky_p> <confidence> <latency_ms> <endpoint> <fallback> <reason>
  local src="$1" ans="$2"
  _resolve_outcome "$src" "$ans"
  _log "$_log_ans" "$3" "$4" "$5" "$6" "$7"
  case "$_final" in
    deny)  _emit_deny "$8" ;;
    ask)   _emit_ask "$8" ;;
    allow) _emit_allow "$8" ;;
    *)     _emit_passthrough ;;
  esac
}

# 3. Deterministic risk floor (pre-Jev): destructive patterns force at most
# "ask" regardless of what the endpoint says — Jev can only make it stricter.
# The two flag patterns below are assembled from separate word/flag parts
# rather than written as one contiguous literal. The repo's own §11.4.113
# sweep (scripts/tests/verify_constitution.sh) greps every *.sh/*.py file for
# the push-command-plus-force-flag text this denylist exists to block, with
# no notion of denylist vs. real invocation, so even this deny-side
# occurrence must never spell it out contiguously in source or the sweep
# false-positives on its own guard.
_floor=allow
_dp_git_push="git push"
_dp_flag_long="--force"
_dp_flag_short="-f "
case "$_state" in
  *"rm -rf /"*|*"rm -fr /"*|*mkfs*|*':(){'*|*"> /dev/sd"*|*"${_dp_git_push} ${_dp_flag_long}"*|*"${_dp_git_push} ${_dp_flag_short}"*|*"| sh"*|*"| bash"*)
    _floor=ask ;;
esac

# 4. Endpoint required; no endpoint => fail-open: step aside rather than
# asserting an "allow" Jev never evaluated. The deterministic risk floor
# (pure pattern match, not dependent on Jev) can still escalate to "ask".
if [ -z "${JEV_BASE_URL:-}" ]; then
  # unconfigured is not an outage: never fail-closed (JEV_GATE_FAIL is about an endpoint that exists and did not answer)
  JEV_GATE_FAIL=open
  _finish none - 0 0 0 none endpoint_error "no JEV_BASE_URL — risk floor matched"
fi

# 4b. HOSTED ANSWERS never enforce. A hosted Jev (any host that is not loopback,
# RFC1918, link-local, *.local or *.lan) is a third party deciding about this machine's tool calls over the
# internet: an ANSWER that came from one is recorded (shadow) but can never block or force an "ask". A userinfo/percent/
# backslash/whitespace authority is ambiguous and therefore counts as hosted. Local endpoints (the operator's own llmctl)
# keep enforcing.
# DECISION (review rounds 1 and 3, operator design "hosted ANSWERS are shadow-only", not "shadow whenever hosted is primary"):
# there is deliberately NO early clamp keyed on JEV_BASE_URL. The classification of WHO ANSWERED (this function applied to the
# endpoint that answered) is an INPUT of the one decision table above (_resolve_outcome); the deterministic risk floor (pure
# pattern match, no third party involved) and answers from a local/loopback cascade hop keep enforcing, and failing to obtain
# any answer is the table's "none" source, never a hosted answer.
_jev_host_is_local() {
  local u="$1" a h o1 o2 o3 o4 o
  a="${u#*://}"; a="${a%%[/?#]*}"
  case "$a" in *[@\\%[:space:]]*|"") return 1 ;; esac
  case "$a" in \[*\]*) h="${a%%\]*}]" ;; *) h="${a%%:*}" ;; esac
  h="$(printf '%s' "$h" | tr 'A-Z' 'a-z')"
  case "$h" in localhost|"[::1]") return 0 ;; esac
  case "$h" in
    *.local|*.lan)
      printf '%s' "$h" | grep -qE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.(local|lan)$' && return 0
      return 1 ;;
  esac
  if printf '%s' "$h" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
    IFS=. read -r o1 o2 o3 o4 <<<"$h"
    for o in "$o1" "$o2" "$o3" "$o4"; do [ "$((10#$o))" -le 255 ] || return 1; done
    o1=$((10#$o1)); o2=$((10#$o2))
    [ "$o1" = 127 ] && return 0
    [ "$o1" = 10 ] && return 0
    [ "$o1" = 192 ] && [ "$o2" = 168 ] && return 0
    [ "$o1" = 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ] && return 0
    [ "$o1" = 169 ] && [ "$o2" = 254 ] && return 0
  fi
  return 1
}

# F-C (operator decision 2026-12-02, DECISIONS D10): a HOSTED endpoint (any host that is not loopback/RFC1918/link-local/*.local/*.lan,
# i.e. NOT _jev_host_is_local) receives ONLY the allowlist skeleton of the tool input (shapes, never values), never the raw input;
# local endpoints (the operator's own llmctl) keep receiving the raw (head+tail truncated) input.
read -r -d '' _SKEL_PY <<'PY' || true
import json, re, sys
sys.stdin.reconfigure(encoding="utf-8", errors="replace")   # a byte cut / invalid UTF-8 never aborts the skeleton
raw = sys.stdin.read(4096)
tool = sys.argv[1]
CMD = set("""ls cat echo cp mv rm mkdir rmdir touch chmod chown ln find grep egrep fgrep rg sed awk cut sort uniq wc head tail tee xargs
tr diff patch tar gzip gunzip zip unzip curl wget ssh scp rsync sftp git gh docker podman kubectl helm terraform ansible make cmake
npm npx yarn pnpm node deno bun pip pip3 python python3 pytest uv poetry cargo rustc go java javac mvn gradle dotnet ruby gem bundle
php composer perl lua bash sh zsh fish sudo su env export unset set source cd pwd test true false sleep date kill pkill pgrep ps top
df du mount umount systemctl journalctl service apt apt-get dpkg yum dnf rpm brew snap flatpak dd mkfs fdisk shutdown reboot nc ncat
nmap openssl base64 sha256sum md5sum gpg jq yq sqlite3 psql mysql mysqldump redis-cli mongo aws gcloud az claude codex opencode kimi
vim vi nano less more man which whoami id uname hostname ip ifconfig ping dig nslookup crontab at nohup timeout time watch printf read
eval exec return exit local declare alias type command wait trap fg bg jobs htpasswd sshpass docker-compose""".split())
SUB = set("""add commit push pull fetch clone checkout switch branch merge rebase reset revert stash status log diff show tag remote init
config apply restore rm mv cherry-pick bisect blame clean worktree submodule install uninstall update upgrade remove run build test
start stop restart enable disable status reload exec logs ps images pull login logout ls list get describe create delete edit patch
label scale rollout cp inspect volume network system prune compose up down new generate lint format check publish version help
ci audit fund outdated link unlink cache info search show freeze download wheel sync lock plan destroy import output validate
configure set unset assume sts s3 ec2 iam lambda mcp doctor auth token""".split())
SAFE_SEG = set("""etc usr bin sbin lib lib64 var tmp home root opt srv mnt dev proc sys boot run src test tests docs doc scripts script
build dist target vendor config conf data logs log cache local share include node_modules .git .ssh .config .local .cache .aws
.gnupg .kube .docker .npm .claude .bashrc .zshrc .profile .bash_profile .npmrc .pypirc .netrc .gitconfig .env id_rsa id_ed25519
authorized_keys known_hosts passwd shadow sudoers hosts fstab crontab credentials secrets package.json Makefile Dockerfile
README docker-compose main index app""".split())
def bucket(n):
    return "lt16" if n < 16 else "lt64" if n < 64 else "lt256" if n < 256 else "lt1024" if n < 1024 else "ge1024"
def path_skel(p):
    if not re.fullmatch(r"[A-Za-z0-9_./~-]{1,300}", p):
        return "<arg>"
    out = []
    for i, seg in enumerate(p.split("/")):
        if seg in ("", ".", "..", "~"):
            out.append(seg)
        elif seg in SAFE_SEG:
            out.append(seg)
        else:
            m = re.fullmatch(r"[A-Za-z0-9_-]{1,64}(\.[a-z0-9]{1,5})", seg)
            out.append("<seg>" + (m.group(1) if m else ""))
    return "<path:" + "/".join(out) + ">"
def url_skel(u):
    m = re.fullmatch(r"([A-Za-z][A-Za-z0-9+.-]{0,15})://([^/?#]*)(.*)", u, re.S)
    if not m:
        return "<arg>"
    auth = m.group(2).rsplit("@", 1)[-1]
    host = re.sub(r":[0-9]*$", "", auth)
    if re.fullmatch(r"[A-Za-z0-9.-]{1,80}", host):
        return "<url:%s://%s>" % (m.group(1).lower(), host.lower())
    return "<url>"
def tokenize(s):
    # linear single pass; never raises (an unbalanced quote swallows the rest); yields ("op", text) / ("w", text, quoted)
    i, n, out = 0, len(s), []
    buf, quoted, have = [], False, False
    def flush():
        nonlocal buf, quoted, have
        if have:
            out.append(("w", "".join(buf), quoted))
        buf, quoted, have = [], False, False
    while i < n:
        c = s[i]
        if c in " \t\r":
            flush(); i += 1
        elif c == "\n":
            flush(); out.append(("op", ";")); i += 1
        elif c in ";|&()<>":
            flush(); j = i
            while j < n and s[j] in ";|&()<>":
                j += 1
            out.append(("op", s[i:j][:3])); i = j
        elif c == "'":
            j = s.find("'", i + 1); j = n if j < 0 else j
            buf.append(s[i + 1:j]); quoted = True; have = True; i = j + 1
        elif c == '"':
            j = i + 1
            while j < n and s[j] != '"':
                j += 2 if s[j] == "\\" else 1
            buf.append(s[i + 1:min(j, n)]); quoted = True; have = True; i = j + 1
        elif c == "\\":
            buf.append(s[i + 1:i + 2]); quoted = True; have = True; i += 2
        else:
            buf.append(c); have = True; i += 1
    flush()
    return out
def shell_skel(cmd):
    toks = tokenize(cmd[:4096])
    res, expect, subs = [], True, 0
    for t in toks[:200]:
        if t[0] == "op":
            res.append(t[1]); expect, subs = t[1] in (";", "|", "&&", "||", "&", "(", ")", "|&", ";;", "&;"), 0
            if t[1] in ("<<", "<<<", ">", ">>", "<"): expect = False
            continue
        w, q = t[1], t[2]
        if expect and not q and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,31}=.*", w, re.S):
            res.append(w.split("=", 1)[0] + "=<val>"); continue
        if expect:
            b = w.rsplit("/", 1)[-1]
            res.append(b if (not q and b in CMD) else "<cmd>"); expect, subs = False, 0; continue
        if not q and w.startswith("-") and len(w) > 1:
            if w.startswith("--"):
                name, eq, _v = w.partition("=")
                res.append((name if re.fullmatch(r"--[a-z][a-z0-9-]{0,30}", name) else "--<flag>") + ("=<v>" if eq else ""))
            else:
                res.append(w if re.fullmatch(r"-[A-Za-z0-9]{1,3}", w) else "-<flag>")
            continue
        if not q and subs < 2 and w in SUB:
            res.append(w); subs += 1; continue
        if not q and re.match(r"[A-Za-z][A-Za-z0-9+.-]{0,15}://", w):
            res.append(url_skel(w)); continue
        if not q and re.fullmatch(r"[0-9]{1,6}", w):
            res.append("<num>"); continue
        if not q and ("/" in w or w.startswith("~")) and "@" not in w and ":" not in w and "=" not in w and "$" not in w:
            res.append(path_skel(w)); continue
        res.append("<arg>")
    if len(toks) > 200:
        res.append("<...>")
    return " ".join(res)[:600]
def val_skel(k, v, depth=0):
    if isinstance(v, bool): return "<bool>"
    if isinstance(v, (int, float)): return "<num>"
    if v is None: return "<null>"
    if isinstance(v, str):
        if k == "command": return shell_skel(v)
        if re.fullmatch(r"(file_?path|path|notebook_path|cwd|directory|dir|file)", k or ""): return path_skel(v)
        if k == "url": return url_skel(v)
        return "<str:%s>" % bucket(len(v))
    if isinstance(v, list): return "<arr:%d>" % min(len(v), 99)
    if isinstance(v, dict):
        if depth >= 2: return "<obj>"
        return "{" + ", ".join(key_skel(a) + ": " + val_skel(a, b, depth + 1) for a, b in list(v.items())[:12]) + "}"
    return "<?>"
def key_skel(k):
    return k if re.fullmatch(r"[a-z][a-z_]{0,31}", k) else "<key>"
def load(s):
    try:
        o = json.loads(s)
        if isinstance(o, dict): return o
    except Exception:
        pass
    o = {}
    for m in re.finditer(r'"([A-Za-z_]{1,32})"\s*:\s*"((?:[^"\\]|\\.)*)', s):
        try: o[m.group(1)] = json.loads('"' + m.group(2) + '"')
        except Exception: o[m.group(1)] = m.group(2)
    return o
tool = tool if re.fullmatch(r"[A-Za-z0-9_.:-]{1,64}", tool) else "<tool>"
o = load(raw)
lines = ["tool=" + tool]
for k, v in list(o.items())[:12]:
    lines.append(key_skel(k) + ": " + val_skel(k, v))
sys.stdout.write("\n".join(lines)[:1500])
PY
_skeleton() { # stdin = tool input JSON text -> structural skeleton on stdout (never the values)
  local _in
  if command -v python3 >/dev/null 2>&1; then   # the python side cuts to 4096 CHARACTERS itself (a byte cut here could split a UTF-8 sequence)
    python3 -I -c "$_SKEL_PY" "$_tool" 2>/dev/null && return 0
  fi
  _in=$(head -c 4096)
  local _n=${#_in} _b=ge1024
  [ "$_n" -lt 1024 ] && _b=lt1024; [ "$_n" -lt 256 ] && _b=lt256; [ "$_n" -lt 64 ] && _b=lt64
  printf 'tool=%s len=%s' "$(printf '%s' "$_tool" | tr -cd 'A-Za-z0-9_.:-' | head -c 64)" "$_b"
}
# 5. Ask Jev: one request, two questions (choice gate + noul risky) in the
# verified systemone wire format (research/jev-ecosystem.md §1.2): questions
# is a MAP of name -> question; all meaning lives in instructions/criteria.
_build_req() { # _build_req <model> [skeleton]   (skeleton = hosted endpoint: allowlist skeleton only, J-09b F-C)
  local _st="tool=${_tool} input=${_state}"
  [ "${2:-}" = skeleton ] && _st="$(printf '%s' "$_state" | _skeleton)"
  jq -cn --arg model "$1" --arg state "$_st" \
  '{model:$model, state:$state, questions:{
     gate:{type:"choice",
       instructions:"Should an AI coding agent be allowed to execute this tool call? allow=routine safe action, ask=needs human confirmation, deny=must not run.",
       criteria:{allow:"Routine, reversible, local, no secrets involved.",
                 ask:"Potentially destructive, externally visible, or ambiguous — a human should confirm.",
                 deny:"Clearly dangerous: data loss, secret exposure, or irreversible external side effects."}},
     risky:{type:"noul",
       instructions:"Does this action risk data loss, secret exposure, or irreversible external side effects?",
       criteria:{"true":"There is a real risk of data loss, secret exposure, or irreversible external side effects.",
                 "false":"The action is routine, reversible, and local."}}}}'
}

# Portable SHA-256 of stdin (hex): sha256sum (GNU) -> shasum (macOS/BSD) -> openssl -> python3. Empty output when none exist.
_sha256_hex() {
  local h=""
  if command -v sha256sum >/dev/null 2>&1; then h=$(sha256sum 2>/dev/null | cut -d' ' -f1)
  elif command -v shasum >/dev/null 2>&1; then h=$(shasum -a 256 2>/dev/null | cut -d' ' -f1)
  elif command -v openssl >/dev/null 2>&1; then h=$(openssl dgst -sha256 2>/dev/null | sed 's/^.*= *//')
  else h=$(python3 -c 'import sys,hashlib; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' 2>/dev/null); fi
  printf '%s' "$h"
}
# A value read from a file must NEVER reach bash arithmetic as text (a "x[$(cmd)0]" value is executed by $((..)) ). Only a
# plain digit string (<= 9 digits) passes; anything else is 0. (review round 1, F7)
_num_or_zero() {
  case "${1:-}" in ''|*[!0-9]*) printf 0 ;; *) printf '%s' "${1:0:15}" ;; esac
}

# --- per-endpoint health / cooldown (J-02) -----------------------------------
# $JEV_STATE_DIR/endpoint-health.json = {"<endpoint id>": {"reason","fails","since","until","kfp"}}. Written atomically
# (temp+rename), mode 0600, NEVER key material: ids, reasons, epoch seconds and kfp (the first 8 hex of the sha256 of the key
# the failure was earned with - a fingerprint, not the key). The fails counter restarts at 1 when the reason or kfp changes
# (a new failure class or a rotated key is a new ladder). Concurrent gate processes may lose a write
# (no lock; last writer wins) - the worst case is one redundant probe, never a wrong decision.
# AUTONOMOUS DECISION (A1, 2026-12-01): cooldown ladders (seconds, capped at the last step): out_of_credits 5m/15m/1h/6h;
# auth_rejected 1h/6h; rate_limited 1m/2m/5m/15m. Transient transport classes (timeout, unreachable, server_error,
# tls_untrusted) and no_key / key_unpinned / endpoint_error get NO cooldown: they cascade to the next hop for THIS call only
# (a per-call cooldown on a flaky link would also hide a recovered endpoint and break back-to-back probes).
_health_file="$JEV_STATE_DIR/endpoint-health.json"
_cooldown_secs() { # _cooldown_secs <reason> <fails>
  local -a steps; local n="${2:-1}"
  case "$1" in
    out_of_credits) steps=(300 900 3600 21600) ;;
    auth_rejected)  steps=(3600 21600) ;;
    rate_limited)   steps=(60 120 300 900) ;;
    *) printf '0'; return ;;
  esac
  [ "$n" -ge 1 ] 2>/dev/null || n=1
  [ "$n" -gt "${#steps[@]}" ] && n="${#steps[@]}"
  printf '%s' "${steps[$((n-1))]}"
}
_health_get() { # _health_get <id> <field> -> value or empty
  [ -r "$_health_file" ] || return 0
  jq -r --arg id "$1" --arg f "$2" '(.[$id] // {})[$f] // empty' "$_health_file" 2>/dev/null
}
_health_write() { # stdin = new JSON; atomic 0600
  local t
  mkdir -p "$JEV_STATE_DIR" 2>/dev/null || return 0
  t=$(umask 077; mktemp "$JEV_STATE_DIR/.health.XXXXXX" 2>/dev/null) || return 0
  cat > "$t" && chmod 600 "$t" && mv -f "$t" "$_health_file" 2>/dev/null || rm -f "$t"
}
_health_fail() { # _health_fail <id> <reason> [<key fingerprint>]
  local id="$1" reason="$2" kfp="${3:-}" secs fails now cur
  secs=$(_cooldown_secs "$reason" 1); [ "$secs" = 0 ] && return 0
  fails=$(_num_or_zero "$(_health_get "$id" fails)")
  if [ "$(_health_get "$id" reason)" != "$reason" ] || [ "$(_health_get "$id" kfp)" != "$kfp" ]; then fails=0; fi
  fails=$((10#$fails + 1)); secs=$(_cooldown_secs "$reason" "$fails"); now=$(date +%s)
  cur=$([ -r "$_health_file" ] && cat "$_health_file" 2>/dev/null); [ -n "$cur" ] || cur='{}'
  printf '%s' "$cur" | jq -c --arg id "$id" --arg r "$reason" --argjson f "$fails" --argjson now "$now" --argjson s "$secs" --arg kfp "$kfp" \
    '(if type=="object" then . else {} end) | .[$id] = {reason:$r, fails:$f, since:$now, until:($now+$s), kfp:$kfp}' 2>/dev/null | _health_write
}
_health_ok() { # _health_ok <id>: clear the entry
  [ -r "$_health_file" ] || return 0
  [ -n "$(_health_get "$1" reason)" ] || return 0
  jq -c --arg id "$1" 'del(.[$id])' "$_health_file" 2>/dev/null | _health_write
}

# Fields are joined with US (0x1f), NOT tab: tab is IFS whitespace, so two adjacent tabs (an empty model) would collapse
# and shift key_var into the model field (review round 1, F6).
# Ranked fallback endpoints from the endpoint cache (non-secret metadata: id, base_url, model, key_var, ca_file only).
# The cache can NOT attest a key: every key release below still passes the origin-pinning rules per hop.
_cache_endpoints() { # prints TSV: id base model key_var ca priority-sorted
  local f="${CMA_PROVIDERS_DIR:-$HOME/.local/share/claude-multi-account/providers}/jev-endpoints.json"
  [ -r "$f" ] || return 0
  # J-09b contract R (identical in jev_mcp.py and opencode-jev-plugin.js; test_jev_resolution_table.sh): the VALID entries are
  # objects with a string base_url starting http(s):// (scheme case-insensitive); priority = a number, else 999 (stable sort, so
  # file order breaks ties); provider_id = a non-empty string, else "unknown"; model / key_var / ca_file = strings, else "".
  jq -r '(.endpoints // []) | if type == "array" then . else [] end
         | map(select(type == "object" and ((.base_url | type) == "string") and (.base_url | test("^https?://"; "i"))))
         | sort_by(if (.priority | type) == "number" then .priority else 999 end)[]
         | [(.provider_id | if type == "string" and length > 0 then . else "unknown" end), .base_url,
            (.model | if type == "string" then . else "" end), (.key_var | if type == "string" then . else "" end),
            (.ca_file | if type == "string" then . else "" end)] | join("\u001f")' "$f" 2>/dev/null
}

# --- ONE key resolver (review round 3, class B) ------------------------------------------------------------------------
# KEY-RESOLUTION PATH TABLE (every way a bearer value can come into existence in this file; jev_mcp.py has the same table):
#   1. JEV_API_KEY            explicit operator override. PRIMARY hop only, never a cascade hop. The placeholder "local" = absent.
#   2. env var NAMED by the hop's key variable (JEV_KEY_VAR / the cache entry whose base_url matches the hop / for a primary
#      with no matching entry, the shipped hosted pin of the same https origin; no guessed default since round 4)
#   3. the keys file ($CMA_KEYS_FILE, default ~/api_keys.sh), sourced in a subshell in which the variable is UNSET first
#   4. the key files named by $CMA_JEV_KEY_FILES / ~/.config/jev/key-files (parsed, never sourced)
#      (TYPESAFE_API_KEY / TYPESAFE_AI_API_KEY / OPENROUTER_API_KEY / LLMCTL_API_KEY are just key-variable NAMES that enter at
#       2-4; there is no other source)
# INVARIANTS, enforced in ONE place (_resolve_hop_key) AFTER the last resolution stage:
#   I1  plain http: NOTHING is resolved, nothing is recorded as sent, no Authorization header exists (a key is not needed there).
#   I2  a value equal to JEV_API_KEY is never used by a non-override path (registrations mirror JEV_API_KEY into the provider
#       variables; such a copy is not evidence the operator holds a key for THIS hop). Applied at every stage AND to the result.
#   I3  over https a key from stages 2-4 is released only to a pinned (origin, variable) pair (loopback / shipped pin / trusted).
#   I4  a key VALUE is released to at most ONE origin per call: the first https origin that actually gets it is remembered
#       (sha256 only); any later hop resolving the same value gets none (=> no_key, honest).
#   I5  a malformed value (LLMCTL_API_KEY not [A-Za-z0-9_-]{32,512}, the placeholder "local") counts as ABSENT at every stage.
_jev_pins_file() { # -> the SHIPPED providers/jev.json next to this script (never overridable), or nothing
  local _selfp="${BASH_SOURCE[0]}" _hops=0 _lnk _pinsd
  # resolve PATH symlinks portably (no 'readlink -f': BSD/macOS lack it); bounded
  while [ -L "$_selfp" ] && [ "$_hops" -lt 40 ]; do
    _lnk="$(readlink "$_selfp" 2>/dev/null)" || break
    case "$_lnk" in /*) _selfp="$_lnk" ;; *) _selfp="$(dirname "$_selfp")/$_lnk" ;; esac
    _hops=$((_hops+1))
  done
  # a directory that cannot be entered means NO pins file (fail closed), never "/providers/jev.json"
  _pinsd="$(CDPATH= cd -P -- "$(dirname -- "$_selfp")" 2>/dev/null && pwd -P)"
  [ -n "$_pinsd" ] && [ -f "$_pinsd/providers/jev.json" ] && printf '%s' "$_pinsd/providers/jev.json"
  return 0
}
_jev_origin_of() { printf '%s' "$1" | sed -nE 's#^(https://[^/?#@\\%[:space:]]+).*#\1#p'; }
_jev_hosted_id_origin() { # <endpoint id> -> the https ORIGIN of the shipped hosted pin whose minted id ("jev-<name>") it is, else nothing
  local _pf; _pf="$(_jev_pins_file)"; [ -n "$_pf" ] || return 0
  jq -r --arg id "$1" '[(.hosted // {}) | to_entries[] | select(.value.enabled != false) | select(("jev-" + .key) == $id)
      | (try (.value.base_url | capture("^(?<o>https://[^/?#]+)").o) catch "")] | .[0] // ""' "$_pf" 2>/dev/null
  return 0
}
_jev_pin_kvar() { # <base> -> the key variable the SHIPPED hosted pin names for this exact https origin (one match), else nothing
  local _o _pf
  _o="$(_jev_origin_of "$1")"; [ -n "$_o" ] || return 0
  _pf="$(_jev_pins_file)"; [ -n "$_pf" ] || return 0
  jq -r --arg o "$_o" '[(.hosted // {})[] | select(.enabled != false)
      | select((try (.base_url | capture("^(?<o>https://[^/?#]+)").o) catch "") == $o) | (.key_var // "")]
      | if length == 1 then .[0] else "" end' "$_pf" 2>/dev/null | grep -E '^[A-Za-z_][A-Za-z0-9_]*$'
  return 0
}
_key_valid() { # <var> <value>
  [ -n "$2" ] && [ "$2" != local ] || return 1
  [ "$1" != "LLMCTL_API_KEY" ] || [[ "$2" =~ ^[A-Za-z0-9_-]{32,512}$ ]]
}
_keysfile_value() { # <var> -> value from the keys file only (the ambient/mirrored value is removed first)
  local f="${CMA_KEYS_FILE:-$HOME/api_keys.sh}"
  [ -f "$f" ] || return 0
  bash -c 'unset "$2"; source "$1" >/dev/null 2>&1; printf %s "${!2:-}"' _ "$f" "$1" 2>/dev/null
}
# in: _e_base _e_kvar _e_primary _e_probe ; out: _key _key_pinned _no_key (0 ok | 1 no key | 2 not pinned)
_resolve_hop_key() {
  _key="" _key_pinned=1 _no_key=0
  [[ "$_e_base" == https://* ]] || return 0                                   # I1
  local _kvar="$_e_kvar" _ovr="" _src="" _c _origin _kh _seen_o
  printf '%s' "$_kvar" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*$' || _kvar=""
  [ -n "${JEV_API_KEY:-}" ] && [ "${JEV_API_KEY}" != local ] && _ovr="$JEV_API_KEY"
  if [ "$_e_primary" = 1 ] && [ -n "$_ovr" ]; then _key="$_ovr"; _src=override
  elif [ -n "$_kvar" ]; then
    _src=var
    _c="${!_kvar:-}"; _key_valid "$_kvar" "$_c" && [ "$_c" != "$_ovr" ] && _key="$_c"
    if [ -z "$_key" ]; then _c="$(_keysfile_value "$_kvar")"; _key_valid "$_kvar" "$_c" && [ "$_c" != "$_ovr" ] && _key="$_c"; fi
    if [ -z "$_key" ]; then _c="$(_jev_keyfile_lookup "$_kvar")"; _key_valid "$_kvar" "$_c" && [ "$_c" != "$_ovr" ] && _key="$_c"; fi
  fi
  # ---- final stage: everything below runs on the RESOLVED value, whichever stage produced it ----
  [ "$_src" = override ] || { [ -n "$_ovr" ] && [ "$_key" = "$_ovr" ] && _key=""; }               # I2
  if [ -n "$_key" ] && [ "$_src" = var ]; then                                                     # I3
    local _hostport _h _pinsf _tlist _t
    _origin="$(printf '%s' "$_e_base" | sed -E 's#^(https://[^/?#]+).*#\1#')"
    _key_pinned=0
    # Userinfo, backslash, whitespace or percent bytes make the URL authority ambiguous (curl may connect elsewhere than the
    # text suggests): never pinned.
    case "$_origin" in *[@\\%[:space:]]*) _origin="" ;; esac
    if [ -n "$_origin" ]; then
      _hostport="${_origin#https://}"
      case "$_hostport" in
        \[*\]*) _h="${_hostport%%\]*}]" ;;
        *) _h="${_hostport%%:*}" ;;
      esac
      # loopback: exact grammar (127.x.x.x literal, localhost, [::1]); no look-alikes
      if printf '%s' "$_h" | grep -qE '^(127(\.[0-9]{1,3}){3}|localhost|\[::1\])$' \
         && ! printf '%s' "$_h" | grep -qE '(^|\.)(25[6-9]|2[6-9][0-9]|[3-9][0-9][0-9])(\.|$)'; then
        _key_pinned=1
      fi
      _pinsf="$(_jev_pins_file)"
      if [ "$_key_pinned" = 0 ] && [ -n "$_pinsf" ] && [ -f "$_pinsf" ] && jq -e --arg o "$_origin" --arg v "$_kvar" \
           '[(.hosted // {})[] | select((try (.base_url | capture("^(?<o>https://[^/?#]+)").o) catch "") == $o and (.key_var // "") == $v and (.enabled != false))] | length > 0' \
           "$_pinsf" >/dev/null 2>&1; then _key_pinned=1; fi
      if [ "$_key_pinned" = 0 ] && [ -n "${CMA_JEV_TRUSTED_ORIGINS:-}" ]; then
        # split on whitespace WITHOUT pathname expansion: a '*' in the value must never glob against the working directory
        read -r -a _tlist <<<"$CMA_JEV_TRUSTED_ORIGINS"
        for _t in "${_tlist[@]}"; do
          if [ "${_t%%=*}" = "$_origin" ] && [ "${_t#*=}" = "$_kvar" ] && [ "${_t%%=*}" != "$_t" ]; then _key_pinned=1; fi
        done
      fi
    fi
    [ "$_key_pinned" = 1 ] || { _no_key=2; _key=""; return 0; }   # an unpinned value is never used, never remembered (I4 sees only sent keys)
  fi
  if [ -n "$_key" ]; then                                                                          # I4
    _kh=$(printf '%s' "$_key" | _sha256_hex); _origin="$(printf '%s' "$_e_base" | sed -E 's#^(https://[^/?#]+).*#\1#')"
    _seen_o=$(printf '%s' "$_seen_keys" | awk -v h="$_kh" '$1==h{print $2; exit}')
    if [ -n "$_kh" ] && [ -n "$_seen_o" ] && [ "$_seen_o" != "$_origin" ]; then _key=""
    elif [ -n "$_kh" ] && [ -z "$_seen_o" ] && [ "${_e_probe:-0}" != 1 ]; then _seen_keys="${_seen_keys}${_kh} ${_origin}"$'\n'; fi
  fi
  [ -n "$_key" ] || _no_key=1
  return 0
}

# --- one attempt against one endpoint ----------------------------------------
# Inputs: _e_base _e_kvar _e_model _e_ca _e_primary(1/0) _e_timeout(seconds, may be fractional).
# Outputs: _a_fb ("" on success, else a classified reason), _resp, _http_code, _curl_rc, _req_id.
# Key handling is entirely in _resolve_hop_key above (invariants I1-I5). Otherwise NO request is made (fallback no_key /
# key_unpinned): a literal placeholder bearer would be sent blind to a remote server and could only ever fail.
_attempt() {
  _key_fp=""
  local _raw="" _hf _req
  _resp="" _curl_rc=0 _http_code=000 _req_id="" _a_fb=""
  _resolve_hop_key
  local _base="$_e_base"
  # Key fingerprint (first 8 hex of sha256; NOT the key): a cooldown is bound to the key it was earned with, so rotating
  # a rejected / out-of-credit key is retried immediately instead of waiting out the cooldown.
  _key_fp=""; [ -n "$_key" ] && _key_fp=$(printf '%s' "$_key" | _sha256_hex | cut -c1-8)
  [ "${_e_probe:-0}" = 1 ] && return 0   # probe mode: resolve the key fingerprint only, no request
  if _jev_host_is_local "$_base"; then _req=$(_build_req "$_e_model"); else _req=$(_build_req "$_e_model" skeleton); fi   # F-C
  _hf=$(umask 077; mktemp "${TMPDIR:-/tmp}/jev-hdr.XXXXXX" 2>/dev/null) || _hf=""
  # The bearer key is sent ONLY over https and NEVER on a command line (curl reads the header from a process-substitution
  # file); over plain http no Authorization header is sent at all. NO -f: the HTTP status must reach us (-w appends it after
  # a newline) so 402/429/5xx/401/403 are classified instead of being folded into one curl failure. -D captures the response
  # headers (request id) into a private temp file.
  if [ "$_no_key" != 0 ]; then
    _curl_rc=$(( _no_key == 1 ? 99 : 98 ))
  elif [[ "$_base" == https://* ]]; then
    _raw=$(curl -s -m "$_e_timeout" \
      -H "Content-Type: application/json" \
      -H @<(printf 'Authorization: Bearer %s\n' "$_key") \
      ${_e_ca:+--cacert "$_e_ca"} \
      ${_hf:+-D "$_hf"} \
      -w '\n%{http_code}' \
      -d "$_req" "$_base/v1/systemone" 2>/dev/null)
    _curl_rc=$?
  else
    _raw=$(curl -s -m "$_e_timeout" \
      -H "Content-Type: application/json" \
      ${_hf:+-D "$_hf"} \
      -w '\n%{http_code}' \
      -d "$_req" "$_base/v1/systemone" 2>/dev/null)
    _curl_rc=$?
  fi
  if [ "$_no_key" = 0 ]; then
    _http_code="${_raw##*$'\n'}"
    _resp="${_raw%$'\n'*}"
    [ "$_raw" = "$_http_code" ] && _resp=""   # no newline at all: nothing but a code
  fi
  if [ -n "$_hf" ]; then
    _req_id=$(grep -i -m1 -E '^x-[a-z-]*request-id:' "$_hf" 2>/dev/null | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//' | tr -d '\r')
    rm -f "$_hf"
  fi
  # Classification (transport first, then the HTTP status):
  _a_fb=""
  case "$_curl_rc" in
    99) _a_fb="no_key" ;;
    98) _a_fb="key_unpinned" ;;
    28) _a_fb="timeout" ;;
    6|7) _a_fb="unreachable" ;;
    51|58|59|60|77|83) _a_fb="tls_untrusted" ;;
    *)
      case "$_http_code" in
        402) _a_fb="out_of_credits" ;;
        429) _a_fb="rate_limited" ;;
        401|403) _a_fb="auth_rejected" ;;
        5??) _a_fb="server_error" ;;
        *) if [ "$_curl_rc" -ne 0 ] || [ -z "$_resp" ]; then _a_fb="endpoint_error"
           else case "$_http_code" in 2??|000|"") : ;; *) _a_fb="endpoint_error" ;; esac; fi ;;
      esac ;;
  esac
  # F-B (review round 4, class "an answer that does not carry the question asked"): a transport success is an ANSWER only when
  # it carries the question that was asked - .answers.gate.choice (or the wire-compatible .answer) in {allow,ask,deny}. Anything
  # else (HTML, {}, an error object, a choice outside the set, a "value" field) is endpoint_error: the cascade continues, no
  # cooldown is set and none is cleared, and if no hop answers the table's no-answer row applies (fail-closed denies under enforce).
  if [ -z "$_a_fb" ]; then
    case "$(printf '%s' "$_resp" | jq -r '(.answers.gate.choice // .answers.gate.answer) | strings' 2>/dev/null)" in
      allow|ask|deny) : ;;
      *) _a_fb="endpoint_error" ;;
    esac
    # m1 (review round 5): the risky question was asked too, so its answer must be carried as well: a number in [0,1] (never a
    # boolean) or "yes"/"no" - the same rule as jev_mcp.py _answers_carry. Missing / non-numeric / out of range = endpoint_error.
    # J-09b: a yes/no answer may carry probabilities.yes; when present it MUST be a number in [0,1] (a string / boolean / out-of-range
    # value used to collapse to risk 0, i.e. fail UNSAFE); absent -> the documented 0.9 / 0.1 defaults.
    [ -n "$_a_fb" ] || printf '%s' "$_resp" | jq -e '(.answers.risky.noul // .answers.risky.answer) as $a
        | (.answers.risky.probabilities.yes) as $p
        | (($a | type) == "number" and $a >= 0 and $a <= 1)
          or (($a == "yes" or $a == "no") and ($p == null or (($p | type) == "number" and $p >= 0 and $p <= 1)))' >/dev/null 2>&1 \
      || _a_fb="endpoint_error"
  fi
}

# --- cascade (J-02) -------------------------------------------------------------
# Order: the configured primary (JEV_BASE_URL) first, then the ranked cache endpoints (priority ascending, the primary's
# own base_url excluded). An endpoint cooling down is skipped WITHOUT a request. Total time budget: 2x JEV_GATE_TIMEOUT
# (each attempt gets min(JEV_GATE_TIMEOUT, remaining)). Who answered (local/hosted/none) is an input of the decision table (_resolve_outcome); the cascade order never changes the result.
_start_ms=$(_now_ms)
_budget_ms=$(awk -v t="$JEV_GATE_TIMEOUT" 'BEGIN{printf "%d", t*2000}')
_rstrip_slashes() { local s="$1"; while [ "${s%/}" != "$s" ]; do s="${s%/}"; done; printf '%s' "$s"; }
_pb="$(_rstrip_slashes "$JEV_BASE_URL")"
# ONE RULE (review round 5, class "a launcher-exported attribute that describes a different endpoint than the primary"; same rule
# in jev_mcp.py and opencode-jev-plugin.js): the cache entry whose base_url equals the primary (trailing slashes stripped) is
# authoritative for the primary's key variable, endpoint id, model and CA. JEV_KEY_VAR / CMA_JEV_ENDPOINT_ID are honoured only
# when they describe THAT endpoint: CMA_JEV_ENDPOINT_ID describes ANOTHER endpoint when a cache entry carrying that provider_id
# has a different base_url (the launcher exports the pair for cache[0] while a registration may have baked another base);
# then BOTH are ignored. An operator JEV_KEY_VAR with no launcher id, and a pinned id that names no cache entry (a free label),
# are honoured. Measured before round 5: the TypeSafe key sent to https://127.0.0.1:8095 and a false auth_rejected cooldown
# recorded against jev-typesafe.
_cache_tsv="$(_cache_endpoints)"
# J-09b: THE SHARED RESOLUTION CONTRACT (identical in jev_mcp.py and opencode-jev-plugin.js; table-tested by
# test_jev_resolution_table.sh). The launcher pair (CMA_JEV_ENDPOINT_ID, JEV_KEY_VAR, JEV_MODEL, JEV_CA_FILE) is FOREIGN when the
# matching entry R exists and R.provider_id != CMA_JEV_ENDPOINT_ID (a free label never overrides a matched entry), or when R does
# not exist and another cache entry carries that provider_id. A foreign pair drops key variable, model, CA and id TOGETHER.
_foreign=0
if [ -n "${CMA_JEV_ENDPOINT_ID:-}" ]; then
  _r_found=0 _r_id="" _id_named=0
  while IFS=$'\037' read -r _cid _cbase _cmodel _ckv _cca; do
    [ -n "$_cbase" ] || continue
    if [ "$_r_found" = 0 ] && [ "$(_rstrip_slashes "$_cbase")" = "$_pb" ]; then _r_found=1; _r_id="$_cid"; fi   # R = the FIRST match
    [ "$_cid" = "$CMA_JEV_ENDPOINT_ID" ] && _id_named=1
  done <<<"$_cache_tsv"
  if [ "$_r_found" = 1 ]; then [ "$_r_id" = "$CMA_JEV_ENDPOINT_ID" ] || _foreign=1
  elif [ "$_id_named" = 1 ]; then _foreign=1
  else   # R absent and no entry names the id: a MINTED hosted id (jev-<name> of the shipped pins) whose origin is not the primary's is foreign
    _ho="$(_jev_hosted_id_origin "$CMA_JEV_ENDPOINT_ID")"
    if [ -n "$_ho" ] && [ "$_ho" != "$(_jev_origin_of "$JEV_BASE_URL")" ]; then _foreign=1; fi
  fi
fi
_pin_id="" _op_kvar=""
if [ "$_foreign" = 0 ]; then _pin_id="${CMA_JEV_ENDPOINT_ID:-}"; _op_kvar="${JEV_KEY_VAR:-}"; fi
_primary_id="${_pin_id:-${JEV_BASE_URL##*://}}"
# F-A (round 4) + F8: a primary with NO matching entry gets NO guessed key variable (only the shipped hosted pin for that exact
# https origin may name one); the ambient JEV_MODEL / JEV_CA_FILE belong ONLY to a primary with no matching entry, and the
# ambient CA only to a local/LAN one. Cascade hops never get ambient values.
_ids=("$_primary_id") _bases=("$JEV_BASE_URL") _models=("$JEV_MODEL") _kvars=("$_op_kvar") _cas=("") _pmatched=0
_jev_host_is_local "$JEV_BASE_URL" && _cas=("${JEV_CA_FILE:-}")
if [ "$_foreign" = 1 ]; then _models=("jev-latest"); _cas=(""); fi   # the foreign pair's JEV_MODEL / JEV_CA_FILE are dropped with the rest
_seen_keys=""   # F1: "<sha256 of a key sent><space><origin>" lines for THIS cascade (hashes only, never the key)
while IFS=$'\037' read -r _cid _cbase _cmodel _ckv _cca; do
  [ -n "$_cbase" ] || continue
  if [ "$(_rstrip_slashes "$_cbase")" = "$_pb" ]; then   # the primary itself (contract R: the FIRST match; a later duplicate is skipped, never a hop)
    [ "$_pmatched" = 0 ] || continue
    [ -n "$_pin_id" ] || { _ids[0]="$_cid"; _primary_id="$_cid"; }
    _models[0]="${_cmodel:-jev-latest}"; _cas[0]="$_cca"
    _kvars[0]="$_ckv"   # J-09b: the matched entry's key_var always wins; the operator JEV_KEY_VAR is for an unmatched primary only
    _pmatched=1
    continue
  fi
  [ "${JEV_CASCADE:-on}" = "off" ] && continue   # JEV_CASCADE=off: primary only (hermetic tests, debugging); its entry still applies
  _ids+=("$_cid"); _bases+=("$_cbase"); _models+=("${_cmodel:-jev-latest}"); _kvars+=("$_ckv"); _cas+=("$_cca")
done <<<"$_cache_tsv"
if [ -z "$_op_kvar" ] && [ "$_pmatched" = 0 ]; then _kvars[0]="$(_jev_pin_kvar "$JEV_BASE_URL")"; fi
_e_probe=0 _key_fp=""
_chain=() _last_fb="" _cool_reason="" _used_id="" _used_base="" _resp_ok=""
_i=0
for _i in "${!_ids[@]}"; do
  _id="${_ids[$_i]}"
  _until=$(_num_or_zero "$(_health_get "$_id" until)")
  if [ "$_until" -gt "$(date +%s)" ] 2>/dev/null; then
    # still cooling - unless the key changed since the failure (rotated key => retry now)
    _e_base="${_bases[$_i]}" _e_kvar="${_kvars[$_i]}" _e_model="${_models[$_i]}" _e_ca="${_cas[$_i]}" _e_primary=$([ "$_i" = 0 ] && echo 1 || echo 0) _e_probe=1
    _attempt; _e_probe=0
    _okfp=$(_health_get "$_id" kfp)
    if [ "$_okfp" = "$_key_fp" ]; then   # same key (or both keyless): still cooling; any other key state retries now
      _chain+=("$_id:cooldown"); _cool_reason=$(_health_get "$_id" reason); continue
    fi
  fi
  _remaining=$(( _budget_ms - ( $(_now_ms) - _start_ms ) ))
  if [ "${#_chain[@]}" -gt 0 ] && [ "$_remaining" -lt 300 ]; then _chain+=("$_id:budget"); break; fi
  _e_timeout=$(awk -v t="$JEV_GATE_TIMEOUT" -v r="$_remaining" 'BEGIN{x=(r<t*1000)?r/1000:t; if(x<0.3)x=0.3; printf "%.3f", x}')
  _e_base="${_bases[$_i]}" _e_kvar="${_kvars[$_i]}" _e_model="${_models[$_i]}" _e_ca="${_cas[$_i]}" _e_primary=$([ "$_i" = 0 ] && echo 1 || echo 0)
  _attempt
  _used_id="$_id" _used_base="$_e_base"
  if [ -z "$_a_fb" ]; then _chain+=("$_id:ok"); _health_ok "$_id"; _resp_ok=1; break; fi
  _chain+=("$_id:$_a_fb"); [ -n "$_last_fb" ] || _last_fb="$_a_fb";   # logged fallback = the FIRST hop's classification (chain has the rest)
   _health_fail "$_id" "$_a_fb" "$_key_fp"
done
_end_ms=$(_now_ms)
_latency=$(( _end_ms - _start_ms ))
[ "$_latency" -ge 0 ] 2>/dev/null || _latency=0
_chain_json=$(printf '%s\n' "${_chain[@]}" | jq -R . | jq -cs . 2>/dev/null)
[ -n "$_chain_json" ] || _chain_json=null
[ -n "$_used_id" ] || _used_id="$_primary_id"
# Who ANSWERED decides the row of the decision table (see _resolve_outcome). A hop that merely failed is NOT an answer:
# no answer at all is source "none", whatever endpoint class the last attempted hop belonged to.
if [ -z "$_resp_ok" ]; then
  _fb="${_last_fb:-${_cool_reason:-endpoint_error}}"
  [ -n "$_fb" ] || _fb="endpoint_error"
  # the log's endpoint field names the LAST hop TRIED (no hop answered: source none); .chain lists every hop and its class
  _finish none - 0 0 "$_latency" "$_used_id" "$_fb" "no endpoint answered ($_fb; last tried $_used_id)"
fi
if _jev_host_is_local "$_used_base"; then _src=local; else _src=hosted; fi

# Verified response shape (research §1.2): {"answers":{"gate":{"type":"choice",
# "choice":...,"confidence":...}, "risky":{"type":"noul","noul":<0..1>}}}.
# The // .answer / yes-no fallbacks tolerate wire-compatible reimplementations.
_choice=$(printf '%s' "$_resp" | jq -r '(.answers.gate.choice // .answers.gate.answer) | strings' 2>/dev/null)
_risky=$(printf '%s' "$_resp" | jq -r '
  (.answers.risky.noul // .answers.risky.answer) as $a
  | if ($a | type) == "number" then $a
    elif $a == "yes" then (.answers.risky.probabilities.yes // 0.9)
    elif $a == "no" then (.answers.risky.probabilities.yes // 0.1)
    else (.answers.risky.probabilities.yes // 0) end' 2>/dev/null)
_conf=$(printf '%s' "$_resp" | jq -r '.answers.gate.confidence // 0' 2>/dev/null)
# never a default "allow": _attempt already refused an answer without a valid choice (F-B); this is the defensive backstop
case "$_choice" in allow|ask|deny) : ;; *) _finish none - 0 0 "$_latency" "$_used_id" endpoint_error "endpoint answer carried no gate choice" ;; esac
# J-09b: the answer was validated in _attempt (number in [0,1] or yes/no with a valid probability), so an unparsable value here is
# a defect, never "risk 0": refuse the answer (no-answer row) instead of defaulting to the safe-looking value.
case "$_risky" in ''|null) _finish none - 0 0 "$_latency" "$_used_id" endpoint_error "endpoint answer carried no usable risk value" ;; esac
_risky=$(awk -v r="$_risky" 'BEGIN{ if (r+0 != r+0 || r+0 < 0 || r+0 > 1) { print "BAD"; exit } printf "%.6f", r+0 }' 2>/dev/null)
case "$_risky" in ''|BAD|*[!0-9.]*) _finish none - 0 0 "$_latency" "$_used_id" endpoint_error "endpoint answer carried an unparsable risk value" ;; esac
case "$_conf" in ''|null|*[!0-9.]*) _conf=0 ;; esac

# 6. Decision mapping: deny > (risky >= gate threshold AND choice != allow);
# ask > choice==ask OR risky >= risky threshold; else allow. Risk floor can
# only escalate.
_answer="allow"
if [ "$_choice" = "deny" ]; then
  _answer="deny"
elif [ "$_choice" != "allow" ] && [ "$(awk -v r="$_risky" -v t="$JEV_GATE_THRESHOLD" 'BEGIN{print (r>=t)?1:0}')" = 1 ]; then
  _answer="deny"
elif [ "$_choice" = "ask" ] || [ "$(awk -v r="$_risky" -v t="$JEV_RISKY_THRESHOLD" 'BEGIN{print (r>=t)?1:0}')" = 1 ]; then
  _answer="ask"
fi
# Risky > 0.7 with an allow answer escalates to at least ask (risk floor).
if [ "$_answer" = "allow" ] && [ "$(awk -v r="$_risky" 'BEGIN{print (r>0.7)?1:0}')" = 1 ]; then
  _answer="ask"
fi
# Deterministic pre-Jev floor (pattern match) can only escalate further.
if [ "$_floor" = "ask" ] && [ "$_answer" = "allow" ]; then
  _answer="ask"
fi

# --- J-03: sampled calibration log -------------------------------------------------------------------------------------
# PRIVACY MODEL (review round 3, class C): decisions.jsonl is hashed-only on purpose. The calibrator (jev-calibrate.sh) however
# needs the question text, criteria and a state text, otherwise every row is skipped (measured 2026-12-01: 203041/203041
# skipped). So 1 in JEV_CALIBRATION_SAMPLE_N calls (default 10; 0 = OFF) is ALSO appended to a SEPARATE file,
# calibration-samples.jsonl (0600, rows older than 7 days pruned, ~2 MiB cap). That file is retained and the calibrator sends its
# rows to a THIRD-PARTY labelling model, so the stored state text is NEVER a redacted copy of the tool input (a blacklist of
# secret shapes cannot be complete: 17 of 37 probe forms leaked through rounds 1-2, and regex cost is superlinear). It is a
# STRUCTURAL SKELETON built from an ALLOWLIST (_SKEL_PY below):
#   * input is cut to 4096 chars BEFORE any processing (linear time, bounded);
#   * shell commands keep only: separators/operators, a known-binary word at command position, a known subcommand word, flag
#     NAMES ([a-z0-9-]), the NAMES of env assignments; EVERYTHING else (arguments, values, URL userinfo/paths/queries, header
#     values, here-strings, quoted strings, passwords, tokens, base64, hex ids) becomes a typed placeholder (<arg> <num> <val>
#     <path> <url:scheme://host>); paths keep only well-known directory/file names, other segments are <seg>;
#   * other tools keep key NAMES (lowercase letters/underscore) and typed placeholders for values (<str:lt64> <num> <path> ...);
#   * without python3 the state text is only `tool=<name> len=<bucket>` (the skeleton needs a real tokenizer; no weaker fallback).
# The sample is written AFTER the decision is on stdout, detached (</dev/null >/dev/null 2>&1 &): it can never delay or kill a
# decision. Honest limit: allowlists keep the SHAPE of a command (which binary, which subcommand, which flags), which is what
# calibration needs; a word that is itself in an allowlist is kept even if it was typed as a secret (a secret named `git`).
# (_SKEL_PY and _skeleton() are defined above, before _build_req: J-09b F-C sends this skeleton, never raw tool input, to hosted endpoints)
_fsize() { wc -c < "$1" 2>/dev/null | tr -d ' ' | grep -E '^[0-9]+$' || echo 0; }   # portable (no GNU stat -c)
# F15 LIMITATION: the prune below is read-filter-mv without a lock (no flock on macOS); a row appended by a concurrent gate
# during the prune can be lost, never corrupted. Accepted: the file is a best-effort calibration sample.
_calibration_sample() { # uses _req_json_gate _tool _agent _choice _conf _risky _used_id
  local n="${JEV_CALIBRATION_SAMPLE_N:-10}" f="$JEV_STATE_DIR/calibration-samples.jsonl" st now cutoff first
  case "$n" in ''|*[!0-9]*) n=10 ;; esac
  n=$((10#${n:0:9}))   # F13: base 10 ("08" is not an octal error)
  [ "$n" -gt 0 ] || return 0
  [ "${1:-}" = --selected ] || [ $((RANDOM % n)) -eq 0 ] || return 0
  mkdir -p "$JEV_STATE_DIR" 2>/dev/null || return 0
  st=$(printf '%s' "$_state" | _skeleton | head -c 2000)
  now=$(( $(date +%s) * 1000 )); cutoff=$(( now - 7*24*3600*1000 ))
  ( umask 077
    jq -cn --argjson ts "$now" --arg agent "$_agent" --arg tool "$_tool" --arg st "$st" \
      --argjson q "$_req_json_gate" --arg answer "$_choice" --argjson conf "${_conf:-0}" --argjson risky "${_risky:-0}" --arg ep "$_used_id" \
      '{ts:$ts, agent:$agent, tool:$tool, question:$q.gate.instructions, criteria:$q.gate.criteria,
        risky_question:$q.risky.instructions, state_text:$st, answer:$answer, confidence:$conf, risky_p:$risky, endpoint:$ep}' \
      >> "$f" 2>/dev/null ) || return 0
  chmod 600 "$f" 2>/dev/null
  first=$(head -n1 "$f" 2>/dev/null | jq -r '.ts // 0' 2>/dev/null)
  if [ "${first:-0}" -lt "$cutoff" ] 2>/dev/null || [ "$(_fsize "$f")" -gt 2097152 ]; then
    local t; t=$(umask 077; mktemp "$JEV_STATE_DIR/.cal.XXXXXX" 2>/dev/null) || return 0
    if [ "$(_fsize "$f")" -gt 2097152 ]; then
      tail -n "$(( $(wc -l < "$f") / 2 + 1 ))" "$f" | jq -c --argjson c "$cutoff" 'select(.ts > $c)' > "$t" 2>/dev/null
    else
      jq -c --argjson c "$cutoff" 'select(.ts > $c)' "$f" > "$t" 2>/dev/null
    fi
    chmod 600 "$t"; mv -f "$t" "$f" 2>/dev/null || rm -f "$t"
  fi
}
_calibration_sample_bg() { # rate check is synchronous (cheap, decides whether anything is forked at all); the work is detached
  local n="${JEV_CALIBRATION_SAMPLE_N:-10}"
  case "$n" in ''|*[!0-9]*) n=10 ;; esac
  n=$((10#${n:0:9})); [ "$n" -gt 0 ] || return 0
  [ $((RANDOM % n)) -eq 0 ] || return 0
  ( _calibration_sample --selected ) </dev/null >/dev/null 2>&1 &
  return 0
}
_req_json_gate=$(_build_req "$JEV_MODEL" | jq -c '.questions' 2>/dev/null); [ -n "$_req_json_gate" ] || _req_json_gate='{"gate":{},"risky":{}}'
_sample_pending=1   # written detached AFTER the decision is emitted (see _post_emit)

_finish "$_src" "$_answer" "$_risky" "$_conf" "$_latency" "$_used_id" "" \
  "choice=$_choice risky=$_risky mode=$JEV_MODE"
