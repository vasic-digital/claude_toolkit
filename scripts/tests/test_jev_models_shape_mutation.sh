#!/usr/bin/env bash
# test_jev_models_shape_mutation.sh - paired §1.1 mutation test for test_jev_models_shape.sh (gate-logic class).
# Each mutant is applied to a COPY of the files the suite needs (in a mktemp -d directory); the suite MUST fail on every
# mutant and pass on the unmutated copy (positive control). A mutant whose source text is not found exactly once is
# reported DID-NOT-APPLY and counts as a failure of this test (a mutation that never ran proves nothing).
# MB1, MB4, MB6, MB7, MB8 are the review-round-1 reviewer mutants (review_lumenfresh_jevmodels_r1.md, part B), carried
# over to the round-2 code: MB6/MB7/MB8 with the reviewer's exact text, MB1 with the reviewer's exact old call-site
# expression, MB4 as "no filter on ids" (the round-2 filter replaced the falsy filter it removed).
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)" || exit 2
trap 'rm -rf -- "${W:?}"' EXIT

python3 -I - "$D" "$W" <<'PY'
import os, shutil, subprocess, sys
D, W = sys.argv[1], sys.argv[2]
FILES = ["jev_mcp.py", "http_noredirect.py", "providers/jev.json", "tests/test_jev_models_shape.sh", "tests/fixtures/jev_server.py"]
M = "jev_mcp.py"; F = "tests/fixtures/jev_server.py"
MUTANTS = [
 ("MB1_revert_callsite", M, 'return dict({"endpoint": base}, **_model_ids(data))',
  'return {"endpoint": base, "models": [m.get("id") for m in data.get("data", [])]}'),
 ("MB4_no_id_filter", M, "kept = [i for i in ids if isinstance(i, str) and i.strip() and len(i) <= _MAX_ID_LEN]", "kept = ids"),
 ("MB6_swap_key_order", M, 'for key in ("data", "models"):', 'for key in ("models", "data"):'),
 ("MB7_truthy_not_list", M, "if isinstance(items, list):", "if items:"),
 ("MB8_no_item_dict_guard", M, " for m in items if isinstance(m, dict)]", " for m in items]"),
 ("MX1_unrecognised_is_silent_empty", M,
  '    if not lists:\n        raise ValueError(', '    if not lists:\n        return {"models": [], "shape": None, "ignored_keys": [], "total": 0, "dropped": 0, "truncated": 0}\n        raise ValueError('),
 ("MX2_no_cap", M, '"models": kept[:_MAX_MODEL_IDS]', '"models": kept'),
 ("MX3_first_list_not_first_nonempty", M, "chosen = next(((k, v) for (k, v) in lists if v), lists[0])", "chosen = lists[0]"),
 ("MX4_key_names_unsanitised", M, 'shown = [k if _SAFE_KEY_RE.match(k) else "<key len=%d>" % len(k) for k in names[:20]]', "shown = names[:20]"),
 ("MX5_no_body_cap", M, "    if len(raw) > _MAX_MODELS_BODY:\n", "    if False:\n"),
 ("MX6_fixture_ignores_shape", F, 'os.environ.get("CMA_JEV_FIXTURE_MODELS_SHAPE", "") == "typesafe"', "False"),
 ("MX7_nonarray_toplevel_silent", M, "    if not isinstance(data, dict):\n        raise", "    if not isinstance(data, dict):\n        return {\"models\": [], \"shape\": None, \"ignored_keys\": [], \"total\": 0, \"dropped\": 0, \"truncated\": 0}\n        raise"),
]

def stage(tag):
    root = os.path.join(W, tag, "scripts")
    for f in FILES:
        os.makedirs(os.path.dirname(os.path.join(root, f)), exist_ok=True)
        shutil.copy2(os.path.join(D, f), os.path.join(root, f))
    return root

def run(root):
    return subprocess.run(["bash", os.path.join(root, "tests/test_jev_models_shape.sh")], capture_output=True, text=True, timeout=180).returncode

bad = 0
rc = run(stage("control"))
print("control (unmutated): rc=%d %s" % (rc, "OK" if rc == 0 else "BROKEN"))
bad += rc != 0
for name, f, old, new in MUTANTS:
    root = stage(name)
    p = os.path.join(root, f)
    s = open(p, encoding="utf-8").read()
    if s.count(old) != 1:
        print("%s: DID-NOT-APPLY (found %d times)" % (name, s.count(old))); bad += 1; continue
    open(p, "w", encoding="utf-8").write(s.replace(old, new))
    rc = run(root)
    print("%s: rc=%d %s" % (name, rc, "KILLED" if rc != 0 else "SURVIVED"))
    bad += rc == 0
print("RESULT", "PASS" if not bad else "FAILED", "%d mutants, %d problems" % (len(MUTANTS), bad))
sys.exit(1 if bad else 0)
PY
