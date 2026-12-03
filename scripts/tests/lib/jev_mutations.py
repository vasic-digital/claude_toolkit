#!/usr/bin/env python3
"""Mutation table for test_jev_detect_https_mutation.sh.

usage: jev_mutations.py list                -> "<idx>\t<suite>\t<label>" per line
       jev_mutations.py check <root>        -> fast static check: every row's anchor is
                                               present in <root> at least as often as the
                                               row expects (rc 3 + the stale rows on stderr)
       jev_mutations.py apply <idx> <root>  -> apply mutation <idx> inside <root>
                                               (a COPY of the repo; exit 3 if the
                                               pattern is absent = stale table)
Every mutation re-introduces one defect class named in the independent review of
the v1.32.0 release (R1..R6 and the docs-review set); the named suite MUST fail.
"""
import sys

CP = "scripts/claude-providers.sh"
GATE = "scripts/jev-gate.sh"
MCP = "scripts/jev_mcp.py"
LIB = "scripts/lib.sh"
HTTPS = "test_jev_detect_https.sh"
WIRING = "test_llmctl_vision_gate_wiring.sh"
DOCS = "test_docs_hub_engine_release.sh"
HARD = "test_hardening_r2.sh"
KORIG = "test_jev_key_origin_class.sh"
HLIVE = "test_jev_hosted_live_fixes.sh"
PLUGIN = "scripts/opencode-jev-plugin.js"
KHOOK = "test_kimi_render_config_jev_hooks.sh"
SETUP = "test_jev_setup_idempotent.sh"
SETUPSH = "scripts/jev-setup.sh"
KLIB = "scripts/jev-kimi-lib.sh"
LDIR = "scripts/jev-lockdir-lib.sh"
KLOCK = "test_jev_kimi_lock.sh"
LIFE = "test_jev_setup_lifecycle.sh"
GPLACE = "test_jev_gate_placeholder_key.sh"
KCONTRACT = "test_jev_key_contract.sh"
DEMOTE = "test_providers_sync_demote_optin.sh"
HOSTED = "test_jev_gate_hosted_shadow.sh"
BASEH = "test_jev_setup_base_homes.sh"

BS = "\\"   # a single backslash (raw strings cannot end with one)
AUTH = r"""-H @<(printf 'Authorization: Bearer %s\n' "$_key") """.rstrip() + " " + BS
AUTH_ARGV = r"""-H "Authorization: Bearer $_key" """.rstrip() + " " + BS

