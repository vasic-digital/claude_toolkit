#!/usr/bin/env python3
"""jev_mcp.py — stdlib-only MCP server exposing the Jev decision layer.

Design: toolkit-jev-design §2.5. python3 >= 3.8 stdlib only (json, os, sys,
urllib.request). Speaks MCP over stdio (JSON-RPC 2.0). Framing: the MCP stdio
transport is newline-delimited JSON (one object per line, no embedded
newlines) and that is the default; Claude Code speaks it. LSP-style
Content-Length framing is still understood, and a reply uses whichever framing
the inbound message used. stdout carries ONLY JSON-RPC; diagnostics go to
stderr.

Tools:
  jev_ask(state, question, options?, decision_type?) -> choice answer
      (options given) or noul probability; passthrough to
      ${JEV_BASE_URL||TYPESAFE_BASE_URL}/v1/systemone, UNLESS decision_type
      matches a route in JEV_ROUTES_FILE, in which case the multi-candidate
      gateway (see _route_ask) answers instead.
  jev_models()                       -> GET /v1/models listing
  jev_stats_summary()                -> aggregate of $JEV_STATE_DIR/decisions.jsonl
  jev_recommend_tier(task_description, risk_hint?) -> {"tier", "confidence",
      "reasoning"}; ADVISORY ONLY. Claude Code's PreToolUse hooks (jev-gate.sh)
      can only allow/ask/deny a tool call — they cannot rewrite its
      parameters, so Jev cannot literally pick which model a Task/Agent
      subagent spawn uses. This tool exists for the ORCHESTRATING Claude to
      call explicitly before it decides which model to pass to a subagent
      dispatch; nothing here enforces the recommendation.

Env: JEV_BASE_URL or TYPESAFE_BASE_URL, JEV_API_KEY (explicit override,
     primary only) or JEV_KEY_VAR (the key's variable NAME in
     api_keys.sh, resolved here at call time rather than exported as secret
     material into the launched agent's whole process tree),
     JEV_MODEL (default jev-latest), JEV_MODE (default shadow),
     JEV_STATE_DIR (default ~/.local/state/jev), JEV_MCP_TIMEOUT (default 4),
     JEV_ROUTES_FILE (optional; see jev-routes.json.template — opt-in
     multi-candidate routing by decision_type, additive, never required).

Any unreachable endpoint yields a structured isError:true result — never a
hang, never a crash.
"""
import json
import os
import re
import stat
import subprocess
import sys
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import http_noredirect as _http  # noqa: E402  (the one shared credential-safe opener)

_KEY_VAR_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")

PROTOCOL_VERSION = "2025-06-18"          # newest revision this server implements
SUPPORTED_PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")
SERVER_INFO = {"name": "jev-mcp", "version": "1.0.0"}

TOOLS = [
    {
        "name": "jev_ask",
        "description": "Ask the Jev decision model an allow/ask/deny-style choice "
                       "question (when options are given) or a noul probability "
                       "question (when they are not). If decision_type matches a "
                       "route in JEV_ROUTES_FILE, the multi-candidate gateway "
                       "answers instead of the single default endpoint.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "state": {"type": "string", "description": "Context the decision is about."},
                "question": {"type": "string", "description": "The decision instruction."},
                "options": {"type": "array", "items": {"type": "string"},
                            "description": "Choice options; omit for a noul probability."},
                "decision_type": {"type": "string",
                                   "description": "Optional route key into JEV_ROUTES_FILE "
                                                   "for multi-candidate specialization/voting."},
            },
            "required": ["state", "question"],
        },
    },
    {
        "name": "jev_models",
        "description": "List decision models served by the active Jev endpoint (OpenAI data[] or TypeSafe models[] shape; an unrecognised body is an error, never an empty list).",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "jev_stats_summary",
        "description": "Summarize the local Jev gate evidence log (decisions.jsonl).",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "jev_recommend_tier",
        "description": "ADVISORY: recommend a Claude model tier (haiku/sonnet/opus) for a "
                       "planned subagent dispatch. Never enforced — the orchestrating "
                       "Claude decides whether to act on the recommendation.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_description": {"type": "string", "description": "What the subagent will do."},
                "risk_hint": {"type": "string", "description": "normal|high; default normal."},
            },
            "required": ["task_description"],
        },
    },
]


def _endpoint():
    return (os.environ.get("JEV_BASE_URL")
            or os.environ.get("TYPESAFE_BASE_URL") or "").rstrip("/")


_LLMCTL_KEY_RE = re.compile(r"[A-Za-z0-9_-]{32,512}")


def _key_valid(var, value):
    """llmctl's bearer contract: LLMCTL_API_KEY must match [A-Za-z0-9_-]{32,512} as a WHOLE single-line value (fullmatch, so a
    trailing newline cannot slip through). A malformed value (a shell-profile 1-char placeholder, garbage, a multi-line injection)
    counts as ABSENT at its source so the next source is consulted. The registration placeholder "local" is never a key. Other
    key variables are not ours to format-check. Same rule as jev-gate.sh `_key_valid` and opencode-jev-plugin.js."""
    if not value or value == "local":
        return False
    if var != "LLMCTL_API_KEY":
        return True
    return _LLMCTL_KEY_RE.fullmatch(value) is not None


def _stage_value(key_var, exclude=None):
    """The value of key variable NAME `key_var` from the first source that has a valid one: the environment, then the keys file
    (sourced with the variable UNSET first, so only the file itself can answer), then the key files. Every stage is
    format-checked, so a placeholder at one source never shadows a good key further down, and a value equal to `exclude` (the
    operator's JEV_API_KEY: registrations mirror it into the provider variables) counts as absent at EVERY stage (invariant I2).
    '' when none. This is the ONLY place a variable-named key is read; confinement happens in _resolve_hop_key."""
    if not key_var or not _KEY_VAR_RE.match(key_var):
        return ""
    envv = os.environ.get(key_var, "")
    if _key_valid(key_var, envv) and envv != exclude:
        return envv
    keys_file = os.environ.get("CMA_KEYS_FILE") or os.path.expanduser("~/api_keys.sh")
    try:
        out = subprocess.run(
            # the keys-file path and the (regex-validated) variable name are positional arguments, never shell text. The ambient
            # value is removed first so only the keys file itself can answer.
            ["bash", "-c", 'f=$1; v=$2; unset "$v"; source "$f" >/dev/null 2>&1; printf %s "${!v:-}"',
             "_", keys_file, key_var],
            capture_output=True, text=True, timeout=4,
        )
        val = out.stdout.strip()
    except Exception:
        val = ""
    if _key_valid(key_var, val) and val != exclude:
        return val
    kf = _keyfile_lookup(key_var)
    return kf if _key_valid(key_var, kf) and kf != exclude else ""


def _resolve_key_var(key_var, exclude=None):
    """Legacy-shaped wrapper of _stage_value: the keyless-loopback PLACEHOLDER "local" when nothing resolves."""
    return _stage_value(key_var, exclude) or "local"


