#!/usr/bin/env bash
# test_jev_mutants_r3.sh - review round 3 mutation driver (class: "the tests must be able to FAIL").
# For each of the 81 mutants (rounds 1-5 + J-09b T2) in fixtures/jev_mutants_r3.py: copy scripts/ into a private mktemp sandbox (the working tree is NEVER
# touched), apply the ONE mutant by exact-string replacement (a stale anchor exits 3 = hard failure), run the designated killer
# suite(s) from the COPY and require at least one of them to FAIL. Control first: the UNMUTATED copy must pass every killer suite.
# Usage: test_jev_mutants_r3.sh [mutant-id ...]   (default: all). Deterministic: fixed order, no randomness added here.
# EVIDENCE CLASS (11.4.289): GATE-LOGIC (mutation test of the gate's own logic).
# EQUIVALENT MUTANTS: none declared. (N21 was suspected partial-equivalent; it is killed, see its killers below.)
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
source "$TESTS_DIR/lib/assert.sh"
MUT="$TESTS_DIR/fixtures/jev_mutants_r3.py"

# mutant -> killer suites (any ONE failing kills it). Chosen from the measured survey; each is a real discriminator.
declare -A KILL=(
  [M1_402_not_out_of_credits]="jev_gate_failover"
  [M2_cooldown_ignores_key_rotation]="jev_gate_failover"
  [M3_override_offered_to_hops]="jev_keys_r3"
  [M4_origin_pinning_removed]="jev_keys_r3"
  [M5_hosted_answer_enforces]="jev_gate_r3_table"
  [N1_cascade_stops_after_first_hop]="jev_gate_r3_table"
  [N2_429_not_cooled]="jev_proof_r3"
  [N3_sample_unredacted]="jev_gate_r3_skeleton"
  [N4_hop_timeout_ignores_budget]="jev_proof_r3"
  [N5_health_0600_dropped]="jev_keys_r3"
  [N6_gate_seen_keys_removed]="jev_keys_r3"
  [N7_gate_override_mirror_check_removed]="jev_keys_r3"
  [N8_mcp_seen_check_removed]="jev_keys_r3"
  [N9_mcp_override_mirror_check_removed]="jev_keys_r3"
  [N10_mcp_hop_timeout_ignores_budget]="jev_proof_r3"
  [N11_num_or_zero_passthrough]="jev_keys_r3 jev_r4"
  [N12_mcp_402_not_classified]="jev_proof_r3"
  [N13_failclosed_no_answer_row_removed]="jev_gate_r3_table"
  [N14_mcp_health_0600_dropped]="jev_keys_r3"
  [N15_calibration_rate_ignored]="jev_gate_r3_skeleton"
  [N16_keysfile_subshell_inherits_env]="jev_keys_r3"
  [N17_mcp_http_resolves_key]="jev_keys_r3"
  [N18_sample_blocks_the_decision]="jev_gate_r3_skeleton"
  [N19_mcp_health_hostile_not_filtered]="jev_keys_r3"
  [N20_timeout_clamp_removed]="jev_proof_r3"
  [N21_gate_http_resolves_key]="jev_gate_r3_table"
  [R8_mcp_cascade_off_ignored]="jev_r4"
  [R4A1_gate_primary_default_typesafe]="jev_r4"
  [R4A2_gate_primary_kvar_not_from_entry]="jev_r4"
  [R4A3_mcp_primary_kvar_from_cache0]="jev_r4"
  [R4A4_mcp_primary_model_ca_ignored]="jev_r4"
  [R4B1_gate_malformed_2xx_accepted]="jev_r4 jev_r5"
  [R4B2_mcp_answer_unchecked]="jev_r4"
  [R4m2_gate_passthrough_logged_enforced]="jev_r4"
  [V1_mcp_bool_noul_accepted]="jev_r5"
  [V2_mcp_noul_range_unchecked]="jev_r5"
  [V3_gate_hop_ambient_ca]="jev_r5"
  [V4_gate_primary_ambient_model]="jev_r5"
  [R5F1_gate_foreign_pair_honoured]="jev_r5"
  [R5F1_mcp_foreign_pair_honoured]="jev_r5"
  [R5F2_mcp_hop_ambient_ca]="jev_r5"
  [R5F2_mcp_primary_ambient_ca]="jev_r5"
  [R5m1_gate_risky_unchecked]="jev_r5"
  [R5OCA_plugin_typesafe_default]="jev_r5"
  [R5OCB1_plugin_non2xx_unchecked]="jev_r5"
  [R5OCB2_plugin_invalid_answer_accepted]="jev_r5"
  [J1_gate_free_label_overrides_matched]="jev_resolution_table"
  [J2_gate_unknown_id_not_foreign]="jev_resolution_table"
  [J3_gate_foreign_keeps_model_ca]="jev_resolution_table"
  [J4_mcp_foreign_keeps_ca]="jev_j09b"
  [J5_mcp_foreign_keeps_model]="jev_resolution_table"
  [J12_gate_op_kvar_overrides_entry]="jev_resolution_table"
  [J13_mcp_op_kvar_overrides_entry]="jev_resolution_table"
  [J14_plugin_op_kvar_overrides_entry]="jev_resolution_table"
  [J6_plugin_norequest_always_allow]="jev_j09b"
  [J7_gate_raw_state_to_hosted]="jev_skeleton_parity"
  [J8_plugin_raw_state_to_hosted]="jev_skeleton_parity"
  [J9_gate_prob_unchecked]="jev_j09b"
  [J10_mcp_prob_unchecked]="jev_j09b"
  [J11_plugin_prob_unchecked]="jev_j09b"
  [RM1_gate_takes_last_match]="jev_resolution_table"
  [R2_gate_dup_becomes_hop]="jev_resolution_table"
  [R3_mcp_dup_overwrites]="jev_resolution_table"
  [R4_plugin_cache_unsorted]="jev_resolution_table"
  [H1_gate_minted_hosted_id_honoured]="jev_resolution_table"
  [H2_mcp_minted_hosted_id_honoured]="jev_resolution_table"
  [H3_plugin_minted_hosted_id_honoured]="jev_resolution_table"
  [RM2_mcp_rejects_null_yes]="jev_j09b"
  [RM3_gate_short_flag_1_8]="jev_skeleton_parity"
  [RM3_plugin_short_flag_1_8]="jev_skeleton_parity"
  [RM4_gate_drops_truncation_tail]="jev_skeleton_parity"
  [R4m5_gate_fails_not_reset]="jev_r4"
  [R4m5_mcp_fails_not_reset]="jev_r4"
  [T2a_mcp_raw_state_to_hosted]="jev_skeleton_parity"
  [T2b_mcp_hosted_bypass_only]="jev_skeleton_parity"
  [T2c_mcp_transport_guard_removed]="jev_skeleton_parity"
  [T2e_mcp_hosted_question_raw]="jev_skeleton_parity"
  [T2f_mcp_hosted_option_labels_raw]="jev_skeleton_parity"
  [T2g_mcp_hosted_risk_hint_raw]="jev_skeleton_parity"
  [T2h_mcp_hosted_answer_not_mapped_back]="jev_skeleton_parity"
  [T2i_mcp_no_skeleton_falls_back_to_raw]="jev_skeleton_parity"
)

