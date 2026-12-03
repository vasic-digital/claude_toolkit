#!/usr/bin/env python3
"""jev_mutants_r3.py <copy_of_scripts_dir> <mutant_id> | --list : apply ONE mutant by exact-string replacement.
Exit 3 when an anchor is absent or its count differs (a stale mutant must fail loudly, never silently pass).
Mutants of review rounds 1-5 against jev-gate.sh / jev_mcp.py / opencode-jev-plugin.js; each carries the suite(s) that must kill it (see test_jev_mutants_r3.sh)."""
import os, sys

G, M, P = "jev-gate.sh", "jev_mcp.py", "opencode-jev-plugin.js"
AWK = "_e_timeout=$(awk -v t=\"$JEV_GATE_TIMEOUT\" -v r=\"$_remaining\" 'BEGIN{x=(r<t*1000)?r/1000:t; if(x<0.3)x=0.3; printf \"%.3f\", x}')"
MUT = {
    "M1_402_not_out_of_credits": [(G, '402) _a_fb="out_of_credits" ;;', '402) _a_fb="endpoint_error" ;;', 1)],
    "M2_cooldown_ignores_key_rotation": [(G, 'if [ "$_okfp" = "$_key_fp" ]; then', 'if true; then', 1)],
    "M3_override_offered_to_hops": [(G, 'if [ "$_e_primary" = 1 ] && [ -n "$_ovr" ]; then _key="$_ovr"; _src=override', 'if [ -n "$_ovr" ]; then _key="$_ovr"; _src=override', 1)],
    "M4_origin_pinning_removed": [(G, '[ "$_key_pinned" = 1 ] || { _no_key=2; _key=""; return 0; }', ':', 1)],
    "M5_hosted_answer_enforces": [(G, 'else _log_ans="$ans"; _final=pass; _log_mode=shadow; fi ;;', 'else _log_ans="$ans"; _final="$ans"; _log_mode=shadow; fi ;;', 1)],
    "N1_cascade_stops_after_first_hop": [(G, '   _health_fail "$_id" "$_a_fb" "$_key_fp"\n', '   _health_fail "$_id" "$_a_fb" "$_key_fp"; break\n', 1)],
    "N2_429_not_cooled": [(G, '    rate_limited)   steps=(60 120 300 900) ;;\n', '', 1)],
    "N3_sample_unredacted": [(G, 'python3 -I -c "$_SKEL_PY" "$_tool" 2>/dev/null && return 0', 'cat && return 0', 1)],
    "N4_hop_timeout_ignores_budget": [(G, AWK, '_e_timeout="$JEV_GATE_TIMEOUT"', 1)],
    "N5_health_0600_dropped": [(G, 'cat > "$t" && chmod 600 "$t" && mv -f', 'cat > "$t" && chmod 644 "$t" && mv -f', 1),
                               (G, 't=$(umask 077; mktemp "$JEV_STATE_DIR/.health.XXXXXX" 2>/dev/null) || return 0', 't=$(umask 022; mktemp "$JEV_STATE_DIR/.health.XXXXXX" 2>/dev/null) || return 0', 1)],
    "N6_gate_seen_keys_removed": [(G, 'if [ -n "$_kh" ] && [ -n "$_seen_o" ] && [ "$_seen_o" != "$_origin" ]; then _key=""', 'if false; then _key=""', 1)],
    "N7_gate_override_mirror_check_removed": [(G, '[ "$_c" != "$_ovr" ] && _key="$_c"', '_key="$_c"', 3),
                                              (G, '[ "$_src" = override ] || { [ -n "$_ovr" ] && [ "$_key" = "$_ovr" ] && _key=""; }', ':', 1)],
    "N8_mcp_seen_check_removed": [(M, 'if prev is not None and prev != origin:', 'if False:', 1)],
    "N9_mcp_override_mirror_check_removed": [(M, '_stage_value(kv, ovr) if kv else ""', '_stage_value(kv, None) if kv else ""', 1),
                                             (M, 'if src == "var" and ovr and key == ovr:', 'if False:', 1)],
    "N10_mcp_hop_timeout_ignores_budget": [(M, 'hop_t = max(0.3, min(t_one, total - (now - t0)))', 'hop_t = t_one', 1)],
    "N11_num_or_zero_passthrough": [(G, "''|*[!0-9]*) printf 0 ;;", "''|*[!0-9]*) printf '%s' \"${1:-}\" ;;", 1)],
    "N12_mcp_402_not_classified": [(M, '        if c == 402:\n            return "out_of_credits"\n', '', 1)],
    "N13_failclosed_no_answer_row_removed": [(G, 'elif [ "$pol" = closed ]; then _log_ans=deny; _final=deny', 'elif false; then _log_ans=deny; _final=deny', 1)],
    "N14_mcp_health_0600_dropped": [(M, 'fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)', 'fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)', 1)],
    "N15_calibration_rate_ignored": [(G, 'n=$((10#${n:0:9}))', 'n=1', 2)],
    "N16_keysfile_subshell_inherits_env": [(G, "bash -c 'unset \"$2\"; source \"$1\"", "bash -c 'source \"$1\"", 1)],
    "N17_mcp_http_resolves_key": [(M, 'if not (base or "").lower().startswith("https://"):\n        return ""', 'if False:\n        return ""', 1)],
    "N18_sample_blocks_the_decision": [(G, '( _calibration_sample --selected ) </dev/null >/dev/null 2>&1 &', '( _calibration_sample --selected ) </dev/null >/dev/null 2>&1', 1)],
    "N19_mcp_health_hostile_not_filtered": [(M, '            if not isinstance(v, dict):\n                continue\n', '', 1)],
    "N20_timeout_clamp_removed": [(G, 'if (t>m) t=m;', '', 1)],
    "N21_gate_http_resolves_key": [(G, '[[ "$_e_base" == https://* ]] || return 0 ', ':  ', 1)],
    # review round 4 (F-A, F-B, minors) + the round-3 reviewer's R8
    "R8_mcp_cascade_off_ignored": [(M, 'cascade = os.environ.get("JEV_CASCADE", "on") != "off"', 'cascade = True', 1)],
    "R4A1_gate_primary_default_typesafe": [(G, '_kvars=("$_op_kvar")', '_kvars=("${_op_kvar:-TYPESAFE_API_KEY}")', 1),
                                           (G, 'then _kvars[0]="$(_jev_pin_kvar "$JEV_BASE_URL")"; fi', 'then :; fi', 1)],
    "R4A2_gate_primary_kvar_not_from_entry": [(G, '    _kvars[0]="$_ckv"   # J-09b', '    :   # J-09b', 1)],
    "R4A3_mcp_primary_kvar_from_cache0": [(M, '    if _primary_entry() is not None:   # J-09b: the matched entry\'s key_var always wins\n        return _cached_key_var()\n', '    return "TYPESAFE_API_KEY"\n', 1)],
    "R4A4_mcp_primary_model_ca_ignored": [(M, '            hops[0]["model"] = model or e.get("model") or "jev-latest"\n            hops[0]["ca"] = e.get("ca_file") or ""\n', '', 1)],
    "R4B1_gate_malformed_2xx_accepted": [(G, '      allow|ask|deny) : ;;\n      *) _a_fb="endpoint_error" ;;', '      *) : ;;', 1)],
    "R4B2_mcp_answer_unchecked": [(M, '    if not _answers_carry(data, questions):\n        raise', '    if False:\n        raise', 1)],
    "R4m2_gate_passthrough_logged_enforced": [(G, '[ "$_lm" = "enforce" ] && [ "${_final:-pass}" != pass ] && _enforced=true', '[ "$_lm" = "enforce" ] && _enforced=true', 1)],
    "R4m5_gate_fails_not_reset": [(G, 'if [ "$(_health_get "$id" reason)" != "$reason" ] || [ "$(_health_get "$id" kfp)" != "$kfp" ]; then fails=0; fi', ':', 1)],
    # review round 5 (V1-V4 of the round-4 reviewer, F1 / F2 / F4 / m1)
    "V1_mcp_bool_noul_accepted": [(M, '            if isinstance(v, bool):\n                return False\n', '', 1)],
    "V2_mcp_noul_range_unchecked": [(M, '(t == "noul" and not 0 <= v <= 1)', 'False', 1)],
    "V3_gate_hop_ambient_ca": [(G, '_cas+=("$_cca")', '_cas+=("${_cca:-${JEV_CA_FILE:-}}")', 1)],
    "V4_gate_primary_ambient_model": [(G, '_models[0]="${_cmodel:-jev-latest}"', '_models[0]="${_cmodel:-${JEV_MODEL:-jev-latest}}"', 1)],
    "R5F1_gate_foreign_pair_honoured": [(G, '  if [ "$_r_found" = 1 ]; then [ "$_r_id" = "$CMA_JEV_ENDPOINT_ID" ] || _foreign=1\n  elif [ "$_id_named" = 1 ]; then _foreign=1\n', '  if false; then :\n  elif false; then :\n', 1)],
    "R5F1_mcp_foreign_pair_honoured": [(M, '    cid = os.environ.get("CMA_JEV_ENDPOINT_ID", "")\n    if not cid:\n        return False\n', '    return False\n', 1)],
    "R5F2_mcp_hop_ambient_ca": [(M, '"ca": e.get("ca_file") or "", "kv"', '"ca": e.get("ca_file") or None, "kv"', 1)],
    "R5F2_mcp_primary_ambient_ca": [(M, '        return e.get("ca_file") or ""\n    if _launcher_foreign()', '        return e.get("ca_file") or None\n    if _launcher_foreign()', 1)],
    "R5m1_gate_risky_unchecked": [(G, '''        | (($a | type) == "number" and $a >= 0 and $a <= 1)\n          or (($a == "yes" or $a == "no") and ($p == null or (($p | type) == "number" and $p >= 0 and $p <= 1)))\' >/dev/null 2>&1 \\\n      || _a_fb="endpoint_error"''', '''        | true\' >/dev/null 2>&1 \\\n      || _a_fb="endpoint_error"''', 1)],
    "R5OCA_plugin_typesafe_default": [(P, 'keyVar = entry ? (entry.key_var || "") : (opKv || pinKeyVar(base));', 'keyVar = (entry ? (entry.key_var || "") : (opKv || pinKeyVar(base))) || "TYPESAFE_API_KEY";', 1)],
    "R5OCB1_plugin_non2xx_unchecked": [(P, '      if (!resp.ok) {', '      if (false) {', 1)],
    "R5OCB2_plugin_invalid_answer_accepted": [(P, 'if (!["allow", "ask", "deny"].includes(rawChoice) || !riskOk) {', 'if (false) {', 1)],
    # J-09b (fresh budget): the shared resolution contract, F-C hosted skeleton, probability validation, plugin no-request rows
    "J1_gate_free_label_overrides_matched": [(G, '  if [ "$_r_found" = 1 ]; then [ "$_r_id" = "$CMA_JEV_ENDPOINT_ID" ] || _foreign=1\n  elif', '  if [ "$_r_found" = 1 ]; then :\n  elif', 1)],
    "J2_gate_unknown_id_not_foreign": [(G, '  elif [ "$_id_named" = 1 ]; then _foreign=1\n', '  elif false; then _foreign=1\n', 1)],
    "J3_gate_foreign_keeps_model_ca": [(G, 'if [ "$_foreign" = 1 ]; then _models=("jev-latest"); _cas=(""); fi', ':', 1)],
    "J4_mcp_foreign_keeps_ca": [(M, '    if _launcher_foreign():   # J-09b: the foreign pair\'s JEV_CA_FILE is dropped with the rest\n        return ""\n', '', 1)],
    "J12_gate_op_kvar_overrides_entry": [(G, '    _kvars[0]="$_ckv"   # J-09b', '    [ -n "$_op_kvar" ] || _kvars[0]="$_ckv"   # J-09b', 1)],
    "J13_mcp_op_kvar_overrides_entry": [(M, '    if _primary_entry() is not None:   # J-09b: the matched entry\'s key_var always wins\n        return _cached_key_var()\n    kv = "" if _launcher_foreign() else os.environ.get("JEV_KEY_VAR", "")\n    return kv or _pin_kvar(_endpoint())', '    kv = "" if _launcher_foreign() else os.environ.get("JEV_KEY_VAR", "")\n    if kv:\n        return kv\n    if _primary_entry() is not None:\n        return _cached_key_var()\n    return _pin_kvar(_endpoint())', 1)],
    "J14_plugin_op_kvar_overrides_entry": [(P, 'keyVar = entry ? (entry.key_var || "") : (opKv || pinKeyVar(base));', 'keyVar = opKv || (entry ? (entry.key_var || "") : pinKeyVar(base));', 1)],
    "J5_mcp_foreign_keeps_model": [(M, 'model or ("jev-latest" if _launcher_foreign() else None)', 'model', 1)],
    "J6_plugin_norequest_always_allow": [(P, 'const ans = floor === "ask" ? "ask" : ((process.env.JEV_GATE_FAIL || "open") === "closed" ? "deny" : "allow");', 'const ans = floor === "ask" ? "ask" : "allow";', 1)],
    "J7_gate_raw_state_to_hosted": [(G, 'else _req=$(_build_req "$_e_model" skeleton); fi', 'else _req=$(_build_req "$_e_model"); fi', 1)],
    "J8_plugin_raw_state_to_hosted": [(P, 'hostIsLocal(ep.base_url) ? rawState : skeletonOf(tool, argsStr)', 'rawState', 1)],
    "J9_gate_prob_unchecked": [(G, '($p == null or (($p | type) == "number" and $p >= 0 and $p <= 1))', 'true', 1)],
    "J10_mcp_prob_unchecked": [(M, 'if py is not None and (isinstance(py, bool) or not isinstance(py, (int, float)) or not 0 <= py <= 1):', 'if False and (isinstance(py, bool) or not isinstance(py, (int, float)) or not 0 <= py <= 1):', 1)],
    "J11_plugin_prob_unchecked": [(P, '(py === undefined || py === null || (typeof py === "number" && py >= 0 && py <= 1))', 'true', 1)],
    "RM1_gate_takes_last_match": [(G, 'if [ "$_r_found" = 0 ] && [ "$(_rstrip_slashes "$_cbase")" = "$_pb" ]; then', 'if [ "$(_rstrip_slashes "$_cbase")" = "$_pb" ]; then', 1)],
    "R2_gate_dup_becomes_hop": [(G, '    [ "$_pmatched" = 0 ] || continue\n', '    :\n', 1)],
    "R3_mcp_dup_overwrites": [(M, '            if matched:\n                continue   # contract R', '            if False:\n                continue   # contract R', 1)],
    "R4_plugin_cache_unsorted": [(P, '.sort((a, b) => pr(a.e) - pr(b.e) || a.i - b.i)', '.sort(() => 0)', 1)],
    "H1_gate_minted_hosted_id_honoured": [(G, 'if [ -n "$_ho" ] && [ "$_ho" != "$(_jev_origin_of "$JEV_BASE_URL")" ]; then _foreign=1; fi', ':', 1)],
    "H2_mcp_minted_hosted_id_honoured": [(M, '    return bool(ho) and ho != (m.group(1) if m else "")', '    return False', 1)],
    "H3_plugin_minted_hosted_id_honoured": [(P, '(eps.some((e) => e.provider_id === cid) || hostedForeign())', '(eps.some((e) => e.provider_id === cid))', 1)],
    "RM2_mcp_rejects_null_yes": [(M, 'if py is not None and (isinstance(py, bool)', 'if (isinstance(py, bool)', 1)],
    "RM3_gate_short_flag_1_8": [(G, 're.fullmatch(r"-[A-Za-z0-9]{1,3}", w)', 're.fullmatch(r"-[A-Za-z0-9]{1,8}", w)', 1)],
    "RM3_plugin_short_flag_1_8": [(P, '/^-[A-Za-z0-9]{1,3}$/.test(w)', '/^-[A-Za-z0-9]{1,8}$/.test(w)', 1)],
    "RM4_gate_drops_truncation_tail": [(G, '…TRUNCATED…$(printf \'%s\' "$_state" | tail -c 6000)"', '…TRUNCATED…"', 1)],
    "R4m5_mcp_fails_not_reset": [(M, 'same = prev.get("reason") == reason and (prev.get("kfp") or "") == kfp', 'same = True', 1)],
    # J-09b T2: the MCP server's hosted payload is the skeleton (killer: jev_skeleton_parity)
    "T2a_mcp_raw_state_to_hosted": [(M, 'if not _host_is_local(base or _endpoint()):', 'if False:', 1), (M, 'if not _host_is_local(base) and not str(state).startswith("tool="):', 'if False:', 1)],
    "T2b_mcp_hosted_bypass_only": [(M, 'if not _host_is_local(base or _endpoint()):', 'if False:', 1)],
    "T2c_mcp_transport_guard_removed": [(M, 'if not _host_is_local(base) and not str(state).startswith("tool="):', 'if False:', 1)],
    "T2e_mcp_hosted_question_raw": [(M, 'hq[name] = {"type": "choice", "instructions": _HOSTED_WITHHELD,', 'hq[name] = {"type": "choice", "instructions": "\\n".join(texts),', 1)],
    "T2f_mcp_hosted_option_labels_raw": [(M, '"criteria": {k: k for k in back}}', '"criteria": crit}', 1)],
    "T2g_mcp_hosted_risk_hint_raw": [(M, 'hint = risk_hint if re.fullmatch(r"[a-z]{1,16}", risk_hint or "") else "normal"', 'hint = risk_hint', 1)],
    "T2h_mcp_hosted_answer_not_mapped_back": [(M, 'a[fld] = back[a[fld]]', 'pass', 1)],
    "T2i_mcp_no_skeleton_falls_back_to_raw": [(M, '        state, questions, unmap = (hosted or _hosted_default(state, questions))()\n', '        try:\n            state, questions, unmap = (hosted or _hosted_default(state, questions))()\n        except RuntimeError:\n            pass\n', 1), (M, 'if not _host_is_local(base) and not str(state).startswith("tool="):', 'if False:', 1)],
}

def main():
    d, mid = sys.argv[1], sys.argv[2]
    for rel, old, new, cnt in MUT[mid]:
        p = os.path.join(d, rel)
        s = open(p, encoding="utf-8").read()
        c = s.count(old)
        if c != cnt:
            print("ANCHOR-COUNT=%d (want %d) for %s in %s" % (c, cnt, mid, rel)); sys.exit(3)
        open(p, "w", encoding="utf-8").write(s.replace(old, new))
    print("applied", mid)

if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--list":
        print("\n".join(MUT)); sys.exit(0)
    main()
