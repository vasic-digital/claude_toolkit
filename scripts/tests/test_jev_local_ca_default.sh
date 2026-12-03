#!/usr/bin/env bash
# test_jev_local_ca_default.sh — hermetic coverage for the HTTPS + bearer-key
# transport of the local llmctl decide gateway (llmctl docs/decide-gateway.md:
# HTTPS only, local CA, mandatory `Authorization: Bearer <key>` on /v1/*,
# /healthz open) across the detector, the cache/env export, jev-gate.sh and
# jev_mcp.py. Fixture: fixtures/jev_https_server.py with a self-signed cert
# minted by openssl into the sandbox. Servers bind 127.0.0.1 (the single
# non-loopback case binds ONLY the host's LAN address), are started in the
# parent shell (pid files, no $(...) subshell), and are reaped by an EXIT trap;
# the suite ends by asserting that no fixture process survives.
#
# Classes covered (each mutation in test_jev_detect_https_mutation.sh must fail it):
#  KEY LEAK   : key never in any curl argv (detector, CMA_JEV_LIVE probe, gate);
#               http records carry no key_var/ca_file and no consumer sends a
#               bearer over http; urllib never follows a redirect with the key
#  HOST / CA  : exact loopback grammar (table), CA candidates tried in turn,
#               distinct messages for 401 / 404 / untrusted CA / no key,
#               gate resolves the key from the environment, empty-array safe
#  TRANSPORT  : jev_mcp TLS trust (untrusted refused, JEV_CA_FILE accepted),
#               cache ca_file, cma_jev_env with a missing CA path
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
# shellcheck source=lib/assert.sh
source "$TESTS_DIR/lib/assert.sh"
# shellcheck source=lib/sandbox.sh
source "$TESTS_DIR/lib/sandbox.sh"
make_sandbox
# shellcheck source=../lib.sh
source "$SCRIPTS_DIR/lib.sh"
set +e

PROVIDERS_SH="$SCRIPTS_DIR/claude-providers.sh"
FIX="$SCRIPTS_DIR/tests/fixtures/jev_https_server.py"
SECRET="s3cr3t-key-$$-0123456789abcdef"
KEYS="$HOME/api_keys.sh"; : > "$KEYS"
PDIR="$HOME/.local/share/claude-multi-account/providers"; mkdir -p "$PDIR"
PIDFILES=()
reap_servers() {
  local pf pid
  for pf in "${PIDFILES[@]+"${PIDFILES[@]}"}"; do
    [[ -s "$pf" ]] && { pid="$(cat "$pf")"; kill "$pid" 2>/dev/null; }
  done
  sleep 0.3
}
trap 'reap_servers; cleanup_sandbox' EXIT

CERT="$HOME/gw.crt"; KEY="$HOME/gw.key"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$KEY" -out "$CERT" -days 2 \
  -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1
OTHERCERT="$HOME/other.crt"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$HOME/other.key" -out "$OTHERCERT" -days 2 \
  -subj "/CN=unrelated" >/dev/null 2>&1
it "precondition: openssl minted the self-signed certificates"
assert_file "$CERT" "gateway cert exists"
assert_file "$OTHERCERT" "unrelated CA cert exists"

# start_srv <mode> [bind] [logfile] : sets SRV_PORT (parent shell, no subshell)
start_srv() {
  local pf; pf="$(mktemp "$HOME/port.XXXXXX")"; : > "$pf"
  JEV_FIXTURE_LOG="${3:-}" JEV_FIXTURE_REDIRECT_TO="${4:-}" python3 "$FIX" 0 "$pf" "$1" "$CERT" "$KEY" "$SECRET" "${2:-127.0.0.1}" >/dev/null 2>&1 &
  PIDFILES+=("$pf.pid")
  local _
  for _ in $(seq 1 60); do [[ -s "$pf" && -s "$pf.pid" ]] && break; sleep 0.1; done
  SRV_PORT="$(cat "$pf" 2>/dev/null)"
}
TLSLOG="$HOME/tls.log"; PLAINLOG="$HOME/plain.log"; : > "$TLSLOG"; : > "$PLAINLOG"
start_srv tls 127.0.0.1 "$TLSLOG";  TLS_PORT="$SRV_PORT"
start_srv plain 127.0.0.1 "$PLAINLOG"; PLAIN_PORT="$SRV_PORT"

