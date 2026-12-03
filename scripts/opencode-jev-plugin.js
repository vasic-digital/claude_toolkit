// opencode-jev-plugin.js — OpenCode plugin gating tool execution through a
// Jev systemone decision endpoint (design: toolkit-jev-design §2.7).
//
// HONEST UPSTREAM CAVEATS (do not remove):
//   - `tool.execute.before` does NOT intercept MCP tool calls (opencode
//     upstream bug #2319) — this gate covers built-in tools only.
//   - It also does NOT intercept subagent tool calls (upstream #5894).
// The gate is therefore partial by design; Claude/Kimi hooks are the
// complete coverage path.
//
// OpenCode is NOT launched through the cma wrappers, so wrapper-exported
// JEV_* env may be absent. The plugin therefore reads the ranked endpoint
// cache (~/.local/share/claude-multi-account/providers/jev-endpoints.json)
// directly, with the same TTL semantics as cma_jev_env, and resolves the key
// var NAME from ~/api_keys.sh via a tiny shell-out. Env vars, when present,
// take precedence.
//
// Modes: JEV_MODE=shadow (default — log the would-be decision, never block)
// | enforce (throw to block on deny). Fail-open on any error. Precedence: env JEV_MODE >
// ~/.config/jev/env (jev-setup --mode) > shadow.

import { readFileSync, appendFileSync, mkdirSync, statSync, accessSync, constants as fsConstants } from "node:fs";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { homedir } from "node:os";
import { join } from "node:path";

