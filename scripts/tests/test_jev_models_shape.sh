#!/usr/bin/env bash
# Unit test (gate-logic class, §11.4.289(C)): jev_models id extraction accepts BOTH the OpenAI list shape
# {"data":[{"id":..}]} and the TypeSafe shape {"models":[{"name":..}]} that the real api.typesafe.ai returns
# (measured 2026-12-09: HTTP 200, {"models":[{"name":"jev-latest"},{"name":"jev-preview"}]}).
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 -I - "$D" <<'PY'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("jev_mcp", sys.argv[1] + "/jev_mcp.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
f = m._model_ids
cases = [
 ({"data": [{"id": "a"}, {"id": "b"}]}, ["a", "b"]),
 ({"models": [{"name": "jev-latest"}, {"name": "jev-preview"}]}, ["jev-latest", "jev-preview"]),
 ({"models": [{"id": "x"}]}, ["x"]),
 ({}, []), ({"data": "bad"}, []), ([], []),
]
bad = 0
for inp, want in cases:
    got = f(inp)
    if got != want:
        bad += 1; print("FAIL", inp, got, want)
print("PASS" if not bad else "FAILED", len(cases) - bad, "/", len(cases))
sys.exit(1 if bad else 0)
PY