W="$(mktemp -d "${TMPDIR:-/tmp}/jev-mut-r3.XXXXXX")" || exit 1
case "$W" in /*/jev-mut-r3.?*) : ;; *) echo "refusing odd sandbox path: $W" >&2; exit 1 ;; esac
trap 'rm -rf "${W:?}"' EXIT

mapfile -t ALL < <(python3 -I "$MUT" --list)
if [ $# -gt 0 ]; then WANT=("$@"); else WANT=("${ALL[@]}"); fi

fresh_copy() { # -> path of a fresh private copy of scripts/
  local d; d="$(mktemp -d "$W/c.XXXXXX")" || return 1
  cp -a "$SCRIPTS_DIR/." "$d/" || return 1
  printf '%s' "$d"
}
run_suites() { # <copy> <suite...> -> 0 when every suite passes; prints failing suite names
  local d="$1" s rc=0; shift
  for s in "$@"; do
    ( cd "$d" && bash "tests/test_${s}.sh" >"$W/last.log" 2>&1 ) || { rc=1; printf '%s ' "$s"; }
  done
  return $rc
}

it "CONTROL: every mutant id has a killer mapping and the mutant list matches the fixture (81)"
assert_eq 81 "${#ALL[@]}" "mutants defined in the fixture"
miss=0; for m in "${ALL[@]}"; do [ -n "${KILL[$m]:-}" ] || { miss=$((miss+1)); echo "    no killer for $m" >&2; }; done
assert_eq 0 "$miss" "mutants without a designated killer"

it "CONTROL: the UNMUTATED copy passes every killer suite (otherwise a 'kill' proves nothing)"
needed=$(for m in "${WANT[@]}"; do echo "${KILL[$m]:-}"; done | tr ' ' '\n' | sort -u | grep .)
ctl=$(fresh_copy); failed=$(run_suites "$ctl" $needed); crc=$?
assert_eq 0 "$crc" "unmutated copy: killer suites that FAIL (should be none): ${failed:-none}"

for m in "${WANT[@]}"; do
  it "MUTANT $m"
  if [ -z "${KILL[$m]:-}" ]; then _fail "unknown mutant id $m"; continue; fi
  d=$(fresh_copy) || { _fail "cannot copy sandbox"; continue; }
  if ! python3 -I "$MUT" "$d" "$m" >"$W/apply.log" 2>&1; then _fail "mutant does not apply (stale anchor)" "$(cat "$W/apply.log")"; continue; fi
  if cmp -s "$d/jev-gate.sh" "$SCRIPTS_DIR/jev-gate.sh" && cmp -s "$d/jev_mcp.py" "$SCRIPTS_DIR/jev_mcp.py" \
     && cmp -s "$d/opencode-jev-plugin.js" "$SCRIPTS_DIR/opencode-jev-plugin.js"; then _fail "mutant changed nothing"; continue; fi
  killers=$(run_suites "$d" ${KILL[$m]}); krc=$?
  if [ "$krc" != 0 ]; then _pass "$m KILLED by: $killers"; else _fail "$m SURVIVED all of: ${KILL[$m]}"; fi
done
summary
