// jev_plugin_origin_test.mjs - drives scripts/opencode-jev-plugin.js with a mocked
// fetch and reports what would have left the machine. One scenario per process
// (the plugin reads its environment at call time, the test sets it per process).
// Output: one JSON line {calls:[{url,auth,auth_is_dummy,redirect}], exploit:bool, log:<decision>}.
// "auth" is null or the literal "present" - an Authorization VALUE is never printed;
// auth_is_dummy says whether it carried JEV_TEST_DUMMY (the test's dummy key).
import { existsSync, readFileSync } from "node:fs";

// Safety: the plugin reads $HOME/api_keys.sh when it resolves a key. Refuse to run
// unless the caller declares a scratch HOME (JEV_TEST_SCRATCH_HOME must equal HOME),
// so this harness can never read the operator's real key file.
if (!process.env.JEV_TEST_SCRATCH_HOME || process.env.JEV_TEST_SCRATCH_HOME !== process.env.HOME) {
  process.stderr.write("jev_plugin_origin_test: refusing to run: set HOME to a scratch dir and JEV_TEST_SCRATCH_HOME to the same path\n");
  process.exit(2);
}
import { JevGate } from "../opencode-jev-plugin.js";

const calls = [];
globalThis.fetch = async (url, init) => {
  const h = (init && init.headers) || {};
  const a = h.Authorization || h.authorization || null;
  const dummy = process.env.JEV_TEST_DUMMY || "";
  // JEV_TEST_KEYMAP ({"label":"dummy value"}) lets a table test learn WHICH dummy key was sent without printing a value.
  let label = null;
  try { for (const [k, v] of Object.entries(JSON.parse(process.env.JEV_TEST_KEYMAP || "{}"))) if (a && v && String(a).includes(v)) { label = k; break; } } catch { /* none */ }
  let model = null, state_len = null, keys = null;
  try { const b = JSON.parse(init.body); model = b.model; state_len = String(b.state).length; keys = Object.keys(b); } catch { /* none */ }
  calls.push({ url: String(url), auth: a ? "present" : null,
    auth_is_dummy: !!(a && dummy && String(a).includes(dummy)),
    auth_label: label, model, state_len, body_keys: keys, state: process.env.JEV_TEST_CAPTURE_STATE ? (JSON.parse(init.body).state) : undefined,
    redirect: (init && init.redirect) || null });
  // JEV_TEST_STATUS (default 200) and JEV_TEST_BODY (raw JSON text) let a test drive non-2xx and malformed answers.
  const status = Number(process.env.JEV_TEST_STATUS || 200);
  const body = process.env.JEV_TEST_BODY !== undefined ? JSON.parse(process.env.JEV_TEST_BODY)
    : { answers: { gate: { choice: process.env.JEV_TEST_CHOICE || "allow" }, risky: { noul: 0 } } };
  return { ok: status >= 200 && status <= 299, status, json: async () => body };
};

const hooks = await JevGate({ client: null });
let blocked = false;
// JEV_TEST_ARGS (JSON object) / JEV_TEST_TOOL override the default tool call; JEV_TEST_CAPTURE_STATE=1 records the state text sent.
const testArgs = process.env.JEV_TEST_ARGS !== undefined ? JSON.parse(process.env.JEV_TEST_ARGS) : { command: "ls" };
try { await hooks["tool.execute.before"]({ tool: process.env.JEV_TEST_TOOL || "bash" }, { args: testArgs }); }
catch { blocked = true; }   // the plugin blocks by throwing (enforce + deny)

const exploitFile = process.env.JEV_TEST_EXPLOIT_FILE || "";
let log = null;
try {
  const lines = readFileSync(`${process.env.JEV_STATE_DIR}/decisions.jsonl`, "utf8").trim().split("\n");
  log = JSON.parse(lines[lines.length - 1]);
} catch { /* no log */ }
process.stdout.write(JSON.stringify({
  calls, blocked, exploit: exploitFile ? existsSync(exploitFile) : false, log,
}) + "\n");
