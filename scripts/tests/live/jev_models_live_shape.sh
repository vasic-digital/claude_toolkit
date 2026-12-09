#!/usr/bin/env bash
# jev_models_live_shape.sh - LIVE-class evidence procedure (§11.4.289(D)) for the jev_models tool.
#
# Performs exactly ONE authenticated GET <endpoint>/v1/models through the REAL tool function _tool_jev_models (real
# endpoint resolution, real key resolution by variable NAME, real opener with TLS verification). The opener is only
# WRAPPED to observe the response: HTTP status, the provider's request-id headers, the peer address and the TLS peer
# certificate hash, and the body's top-level key NAMES. Nothing is replaced.
#
# Usage: jev_models_live_shape.sh OUT_DIR
#   Endpoint: JEV_BASE_URL, else TYPESAFE_BASE_URL, else the shipped hosted pin https://api.typesafe.ai.
#   Key:      resolved by the tool itself from the variable its endpoint names (TYPESAFE_API_KEY for the shipped pin),
#             env first, then the operator key files. The value is never printed, logged or written; the record is
#             checked to not contain it before it is written.
# Output: OUT_DIR/jev_models_live_shape_<UTC timestamp>.json, and its sha256 on stdout.
#   verdict LIVE-RECORDED  - the call returned and was parsed (the record carries the shape the endpoint served)
#   verdict LIVE-ERROR     - the call reached the endpoint and returned an error (status / text recorded)
#   verdict SKIP           - no key resolved (credentials_absent: variable NAME only) or the endpoint was unreachable
#                            (network_unreachable_external, exact error text); never a PASS (§11.4.289(E)).
# Exit: 0 LIVE-RECORDED, 1 LIVE-ERROR, 3 SKIP, 2 usage / record could not be written.
set -u
OUT="${1:?usage: jev_models_live_shape.sh OUT_DIR}"
mkdir -p -- "$OUT" || exit 2
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 -I - "$D" "$OUT" <<'PY'
import datetime, hashlib, json, os, re, sys, importlib.util
D, OUT = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("jev_mcp", D + "/jev_mcp.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

if not m._endpoint():
    os.environ["JEV_BASE_URL"] = "https://api.typesafe.ai"   # the shipped hosted pin (providers/jev.json)
base = m._endpoint()
kvar = m._primary_kvar()
now = datetime.datetime.now(datetime.timezone.utc)
rec = {"schema": "jev_models_live_shape/1", "time_utc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
       "command": "scripts/tests/live/jev_models_live_shape.sh", "tool": "jev_mcp._tool_jev_models",
       "endpoint": base, "key_variable": kvar or None, "evidence_class": "LIVE (§11.4.289(D))"}

# The key value is needed ONLY to prove the record does not contain it; it is never printed or stored.
try:
    key = m._resolve_hop_key(base, kvar, True, {}, record=False)
except Exception as e:
    key = ""; rec["key_resolution"] = str(e).split(":")[0]

obs = {}
real_open = m._open
def observing_open(req, timeout, ca=None):
    resp = real_open(req, timeout, ca)
    obs["http_status"] = getattr(resp, "status", None)
    hdrs = {k.lower(): v for (k, v) in (resp.getheaders() if hasattr(resp, "getheaders") else [])}
    # every header whose NAME marks a request / trace id (the provider's own, e.g. x-typesafe-request-id, and the CDN's)
    obs["request_id_headers"] = {k: hdrs[k] for k in sorted(hdrs) if re.search(r"(request-?id|requestid|trace-?id|cf-ray)$", k)}
    obs["response_header_names"] = sorted(hdrs)
    obs["content_type"] = hdrs.get("content-type")
    try:
        sock = resp.fp.raw._sock
        obs["peer"] = "%s:%s" % sock.getpeername()[:2]
        der = sock.getpeercert(binary_form=True)
        obs["tls_peer_cert_sha256"] = hashlib.sha256(der).hexdigest() if der else None
        cert = sock.getpeercert() or {}
        obs["tls_peer_subject_cn"] = [v for t in cert.get("subject", ()) for (k, v) in t if k == "commonName"]
        obs["tls_version"] = sock.version()
    except Exception as e:
        obs["peer_error"] = type(e).__name__
    real_read = resp.read
    def read(n=-1):
        b = real_read(n)
        obs["body_bytes"] = len(b)
        try:
            j = json.loads(b.decode("utf-8"))
            obs["body_top_level_type"] = type(j).__name__
            obs["body_top_level_keys"] = m._key_names(j) if isinstance(j, dict) else None
        except Exception as e:
            obs["body_parse_error"] = type(e).__name__
        return b
    resp.read = read
    return resp
m._open = observing_open

code = 3
if not key:
    rec["verdict"] = "SKIP"; rec["reason"] = "credentials_absent"
    rec["detail"] = "no key resolved for variable %s (name only)" % (kvar or "<none named>")
else:
    try:
        out = m._tool_jev_models({})
        rec["verdict"] = "LIVE-RECORDED"; rec["tool_result"] = out; code = 0
    except Exception as e:
        txt = str(e)
        if obs.get("http_status") is None and "http_status" not in obs and not re.search(r"HTTP Error \d+", txt):
            rec["verdict"] = "SKIP"; rec["reason"] = "network_unreachable_external"
        else:
            rec["verdict"] = "LIVE-ERROR"; code = 1
        rec["error"] = txt[:500]
        m2 = re.search(r"HTTP Error (\d+)", txt)
        if m2 and "http_status" not in obs:
            obs["http_status"] = int(m2.group(1))
rec["observed"] = obs

text = json.dumps(rec, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
if key and key in text:
    print("REFUSED: the record would contain the key value; nothing written", file=sys.stderr); sys.exit(2)
path = os.path.join(OUT, "jev_models_live_shape_%s.json" % now.strftime("%Y%m%dT%H%M%SZ"))
with open(path, "w", encoding="utf-8") as fh:
    fh.write(text)
print("%s  %s  verdict=%s" % (hashlib.sha256(text.encode()).hexdigest(), os.path.basename(path), rec["verdict"]))
sys.exit(code)
PY