def _keyfile_candidates():
    """Candidate key files: $CMA_JEV_KEY_FILES (colon list) then the lines of
    ${JEV_CONFIG_DIR:-~/.config/jev}/key-files. Same contract as
    jev-keyfile-lib.sh / jev-gate.sh (shared vectors: test_jev_keyfile.sh)."""
    out = [p for p in (os.environ.get("CMA_JEV_KEY_FILES") or "").split(":")]
    cfg = os.path.join(os.environ.get("JEV_CONFIG_DIR") or os.path.expanduser("~/.config/jev"), "key-files")
    try:
        with open(cfg, encoding="utf-8", errors="replace") as fh:
            out.extend(fh.read().replace("\r", "").split("\n"))
    except OSError:
        pass
    for p in out:
        p = p.strip()
        if not p or p.startswith("#"):
            continue
        if p.startswith("~/"):
            p = os.path.join(os.path.expanduser("~"), p[2:])
        yield p


def _keyfile_lookup(name):
    """Value of NAME parsed from the first usable key file (never sourced):
    regular, readable, owned by the current user; last `NAME=`/`export NAME=`
    line wins; CR and trailing blanks stripped; ONE pair of matching quotes
    removed; nothing expanded. '' when none."""
    if not name or not _KEY_VAR_RE.match(name):
        return ""
    for p in _keyfile_candidates():
        try:
            st = os.stat(p)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or not os.access(p, os.R_OK):
                continue
            found = None
            with open(p, encoding="utf-8", errors="replace") as fh:
                for raw in fh:
                    line = raw[:-1] if raw.endswith("\n") else raw
                    line = (line[:-1] if line.endswith("\r") else line).lstrip(" \t")
                    if re.match(r"export[ \t]+", line):
                        line = re.sub(r"^export[ \t]+", "", line, count=1)
                    if line.startswith(name + "="):
                        found = line[len(name) + 1:]
        except OSError:
            continue
        if found is None:
            continue
        v = found.rstrip(" \t")
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        if v:
            return v
    return ""


def _primary_entry():
    """The ranked-cache entry whose base_url equals the primary (JEV_BASE_URL / TYPESAFE_BASE_URL), or None.
    F-A (review round 4, class "a primary attribute not taken from its matching cache entry"): the primary's key variable,
    model and CA come from THIS entry - never from cache[0], which is a different endpoint whenever the primary is not ranked
    first (measured: the TypeSafe key sent to https://127.0.0.1:8095 when the local gateway was primary and cache[1])."""
    p = _endpoint()
    if not p:
        return None
    for e in _cache_endpoints():
        if (e.get("base_url") or "").rstrip("/") == p:
            return e
    return None


def _launcher_foreign():
    """J-09b: THE SHARED RESOLUTION CONTRACT (identical in jev-gate.sh and opencode-jev-plugin.js; table-tested by
    test_jev_resolution_table.sh). The launcher pair (CMA_JEV_ENDPOINT_ID, JEV_KEY_VAR, JEV_MODEL, JEV_CA_FILE) is FOREIGN when the
    entry R matching the primary exists and R.provider_id != CMA_JEV_ENDPOINT_ID (a free label never overrides a matched entry),
    or when R does not exist and another cache entry carries that provider_id. A foreign pair drops key variable, model, CA and
    id TOGETHER. An operator JEV_KEY_VAR with no id, and a free label on an UNMATCHED primary, are honoured. Correctness does not
    depend on whether the agent passes its environment to this server: without those variables the entry rule applies anyway."""
    cid = os.environ.get("CMA_JEV_ENDPOINT_ID", "")
    if not cid:
        return False
    r = _primary_entry()
    if r is not None:
        return r.get("provider_id") != cid
    if any(e.get("provider_id") == cid for e in _cache_endpoints()):
        return True
    # R absent and no entry names the id: a MINTED hosted id ("jev-<name>" of the shipped pins) whose origin is not the primary's
    ho = _shipped_hosted_id_origin(cid)
    m = re.match(r"^(https://[^/?#]+)", _endpoint() or "")
    return bool(ho) and ho != (m.group(1) if m else "")


def _pinned_id():
    """CMA_JEV_ENDPOINT_ID when it describes the primary (see _launcher_foreign), else ''."""
    return "" if _launcher_foreign() else os.environ.get("CMA_JEV_ENDPOINT_ID", "")


_LOCAL_HOST_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.(local|lan)$")


def _host_is_local(url):
    """Same rule and grammar as jev-gate.sh _jev_host_is_local: loopback / RFC1918 / link-local / *.local / *.lan."""
    a = re.sub(r"^[a-z][a-z0-9+.-]*://", "", url or "", flags=re.I)
    a = re.split(r"[/?#]", a)[0]
    if not a or re.search(r"[@\\%\s]", a):
        return False
    h = (a[:a.index("]") + 1] if a.startswith("[") and "]" in a else a.split(":")[0]).lower()
    if h in ("localhost", "[::1]"):
        return True
    if h.endswith((".local", ".lan")):
        return bool(_LOCAL_HOST_RE.match(h))
    m = re.match(r"^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$", h)
    if not m:
        return False
    o = [int(x) for x in m.groups()]
    if any(x > 255 for x in o):
        return False
    return o[0] in (127, 10) or (o[0] == 192 and o[1] == 168) or (o[0] == 172 and 16 <= o[1] <= 31) or (o[0] == 169 and o[1] == 254)


def _primary_ca():
    """F8 (review round 5): the matching entry's ca_file ("" = the system store only, never the ambient JEV_CA_FILE); with NO
    matching entry the operator's JEV_CA_FILE, and only for a local/LAN primary (never extended to a hosted origin)."""
    e = _primary_entry()
    if e is not None:
        return e.get("ca_file") or ""
    if _launcher_foreign():   # J-09b: the foreign pair's JEV_CA_FILE is dropped with the rest
        return ""
    return None if _host_is_local(_endpoint()) else ""


def _cached_key_var():
    """The key variable NAME (never a value) of the cache entry that MATCHES the primary ('' when none matches or it names
    none). The registration written by jev-setup carries only the base URL, so this is how a registered server learns which
    variable to resolve at call time (env > keys file > jev key files)."""
    e = _primary_entry() or {}
    kv = e.get("key_var") or ""
    return kv if isinstance(kv, str) and _KEY_VAR_RE.match(kv) else ""


def _pin_kvar(base):
    """The key variable the SHIPPED hosted pin names for this exact https origin (exactly one match), else ''."""
    m = re.match(r"^(https://[^/?#]+)", base or "")
    if not m:
        return ""
    kvs = [k for (o, k) in _shipped_pins() if o == m.group(1)]
    return kvs[0] if len(kvs) == 1 and _KEY_VAR_RE.match(kvs[0] or "") else ""


def _primary_kvar():
    """The key variable NAME of the primary endpoint: the key_var of the cache entry matching the primary (always wins, J-09b);
    else - only when NO entry matches - JEV_KEY_VAR (unless the launcher pair is foreign), else the variable the shipped hosted pin names for that exact origin
    (attested, not guessed); else '' (no guessed default: a primary without one gets no_key unless JEV_API_KEY applies)."""
    if _primary_entry() is not None:   # J-09b: the matched entry's key_var always wins
        return _cached_key_var()
    kv = "" if _launcher_foreign() else os.environ.get("JEV_KEY_VAR", "")
    return kv or _pin_kvar(_endpoint())