// Computed at call time so CMA_PROVIDERS_DIR (and a changed HOME) is honoured,
// exactly like the shell side (cma_jev_env).
function cachePath() {
  const dir = process.env.CMA_PROVIDERS_DIR
    || join(homedir(), ".local/share/claude-multi-account/providers");
  return join(dir, "jev-endpoints.json");
}
const STATE_DIR = process.env.JEV_STATE_DIR || join(homedir(), ".local/state/jev");
// Mode precedence: process env JEV_MODE > ~/.config/jev/env (written by `jev-setup --mode`; $JEV_CONFIG_DIR/env when set) > shadow.
// The file is parsed, never executed: only an exact JEV_MODE=shadow|enforce line counts (last wins).
function resolveMode() {
  if (process.env.JEV_MODE) return process.env.JEV_MODE;
  try {
    const f = join(process.env.JEV_CONFIG_DIR || join(homedir(), ".config/jev"), "env");
    const hits = readFileSync(f, "utf8").split("\n").filter((l) => /^JEV_MODE=(shadow|enforce)$/.test(l.replace(/\r$/, "")));
    if (hits.length) return hits[hits.length - 1].replace(/\r$/, "").split("=")[1];
  } catch { /* no file: default */ }
  return "shadow";
}
const MODE = resolveMode();
// Hosted endpoints never enforce: a Jev whose host is not loopback / RFC1918 / link-local / *.local / *.lan is a third party;
// its answers are logged (shadow) but never block. Same rule and grammar as jev-gate.sh (_jev_host_is_local). An authority with
// userinfo, backslash, percent or whitespace is ambiguous and counts as hosted.
function hostIsLocal(url) {
  let a = String(url || "").replace(/^[a-z][a-z0-9+.-]*:\/\//i, "");
  a = a.split(/[\/?#]/)[0];
  if (!a || /[@\\%\s]/.test(a)) return false;
  const h = (a.startsWith("[") ? a.slice(0, a.indexOf("]") + 1) : a.split(":")[0]).toLowerCase();
  if (h === "localhost" || h === "[::1]") return true;
  if (/^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.(local|lan)$/.test(h)) return true;
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(h);
  if (!m) return false;
  const o = m.slice(1).map(Number);
  if (o.some((n) => n > 255)) return false;
  return o[0] === 127 || o[0] === 10 || (o[0] === 192 && o[1] === 168)
    || (o[0] === 172 && o[1] >= 16 && o[1] <= 31) || (o[0] === 169 && o[1] === 254);
}
function effectiveMode(baseUrl) {
  return MODE === "enforce" && !hostIsLocal(baseUrl) ? "shadow" : MODE;
}
const TIMEOUT_MS = Number(process.env.JEV_GATE_TIMEOUT || 2) * 1000;
const RISKY_THRESHOLD = Number(process.env.JEV_RISKY_THRESHOLD || 0.7);

// Deterministic risk floor (mirrors jev-gate.sh — duplication is deliberate:
// the plugin shares nothing with the bash gate).
const FLOOR_PATTERNS = [/rm -rf \//, /rm -fr \//, /mkfs/, /:\(\)\{/, /> \/dev\/sd/,
  /git push (--force|-f)/, /\|\s*(ba)?sh\b/];

// Key-origin rule (same as jev-gate.sh / jev_mcp.py): a key is released to an
// https origin ONLY when it is loopback, one of the SHIPPED pins below with the
// SAME key variable, or listed by the operator in CMA_JEV_TRUSTED_ORIGINS
// ("origin=KEYVAR" pairs). Plain http never carries a key. The cache file is
// NOT an attestation. A test keeps this list equal to providers/jev.json.
// SHIPPED_ORIGINS: https://api.typesafe.ai=TYPESAFE_API_KEY https://openrouter.ai=OPENROUTER_API_KEY
const SHIPPED_ORIGINS = ["https://api.typesafe.ai=TYPESAFE_API_KEY",
  "https://openrouter.ai=OPENROUTER_API_KEY"];
const KEYVAR_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;

function originAllowsKey(baseUrl, keyVar) {
  const m = /^(https:\/\/[^/?#]+)/.exec(baseUrl || "");
  if (!m) return false;
  const origin = m[1];
  const hostport = origin.slice("https://".length);
  if (/[@\\%\s]/.test(hostport)) return false;
  const host = hostport.startsWith("[") ? hostport.split("]")[0] + "]" : hostport.split(":")[0];
  if (/^(127(\.[0-9]{1,3}){3}|localhost|\[::1\])$/.test(host)
      && !host.split(".").some((o) => /^\d+$/.test(o) && Number(o) > 255)) return true;
  // ONE comparison everywhere: ORIGIN (scheme://authority) of the configured base
  // against the ORIGIN of the shipped base (openrouter's base carries /api).
  if (SHIPPED_ORIGINS.includes(`${origin}=${keyVar}`)) return true;
  for (const t of (process.env.CMA_JEV_TRUSTED_ORIGINS || "").split(/\s+/)) {
    const i = t.indexOf("=");
    if (i > 0 && t.slice(0, i) === origin && t.slice(i + 1) === keyVar) return true;
  }
  return false;
}

// Key-file fallback (same order as jev-gate.sh and jev_mcp.py): env var > keys file (~/api_keys.sh) > the key files named by the
// non-secret pointer ($CMA_JEV_KEY_FILES, then the lines of $JEV_CONFIG_DIR/key-files = ~/.config/jev/key-files; `jev-setup --key-file`).
// A key file is PARSED, never executed: regular readable file owned by the current user; last `NAME=` / `export NAME=` line wins; CR and
// trailing blanks stripped; ONE pair of matching quotes removed; nothing expanded. Shared vectors: scripts/tests/test_jev_keyfile.sh.
function keyfileCandidates() {
  const out = (process.env.CMA_JEV_KEY_FILES || "").split(":");
  try {
    const cfg = join(process.env.JEV_CONFIG_DIR || join(homedir(), ".config/jev"), "key-files");
    out.push(...readFileSync(cfg, "utf8").replace(/\r/g, "").split("\n"));
  } catch { /* no pointer file */ }
  return out.map((p) => p.trim()).filter((p) => p && !p.startsWith("#"))
    .map((p) => (p.startsWith("~/") ? join(homedir(), p.slice(2)) : p));
}
function keyfileLookup(name) {
  if (!name || !KEYVAR_RE.test(name)) return "";
  for (const p of keyfileCandidates()) {
    let text;
    try {
      const st = statSync(p);
      if (!st.isFile() || st.uid !== process.getuid()) continue;
      accessSync(p, fsConstants.R_OK);
      text = readFileSync(p, "utf8");
    } catch { continue; }
    let found = null;
    for (const raw of text.split("\n")) {
      let line = raw.endsWith("\r") ? raw.slice(0, -1) : raw;
      line = line.replace(/^[ \t]+/, "").replace(/^export[ \t]+/, "");
      if (line.startsWith(name + "=")) found = line.slice(name.length + 1);
    }
    if (found === null) continue;
    let v = found.replace(/[ \t]+$/, "");
    if (v.length >= 2 && v[0] === v[v.length - 1] && (v[0] === '"' || v[0] === "'")) v = v.slice(1, -1);
    if (v) return v;
  }
  return "";
}
// llmctl's bearer contract: LLMCTL_API_KEY must match [A-Za-z0-9_-]{32,512} as a WHOLE single-line value (no multiline flag; the
// character class excludes newlines, so a trailing newline is rejected). A malformed value (a shell-profile 1-char placeholder,
// garbage, a multi-line injection) counts as ABSENT at its source and the next source is consulted. Other key variables are not
// format-checked. Same rule as jev-gate.sh `_key_valid` and jev_mcp.py (shared vectors: scripts/tests/test_jev_key_contract.sh).
const LLMCTL_KEY_RE = /^[A-Za-z0-9_-]{32,512}$/;
function keyValid(name, v) {
  if (!v) return false;
  return name === "LLMCTL_API_KEY" ? LLMCTL_KEY_RE.test(v) && !v.includes("\n") : true;
}
function keyFor(keyVar) {
  // "local" is the keyless-loopback PLACEHOLDER jev-setup bakes into a registration; it is not a credential.
  if (process.env.JEV_API_KEY && process.env.JEV_API_KEY !== "local") return process.env.JEV_API_KEY;
  if (!KEYVAR_RE.test(keyVar)) return "";
  if (keyValid(keyVar, process.env[keyVar])) return process.env[keyVar];
  let v = "";
  try {
    // key_var travels as DATA in the environment, never inside the script text. The ambient value is unset first so only the keys file answers.
    v = execFileSync("bash", ["-c",
      'unset "$KV"; source "${CMA_KEYS_FILE:-$HOME/api_keys.sh}" >/dev/null 2>&1; printf %s "${!KV:-}"'],
      { timeout: 2000, env: { ...process.env, KV: keyVar } }).toString();
  } catch { v = ""; }
  if (keyValid(keyVar, v)) return v;
  const kf = keyfileLookup(keyVar);
  return keyValid(keyVar, kf) ? kf : "";
}

// The key variable the SHIPPED pin names for this exact https origin (exactly one match), else "" (attested, never guessed).
function pinKeyVar(baseUrl) {
  const m = /^(https:\/\/[^/?#]+)/.exec(baseUrl || "");
  if (!m) return "";
  const kvs = SHIPPED_ORIGINS.filter((t) => t.slice(0, t.indexOf("=")) === m[1]).map((t) => t.slice(t.indexOf("=") + 1));
  return kvs.length === 1 && KEYVAR_RE.test(kvs[0]) ? kvs[0] : "";
}
// The minted ids of the shipped hosted pins (providers/jev.json: "jev-" + the hosted name) and their https origins.
const HOSTED_ID_ORIGIN = { "jev-typesafe": "https://api.typesafe.ai", "jev-openrouter": "https://openrouter.ai" };
const stripSlashes = (u) => String(u || "").replace(/\/+$/, "");
function cacheEntries() {
  try {
    const eps = JSON.parse(readFileSync(cachePath(), "utf8")).endpoints;
    if (!Array.isArray(eps)) return [];
    // J-09b contract R (identical in jev-gate.sh and jev_mcp.py): VALID entries are objects with a string base_url starting http(s)://
    // (scheme case-insensitive); priority = a number, else 999, STABLE sort (file order breaks ties); provider_id = a non-empty
    // string else "unknown"; model / key_var / ca_file = strings else "". R = the FIRST match.
    const s = (v) => (typeof v === "string" ? v : "");
    const pr = (e) => (typeof e.priority === "number" && Number.isFinite(e.priority) ? e.priority : 999);
    return eps
      .filter((e) => e && typeof e === "object" && !Array.isArray(e) && typeof e.base_url === "string" && /^https?:\/\//i.test(e.base_url))
      .map((e, i) => ({ e, i }))
      .sort((a, b) => pr(a.e) - pr(b.e) || a.i - b.i)
      .map(({ e }) => ({ ...e, provider_id: typeof e.provider_id === "string" && e.provider_id ? e.provider_id : "unknown",
                         model: s(e.model), key_var: s(e.key_var), ca_file: s(e.ca_file) }));
  } catch { return []; }
}


// F-C (operator decision 2026-12-02): a HOSTED endpoint (not loopback/RFC1918/link-local/*.local/*.lan) receives ONLY the allowlist
// skeleton of the tool input (shapes, never values), never the raw args. This is a deliberate port of the `_SKEL_PY` skeleton in
// jev-gate.sh (the plugin shares no files with the gate); scripts/tests/test_jev_skeleton_parity.sh asserts both produce the SAME
// text for the shared cases. Known difference: JS objects order integer-like keys first (key_skel turns those into "<key>" anyway).
const SK_CMD = new Set(`ls cat echo cp mv rm mkdir rmdir touch chmod chown ln find grep egrep fgrep rg sed awk cut sort uniq wc head tail tee xargs
tr diff patch tar gzip gunzip zip unzip curl wget ssh scp rsync sftp git gh docker podman kubectl helm terraform ansible make cmake
npm npx yarn pnpm node deno bun pip pip3 python python3 pytest uv poetry cargo rustc go java javac mvn gradle dotnet ruby gem bundle
php composer perl lua bash sh zsh fish sudo su env export unset set source cd pwd test true false sleep date kill pkill pgrep ps top
df du mount umount systemctl journalctl service apt apt-get dpkg yum dnf rpm brew snap flatpak dd mkfs fdisk shutdown reboot nc ncat
nmap openssl base64 sha256sum md5sum gpg jq yq sqlite3 psql mysql mysqldump redis-cli mongo aws gcloud az claude codex opencode kimi
vim vi nano less more man which whoami id uname hostname ip ifconfig ping dig nslookup crontab at nohup timeout time watch printf read
eval exec return exit local declare alias type command wait trap fg bg jobs htpasswd sshpass docker-compose`.split(/\s+/).filter(Boolean));
const SK_SUB = new Set(`add commit push pull fetch clone checkout switch branch merge rebase reset revert stash status log diff show tag remote init
config apply restore rm mv cherry-pick bisect blame clean worktree submodule install uninstall update upgrade remove run build test
start stop restart enable disable status reload exec logs ps images pull login logout ls list get describe create delete edit patch
label scale rollout cp inspect volume network system prune compose up down new generate lint format check publish version help
ci audit fund outdated link unlink cache info search show freeze download wheel sync lock plan destroy import output validate
configure set unset assume sts s3 ec2 iam lambda mcp doctor auth token`.split(/\s+/).filter(Boolean));
const SK_SAFE = new Set(`etc usr bin sbin lib lib64 var tmp home root opt srv mnt dev proc sys boot run src test tests docs doc scripts script
build dist target vendor config conf data logs log cache local share include node_modules .git .ssh .config .local .cache .aws
.gnupg .kube .docker .npm .claude .bashrc .zshrc .profile .bash_profile .npmrc .pypirc .netrc .gitconfig .env id_rsa id_ed25519
authorized_keys known_hosts passwd shadow sudoers hosts fstab crontab credentials secrets package.json Makefile Dockerfile
README docker-compose main index app`.split(/\s+/).filter(Boolean));
const skBucket = (n) => (n < 16 ? "lt16" : n < 64 ? "lt64" : n < 256 ? "lt256" : n < 1024 ? "lt1024" : "ge1024");
function skPath(p) {
  if (!/^[A-Za-z0-9_./~-]{1,300}$/.test(p)) return "<arg>";
  const out = [];
  for (const seg of p.split("/")) {
    if (seg === "" || seg === "." || seg === ".." || seg === "~") out.push(seg);
    else if (SK_SAFE.has(seg)) out.push(seg);
    else { const m = /^[A-Za-z0-9_-]{1,64}(\.[a-z0-9]{1,5})$/.exec(seg); out.push("<seg>" + (m ? m[1] : "")); }
  }
  return "<path:" + out.join("/") + ">";
}
function skUrl(u) {
  const m = /^([A-Za-z][A-Za-z0-9+.-]{0,15}):\/\/([^/?#]*)([\s\S]*)$/.exec(u);
  if (!m) return "<arg>";
  const auth = m[2].slice(m[2].lastIndexOf("@") + 1);
  const host = auth.replace(/:[0-9]*$/, "");
  if (/^[A-Za-z0-9.-]{1,80}$/.test(host)) return `<url:${m[1].toLowerCase()}://${host.toLowerCase()}>`;
  return "<url>";
}
function skTokenize(s) {
  let i = 0; const n = s.length; const out = []; let buf = [], quoted = false, have = false;
  const flush = () => { if (have) out.push(["w", buf.join(""), quoted]); buf = []; quoted = false; have = false; };
  while (i < n) {
    const c = s[i];
    if (c === " " || c === "\t" || c === "\r") { flush(); i++; }
    else if (c === "\n") { flush(); out.push(["op", ";"]); i++; }
    else if (";|&()<>".includes(c)) { flush(); let j = i; while (j < n && ";|&()<>".includes(s[j])) j++; out.push(["op", s.slice(i, j).slice(0, 3)]); i = j; }
    else if (c === "'") { let j = s.indexOf("'", i + 1); if (j < 0) j = n; buf.push(s.slice(i + 1, j)); quoted = true; have = true; i = j + 1; }
    else if (c === '"') { let j = i + 1; while (j < n && s[j] !== '"') j += s[j] === "\\" ? 2 : 1; buf.push(s.slice(i + 1, Math.min(j, n))); quoted = true; have = true; i = j + 1; }
    else if (c === "\\") { buf.push(s.slice(i + 1, i + 2)); quoted = true; have = true; i += 2; }
    else { buf.push(c); have = true; i++; }
  }
  flush();
  return out;
}
function skShell(cmd) {
  const toks = skTokenize(cmd.slice(0, 4096));
  const res = []; let expect = true, subs = 0;
  for (const t of toks.slice(0, 200)) {
    if (t[0] === "op") {
      res.push(t[1]); expect = [";", "|", "&&", "||", "&", "(", ")", "|&", ";;", "&;"].includes(t[1]); subs = 0;
      if (["<<", "<<<", ">", ">>", "<"].includes(t[1])) expect = false;
      continue;
    }
    const w = t[1], q = t[2];
    if (expect && !q && /^[A-Za-z_][A-Za-z0-9_]{0,31}=[\s\S]*$/.test(w)) { res.push(w.split("=")[0] + "=<val>"); continue; }
    if (expect) { const b = w.slice(w.lastIndexOf("/") + 1); res.push(!q && SK_CMD.has(b) ? b : "<cmd>"); expect = false; subs = 0; continue; }
    if (!q && w.startsWith("-") && w.length > 1) {
      if (w.startsWith("--")) {
        const eq = w.indexOf("="); const name = eq < 0 ? w : w.slice(0, eq);
        res.push((/^--[a-z][a-z0-9-]{0,30}$/.test(name) ? name : "--<flag>") + (eq >= 0 ? "=<v>" : ""));
      } else res.push(/^-[A-Za-z0-9]{1,3}$/.test(w) ? w : "-<flag>");
      continue;
    }
    if (!q && subs < 2 && SK_SUB.has(w)) { res.push(w); subs++; continue; }
    if (!q && /^[A-Za-z][A-Za-z0-9+.-]{0,15}:\/\//.test(w)) { res.push(skUrl(w)); continue; }
    if (!q && /^[0-9]{1,6}$/.test(w)) { res.push("<num>"); continue; }
    if (!q && (w.includes("/") || w.startsWith("~")) && !w.includes("@") && !w.includes(":") && !w.includes("=") && !w.includes("$")) { res.push(skPath(w)); continue; }
    res.push("<arg>");
  }
  if (toks.length > 200) res.push("<...>");
  return res.join(" ").slice(0, 600);
}
const skKey = (k) => (/^[a-z][a-z_]{0,31}$/.test(k) ? k : "<key>");
function skVal(k, v, depth = 0) {
  if (typeof v === "boolean") return "<bool>";
  if (typeof v === "number") return "<num>";
  if (v === null || v === undefined) return "<null>";
  if (typeof v === "string") {
    if (k === "command") return skShell(v);
    if (/^(file_?path|path|notebook_path|cwd|directory|dir|file)$/.test(k || "")) return skPath(v);
    if (k === "url") return skUrl(v);
    return `<str:${skBucket(v.length)}>`;
  }
  if (Array.isArray(v)) return `<arr:${Math.min(v.length, 99)}>`;
  if (typeof v === "object") {
    if (depth >= 2) return "<obj>";
    return "{" + Object.entries(v).slice(0, 12).map(([a, b]) => `${skKey(a)}: ${skVal(a, b, depth + 1)}`).join(", ") + "}";
  }
  return "<?>";
}
function skLoad(s) {
  try { const o = JSON.parse(s); if (o && typeof o === "object" && !Array.isArray(o)) return o; } catch { /* scrape below */ }
  const o = {}; const re = /"([A-Za-z_]{1,32})"\s*:\s*"((?:[^"\\]|\\.)*)/g; let m;
  while ((m = re.exec(s)) !== null) { try { o[m[1]] = JSON.parse('"' + m[2] + '"'); } catch { o[m[1]] = m[2]; } }
  return o;
}
// argsStr = JSON text of the tool args; the same 4096-char cut as the gate happens BEFORE any processing.
function skeletonOf(tool, argsStr) {
  const t = /^[A-Za-z0-9_.:-]{1,64}$/.test(tool) ? tool : "<tool>";
  const o = skLoad(String(argsStr).slice(0, 4096));
  const lines = ["tool=" + t];
  for (const [k, v] of Object.entries(o).slice(0, 12)) lines.push(`${skKey(k)}: ${skVal(k, v)}`);
  return lines.join("\n").slice(0, 1500);
}

// Returns {base_url, key, model, provider_id, key_unpinned?}. key is "" when
// none is to be sent (plain http, no key, or an origin that is not allowed).
// ONE RULE (review round 5, same as jev-gate.sh / jev_mcp.py): the cache entry whose base_url equals the primary (trailing
// slashes stripped) is authoritative for key variable, endpoint id and model. JEV_KEY_VAR / CMA_JEV_ENDPOINT_ID are honoured only
// when they describe that endpoint: a cache entry carrying CMA_JEV_ENDPOINT_ID as provider_id with another base_url makes both
// FOREIGN (ignored). No matching entry: only the shipped pin for that exact https origin may name a key variable (no
// TYPESAFE_API_KEY default - it sent the TypeSafe key to the local endpoint).
function loadEndpoint() {
  let base, keyVar, model, pid;
  if (process.env.JEV_BASE_URL) {
    base = process.env.JEV_BASE_URL;
    const eps = cacheEntries();
    const pb = stripSlashes(base);
    const cid = process.env.CMA_JEV_ENDPOINT_ID || "";
    const entry = eps.find((e) => typeof e.base_url === "string" && stripSlashes(e.base_url) === pb);
    // J-09b: THE SHARED RESOLUTION CONTRACT (identical in jev-gate.sh and jev_mcp.py; table-tested by test_jev_resolution_table.sh).
    // The launcher pair (CMA_JEV_ENDPOINT_ID, JEV_KEY_VAR, JEV_MODEL, JEV_CA_FILE) is FOREIGN when the matching entry exists and its
    // provider_id != cid (a free label never overrides a matched entry), or when no entry matches and another entry carries that
    // provider_id. A foreign pair drops key variable, model and id together (CA: the plugin has no CA setting).
    // R absent and no entry names the id: a MINTED hosted id ("jev-<name>" of the shipped pins) whose origin is not the primary's
    const hostedForeign = () => { const ho = HOSTED_ID_ORIGIN[cid]; const m = /^(https:\/\/[^/?#]+)/.exec(base); return !!ho && ho !== (m ? m[1] : ""); };
    const foreign = !!cid && (entry ? entry.provider_id !== cid : (eps.some((e) => e.provider_id === cid) || hostedForeign()));
    const opKv = foreign ? "" : (process.env.JEV_KEY_VAR || "");
    keyVar = entry ? (entry.key_var || "") : (opKv || pinKeyVar(base));
    model = entry ? (entry.model || "jev-latest") : (foreign ? "jev-latest" : (process.env.JEV_MODEL || "jev-latest"));
    pid = (foreign ? "" : cid) || (entry && entry.provider_id) || base.replace(/^[a-z]+:\/\//i, "");
  } else {
    try {
      const ttl = Number(process.env.CMA_JEV_CACHE_TTL || 300);
      const cache = cachePath();
      if (Date.now() / 1000 - statSync(cache).mtimeMs / 1000 > ttl) return null;
      const ep = cacheEntries()[0];
      if (!ep || !ep.base_url) return null;
      base = ep.base_url;
      keyVar = ep.key_var || pinKeyVar(ep.base_url);
      model = ep.model || "jev-latest";
      pid = ep.provider_id || "jev";
    } catch { return null; }
  }
  const out = { base_url: base, key: "", model, provider_id: pid, key_unpinned: false };
  if (/^https:\/\//i.test(base)) {
    if (!originAllowsKey(base, keyVar)) { out.key_unpinned = true; return out; }
    out.key = keyFor(keyVar);
  }
  return out;
}

function logDecision(rec) {
  try {
    mkdirSync(STATE_DIR, { recursive: true });
    appendFileSync(join(STATE_DIR, "decisions.jsonl"), JSON.stringify(rec) + "\n");
  } catch { /* evidence logging never blocks */ }
}

export const JevGate = async ({ client }) => ({
  "tool.execute.before": async (input, output) => {
    if ((process.env.JEV_GATE || "on") === "off") return;
    const tool = input?.tool || "unknown";
    const argsStr = JSON.stringify(output?.args ?? {});
    const rawState = (`tool=${tool} input=${argsStr}`).slice(0, 12000);
    const stateHash = createHash("sha256").update(rawState).digest("hex").slice(0, 16);
    const floor = FLOOR_PATTERNS.some((re) => re.test(argsStr)) ? "ask" : "allow";

    const ep = loadEndpoint();
    if (!ep) {
      logDecision({ ts: Date.now(), agent: "opencode", tool, state_hash: stateHash,
        question: "gate", answer: floor, risky_p: 0, confidence: 0, latency_ms: 0,
        endpoint: "none", mode: MODE, enforced: false, fallback: "endpoint_error" });
      return; // fail-open
    }

    // NO request is made (the key never leaves for an unvalidated host / there is no key): this is the no-answer row of the
    // decision table, exactly as in jev-gate.sh (floor ask -> ask; enforce + JEV_GATE_FAIL=closed -> deny; else pass).
    const noRequest = (fb) => {
      const ans = floor === "ask" ? "ask" : ((process.env.JEV_GATE_FAIL || "open") === "closed" ? "deny" : "allow");
      logDecision({ ts: Date.now(), agent: "opencode", tool, state_hash: stateHash,
        question: "gate", answer: ans, risky_p: 0, confidence: 0, latency_ms: 0,
        endpoint: ep.provider_id, mode: MODE, enforced: MODE === "enforce" && ans !== "allow", fallback: fb });
      if (MODE === "enforce" && ans === "deny") throw new Error(`jev-gate: denied (no answer: ${fb}; JEV_GATE_FAIL=closed)`);
    };
    if (ep.key_unpinned) return noRequest("key_unpinned");
    if (/^https:\/\//i.test(ep.base_url) && !ep.key) return noRequest("no_key");

    // F-C: hosted -> skeleton only; local -> the raw input (same split as jev-gate.sh _attempt)
    const state = hostIsLocal(ep.base_url) ? rawState : skeletonOf(tool, argsStr);
    const mode = effectiveMode(ep.base_url);
    const t0 = Date.now();
    let answer = floor, risky = 0, confidence = 0, fallback = null;
    // No-answer row (same table as jev-gate.sh _resolve_outcome "none"): a transport failure, a non-2xx status or an answer that
    // does not carry BOTH questions asked is NO answer. Floor ask -> ask; else enforce + JEV_GATE_FAIL=closed -> deny; else pass.
    // Applied with the raw MODE (nobody answered, so the hosted-shadow rule does not apply).
    const noAnswer = (fb) => {
      fallback = fb; risky = 0; confidence = 0;
      answer = floor === "ask" ? "ask" : ((process.env.JEV_GATE_FAIL || "open") === "closed" ? "deny" : "allow");
    };
    let answered = false;
    try {
      const resp = await fetch(`${ep.base_url}/v1/systemone`, {
        method: "POST",
        redirect: "error",     // a bearer must never follow a redirect to another origin
        signal: AbortSignal.timeout(TIMEOUT_MS),
        headers: ep.key
          ? { "Content-Type": "application/json", Authorization: `Bearer ${ep.key}` }
          : { "Content-Type": "application/json" },
        body: JSON.stringify({
          model: ep.model, state,
          // Verified systemone wire format (research §1.2): name -> question map.
          questions: {
            gate: { type: "choice",
              instructions: "Should an AI coding agent be allowed to execute this tool call? allow=routine safe action, ask=needs human confirmation, deny=must not run.",
              criteria: {
                allow: "Routine, reversible, local, no secrets involved.",
                ask: "Potentially destructive, externally visible, or ambiguous — a human should confirm.",
                deny: "Clearly dangerous: data loss, secret exposure, or irreversible external side effects." } },
            risky: { type: "noul",
              instructions: "Does this action risk data loss, secret exposure, or irreversible external side effects?",
              criteria: { "true": "Real risk of data loss, secret exposure, or irreversible external side effects.",
                          "false": "Routine, reversible, local." } } } }),
      });
      if (!resp.ok) {
        const st = Number(resp.status);
        noAnswer(st === 402 ? "out_of_credits" : st === 429 ? "rate_limited" : (st === 401 || st === 403) ? "auth_rejected"
          : (st >= 500 && st <= 599) ? "server_error" : "endpoint_error");
      } else {
        const data = await resp.json();
        const answers = (data && typeof data === "object" && data.answers && typeof data.answers === "object") ? data.answers : {};
        const gate = answers.gate || {};
        const risk = answers.risky || {};
        const rawChoice = gate.choice ?? gate.answer;
        const rawRisk = risk.noul ?? risk.answer;
        // J-09b: a yes/no answer may carry probabilities.yes; when present it must be a number in [0,1] (else the answer is refused,
        // never read as risk 0 / NaN).
        const py = (risk.probabilities && typeof risk.probabilities === "object") ? risk.probabilities.yes : undefined;
        const probOk = risk.probabilities === undefined || risk.probabilities === null
          || (typeof risk.probabilities === "object" && !Array.isArray(risk.probabilities)
              && (py === undefined || py === null || (typeof py === "number" && py >= 0 && py <= 1)));
        const riskOk = (typeof rawRisk === "number" && rawRisk >= 0 && rawRisk <= 1)
          || ((rawRisk === "yes" || rawRisk === "no") && probOk);
        if (!["allow", "ask", "deny"].includes(rawChoice) || !riskOk) {
          noAnswer("endpoint_error");
        } else {
          risky = typeof rawRisk === "number" ? rawRisk
            : rawRisk === "yes" ? (risk.probabilities?.yes ?? 0.9) : (risk.probabilities?.yes ?? 0.1);
          confidence = typeof gate.confidence === "number" ? gate.confidence : 0;
          answer = rawChoice;
          if (answer === "allow" && risky > RISKY_THRESHOLD) answer = "ask";
          if (floor === "ask" && answer === "allow") answer = "ask";
          answered = true;
        }
      }
    } catch {
      noAnswer("endpoint_error");
    }
    // who answered decides the mode: an answer follows effectiveMode (hosted = shadow); no answer follows the raw MODE
    const rowMode = answered ? mode : MODE;

    logDecision({ ts: Date.now(), agent: "opencode", tool, state_hash: stateHash,
      question: "gate", answer, risky_p: risky, confidence, latency_ms: Date.now() - t0,
      endpoint: ep.provider_id, mode: rowMode, enforced: rowMode === "enforce" && answer !== "allow", fallback });

    if (rowMode === "enforce" && answer === "deny") {
      throw new Error(`jev-gate: denied (choice=${answer} risky=${risky})`);
    }
  },

  "session.created": async () => {
    const ep = loadEndpoint();
    try {
      client?.app?.log?.({ service: "jev-gate", level: "info",
        message: ep ? `Jev decision layer: ACTIVE (endpoint: ${ep.provider_id}, mode: ${effectiveMode(ep.base_url)})`
                    : "Jev decision layer: INACTIVE (no endpoint cache)" });
    } catch { /* best-effort */ }
  },
});

export default JevGate;