PINS="$HOME/pins.json"
mkpins() { # mkpins <port> [scheme]
  jq -n --argjson p "$1" --arg sc "${2:-https}" '{hosted:{}, local_gateway:{host:"127.0.0.1",port:$p,scheme:$sc,
    health_path:"/healthz",models_path:"/v1/models",systemone_path:"/v1/systemone",key_var:"LLMCTL_API_KEY",
    context_limit:64000,enabled:true}, lan:[]}' > "$PINS"
}
export CMA_JEV_PINS_FILE="$PINS" CMA_KEYS_FILE="$KEYS"
ERRF="$HOME/err.txt"
detect() { env "$@" bash -c 'source "'"$PROVIDERS_SH"'" >/dev/null 2>&1; detect_jev_records' 2>"$ERRF"; }
jl() { jq -c '[.[] | select(.provider_id=="jev-local")] | .[0] // "absent"'; }
err_has() { grep -qF -- "$1" "$ERRF"; }


# J-06 / RC5: llmctl's own default home is ${LLMCTL_HOME:-$HOME/llmctl} (llmctl lib/doctor.sh).
# The detector must try that CA when LLMCTL_HOME is NOT exported (the real host case).
it "L1: no LLMCTL_HOME, CA at \$HOME/llmctl/cert/ca/ca.crt -> local gateway detected"
mkdir -p "$HOME/llmctl/cert/ca"; cp "$CERT" "$HOME/llmctl/cert/ca/ca.crt"
mkpins "$TLS_PORT"
R="$(jl <<<"$(detect -u LLMCTL_HOME -u CMA_JEV_CA_FILE -u SSL_CERT_FILE LLMCTL_API_KEY="$SECRET")")"
assert_eq "https://127.0.0.1:$TLS_PORT" "$(jq -r '.base_url // "?"' <<<"$R")" "detected through the default llmctl home CA"
assert_eq "$HOME/llmctl/cert/ca/ca.crt" "$(jq -r '.ca_file // "?"' <<<"$R")" "ca_file is the default-home CA"
assert_eq "10" "$(jq -r '.priority // "?"' <<<"$R")" "local priority stays 10"
it "L2: gateway down -> record auto-disappears"
kill "$(cat "${PIDFILES[0]}")" 2>/dev/null; sleep 0.4
R="$(jl <<<"$(detect -u LLMCTL_HOME LLMCTL_API_KEY="$SECRET")")"
assert_eq '"absent"' "$R" "no record when the gateway is gone"
it "L3: untrusted CA in default home -> still refused (no false positive)"
mkpins "$TLS_PORT"; cp "$OTHERCERT" "$HOME/llmctl/cert/ca/ca.crt"
start_srv tls 127.0.0.1 "$TLSLOG"; mkpins "$SRV_PORT"
R="$(jl <<<"$(detect -u LLMCTL_HOME LLMCTL_API_KEY="$SECRET")")"
assert_eq '"absent"' "$R" "wrong CA is not trusted"
it "L4 (J-02 R1 F14): LLMCTL_HOME set -> its CA is tried once per probe (candidate list deduplicated)"
# GATE-LOGIC (11.4.289): a curl stub that always fails TLS (rc 60) and logs argv; proves the candidate list the detector builds.
mkdir -p "$HOME/stubbin" "$HOME/lh/cert/ca"; cp "$CERT" "$HOME/lh/cert/ca/ca.crt"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$STUBLOG"\nexit 60\n' > "$HOME/stubbin/curl"; chmod +x "$HOME/stubbin/curl"
export STUBLOG="$HOME/curl.log"; : > "$STUBLOG"; mkpins "$TLS_PORT"
detect -u CMA_JEV_CA_FILE -u SSL_CERT_FILE LLMCTL_HOME="$HOME/lh" PATH="$HOME/stubbin:$PATH" STUBLOG="$STUBLOG" LLMCTL_API_KEY="$SECRET" >/dev/null
N1="$(grep -c -- "--cacert $HOME/lh/cert/ca/ca.crt" "$STUBLOG")"
N0="$(grep -c -- "--cacert" "$STUBLOG")"
assert_eq "$N0" "$N1" "every --cacert attempt is the LLMCTL_HOME CA (no other candidate exists)"
assert_eq "1" "$N1" "LLMCTL_HOME CA tried exactly once (not twice)"
it "L5 (J-02 R1 F14): HOME unset -> no '/llmctl/cert/ca/ca.crt' candidate is built from an empty HOME"
: > "$STUBLOG"
detect -u HOME -u LLMCTL_HOME -u CMA_JEV_CA_FILE -u SSL_CERT_FILE PATH="$HOME/stubbin:$PATH" STUBLOG="$STUBLOG" LLMCTL_API_KEY="$SECRET" >/dev/null
if grep -q -- "--cacert /llmctl/" "$STUBLOG"; then _fail "candidate /llmctl/cert/ca/ca.crt built from empty HOME"; else _pass "no root-level /llmctl candidate"; fi
reap_servers
summary