def _api_key():
    """The primary's bearer WITHOUT origin confinement (kept for the key-file contract tests): JEV_API_KEY unless it is the
    "local" placeholder, else the primary's key variable resolved at call time; "local" when nothing resolves."""
    direct = os.environ.get("JEV_API_KEY")
    if direct and direct != "local":
        return direct
    return _stage_value(_primary_kvar()) or "local"


_LOOPBACK_RE = re.compile(r"^(127(\.[0-9]{1,3}){3}|localhost|\[::1\])$")


def _shipped_pins():
    """(origin, key_var) pairs from the SHIPPED providers/jev.json next to this
    script. Deliberately NOT overridable by environment or cache: an override
    file must never be able to attest where a key may go."""
    try:
        path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "providers", "jev.json")
        with open(path, "r", encoding="utf-8") as fh:
            hosted = (json.load(fh).get("hosted") or {})
        out = set()
        for h in hosted.values():
            if not h.get("enabled", True):
                continue
            m = re.match(r"^(https://[^/?#]+)", h.get("base_url") or "")
            if m:                      # ORIGIN of the shipped base (openrouter lives under /api)
                out.add((m.group(1), h.get("key_var") or ""))
        return out
    except Exception:
        return set()


def _shipped_hosted_id_origin(cid):
    """The https origin of the SHIPPED hosted pin whose minted id ("jev-<name>") is `cid`, else ''."""
    try:
        path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "providers", "jev.json")
        with open(path, "r", encoding="utf-8") as fh:
            hosted = (json.load(fh).get("hosted") or {})
        for name, h in hosted.items():
            if isinstance(h, dict) and h.get("enabled", True) is not False and "jev-" + name == cid:
                m = re.match(r"^(https://[^/?#]+)", h.get("base_url") or "")
                return m.group(1) if m else ""
    except Exception:
        pass
    return ""


def _origin_allows_key(base, key_var):
    """True when a key held in variable `key_var` may be sent to `base`.
    http never carries a key. https only to: a loopback host; the shipped pin
    with the SAME key variable; or an operator-listed
    CMA_JEV_TRUSTED_ORIGINS=origin=KEYVAR pair."""
    m = re.match(r"^(https://[^/?#]+)", base or "")
    if not m:
        return False
    origin = m.group(1)
    hostport = origin[len("https://"):]
    if re.search(r"[@\\%\s]", hostport):
        return False
    host = hostport.split("]")[0] + "]" if hostport.startswith("[") else hostport.split(":")[0]
    if _LOOPBACK_RE.match(host):
        octets = host.split(".")
        if not (len(octets) == 4 and any(int(o) > 255 for o in octets)):
            return True
    if (origin, key_var) in _shipped_pins():
        return True
    for t in os.environ.get("CMA_JEV_TRUSTED_ORIGINS", "").split():
        o, sep, k = t.partition("=")
        if sep and o == origin and k == key_var:
            return True
    return False


# --- ONE key resolver (review round 3, class B) ---------------------------------------------------------------------------
# KEY-RESOLUTION PATH TABLE (same table as jev-gate.sh; every way a bearer value can come into existence here):
#   1. JEV_API_KEY            explicit operator override, PRIMARY hop only ("local" = the registration placeholder = absent)
#   2. env var named by the hop's key variable (JEV_KEY_VAR / the matching cache entry's key_var / route candidate key_var /
#      for a primary with no matching entry, the shipped hosted pin of the same origin; no guessed default) [_stage_value]
#   3. the keys file ($CMA_KEYS_FILE), variable unset first                                       [_stage_value]
#   4. the key files ($CMA_JEV_KEY_FILES, ~/.config/jev/key-files), parsed never sourced           [_stage_value]
# Callers: single endpoint / cascade primary, cascade hops, jev_models, route candidates - ALL go through _resolve_hop_key.
# INVARIANTS (all applied AFTER the last resolution stage):
#   I1 plain http: nothing is resolved, nothing is remembered as sent, no Authorization header exists
#   I2 a value equal to JEV_API_KEY is never used by a non-override path
#   I3 over https a key from stages 2-4 goes only to a loopback / shipped-pin / operator-trusted (origin, variable) pair
#   I4 one key VALUE is sent to at most ONE origin per call (`seen` holds sha256 only and records ONLY keys actually sent over https)
#   I5 malformed / placeholder values are absent at every stage
def _resolve_hop_key(base, kvar, primary, seen, record=True):
    """The bearer for one hop, '' when none is needed (plain http), RuntimeError('key_unpinned: ...' | 'no_key: ...') otherwise."""
    if not (base or "").lower().startswith("https://"):
        return ""                                                                           # I1
    import hashlib
    ovr = os.environ.get("JEV_API_KEY", "")
    ovr = ovr if ovr and ovr != "local" else ""
    kv = kvar if kvar and _KEY_VAR_RE.match(kvar) else ""
    if primary and ovr:
        key, src = ovr, "override"
    else:
        key, src = (_stage_value(kv, ovr) if kv else ""), "var"
    if src == "var" and ovr and key == ovr:
        key = ""                                                                            # I2 (final)
    if src == "var" and key and not _origin_allows_key(base, kv):
        raise RuntimeError("key_unpinned: origin is not loopback, a shipped pin for "
                           "this key variable, or in CMA_JEV_TRUSTED_ORIGINS")              # I3
    if not key:
        raise RuntimeError("no_key: no key resolved for this endpoint")
    m = re.match(r"^(https://[^/?#]+)", base, re.I)
    origin = m.group(1).lower() if m else base
    kh = hashlib.sha256(key.encode()).hexdigest()
    prev = seen.get(kh)
    if prev is not None and prev != origin:
        raise RuntimeError("no_key: this key value was already used for another origin")    # I4
    if record:
        seen[kh] = origin
    return key


def _seen_record(base, key, seen):
    """Remember that `key` is about to be SENT to `base`'s origin (https only). Cascade hops resolve with record=False and call
    this only for a hop that is actually attempted, so a hop skipped for cooldown/budget never reserves a key (I4)."""
    if not key or not (base or "").lower().startswith("https://"):
        return
    import hashlib
    m = re.match(r"^(https://[^/?#]+)", base, re.I)
    seen[hashlib.sha256(key.encode()).hexdigest()] = m.group(1).lower() if m else base


def _ssl_ctx(ca_file=None):
    """TLS context for an https decide gateway: trust a CA in ADDITION to the
    system store; verification is never off. ca_file None -> JEV_CA_FILE (the
    single configured endpoint with no matching cache entry, local primary only;
    "" -> the system store only, never JEV_CA_FILE: cascade hops and a primary
    whose matching entry names no CA). A routes.json candidate WITHOUT its own
    ca_file also reaches this branch, so it trusts JEV_CA_FILE as an extra root
    on top of the system store - deliberate and documented (the operator's own
    configured CA; see the Jev User Guide, routes.json). An EXPLICIT ca_file
    (a candidate's own CA) must be a readable file: otherwise raise (fail
    closed) instead of silently falling back to a different trust root."""
    import ssl
    ctx = ssl.create_default_context()
    if ca_file:
        if not os.path.isfile(ca_file) or not os.access(ca_file, os.R_OK):
            raise RuntimeError("candidate ca_file is not a readable file")
        ca = ca_file
        ctx.load_verify_locations(cafile=ca)
        return ctx
    if ca_file is not None:   # "" : system store only
        return ctx
    ca = os.environ.get("JEV_CA_FILE", "")
    if ca and os.path.isfile(ca):
        ctx.load_verify_locations(cafile=ca)
    return ctx