M = [
 # --- KEY LEAK class
 ("detector: key moved into curl argv (R1)", CP, HTTPS,
  AUTH, AUTH_ARGV, None),
 ("detector: http fallback probe sends Authorization (R2)", CP, HTTPS,
  r"""_hz="$(curl -sf --max-time "$_t" "${_b}${_thpath}" 2>/dev/null)" || _hz="" """.rstrip(),
  r"""_hz="$(curl -sf --max-time "$_t" -H "Authorization: Bearer leaked" "${_b}${_thpath}" 2>/dev/null)" || _hz="" """.rstrip(), 1),
 ("detector: ca_file recorded on http records (R3)", CP, HTTPS,
  r"""_cafield=""; [[ "$_auth" == 1 && -n "$_okca" ]] && _cafield="$_okca" """.rstrip(),
  r"""_cafield="${CMA_JEV_CA_FILE:-}" """.rstrip(), 1),
 ("detector: http record keeps key_var", CP, HTTPS,
  r"""_base="$_b"; _tkeyvar="" """.rstrip(), r"""_base="$_b" """.rstrip(), 1),
 ("detector: http fallback on by default", CP, HTTPS,
  r"""[[ "${CMA_JEV_ALLOW_HTTP:-0}" == "1" || "$_tscheme" == "http" ]] || exit 0""", ":", 1),
 ("detector: loopback matched by prefix (R4)", CP, HTTPS,
  r"""if [[ "$h" =~ ^127(\.[0-9]{1,3}){3}$ ]]; then""", r"""if [[ "$h" == 127.* ]]; then""", 1),
 ("detector: non-loopback plain http allowed", CP, HTTPS,
  r"""if (( ! _loop )); then""", "if false; then", 1),
 ("detector: TLS verification disabled (curl -k)", CP, HTTPS,
  r"""_co=(); [[ -n "$_c" ]] && _co=(--cacert "$_c")""", "_co=(-k)", 1),
 ("detector: only the first CA candidate is tried", CP, HTTPS,
  '              _cas+=("$_c")\n            done', '              [[ ${#_cas[@]} -eq 0 ]] && _cas+=("$_c")\n            done', 1),
 ("detector: HTTP 404 worded as a rejected key", CP, HTTPS,
  "401|403|429)", "401|403|404|429)", 1),
 ("detector: untrusted-CA warning removed", CP, HTTPS,
  "elif (( _certrc != 0 )); then", "elif false; then", 1),
 ("detector: bearer header dropped from the models request", CP, HTTPS,
  r"""                  -H @<(printf 'Authorization: Bearer %s\n' "$_key") \
""", "", 1),
 ("detector: cache drops ca_file", CP, HTTPS,
  """ca_file: (.ca_file // ""),""", "", 1),
 ("live probe: key moved into curl argv", CP, HTTPS,
  r"""-H @<(if [[ "${_h_base%/}" == https://* ]]; then printf 'Authorization: Bearer %s\n' "$_h_secret"; fi)""", r"""-H "Authorization: Bearer $_h_secret" """.rstrip(), 1),
 ("live probe: bearer also sent over plain http (round-5 R4)", CP, "test_jev_probe_http_nokey.sh",
  r"""-H @<(if [[ "${_h_base%/}" == https://* ]];""", r"""-H @<(if [[ "${_h_base%/}" != http://* ]];""", 1),
 ("gate: pins looked up relative to the unresolved symlink path (round-5 m1)", GATE, KORIG,
  'while [ -L "$_selfp" ] && [ "$_hops" -lt 40 ]; do', 'while false; do', 1),
 ("mcp: shipped pins looked up via abspath, not realpath (round-5 m1)", MCP, KORIG,
  'os.path.dirname(os.path.realpath(__file__)), "providers", "jev.json")\n        with', 'os.path.dirname(os.path.abspath(__file__)), "providers", "jev.json")\n        with', 1),
 ("mcp: keys-file path interpolated into shell text (round-5 N3)", MCP, KORIG,
  """["bash", "-c", 'f=$1; v=$2; unset "$v"; source "$f" >/dev/null 2>&1; printf %s "${!v:-}"',
             "_", keys_file, key_var],""", """["bash", "-c", 'source "{0}" >/dev/null 2>&1; printf %s "${{{1}:-}}"'.format(keys_file, key_var)],""", 1),
 ("mcp: bare trusted-origin entry accepts any key variable (round-5 R3)", MCP, KORIG,
  "        if sep and o == origin and k == key_var:", "        if o == origin and (k == key_var or not sep):", 1),
 ("mcp: candidate scheme not lower-cased before the origin check (round-5 R8)", MCP, KORIG,
  '    if not (base or "").lower().startswith("https://"):\n        return ""', '    if not (base or "").startswith("https://"):\n        return ""', 1),
 # --- mcp stdio framing (30 s CONNECT_TIMEOUT regression: replies were always Content-Length framed)
 ("mcp: replies always Content-Length framed (Claude Code CONNECT_TIMEOUT)", MCP, "test_jev_mcp.sh",
  '    if framing == "header":', "    if True:", 1),
 ("mcp: client protocolVersion not echoed", MCP, "test_jev_mcp.sh",
  "pv = want if want in SUPPORTED_PROTOCOL_VERSIONS else PROTOCOL_VERSION", 'pv = "2024-11-05"', 1),
 ("mcp: NDJSON message does not reset the reply framing", MCP, "test_jev_mcp.sh",
  '    _MSG_FRAMING[0] = "ndjson"\n', "", 1),
 ("mcp: unterminated final line dropped at EOF", MCP, "test_jev_mcp.sh",
  "    _drain(buf, eof=True)\n", "    pass\n", 1),
 ("mcp: malformed line kills the server", MCP, "test_jev_mcp.sh",
  "except (ValueError, UnicodeDecodeError):", "except KeyError:", 1),
 ("mcp: notification answered with an error", MCP, "test_jev_mcp.sh",
  "    if req_id is None:\n        return None\n", "", 1),
 # --- gate
 ("gate: key moved into curl argv", GATE, HTTPS,
  AUTH, AUTH_ARGV, 1),
 ("gate: drops --cacert", GATE, HTTPS,
  """${_e_ca:+--cacert "$_e_ca"}""", "", 1),
 ("gate: sends the bearer over http too", GATE, HTTPS,
  """elif [[ "$_base" == https://* ]]; then""", "elif true; then", 1),
 ("gate: ignores JEV_KEY_VAR in the environment", GATE, HTTPS,
  '    _c="${!_kvar:-}"; _key_valid', '    _c=""; _key_valid', 1),
 # --- jev_mcp
 ("mcp: TLS verification off (R5)", MCP, HTTPS,
  "ctx = ssl.create_default_context()", "ctx = ssl._create_unverified_context()", 1),
 ("mcp: JEV_CA_FILE never loaded (R5b)", MCP, HTTPS,
  "    if ca and os.path.isfile(ca):\n        ctx.load_verify_locations(cafile=ca)", "    if ca and os.path.isfile(ca):\n        pass", 1),
 ("mcp: redirects followed with the key", "scripts/http_noredirect.py", HTTPS,
  "handlers = [SameOriginRedirect() if same_origin else NoRedirect()]", "handlers = [urllib.request.HTTPRedirectHandler()]", 1),
 # --- lib.sh
 ("cma_jev_env: exports a CA path that no longer exists (R6)", LIB, HTTPS,
  """if [ -n "$_jev_ca" ] && [ -f "$_jev_ca" ]; then export JEV_CA_FILE""", """if [ -n "$_jev_ca" ]; then export JEV_CA_FILE""", 1),
 ("ensure_active: every exit 75 is a failed rollback", LIB, WIRING,
  """if [[ "$_cma_lc_rows3" != "$_cma_lc_rows" || "$_cma_lc_row3" != "$_cma_lc_row" ]]; then""", "if true; then", 1),
 ("ensure_active: gate exit code replaced by 1", LIB, WIRING,
  'return "$_cma_lc_switch_rc"', "return 1", 1),
 ("ensure_active: STRICT already-active check removed", LIB, WIRING,
  """if [[ "${LLMCTL_VALIDATE_STRICT:-0}" == "1" ]]; then
      local _cma_lc_rv_out""", """if false; then
      local _cma_lc_rv_out""", 1),
 # --- hardening round 2 (HARD suite)
 ("gate: JEV_GATE=off no longer recorded", GATE, HARD,
  "$JEV_STATE_DIR/gate-off.log\" 2>/dev/null || true", "/dev/null 2>/dev/null || true", 1),
 ("jev-setup: consent gate removed", "scripts/jev-setup.sh", HARD,
  'if [ "$CHECK" = 0 ] && [ "$UNINSTALL" = 0 ] && [ "$CONSENT" != 1 ]; then', "if false; then", 1),
 ("assert.sh: zero-assertion file passes", "scripts/tests/lib/assert.sh", HARD,
  "if (( TESTS_PASSED + TESTS_FAILED == 0 )); then", "if false; then", 1),
 ("shared opener follows cross-origin redirects", "scripts/http_noredirect.py", HARD,
  "if self._origin(newurl) != self._origin(req.full_url):", "if False:", 1),
 ("cma_jq_edit swallows a failed edit", "scripts/lib.sh", HARD,
  "    return 1\n  fi\n  mode=", "    return 0\n  fi\n  mode=", 1),
 ("fixture pid lost in a subshell", "scripts/tests/test_failing_layer_attribution.sh", HARD,
  'start_server notools; PORT_NT="$SRV_PORT"', 'PORT_NT="$(start_server notools)"', 1),
# --- review round (NO-GO fix): classes A-C, E
 ("mcp: Authorization no longer stripped for non-https", MCP, HARD,
  'req.headers.pop("Authorization", None)', "pass", 1),
 ("redirect policy: _origin drops the host", "scripts/http_noredirect.py", HARD,
  'return (u.scheme, (u.hostname or "").lower(), port)', "return (u.scheme, port)", 1),
 ("redirect policy: _origin drops the scheme", "scripts/http_noredirect.py", HARD,
  'return (u.scheme, (u.hostname or "").lower(), port)', 'return ((u.hostname or "").lower(), port)', 1),
 ("kimi hooks: stale non-tool matcher restored", "scripts/jev-kimi-tools.txt", KHOOK,
  "Bash|Write|Edit", "Bash|WriteFile|StrReplaceFile", 1),
 ("kimi hooks: backslash in the gate path accepted", KLIB, KHOOK,
  r"""'' | *\\* | *\"* | *[[:cntrl:]]*) return 1 ;;""", r"""'' | *\"* | *[[:cntrl:]]*) return 1 ;;""", 1),
 ("kimi hooks: renderer ignores the consent stamp (agents list)", CP, KHOOK,
  'jev_kimi_stamp_has "$stamp" kimi || return 0', ': # stamp ignored', 1),
 ("kimi hooks: after_sync no longer refreshes the twins", CP, KHOOK,
  '  _cma_jev_write_endpoint_cache "$records"\n  _cma_kimi_jev_hooks_refresh || true\n}', '  _cma_jev_write_endpoint_cache "$records"\n}', 1),
 ("jev-setup: --uninstall leaves the canonical gate copy", SETUPSH, LIFE,
  'rm -f "$GATE_INSTALLED" 2>/dev/null || true', ': # gate copy kept', 1),
 ("jev-setup: _jq_merge ignores jq's exit status", SETUPSH, HARD,
  'if [ "$_jqrc" -eq 0 ] && [ -z "$_jqerr" ] && [ -s "$tmp" ]; then', 'if [ -z "$_jqerr" ] && [ -s "$tmp" ]; then', 1),
 ("mcp: candidate ca_file ignored (per-candidate trust root)", MCP, HARD,
  "    if ca_file:\n        if not os.path.isfile(ca_file)", "    if False:\n        if not os.path.isfile(ca_file)", 1),
 ("mcp: route candidate's ca_file not passed through", MCP, HARD,
  'ca_file=_route_ca_file(candidate.get("ca_file")),', "ca_file=None,", 1),
 ("detector: IPv6 host not bracketed in URLs", CP, HTTPS,
  "    *:*) printf '[%s]' \"$h\" ;;", "    *:*) printf '%s' \"$h\" ;;", 1),
 ("detector: silent on a non-loopback https /healthz failure (warning branch removed)", CP, HTTPS,
  "                  printf 'gateway at https://%s:%s did not answer %s (curl rc %s) - not registered\\n' \\\n                    \"$_uh\" \"$_tport\" \"$_thpath\" \"$_tlsrc\" > \"$_note\"", "                  :", 1),
# --- review round 2 (NO-GO fix): classes A-D, reviewer mutants M2-M4
 ("kimi hooks: control chars accepted in the gate path (reviewer M4)", KLIB, KHOOK,
  r"""'' | *\\* | *\"* | *[[:cntrl:]]*) return 1 ;;""", r"""'' | *\\* | *\"*) return 1 ;;""", 1),
 ("kimi hooks: control chars accepted in the gate path (lifecycle, real jev-setup)", KLIB, LIFE,
  r"""'' | *\\* | *\"* | *[[:cntrl:]]*) return 1 ;;""", r"""'' | *\\* | *\"*) return 1 ;;""", 1),
 ("kimi hooks: over-matching matcher Bash|Write|Edit|ea (reviewer M2)", "scripts/jev-kimi-tools.txt", KHOOK,
  "Bash|Write|Edit", "Bash|Write|Edit|ea", 1),
 ("mcp: candidate ca_file falls through to JEV_CA_FILE (reviewer M3, trust roots mixed)", MCP, HARD,
  "        ca = ca_file\n        ctx.load_verify_locations(cafile=ca)\n        return ctx\n", "        ca = ca_file\n        ctx.load_verify_locations(cafile=ca)\n        if os.environ.get('JEV_CA_FILE'): ctx.load_verify_locations(cafile=os.environ['JEV_CA_FILE'])\n        return ctx\n", 1),
 ("kimi hooks: stamp match is a substring (kimix counts as kimi)", KLIB, KHOOK,
  '*,"${2-}",* | *,all,*) return 0 ;;', '*"${2-}"* | *,all,*) return 0 ;;', 1),
 ("kimi hooks: legacy empty stamp grants consent", KLIB, KHOOK,
  '[ -e "${1-}" ] || return 1', '[ -e "${1-}" ] || return 1; [ -s "$1" ] || return 0', 1),
 ("jev-setup: uninstall of one agent deletes shared artifacts despite other wiring", SETUPSH, LIFE,
  'if [ -n "$keep" ]; then', 'if false; then', 1),
 ("jev-setup: claude --check does not verify the hook target is executable", SETUPSH, LIFE,
  '\n          elif [ ! -x "$_c" ]; then _say "claude: $sf hook target $_c not executable"; _bad=1; fi', '; fi', 1),
 ("jev-setup: kimi --check does not flag a stale matcher", SETUPSH, LIFE,
  'elif [ "$(_kimi_block_current "$conf")" != "$(_kimi_block_desired)" ]; then\n              _say "kimi: $conf hooks STALE', 'elif false; then\n              _say "kimi: $conf hooks STALE', 1),
 ("jev-setup: kimi install does not upgrade a stale marker block", SETUPSH, LIFE,
  'if [ "$(_kimi_block_current "$conf")" != "$(_kimi_block_desired)" ]; then\n                _kimi_block_write', 'if false; then\n                _kimi_block_write', 1),
 ("jev-setup: stamp does not record which agents were selected", SETUPSH, LIFE,
  'agents=%s', 'agents=%.0s', 1),
 ("jev-setup inventory: claude wiring not counted (R8)", SETUPSH, LIFE,
  '&& { found="$found,claude"; break; }', '&& { :; break; }', 1),
 ("jev-setup inventory: kimi wiring not counted (R3)", SETUPSH, LIFE,
  '&& { found="$found,kimi"; break; }', '&& { :; break; }', 1),
 ("jev-setup inventory: opencode wiring not counted (R7)", SETUPSH, LIFE,
  'found="$found,opencode"', ':', 1),
 ("jev-setup uninstall: inventory ignored when deciding to keep the shared gate (R9)", SETUPSH, LIFE,
  'inv="$(_inventory_wiring)"', 'inv=""', 1),
 ("renderer refresh: rewritten config lacking default_model replaces the original (guard removed)", CP, KHOOK,
  " || ! grep -q '^default_model = ' \"$tmp\" 2>/dev/null; then", "; then", 1),
 ("mcp: relative candidate ca_file resolved against the cwd", MCP, HARD,
  'ca_file=_route_ca_file(candidate.get("ca_file")),', 'ca_file=candidate.get("ca_file") or None,', 1),
 ("renderer refresh: write failure replaces the config (fail-closed check removed)", CP, KHOOK,
  '    if ! { awk -v b=\'# cma-jev:hooks BEGIN\' -v e=\'# cma-jev:hooks END\' \'\n        (index($0, b) == 1 && $0 != b) || (index($0, e) == 1 && $0 != e) { bad = 1 }\n        skip { if ($0 == e) skip = 0; next }\n        $0 == b { skip = 1; pend = 0; next }\n        $0 == "" { pend++; next }\n        { while (pend > 0) { print ""; pend-- } print }\n        END { if (skip || bad) exit 7; while (pend > 0) { print ""; pend-- } }\' "$f" \\\n        && { [[ -z "$blk" ]] || printf \'%s\\n\' "$blk"; }; } > "$tmp" 2>/dev/null \\\n       || [[ ! -s "$tmp" ]] || ! grep -q \'^default_model = \' "$tmp" 2>/dev/null; then\n', '    if false; then\n', 1),
# --- R4 reviewer mutations (round 4 review of v1.32.0): each MUST be killed by the named suite
 ("opencode inventory: plugin-file half dropped (o1)", SETUPSH, LIFE,
  """  if [ -e "$HOME/.config/opencode/plugins/jev-gate.js" ] \\
     || jq -e '.mcp.jev' "$OPENCODE_CONFIG" >/dev/null 2>&1; then""",
  """  if jq -e '.mcp.jev' "$OPENCODE_CONFIG" >/dev/null 2>&1; then""", 1),
 ("opencode inventory: .mcp.jev half dropped (o2)", SETUPSH, LIFE,
  """  if [ -e "$HOME/.config/opencode/plugins/jev-gate.js" ] \\
     || jq -e '.mcp.jev' "$OPENCODE_CONFIG" >/dev/null 2>&1; then""",
  """  if [ -e "$HOME/.config/opencode/plugins/jev-gate.js" ]; then""", 1),
 ("agents: empty --agents list accepted (o3)", SETUPSH, LIFE,
  """  [ -n "$csv" ] || _usage_err "--agents needs a non-empty list (claude,kimi,pi,opencode or all)""", "  :", 1),
 ("agents: empty list entry accepted (o3c)", SETUPSH, LIFE,
  """  case ",$csv," in *,,*) _usage_err""", """  case ",$csv," in __NEVER__) _usage_err""", 1),
 ("if-stale: digit check removed (o4)", SETUPSH, LIFE,
  """case "$IF_STALE" in ''|*[!0-9]*) _usage_err "--if-stale needs a number of seconds, got '$IF_STALE'" ;; esac""", ":", 1),
 ("kimi write: backup not fail-closed (o6)", SETUPSH, LIFE,
  """    if _backup "$f" && mv -f "$tmp" "$f"; then""", """    if { _backup "$f" || true; } && mv -f "$tmp" "$f"; then""", 1),
 ("_backup: failed copy reported as success (o6b)", SETUPSH, LIFE,
  """    printf 'jev-setup: backup of %s failed - left untouched (nothing written)\\n' "$1" >&2
    return 1""", """    printf 'jev-setup: backup of %s failed - left untouched (nothing written)\\n' "$1" >&2
    return 0""", 1),
 ("uninstall keep: stamp agents ignored (o8)", SETUPSH, LIFE,
  """  keep="$(_csv_union "$remaining" "$inv")""", """  keep="$(_csv_union "" "$inv")""", 1),
 ("mcp: unreadable explicit ca_file falls back to the default trust (o12)", MCP, HARD,
  """            raise RuntimeError("candidate ca_file is not a readable file")""", "            return ctx", 1),
 ("kimi --check: not-executable gate not reported (o15)", SETUPSH, LIFE,
  """            elif [ ! -x "$GATE_INSTALLED" ]; then
              _say "kimi: $conf hook target $GATE_INSTALLED not executable"; changed=1""",
  """            elif false; then
              :""", 1),
 ("lock: jev-setup pre-flight lock probe removed (R4-1/R5-6)", SETUPSH, KLOCK,
  """  # Pre-flight: fail BEFORE anything is written when the lock cannot be taken.
  if ! jev_kimi_lock "$JEV_STATE_DIR"; then""", """  # Pre-flight: fail BEFORE anything is written when the lock cannot be taken.
  if ! true; then""", 1),
 ("lock: jev-setup section lock _lk never takes the lock (R5-6)", SETUPSH, KLOCK,
  """  if ! jev_kimi_lock "$JEV_STATE_DIR"; then
    printf 'jev-setup: could not take the config lock %s/kimi-config.lock (another run holds it?) - remaining steps skipped""", """  if ! true; then
    printf 'jev-setup: could not take the config lock %s/kimi-config.lock (another run holds it?) - remaining steps skipped""", 1),
 ("lock: refresh takes no lock (R4-1)", CP, LIFE,
  """  jev_kimi_lock "$(_cma_jev_state_dir)"
}""", """  return 0
}""", 1),
 ("lock: refresh block computed BEFORE the lock, stale under it (R4-1)", CP, LIFE,
  """  local f tmp blk real rrc=0
  if ! _cma_kimi_cfg_lock; then
    printf 'claude-providers: could not take the config lock - Kimi twin hooks not refreshed\\n' >&2
    return 0
  fi
  # Computed once per run but UNDER the lock; its warnings (unusable
  # jev-kimi-tools.txt ...) reach stderr.
  blk="$(_cma_kimi_jev_hooks_block)\"""",
  """  local f tmp blk real rrc=0
  blk="$(_cma_kimi_jev_hooks_block)"
  if ! _cma_kimi_cfg_lock; then
    printf 'claude-providers: could not take the config lock - Kimi twin hooks not refreshed\\n' >&2
    return 0
  fi""", 1),
 ("claude --check: interpreter-prefixed command split on spaces (R4-11)", SETUPSH, LIFE,
  """            while [ ! -e "$_w" ] && [[ "$_w" == *" "* ]]; do _w="${_w#* }"; done""",
  """            _w="${_w##* }""" + '"', 1),
 ("lock R5-1: mkdir backend never breaks a stale lockdir (M4)", LDIR, KLOCK,
  """        if ! _cma_lockdir_alive "$holder"; then _cma_lockdir_break_stale "$dir" "$holder"; fi""",
  """        if false; then _cma_lockdir_break_stale "$dir" "$holder"; fi""", 1),
 ("lock R5-1/R6: the pid claim is a plain write, not O_EXCL (mkdir alone is the mutex; M10)", LDIR, KLOCK,
  """_cma_lockdir_claim() { ( set -C; printf""",
  """_cma_lockdir_claim() { ( printf""", 1),
 ("lock R6: breaker role not claimed O_EXCL (any mkdir 'winner' breaks)", LDIR, KLOCK,
  """  if ! _cma_lockdir_claim "$br"; then return 0; fi""",
  """  true""", 1),
 ("lock R5-1: breaker removes without re-reading the observed pid", LDIR, KLOCK,
  """    if { [ -n "$observed" ] && [ "$cur" = "$observed" ] && ! _cma_lockdir_alive "$cur"; } \\""",
  """    if { [ -n "$observed" ] && true; } \\""", 1),
 ("lock R5-1: release is blind (removes a lock owned by another)", LDIR, KLOCK,
  """  if [ "$(_cma_lockdir_pid "$dir")" = "$$" ]; then
    rm -f "$dir/pid" 2>/dev/null; rmdir "$dir" 2>/dev/null""", """  if true; then
    rm -f "$dir/pid" 2>/dev/null; rmdir "$dir" 2>/dev/null""", 1),
 ("lock R5-1: pid-less lockdir never broken (no grace break)", LDIR, KLOCK,
  """        if [ $((now - empty_since)) -ge "$grace" ]; then""", """        if false; then""", 1),
 ("lock R5-1: wait deadline never enforced", LDIR, KLOCK,
  """    [ $((now - start)) -ge "$wait" ] && return 1""", """    :""", 1),
 ("lock R5-2: re-entrant acquire does not count depth (M9)", KLIB, KLOCK,
  """    _JEV_LOCK_DEPTH=$((_JEV_LOCK_DEPTH + 1))
    return 0
  fi
  mkdir -p""", """    return 0
  fi
  mkdir -p""", 1),
 ("lock R5-2: flock -w timeout fails open (M5)", KLIB, KLOCK,
  """    else flock -w "$wait" 7 || { { exec 7>&-; } 2>/dev/null; return 1; }""",
  """    else flock -w "$wait" 7 || { { exec 7>&-; } 2>/dev/null; return 0; }""", 1),
 ("lock R5-2: render decides the hooks block BEFORE the lock (M2)", CP, KLOCK,
  """  if ! _cma_kimi_cfg_lock; then
    rm -f "$tmp"
    cma_warn "kimi config: could not take the config lock — $kdir/config.toml not rewritten"
    return 1
  fi
  _cma_kimi_jev_hooks_block >> "$tmp"
""", """  _cma_kimi_jev_hooks_block >> "$tmp"
  if ! _cma_kimi_cfg_lock; then
    rm -f "$tmp"
    cma_warn "kimi config: could not take the config lock — $kdir/config.toml not rewritten"
    return 1
  fi
""", 1),
 ("refresh R5-5: variant BEGIN/END lines not detected (prefix-only match)", CP, KLOCK,
  """        (index($0, b) == 1 && $0 != b) || (index($0, e) == 1 && $0 != e) { bad = 1 }
""", "", 1),
 ("refresh R5-5: unterminated BEGIN no longer fails closed", CP, KLOCK,
  """END { if (skip || bad) exit 7;""", """END { if (0) exit 7;""", 1),
 ("refresh R5-5: blank lines outside the block dropped", CP, KLOCK,
  """        $0 == "" { pend++; next }""", """        $0 == "" { next }""", 1),
 ("refresh R5-5: malformed block does not make refresh return nonzero", CP, KLOCK,
  """  return "$rrc\"""", """  return 0""", 1),
 ("jev-setup R5-6: config lock held across the whole run", SETUPSH, KLOCK,
  """_ulk() { [ "$CHECK" = 1 ] || jev_kimi_unlock; }""", """_ulk() { :; }""", 1),
 ("jev-setup R5-6: lock fd 7 leaks into the endpoint-env subshell and its keys-file process", SETUPSH, KLOCK,
  "$(exec 7>&-; _jev_endpoint_env)", "$(_jev_endpoint_env)", 3),
# --- docs
 ("docs: README anchor broken (reviewer mutation A)", "README.md", DOCS,
  "(#-constitution-hub-engine)", "(#-constitution-hub-engines-BROKEN)", 1),
 ("docs: mermaid statement broken by a semicolon", "docs/diagrams/decide-gateway-flow.mmd", DOCS,
  "Note over GW: HTTPS only, bearer key mandatory", "Note over GW: HTTPS only; bearer key mandatory", 1),
 ("docs: README names only one third-party submodule", "README.md", DOCS,
  "and\n  `submodules/ccusage`.", ".", 1),

# --- round-3 class: "a key can reach a host that was never validated" (review r2 I-1..I-3)
 ("gate: every https origin counts as pinned (key released anywhere)", GATE, KORIG,
  "    _key_pinned=0\n    # Userinfo", "    _key_pinned=1\n    # Userinfo", 1),
 ("gate: shipped-pin check dropped (api.typesafe.ai no longer released its own key)", GATE, KORIG,
  """if [ "$_key_pinned" = 0 ] && [ -n "$_pinsf" ] && [ -f "$_pinsf" ] && jq -e""", """if false && jq -e""", 1),
 ("gate: pin matches the origin but not the key variable", GATE, KORIG,
  """and (.key_var // "") == $v and (.enabled != false))]""", """and (.enabled != false))]""", 1),
 ("gate: operator trusted-origin list ignores the key variable", GATE, KORIG,
  """[ "${_t#*=}" = "$_kvar" ] && """, """true && """, 1),
 ("gate: loopback octets above 255 accepted (127.999.0.1)", GATE, KORIG,
  r""" \
         && ! printf '%s' "$_h" | grep -qE '(^|\.)(25[6-9]|2[6-9][0-9]|[3-9][0-9][0-9])(\.|$)'; then""", """; then""", 1),
 ("gate: userinfo/backslash/percent authority not refused", GATE, KORIG,
  r"""case "$_origin" in *[@\\%[:space:]]*) _origin="" ;; esac""", ":", 1),
 ("gate: unpinned origin still makes the request (key_unpinned ignored)", GATE, KORIG,
  """    [ "$_key_pinned" = 1 ] || { _no_key=2; _key=""; return 0; }""", "    :", 1),
 ("gate: endpoint cache attests a key (cache used as a pin)", GATE, HLIVE,
  "    _key_pinned=0\n    # Userinfo", "    _key_pinned=$( [ -s \"${CMA_PROVIDERS_DIR:-/nonexistent}/jev-endpoints.json\" ] && echo 1 || echo 0 )\n    # Userinfo", 1),
 ("mcp: key released to any https base (origin rule removed)", MCP, KORIG,
  '    if src == "var" and key and not _origin_allows_key(base, kv):', "    if False:", 1),
 ("mcp: shipped pins read from an environment override", MCP, KORIG,
  """path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "providers", "jev.json")""",
  """path = os.environ.get("CMA_JEV_PINS_FILE") or os.path.join(os.path.dirname(os.path.realpath(__file__)), "providers", "jev.json")""", 1),
 ("mcp: pin matches the origin but not the key variable", MCP, KORIG,
  "    if (origin, key_var) in _shipped_pins():", "    if any(o == origin for o, _k in _shipped_pins()):", 1),
 ("mcp: userinfo/backslash/percent authority accepted", MCP, KORIG,
  r"""    if re.search(r"[@\\%\s]", hostport):
        return False""", "    pass", 1),
 ("plugin: key released to any https base (origin rule removed)", PLUGIN, KORIG,
  "    if (!originAllowsKey(base, keyVar)) { out.key_unpinned = true; return out; }", "    if (false) { out.key_unpinned = true; return out; }", 1),
 ("plugin: pin matches the origin but not the key variable", PLUGIN, KORIG,
  "  if (SHIPPED_ORIGINS.includes(`${origin}=${keyVar}`)) return true;", "  if (SHIPPED_ORIGINS.some((s) => s.startsWith(origin + \"=\"))) return true;", 1),
 ("plugin: key_var unvalidated and interpolated into the shell script text", PLUGIN, KORIG,
  r"""  if (!KEYVAR_RE.test(keyVar)) return "";
  if (keyValid(keyVar, process.env[keyVar])) return process.env[keyVar];
  let v = "";
  try {
    // key_var travels as DATA in the environment, never inside the script text. The ambient value is unset first so only the keys file answers.
    v = execFileSync("bash", ["-c",
      'unset "$KV"; source "${CMA_KEYS_FILE:-$HOME/api_keys.sh}" >/dev/null 2>&1; printf %s "${!KV:-}"'],""",
  r"""  if (process.env[keyVar]) return process.env[keyVar];
  let v = "";
  try {
    // key_var travels as DATA in the environment, never inside the script text. The ambient value is unset first so only the keys file answers.
    v = execFileSync("bash", ["-c",
      'unset "$KV"; source "${CMA_KEYS_FILE:-$HOME/api_keys.sh}" >/dev/null 2>&1; printf %s "${' + keyVar + ':-}"'],""", 1),
 ("plugin: key_var not validated before use", PLUGIN, KORIG,
  "  if (!KEYVAR_RE.test(keyVar)) return \"\";", "", 1),
 ("plugin: providers dir hardcoded (CMA_PROVIDERS_DIR ignored)", PLUGIN, KORIG,
  "process.env.CMA_PROVIDERS_DIR", "process.env.CMA_PROVIDERS_DIR_IGNORED", 1),
 ("probe: systemone_path not validated (userinfo path reaches curl)", CP, KORIG,
  """if [[ "$_h_spath" =~ ^/[A-Za-z0-9._~/-]*$ && "$_h_spath" != *..* ]]; then _h_pathok=1; fi""", "_h_pathok=1", 1),
 ("probe: path validation and final-URL host re-classification both removed", CP, KORIG,
  r"""      if [[ "$_h_spath" =~ ^/[A-Za-z0-9._~/-]*$ && "$_h_spath" != *..* ]]; then _h_pathok=1; fi
      if (( ! _h_pathok )); then _h_send=0
      elif [[ "$(_cma_jev_base_host_class "${_h_base%/}")" == "loopback" && "$(_cma_jev_base_host_class "${_h_base%/}$_h_spath")" == "loopback" ]]; then _h_send=1""",
  r"""      _h_pathok=1
      if false; then _h_send=0
      elif [[ "$(_cma_jev_base_host_class "${_h_base%/}")" == "loopback" ]]; then _h_send=1""", 1),
 ("probe: shipped-pin check dropped (any https base receives the key)", CP, KORIG,
  """elif [[ "${_h_base%/}" == https://* ]] && jq -e --arg h "$_hs\"""", """elif [[ "${_h_base%/}" == https://* ]] && true || jq -e --arg h "$_hs\"""", 1),
 ("host classifier: userinfo guard removed and port grammar loosened", CP, KORIG,
  r"""  case "$auth" in
    ""|*[@\\%[:space:]]*) printf 'invalid'; return 0 ;;
  esac
  if [[ "$auth" =~ ^(\[[^]]+\]|[^:]+)(:[0-9]+)?$ ]]; then host=""",
  r"""  case "$auth" in
    "") printf 'invalid'; return 0 ;;
  esac
  if [[ "$auth" =~ ^(\[[^]]+\]|[^:]+)(:.*)?$ ]]; then host=""", 1),
 # --- round-3 review set (I-1, I-2, minors a/b/c/d, redirect nit)
 ("gate: disabled shipped pin still attests (enabled check removed)", GATE, KORIG,
  """ and (.enabled != false))] | length > 0'""", """)] | length > 0'""", 1),
 ("probe: disabled shipped pin still attests (enabled check removed)", CP, KORIG,
  """ and ($p.enabled != false)'""", """'""", 1),
 ("gate: origin compare replaced by full base_url equality (openrouter path breaks)", GATE, KORIG,
  """select((try (.base_url | capture("^(?<o>https://[^/?#]+)").o) catch "") == $o""",
  """select((.base_url // "") == $o""", 1),
 ("mcp: shipped pins keep the full base_url instead of the origin", MCP, KORIG,
  """out.add((m.group(1), h.get("key_var") or ""))""", """out.add((h.get("base_url"), h.get("key_var") or ""))""", 1),
 ("gate: trusted-origins list pathname-globbed again", GATE, KORIG,
  """for _t in "${_tlist[@]}"; do""", """for _t in $CMA_JEV_TRUSTED_ORIGINS; do""", 1),
 ("plugin: fetch follows redirects with the bearer", PLUGIN, KORIG,
  """        redirect: "error",""", """        redirect: "follow",""", 1),
 ("mcp: routes candidate sends its key to any https origin", MCP, KORIG,
  '    if src == "var" and key and not _origin_allows_key(base, kv):\n        raise', "    if False:\n        raise", 1),
 ("jev-setup: state dir ignores CMA_PROVIDERS_DIR", SETUPSH, LIFE,
  """  if [ -n "${CMA_PROVIDERS_DIR:-}" ]; then JEV_STATE_DIR="$CMA_PROVIDERS_DIR/jev-state"
  else JEV_STATE_DIR="$HOME/.local/state/jev"; fi""",
  """  JEV_STATE_DIR="$HOME/.local/state/jev\"""", 1),
 ("gate: relative symlink target not resolved against the link's directory (round-6 m1 mutant A)", GATE, KORIG,
  '*) _selfp="$(dirname "$_selfp")/$_lnk" ;; esac', '*) _selfp="$_lnk" ;; esac', 1),
 ("gate: symlink hop bound reduced to one hop (round-6 m1 mutant B)", GATE, KORIG,
  '[ "$_hops" -lt 40 ]', '[ "$_hops" -lt 1 ]', 1),
 ("gate: failed cd falls back to the lexical directory instead of failing closed (round-6 N5)", GATE, KORIG,
  '  [ -n "$_pinsd" ] && [ -f "$_pinsd/providers/jev.json" ] && printf \'%s\' "$_pinsd/providers/jev.json"', '  printf \'%s\' "${_pinsd:-$(dirname "$_selfp")}/providers/jev.json"', 1),
 ("gate: pin-directory cd honours an exported CDPATH (round-7 N7)", GATE, KORIG,
  'CDPATH= cd -P -- "$(dirname -- "$_selfp")"', 'cd "$(dirname "$_selfp")"', 1),
 # --- v1.33.2: LLMCTL_API_KEY format contract, applied in lock-step by every consumer
 ("gate: LLMCTL key length floor dropped (placeholder accepted)", GATE, GPLACE,
  '{32,512}$', '{1,512}$', 1),
 ("gate: format check not applied to the environment value", GATE, GPLACE,
  '    _c="${!_kvar:-}"; _key_valid "$_kvar" "$_c" && [ "$_c" != "$_ovr" ] && _key="$_c"', '    _c="${!_kvar:-}"; [ -n "$_c" ] && [ "$_c" != "$_ovr" ] && _key="$_c"', 1),
 ("mcp: LLMCTL key length floor dropped (placeholder accepted)", MCP, KCONTRACT,
  '[A-Za-z0-9_-]{32,512}', '[A-Za-z0-9_-]{1,512}', 1),
 ("mcp: fullmatch weakened to match (trailing-garbage accepted)", MCP, KCONTRACT,
  '_LLMCTL_KEY_RE.fullmatch(value) is not None', '_LLMCTL_KEY_RE.match(value) is not None', 1),
 ("mcp: environment value not format-checked", MCP, KCONTRACT,
  '    if _key_valid(key_var, envv) and envv != exclude:', '    if envv and envv != exclude:', 1),
 ("mcp: keys-file value not format-checked", MCP, KCONTRACT,
  '    if _key_valid(key_var, val) and val != exclude:', '    if val and val != exclude:', 1),
 ("mcp: key-file value not format-checked", MCP, KCONTRACT,
  '    return kf if _key_valid(key_var, kf) and kf != exclude else ""', '    return kf if kf and kf != exclude else ""', 1),
 ("plugin: LLMCTL key length floor dropped (placeholder accepted)", PLUGIN, KCONTRACT,
  '{32,512}$/', '{1,512}$/', 1),
 ("plugin: environment value not format-checked", PLUGIN, KCONTRACT,
  'if (keyValid(keyVar, process.env[keyVar])) return process.env[keyVar];', 'if (process.env[keyVar]) return process.env[keyVar];', 1),
 ("plugin: keys-file value not format-checked", PLUGIN, KCONTRACT,
  '  if (keyValid(keyVar, v)) return v;', '  if (v) return v;', 1),
 ("plugin: key-file value not format-checked", PLUGIN, KCONTRACT,
  '  return keyValid(keyVar, kf) ? kf : "";', '  return kf;', 1),
 # --- v1.33.2: sync demotion is opt-in
 ("providers: sync demotes orphans by default (opt-in lost)", CP, DEMOTE,
  '    if (( ! DEMOTE )); then\n      orphans+=', '    if false; then\n      orphans+=', 1),
 ("providers: --demote flag not parsed", CP, DEMOTE,
  '    --demote) DEMOTE=1; shift ;;', '    --demote) shift ;;', 1),
 ("providers: orphans no longer reported when not demoting", CP, DEMOTE,
  '  if (( ! DEMOTE )) && [[ -n "$orphans" ]]; then', '  if false; then', 1),
 # --- v1.33.2: hosted never enforces
 ("gate: hosted endpoint no longer clamped to shadow", GATE, HOSTED,
  'if _jev_host_is_local "$_used_base"; then _src=local; else _src=hosted; fi', 'if true; then _src=local; else _src=hosted; fi', 1),
 ("gate: every endpoint treated as hosted (local enforcement lost)", GATE, HOSTED,
  'if _jev_host_is_local "$_used_base"; then _src=local; else _src=hosted; fi', 'if false; then _src=local; else _src=hosted; fi', 1),
 ("gate: RFC1918 10/8 not local", GATE, HOSTED,
  '    [ "$o1" = 10 ] && return 0\n', '', 1),
 ("gate: 172.16/12 range widened past 31", GATE, HOSTED,
  '[ "$o2" -le 31 ]', '[ "$o2" -le 255 ]', 1),
 ("gate: userinfo authority accepted as local", GATE, HOSTED,
  '  case "$a" in *[@\\\\%[:space:]]*|"") return 1 ;; esac\n', '', 1),
 ("plugin: hosted endpoint no longer clamped to shadow", PLUGIN, HOSTED,
  'return MODE === "enforce" && !hostIsLocal(baseUrl) ? "shadow" : MODE;', 'return MODE;', 1),
 ("plugin: every endpoint treated as hosted", PLUGIN, HOSTED,
  'return MODE === "enforce" && !hostIsLocal(baseUrl) ? "shadow" : MODE;', 'return MODE === "enforce" ? "shadow" : MODE;', 1),
 ("plugin: userinfo authority accepted as local", PLUGIN, HOSTED,
  'if (!a || /[@\\\\%\\s]/.test(a)) return false;', 'if (!a) return false;', 1),
 ("plugin: enforce throw ignores effective mode", PLUGIN, HOSTED,
  '    if (rowMode === "enforce" && answer === "deny") {', '    if (MODE === "enforce" && answer === "deny") {', 1),
 ("jev-setup: --base-homes flag not parsed", SETUPSH, BASEH,
  '    --base-homes) BASE_HOMES=1; shift ;;', '    --base-homes) shift ;;', 1),
 ("jev-setup: env JEV_WIRE_AGENT_HOMES ignored", SETUPSH, BASEH,
  'BASE_HOMES=0; [ "${JEV_WIRE_AGENT_HOMES:-0}" = 1 ] && BASE_HOMES=1', 'BASE_HOMES=0', 1),
 ("jev-setup: base homes always wired without opt-in", SETUPSH, BASEH,
  '  [ "$BASE_HOMES" = 1 ] || [ "$UNINSTALL" = 1 ] || [ "${_INVENTORY:-0}" = 1 ] || [ "$1" = 1 ]', '  true', 1),
 ("jev-setup: uninstall no longer reaches base homes", SETUPSH, BASEH,
  '  [ "$BASE_HOMES" = 1 ] || [ "$UNINSTALL" = 1 ] ||', '  [ "$BASE_HOMES" = 1 ] ||', 1),
 ("jev-setup: marked base home not maintained without opt-in", SETUPSH, BASEH,
  '|| [ "${_INVENTORY:-0}" = 1 ] || [ "$1" = 1 ]', '|| [ "${_INVENTORY:-0}" = 1 ]', 1),
 ("jev-setup: ~/.kimi-code not treated as a native kimi home", SETUPSH, BASEH,
  '      */.kimi-code-*|*/.kimi-code)', '      */.kimi-code-*)', 1),
 ("jev-setup: homes not deduplicated by physical path", SETUPSH, BASEH,
  '    case "$seen" in *$\'\\n\'"$r"$\'\\n\'*) continue ;; esac', '    :', 1),
 ("jev-setup: ~/.pi wired without opt-in", SETUPSH, BASEH,
  '    [ "$BASE_HOMES" = 1 ] && [ -d "$HOME/.pi" ] && printf', '    [ -d "$HOME/.pi" ] && printf', 1),
 # --- v1.33.2: hermetic sandbox
 ("sandbox: ambient Jev environment no longer scrubbed", "scripts/tests/lib/sandbox.sh", "test_sandbox_hermetic_jev.sh",
  'JEV_*|CMA_JEV_*|LLMCTL_API_KEY|TYPESAFE_API_KEY|TYPESAFE_AI_API_KEY|TYPESAFE_BASE_URL|OPENROUTER_API_KEY) unset "$_cma_v" ;;', 'JEV_*|CMA_JEV_*|LLMCTL_API_KEY|TYPESAFE_API_KEY|TYPESAFE_AI_API_KEY|TYPESAFE_BASE_URL|OPENROUTER_API_KEY) : ;;', 1),
]