def _open(req, timeout, ca_file=None):
    """urlopen with the CA-aware TLS context, no redirects, and the bearer
    key only ever sent over https (stripped for any other scheme)."""
    if not req.full_url.lower().startswith("https://"):
        req.headers.pop("Authorization", None)
    return _http.open_url(req, timeout=timeout, context=_ssl_ctx(ca_file))


# --- J-09b F-C / D10: a HOSTED endpoint receives ONLY the allowlist skeleton, never agent-composed input -------------------
# The skeleton program is the gate's own (_SKEL_PY, the heredoc in the sibling jev-gate.sh): it is extracted from that file and
# run, never re-implemented here, so there is ONE redaction (scripts/tests/test_jev_skeleton_parity.sh checks MCP == gate).
# A hosted endpoint is any host that is not loopback / RFC1918 / link-local / *.local / *.lan (_host_is_local, the gate's rule).
# Local/LAN endpoints keep the full payload. When no skeleton can be built the hosted call is REFUSED ("skeleton_unavailable"):
# the cascade moves on to the next hop and the raw input is never the fallback. Every POST goes through _send(), the only call
# site of _post_systemone_one; _post_systemone_one itself also refuses a non-local base whose state is not a skeleton.
_SKEL_RE = re.compile(r"^read -r -d '' _SKEL_PY <<'PY' \|\| true\n(.*?)\nPY$", re.S | re.M)
_SKEL_CODE = None


def _skeleton_code():
    """The gate's allowlist-skeleton program, extracted from the jev-gate.sh next to this file (exactly one heredoc, else refuse)."""
    global _SKEL_CODE
    if _SKEL_CODE is None:
        gate = os.path.join(os.path.dirname(os.path.realpath(__file__)), "jev-gate.sh")
        try:
            with open(gate, encoding="utf-8") as fh:
                found = _SKEL_RE.findall(fh.read())
        except OSError as exc:
            raise RuntimeError("skeleton_unavailable: cannot read jev-gate.sh (%s)" % type(exc).__name__)
        if len(found) != 1 or "def shell_skel" not in found[0]:
            raise RuntimeError("skeleton_unavailable: the gate's skeleton program was not found exactly once")
        _SKEL_CODE = found[0]
    return _SKEL_CODE


def _skeleton(tool, obj):
    """Skeleton text (shapes and length buckets, never values) of the JSON object `obj`, built by the gate's own program."""
    code = _skeleton_code()
    try:
        p = subprocess.run([sys.executable or "python3", "-I", "-c", code, str(tool)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           input=json.dumps(obj, ensure_ascii=False).encode("utf-8", "replace"), timeout=5)
    except Exception as exc:  # noqa: BLE001 - any failure refuses the hosted call
        raise RuntimeError("skeleton_unavailable: skeleton program failed (%s)" % type(exc).__name__)
    out = p.stdout.decode("utf-8", "replace")
    if p.returncode != 0 or not out.startswith("tool="):
        raise RuntimeError("skeleton_unavailable: skeleton program returned no skeleton")
    return out


_HOSTED_WITHHELD = "The question text is withheld from this endpoint; answer from the structural summary in state."


def _hosted_default(state, questions, tool="jev_ask"):
    """Default hosted-payload builder: () -> (skeleton state, hosted questions, unmap). The agent-composed state, question text
    and choice labels never leave: the skeleton keeps key names and length buckets and the option COUNT; a choice is asked over
    positional ids (opt1..optN) and `unmap` turns the answer back into the caller's own label. An untyped question carries
    nothing (it is replaced by {}), so no agent text can ride in an unexpected shape."""
    def build():
        texts, opts, hq, backs = [], [], {}, {}
        for name, qq in (questions.items() if isinstance(questions, dict) else []):
            kind = qq.get("type") if isinstance(qq, dict) else None
            if kind not in ("choice", "noul", "score"):
                hq[name] = {}
                continue
            texts.append(str(qq.get("instructions", "")))
            crit = qq.get("criteria") if isinstance(qq.get("criteria"), dict) else {}
            if kind == "choice":
                back = {"opt%d" % (i + 1): k for i, k in enumerate(crit)}
                backs[name] = back
                opts.extend(back.values())
                hq[name] = {"type": "choice", "instructions": _HOSTED_WITHHELD, "criteria": {k: k for k in back}}
            else:
                hq[name] = {"type": kind, "instructions": _HOSTED_WITHHELD}
                if kind == "noul":
                    hq[name]["criteria"] = {"true": "yes", "false": "no"}
        sk = _skeleton(tool, {"state": state, "question": "\n".join(texts), "options": opts})

        def unmap(data):
            if not backs or not isinstance(data, dict) or not isinstance(data.get("answers"), dict):
                return data
            for name, back in backs.items():
                a = data["answers"].get(name)
                if isinstance(a, dict):
                    for fld in ("choice", "answer"):
                        if isinstance(a.get(fld), str) and a[fld] in back:
                            a[fld] = back[a[fld]]
                    if isinstance(a.get("probabilities"), dict):
                        a["probabilities"] = {back.get(k, k): v for k, v in a["probabilities"].items()}
            return data
        return sk, hq, unmap
    return build


def _tier_instructions(risk_hint):
    return ("Pick the cheapest Claude model tier that can reliably complete this "
            "subagent task without needing escalation. risk_hint={0}. "
            "Prefer haiku for mechanical/narrow work, sonnet for standard "
            "multi-step work, opus only for tasks needing deep judgment or "
            "high-stakes correctness.".format(risk_hint))


def _hosted_tier_builder(task_description, risk_hint, tiers):
    """jev_recommend_tier -> hosted payload: the tool's fixed template (risk_hint only when it is a plain lowercase word) and the
    skeleton of the task description. The tiers are the tool's own constants, not agent text."""
    def build():
        sk = _skeleton("jev_recommend_tier", {"task_description": task_description, "risk_hint": risk_hint})
        hint = risk_hint if re.fullmatch(r"[a-z]{1,16}", risk_hint or "") else "normal"
        return sk, {"ask": {"type": "choice", "instructions": _tier_instructions(hint), "criteria": {t: t for t in tiers}}}, None
    return build


def _send(state, questions, hosted, model, base, key, ca_file, timeout=None):
    """The ONLY caller of _post_systemone_one. A non-local base gets the hosted (skeleton) payload, local/LAN the full one."""
    unmap = None
    if not _host_is_local(base or _endpoint()):
        state, questions, unmap = (hosted or _hosted_default(state, questions))()
    data = _post_systemone_one(state, questions, model, base, key, ca_file, timeout) if timeout is not None \
        else _post_systemone_one(state, questions, model, base, key, ca_file)
    return unmap(data) if unmap else data


def _post_systemone_one(state, questions, model=None, base=None, key=None, ca_file=None, timeout=None):
    """POST one systemone request. base/key/model default to the single
    configured endpoint's env vars; a route candidate overrides any subset
    to call a different endpoint without touching the process environment."""
    base = (base or _endpoint())
    if not base:
        raise RuntimeError("no JEV_BASE_URL/TYPESAFE_BASE_URL configured")
    if not _host_is_local(base) and not str(state).startswith("tool="):   # defense in depth: _send() builds the skeleton
        raise RuntimeError("skeleton_unavailable: a non-local endpoint is never sent a state that is not a skeleton")
    payload = json.dumps({
        "model": model or os.environ.get("JEV_MODEL") or "jev-latest",
        "state": state,
        "questions": questions,
    }).encode("utf-8")
    if key is None:
        key = _resolve_hop_key(base, _primary_kvar(), base.rstrip("/") == _endpoint(), {})
    headers = {"Content-Type": "application/json"}
    if key and base.lower().startswith("https://"):
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(base.rstrip("/") + "/v1/systemone", data=payload, headers=headers)
    if timeout is None:
        timeout = float(os.environ.get("JEV_MCP_TIMEOUT", "4"))
    with _open(req, timeout, ca_file) as resp:
        return json.loads(resp.read().decode("utf-8"))


# --- J-02: HTTP classification, ranked cascade, per-endpoint cooldown (mirrors jev-gate.sh) -----------------------------
# Shared state file with the gate: $JEV_STATE_DIR/endpoint-health.json {id: {reason,fails,since,until}} (0600, atomic, no
# secrets). Ladders (seconds, capped at the last step) are the SAME as the gate's: out_of_credits 5m/15m/1h/6h, auth_rejected
# 1h/6h, rate_limited 1m/2m/5m/15m; transient transport classes and config classes get no cooldown (cascade per call only).
_COOLDOWNS = {
    "out_of_credits": (300, 900, 3600, 21600), "auth_rejected": (3600, 21600),
    "rate_limited": (60, 120, 300, 900),
}


def _health_path():
    return os.path.join(os.environ.get("JEV_STATE_DIR") or os.path.join(os.path.expanduser("~"), ".local/state/jev"),
                        "endpoint-health.json")


def _health_load():
    try:
        with open(_health_path(), encoding="utf-8") as fh:
            d = json.load(fh)
        if not isinstance(d, dict):
            return {}
        # hostile / corrupt content self-heals (same as jev-gate.sh F7): only dict entries with numeric until/fails survive
        clean = {}
        for k, v in d.items():
            if not isinstance(v, dict):
                continue
            u, f = v.get("until", 0), v.get("fails", 0)
            if isinstance(u, bool) or not isinstance(u, (int, float)) or isinstance(f, bool) or not isinstance(f, (int, float)):
                continue
            clean[str(k)] = v
        return clean
    except (OSError, ValueError, TypeError, AttributeError, RecursionError):
        return {}


def _health_save(d):
    path = _health_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = "%s.%d.tmp" % (path, os.getpid())
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(d, fh, separators=(",", ":"))
        os.replace(tmp, path)
    except OSError:
        pass


def _classify_exc(exc):
    """Classified reason for a failed request (same vocabulary as jev-gate.sh)."""
    import socket
    import ssl
    if isinstance(exc, urllib.error.HTTPError):
        c = exc.code
        if c == 402:
            return "out_of_credits"
        if c == 429:
            return "rate_limited"
        if c in (401, 403):
            return "auth_rejected"
        if 500 <= c <= 599:
            return "server_error"
        return "endpoint_error"
    if isinstance(exc, RuntimeError) and str(exc).startswith("key_unpinned"):
        return "key_unpinned"
    if isinstance(exc, RuntimeError) and str(exc).startswith("no_key"):
        return "no_key"
    if isinstance(exc, RuntimeError) and str(exc).startswith("skeleton_unavailable"):
        return "skeleton_unavailable"
    r = getattr(exc, "reason", exc)
    if isinstance(r, ssl.SSLError) or isinstance(exc, ssl.SSLError):
        return "tls_untrusted"
    if isinstance(r, (socket.timeout, TimeoutError)) or isinstance(exc, (socket.timeout, TimeoutError)):
        return "timeout"
    if isinstance(exc, (urllib.error.URLError, ConnectionError, OSError)):
        return "unreachable"
    return "endpoint_error"


def _cache_endpoints():
    pdir = os.environ.get("CMA_PROVIDERS_DIR") or os.path.join(os.path.expanduser("~"), ".local/share/claude-multi-account/providers")
    try:
        with open(os.path.join(pdir, "jev-endpoints.json"), encoding="utf-8") as fh:
            eps = json.load(fh).get("endpoints") or []
    except (OSError, ValueError, AttributeError):
        return []
    if not isinstance(eps, list):
        return []
    # J-09b contract R (identical in jev-gate.sh and opencode-jev-plugin.js): VALID entries are objects with a string base_url
    # starting http(s):// (scheme case-insensitive); priority = a number (not a bool), else 999, STABLE sort so file order breaks
    # ties; provider_id = a non-empty string else "unknown"; model / key_var / ca_file = strings else "". R = the FIRST match.
    def _s(v):
        return v if isinstance(v, str) else ""
    def _pr(e):
        p = e.get("priority")
        return p if isinstance(p, (int, float)) and not isinstance(p, bool) else 999
    ok = [e for e in eps if isinstance(e, dict) and isinstance(e.get("base_url"), str) and re.match(r"^https?://", e["base_url"], re.I)]
    out = []
    for e in sorted(ok, key=_pr):
        n = dict(e)
        n["provider_id"] = e["provider_id"] if isinstance(e.get("provider_id"), str) and e["provider_id"] else "unknown"
        for k in ("model", "key_var", "ca_file"):
            n[k] = _s(e.get(k))
        out.append(n)
    return out


def _answers_carry(data, questions):
    """F-B (review round 4, class "an answer that does not carry the question asked"): True only when `data` is an object whose
    `answers` object holds, for EVERY typed question asked, an answer of that type with a usable value: choice -> a string that
    is one of the question's criteria keys; noul -> a number in [0,1] (or "yes"/"no"); score -> a number. Questions without a
    type (only test transports send those) carry no requirement beyond the answers object itself."""
    if not isinstance(data, dict) or not isinstance(data.get("answers"), dict):
        return False
    ans = data["answers"]
    if not isinstance(questions, dict):   # only the typed dict form carries per-question requirements
        return True
    for name, q in questions.items():
        if not isinstance(q, dict) or q.get("type") not in ("choice", "noul", "score"):
            continue
        a = ans.get(name)
        if not isinstance(a, dict):
            return False
        t = q["type"]
        if t == "choice":
            v, crit = a.get("choice", a.get("answer")), q.get("criteria") or {}
            if not isinstance(v, str) or (isinstance(crit, dict) and crit and v not in crit):
                return False
        else:
            v = a.get(t, a.get("answer"))
            if isinstance(v, bool):
                return False
            if t == "noul" and v in ("yes", "no"):
                pr = a.get("probabilities")
                if pr is not None and not isinstance(pr, dict):
                    return False
                if isinstance(pr, dict) and "yes" in pr:   # J-09b: a present probability must be a number in [0,1]
                    py = pr["yes"]
                    if py is not None and (isinstance(py, bool) or not isinstance(py, (int, float)) or not 0 <= py <= 1):
                        return False   # null = absent (parity with the gate and the plugin)
                continue
            if not isinstance(v, (int, float)) or (t == "noul" and not 0 <= v <= 1):
                return False
    return True


def _checked(data, questions):
    if not _answers_carry(data, questions):
        raise RuntimeError("endpoint_error: the endpoint's answer does not carry the question asked")
    return data


def _post_systemone(state, questions, model=None, base=None, key=None, ca_file=None, hosted=None):
    """Single configured endpoint WITH cascade: primary (env) first, then the ranked endpoint cache; classified failures
    set a cooldown that is skipped until it expires. An explicit base/key (a routes.json candidate) is never cascaded.
    A transport success whose answer does not carry the question asked is endpoint_error (F-B): checked BEFORE any health
    entry is cleared, the cascade continues and no cooldown is set."""
    if base or key is not None:
        return _checked(_send(state, questions, hosted, model, base, key, ca_file), questions)
    import time
    primary = _endpoint()
    if not primary:
        raise RuntimeError("no JEV_BASE_URL/TYPESAFE_BASE_URL configured")
    pid = _pinned_id() or re.sub(r"^[a-z]+://", "", primary)
    # an UNMATCHED primary: the operator's JEV_MODEL (model None -> ambient) and the ambient CA only when local (_primary_ca)
    # J-09b: a foreign launcher pair also drops the ambient JEV_MODEL (model jev-latest)
    hops = [{"id": pid, "base": primary, "model": model or ("jev-latest" if _launcher_foreign() else None), "ca": _primary_ca(), "primary": True}]
    cascade = os.environ.get("JEV_CASCADE", "on") != "off"   # off: primary only (its matching entry still applies)
    matched = False
    for e in _cache_endpoints():
        if (e.get("base_url") or "").rstrip("/") == primary.rstrip("/"):
            if matched:
                continue   # contract R: the FIRST match is the primary's entry; a later duplicate is skipped (never a hop, never an override)
            matched = True
            if not _pinned_id():
                hops[0]["id"] = e["provider_id"]   # adopt the cache's stable id for the primary
            # F-A / F8: the matching entry is authoritative for the primary's model and CA (key_var: _primary_kvar); an empty
            # entry field is the default (jev-latest / the system store), never the ambient JEV_MODEL / JEV_CA_FILE
            hops[0]["model"] = model or e.get("model") or "jev-latest"
            hops[0]["ca"] = e.get("ca_file") or ""
            continue
        if not cascade:
            continue
        hops.append({"id": e["provider_id"], "base": e["base_url"], "model": e.get("model") or "jev-latest",
                     "ca": e.get("ca_file") or "", "kv": e.get("key_var") or "", "primary": False})
    t0 = time.time()
    total = 2 * float(os.environ.get("JEV_MCP_TIMEOUT", "4"))
    t_one = float(os.environ.get("JEV_MCP_TIMEOUT", "4"))
    chain, last_exc, seen = [], None, {}
    for hop in hops:
        now = time.time()
        h = _health_load().get(hop["id"]) or {}
        key_err, hkey = None, None
        try:
            hkey = _resolve_hop_key(hop["base"], hop.get("kv") or (_primary_kvar() if hop["primary"] else ""), hop["primary"], seen, record=False)
        except Exception as exc:  # noqa: BLE001 - classified below
            key_err = exc
        import hashlib
        kfp = hashlib.sha256(hkey.encode()).hexdigest()[:8] if hkey else ""
        if h.get("until", 0) > now and (h.get("kfp") or "") == kfp:
            chain.append(hop["id"] + ":cooldown")
            last_exc = last_exc or RuntimeError("%s: endpoint cooling down (%s)" % (h.get("reason", "unavailable"), hop["id"]))
            continue
        if chain and total - (now - t0) < 0.3:
            chain.append(hop["id"] + ":budget")
            break
        try:
            if key_err is not None:
                raise key_err
            # per-hop timeout never exceeds what is left of the 2x total budget (J-02 R1 F10)
            hop_t = max(0.3, min(t_one, total - (now - t0)))
            _seen_record(hop["base"], hkey, seen)
            data = _checked(_send(state, questions, hosted, hop["model"], hop["base"], hkey, hop["ca"], hop_t), questions)
            if isinstance(data, dict):
                data["_jev_endpoint"] = hop["id"]
                data["_jev_chain"] = chain + [hop["id"] + ":ok"]
            d = _health_load()
            if hop["id"] in d:
                d.pop(hop["id"], None)
                _health_save(d)
            return data
        except Exception as exc:  # noqa: BLE001 - classify, record, try the next hop
            reason = _classify_exc(exc)
            chain.append("%s:%s" % (hop["id"], reason))
            _msg = str(exc)
            if _msg.startswith(reason + ":"):
                _msg = _msg[len(reason) + 1:].lstrip()   # the resolver's own "no_key: ..." / "key_unpinned: ..." must not be doubled
            last_exc = RuntimeError("%s: %s (chain %s)" % (reason, _msg, ",".join(chain)))
            steps = _COOLDOWNS.get(reason)
            if steps:
                d = _health_load()
                prev = d.get(hop["id"]) or {}
                # the ladder restarts when the reason or the key fingerprint changed (a new class / a rotated key)
                same = prev.get("reason") == reason and (prev.get("kfp") or "") == kfp
                fails = (int(prev.get("fails", 0)) if same else 0) + 1
                d[hop["id"]] = {"reason": reason, "fails": fails, "since": int(now),
                                "until": int(now) + steps[min(fails, len(steps)) - 1], "kfp": kfp}
                _health_save(d)
    raise last_exc or RuntimeError("endpoint_error: no endpoint attempted")


def _load_routes():
    """Opt-in routes.json: {"routes": {decision_type: {candidates:[...],
    min_confidence, min_agreement}}}. Absent/unreadable/malformed -> {} so
    every caller falls back to the single-endpoint path unchanged."""
    path = os.environ.get("JEV_ROUTES_FILE", "")
    if not path or not os.path.isfile(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        routes = data.get("routes") if isinstance(data, dict) else None
        return routes if isinstance(routes, dict) else {}
    except Exception:
        return {}


def _route_ca_file(ca):
    """A candidate's relative ca_file is relative to the routes.json that names
    it (never to the process cwd, which is attacker/launcher-controlled)."""
    if not ca or os.path.isabs(ca):
        return ca or None
    base = os.path.dirname(os.path.abspath(os.environ.get("JEV_ROUTES_FILE", "")))
    return os.path.join(base, ca)


def _candidate_answer(candidate, state, questions, seen=None):
    """Query one route candidate; returns the raw answers dict for the
    'ask' question, or None on any failure (never raises — a candidate
    going down must not abort the route, just fall through to the next)."""
    try:
        base = candidate.get("base_url", "")
        kv = candidate.get("key_var", "")
        # one resolver for every path: https needs a pinned (origin, variable) pair and a real key; a candidate that fails is
        # skipped, never sent unauthenticated (plain http: key "" and no Authorization header)
        key = _resolve_hop_key(base, kv, False, seen if seen is not None else {})
        data = _post_systemone(
            state, questions,
            model=candidate.get("model"),
            base=base,
            key=key,
            ca_file=_route_ca_file(candidate.get("ca_file")),
        )
        return (data.get("answers") or {}).get("ask")
    except Exception:
        return None


def _answer_value(a):
    return a.get("choice", a.get("noul", a.get("answer")))


def _route_ask(route, state, questions):
    """Multi-candidate specialization/voting gateway for one route. Never
    requires a second real decision model to exist: with one candidate (or
    min_agreement unset) it behaves as ordered failover; with
    min_agreement set and >=2 candidates configured, it requires two
    candidates to agree before trusting the result, degrading honestly
    (never silently) when they don't."""
    candidates = route.get("candidates") or []
    min_confidence = float(route.get("min_confidence", 0.0) or 0.0)
    min_agreement = route.get("min_agreement")
    results = []  # [(candidate, answer_dict_or_None)]
    seen = {}     # I4: one key value, one origin, for the whole route
    for c in candidates:
        results.append((c, _candidate_answer(c, state, questions, seen)))
        if min_agreement is None and results[-1][1] is not None \
                and results[-1][1].get("confidence", results[-1][1].get("noul", 0)) >= min_confidence:
            a = results[-1][1]
            return {"answer": _answer_value(a), "probabilities": a.get("probabilities", {}),
                    "confidence": a.get("confidence", 0), "endpoint": c.get("base_url", ""),
                    "provider_id": c.get("provider_id"), "degraded": False}
    live = [(c, a) for c, a in results if a is not None]
    if min_agreement is not None:
        for i in range(len(live)):
            for j in range(i + 1, len(live)):
                c1, a1 = live[i]
                c2, a2 = live[j]
                conf1 = a1.get("confidence", a1.get("noul", 0))
                conf2 = a2.get("confidence", a2.get("noul", 0))
                if _answer_value(a1) == _answer_value(a2) and conf1 >= min_confidence and conf2 >= min_confidence:
                    return {"answer": _answer_value(a1), "probabilities": a1.get("probabilities", {}),
                            "confidence": min(conf1, conf2),
                            "agreement": True,
                            "agreed_candidates": [c1.get("provider_id"), c2.get("provider_id")],
                            "degraded": False}
    # No candidate (or pair) cleared the bar: degrade honestly to the
    # highest-priority live answer rather than hard-failing the tool call.
    if live:
        c, a = live[0]
        return {"answer": _answer_value(a), "probabilities": a.get("probabilities", {}),
                "confidence": a.get("confidence", a.get("noul", 0)),
                "endpoint": c.get("base_url", ""), "provider_id": c.get("provider_id"),
                "agreement": False, "degraded": True,
                "reason": "no candidate met min_confidence/min_agreement"}
    raise RuntimeError("no route candidate reachable")


def _tool_jev_ask(args):
    state = str(args.get("state", ""))[:12000]
    question = str(args.get("question", ""))
    options = args.get("options") or []
    decision_type = str(args.get("decision_type", "") or "")
    # Verified systemone wire format (research §1.2): questions is a name ->
    # question map; meaning lives in instructions/criteria only.
    if options:
        q = {"ask": {"type": "choice", "instructions": question,
                     "criteria": {str(o): str(o) for o in options}}}
    else:
        q = {"ask": {"type": "noul", "instructions": question,
                     "criteria": {"true": "yes", "false": "no"}}}
    routes = _load_routes() if decision_type else {}
    route = routes.get(decision_type) if routes else None
    if route:
        return _route_ask(route, state, q)
    data = _post_systemone(state, q)
    a = (data.get("answers") or {}).get("ask")
    if not a:
        raise RuntimeError("endpoint returned no answers")
    answer = _answer_value(a)
    return {"answer": answer, "probabilities": a.get("probabilities", {}),
            "confidence": a.get("confidence", 0),
            "endpoint": data.get("_jev_endpoint") or _endpoint(), "model": data.get("model"),
            "chain": data.get("_jev_chain")}


def _tool_jev_recommend_tier(args):
    """ADVISORY: a Choice question over {haiku, sonnet, opus}. The caller
    (the orchestrating Claude, before dispatching a subagent) decides
    whether to act on the recommendation — nothing here is enforced."""
    task_description = str(args.get("task_description", ""))[:4000]
    risk_hint = str(args.get("risk_hint", "normal") or "normal")
    tiers = ["haiku", "sonnet", "opus"]
    instructions = _tier_instructions(risk_hint)
    q = {"ask": {"type": "choice", "instructions": instructions,
                 "criteria": {t: t for t in tiers}}}
    data = _post_systemone(task_description, q, hosted=_hosted_tier_builder(task_description, risk_hint, tiers))
    a = (data.get("answers") or {}).get("ask")
    if not a:
        raise RuntimeError("endpoint returned no answers")
    tier = _answer_value(a)
    if tier not in tiers:
        tier = "sonnet"
    return {"tier": tier, "confidence": a.get("confidence", 0),
            "reasoning": "jev choice over {0}; advisory only, not enforced".format(tiers),
            "probabilities": a.get("probabilities", {})}


# /v1/models result bounds (B-5, review r1). COMPUTED, never host-tuned: an MCP tool result is read into the client's context,
# so the ids it carries are bounded by a fixed text budget. One id costs at most _MAX_ID_LEN characters plus 4 of JSON
# framing (two quotes, a comma, a space), so the cap is _MODELS_RESULT_BUDGET // (_MAX_ID_LEN + 4) = 252 ids. The body read
# is bounded separately so a hostile or broken endpoint cannot make the server buffer an unbounded response.
_MODELS_RESULT_BUDGET = 65536
_MAX_ID_LEN = 256
_MAX_MODEL_IDS = _MODELS_RESULT_BUDGET // (_MAX_ID_LEN + 4)
_MAX_MODELS_BODY = 8 << 20
_MODEL_LIST_KEYS = ("data", "models")
_SAFE_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.-]{0,31}$")


def _key_names(obj):
    """Top-level key NAMES of an unrecognised body, for the error text: never a value. A name that is long or carries
    characters outside [A-Za-z0-9_.-] is shown only by its length (a token-like key must not leak); at most 20 names."""
    names = sorted(obj) if isinstance(obj, dict) else []
    shown = [k if _SAFE_KEY_RE.match(k) else "<key len=%d>" % len(k) for k in names[:20]]
    if len(names) > 20:
        shown.append("+%d more" % (len(names) - 20))
    return shown


def _model_ids(data):
    """Parse a /v1/models body. Recognised: OpenAI {"data":[{"id":..}]} and TypeSafe {"models":[{"name":..}]} (live shape:
    scripts/tests/live/jev_models_live_shape.sh). Returns {"models", "shape", "ignored_keys", "total", "dropped",
    "truncated"}. The first NON-EMPTY recognised list wins (an empty "data" never shadows a non-empty "models"); when every
    recognised list is empty the result is a genuine empty listing. An item counts only when it is an object whose "id"
    (else "name") is a non-blank string of at most _MAX_ID_LEN characters; every other item is dropped and counted.
    Anything else is an UNRECOGNISED shape and raises ValueError naming the top-level key names only - never a silent []
    (§11.4.201(6): "no models" and "could not read the listing" must not look the same)."""
    if not isinstance(data, dict):
        raise ValueError("unrecognised /v1/models response shape: top-level JSON %s, expected an object with a 'data' or "
                         "'models' list" % type(data).__name__)
    lists = []
    for key in ("data", "models"):
        items = data.get(key)
        if isinstance(items, list):
            lists.append((key, items))
    if not lists:
        raise ValueError("unrecognised /v1/models response shape: no 'data' or 'models' list; top-level keys %s"
                         % json.dumps(_key_names(data)))
    chosen = next(((k, v) for (k, v) in lists if v), lists[0])
    key, items = chosen
    ignored = [k for (k, v) in lists if k != key and v]
    ids = [m.get("id") or m.get("name") for m in items if isinstance(m, dict)]
    kept = [i for i in ids if isinstance(i, str) and i.strip() and len(i) <= _MAX_ID_LEN]
    return {"models": kept[:_MAX_MODEL_IDS], "shape": key, "ignored_keys": ignored, "total": len(items),
            "dropped": len(items) - len(kept), "truncated": max(0, len(kept) - _MAX_MODEL_IDS)}


def _tool_jev_models(_args):
    base = _endpoint()
    if not base:
        raise RuntimeError("no JEV_BASE_URL/TYPESAFE_BASE_URL configured")
    key = _resolve_hop_key(base, _primary_kvar(), True, {})
    req = urllib.request.Request(base + "/v1/models", headers={"Authorization": "Bearer " + key} if key else {})
    timeout = float(os.environ.get("JEV_MCP_TIMEOUT", "4"))
    with _open(req, timeout, _primary_ca()) as resp:
        raw = resp.read(_MAX_MODELS_BODY + 1)
    if len(raw) > _MAX_MODELS_BODY:
        raise RuntimeError("/v1/models response too large (more than %d bytes); not parsed" % _MAX_MODELS_BODY)
    data = json.loads(raw.decode("utf-8"))
    return dict({"endpoint": base}, **_model_ids(data))


def _tool_jev_stats_summary(_args):
    state_dir = os.environ.get("JEV_STATE_DIR",
                               os.path.expanduser("~/.local/state/jev"))
    path = os.path.join(state_dir, "decisions.jsonl")
    totals = {"total": 0, "by_answer": {}, "by_mode": {}, "by_agent": {},
              "fallbacks": 0, "avg_latency_ms": 0}
    lat_sum = 0
    if os.path.isfile(path):
        with open(path, "r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                totals["total"] += 1
                for key, field in (("by_answer", "answer"), ("by_mode", "mode"),
                                   ("by_agent", "agent")):
                    v = str(rec.get(field, "unknown"))
                    totals[key][v] = totals[key].get(v, 0) + 1
                if rec.get("fallback"):
                    totals["fallbacks"] += 1
                lat_sum += int(rec.get("latency_ms", 0) or 0)
    if totals["total"]:
        totals["avg_latency_ms"] = round(lat_sum / totals["total"], 1)
    totals["log"] = path
    return totals


def _call_tool(name, args):
    if name == "jev_ask":
        return _tool_jev_ask(args or {})
    if name == "jev_models":
        return _tool_jev_models(args or {})
    if name == "jev_stats_summary":
        return _tool_jev_stats_summary(args or {})
    if name == "jev_recommend_tier":
        return _tool_jev_recommend_tier(args or {})
    raise RuntimeError("unknown tool: %s" % name)


def _result(req_id, result):
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


def _error(req_id, code, message):
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


def _handle(msg):
    method = msg.get("method", "")
    req_id = msg.get("id")
    if method == "initialize":
        # MCP lifecycle: echo the client's version when supported, else offer ours.
        want = (msg.get("params") or {}).get("protocolVersion")
        pv = want if want in SUPPORTED_PROTOCOL_VERSIONS else PROTOCOL_VERSION
        return _result(req_id, {"protocolVersion": pv,
                                "capabilities": {"tools": {}},
                                "serverInfo": SERVER_INFO})
    if method in ("notifications/initialized", "initialized"):
        return None
    if method == "tools/list":
        return _result(req_id, {"tools": TOOLS})
    if method == "tools/call":
        params = msg.get("params") or {}
        try:
            out = _call_tool(params.get("name", ""), params.get("arguments"))
            return _result(req_id, {
                "content": [{"type": "text", "text": json.dumps(out)}],
                "structuredContent": out})
        except Exception as exc:  # graceful: endpoint down, bad args, ...
            return _result(req_id, {
                "content": [{"type": "text", "text": "jev error: %s" % exc}],
                "isError": True})
    if method == "ping":
        return _result(req_id, {})
    if req_id is None:
        return None
    return _error(req_id, -32601, "method not found: %s" % method)


# Output framing follows the client. MCP stdio is newline-delimited JSON (Claude
# Code speaks it); LSP-style Content-Length framing is kept for legacy clients
# and is chosen only when the inbound message used it. Default: NDJSON.
_FRAMING = "ndjson"


def _write(msg, framing=None):
    framing = framing or _FRAMING
    if framing == "header":
        body = json.dumps(msg).encode("utf-8")
        data = b"Content-Length: %d\r\n\r\n" % len(body) + body
    else:
        # json.dumps escapes control chars and (ensure_ascii) all non-ASCII, so
        # the line can never contain an embedded newline.
        data = json.dumps(msg).encode("utf-8") + b"\n"
    sys.stdout.buffer.write(data)
    sys.stdout.buffer.flush()


_MSG_FRAMING = ["ndjson"]   # framing of the message most recently parsed


def _read_message(buf):
    """Read one framed (Content-Length) or newline-delimited message."""
    # Header framing?
    nl = buf.find(b"\n")
    first = buf[:nl] if nl != -1 else buf
    if first.lower().startswith(b"content-length:"):
        # Need headers + blank line + body.
        hdr_end = buf.find(b"\r\n\r\n")
        sep_len = 4
        if hdr_end == -1:
            hdr_end = buf.find(b"\n\n")
            sep_len = 2
        if hdr_end == -1:
            return None, buf  # wait for more
        length = int(first.split(b":", 1)[1].strip())
        if len(buf) < hdr_end + sep_len + length:
            return None, buf
        body = buf[hdr_end + sep_len: hdr_end + sep_len + length]
        _MSG_FRAMING[0] = "header"
        return json.loads(body.decode("utf-8")), buf[hdr_end + sep_len + length:]
    if nl == -1:
        return None, buf
    line = buf[:nl].strip()
    rest = buf[nl + 1:]
    if not line:
        return "skip", rest
    _MSG_FRAMING[0] = "ndjson"
    return json.loads(line.decode("utf-8")), rest


def _drain(buf, eof=False):
    """Handle every complete message in buf; return the unconsumed remainder."""
    while True:
        if eof and buf.strip() and b"\n" not in buf and \
                not buf.lower().startswith(b"content-length:"):
            buf += b"\n"          # unterminated final NDJSON line at EOF
        try:
            msg, buf = _read_message(buf)
        except (ValueError, UnicodeDecodeError):
            # malformed line: drop it, never write non-JSON-RPC to stdout
            buf = buf.split(b"\n", 1)[1] if b"\n" in buf else b""
            continue
        if msg is None:
            return buf
        if msg == "skip":
            continue
        if not isinstance(msg, dict):
            continue
        out = _handle(msg)
        if out is not None:
            _write(out, _MSG_FRAMING[0])


def main():
    buf = b""
    while True:
        chunk = sys.stdin.buffer.read1(65536) if hasattr(sys.stdin.buffer, "read1") \
            else sys.stdin.buffer.read(65536)
        if not chunk:
            break
        buf = _drain(buf + chunk)
    _drain(buf, eof=True)


if __name__ == "__main__":
    main()