# Rows whose kill needs an environment capability the owning suite probes itself and honestly SKIPs when it is missing
# (label -> regex of that suite's own SKIP line). Root cause (2026-10-27): "mermaid statement broken by a semicolon" can only be
# killed by test_docs_hub_engine_release.sh's mmdc render check; on a host whose mmdc cannot render (no browser) that check is a
# reported SKIP, the suite stays green, and the harness counted the surviving mutant as a defect of the suite. `envgate <idx> <suite-output>`
# prints the matching SKIP line (rc 0) only for a listed row whose suite output carries it; the harness then reports the row as SKIP
# (unproven here, never PASS). A row whose suite output has no such SKIP line is still a survivor and still fails.
ENV_GATED = {
    "docs: mermaid statement broken by a semicolon": r"\[SKIP\].*mmdc (not installed|cannot render)",
}

def main():
    if sys.argv[1] == "list":
        for i, m in enumerate(M):
            print("%d\t%s\t%s" % (i, m[2], m[0]))
        return 0
    if sys.argv[1] == "check":
        stale = []
        for i, (label, f, suite, old, new, count) in enumerate(M):
            try:
                s = open(sys.argv[2] + "/" + f, encoding="utf-8").read()
            except OSError:
                stale.append("%d\t%s\tfile missing: %s" % (i, label, f)); continue
            if old == new:
                stale.append("%d\t%s\told == new" % (i, label))
            elif s.count(old) < (1 if count is None else count):
                stale.append("%d\t%s\tanchor present %d time(s), row expects %s" % (i, label, s.count(old), "1+" if count is None else count))
        for r in stale:
            print("stale row " + r, file=sys.stderr)
        return 3 if stale else 0
    if sys.argv[1] == "envgate":
        import re
        pat = ENV_GATED.get(M[int(sys.argv[2])][0])
        if not pat:
            return 1
        for line in open(sys.argv[3], encoding="utf-8", errors="replace"):
            line = re.sub(r"\x1b\[[0-9;]*m", "", line)
            if re.search(pat, line):
                print(line.strip())
                return 0
        return 1
    idx, root = int(sys.argv[2]), sys.argv[3]
    label, f, suite, old, new, count = M[idx]
    p = root + "/" + f
    s = open(p, encoding="utf-8").read()
    if old not in s:
        print("pattern absent: " + label, file=sys.stderr)
        return 3
    s = s.replace(old, new) if count is None else s.replace(old, new, count)
    open(p, "w", encoding="utf-8").write(s)
    return 0

if __name__ == "__main__":
    sys.exit(main())
