import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { gzipSync } from "node:zlib";

const root = resolve(import.meta.dir, "..");
const binPath = resolve(root, "zig-out/bin/lebop");
const wasmPath = resolve(root, "zig-out/wasm/lebop.wasm");
const wasmOptPath = resolve(root, "zig-out/wasm/lebop.opt.wasm");

function assert(cond, msg) {
  if (!cond) throw new Error(`E2E assertion failed: ${msg}`);
}

function loadDotEnvLocal() {
  const p = resolve(root, ".env.local");
  if (!existsSync(p)) return {};
  const env = {};
  for (const rawLine of readFileSync(p, "utf8").split("\n")) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;
    const eq = line.indexOf("=");
    if (eq === -1) continue;
    const k = line.slice(0, eq).trim();
    const v = line.slice(eq + 1).trim();
    if (k && v) env[k] = v;
  }
  return env;
}

function runCli(args, extraEnv = {}) {
  const t0 = performance.now();
  const r = spawnSync(binPath, args, {
    encoding: "utf8",
    timeout: 30_000,
    env: { ...process.env, ...extraEnv },
  });
  return {
    status: r.status,
    stdout: r.stdout ?? "",
    stderr: r.stderr ?? "",
    ms: Number((performance.now() - t0).toFixed(2)),
  };
}

async function runMcpSession(requests, extraEnv = {}, profile = "core") {
  return new Promise((resolvePromise, reject) => {
    const child = spawn(binPath, ["mcp", "--profile", profile], {
      stdio: ["pipe", "pipe", "pipe"],
      env: { ...process.env, ...extraEnv },
    });
    let out = "";
    let err = "";
    const responses = [];
    const expectedCount = requests.filter((r) => r.id !== undefined).length;
    const timer = setTimeout(() => {
      child.kill("SIGTERM");
      reject(
        new Error(
          `MCP timed out waiting for ${expectedCount} responses (got ${responses.length}); stderr=${err}`,
        ),
      );
    }, 30_000);

    child.stderr.on("data", (c) => {
      err += c.toString();
    });
    child.stdout.on("data", (c) => {
      out += c.toString();
      while (true) {
        const nl = out.indexOf("\n");
        if (nl === -1) break;
        const line = out.slice(0, nl).trim();
        out = out.slice(nl + 1);
        if (line) responses.push(JSON.parse(line));
      }
      if (responses.length >= expectedCount) {
        child.stdin.end();
      }
    });
    child.on("exit", (code) => {
      clearTimeout(timer);
      if (code !== 0) {
        reject(new Error(`MCP exited with code ${code}; stderr=${err}`));
        return;
      }
      resolvePromise({ responses, stderr: err });
    });

    for (const req of requests) {
      child.stdin.write(`${JSON.stringify(req)}\n`);
    }
  });
}

// --- 1. Offline CLI checks ---
const ver = runCli(["--version"]);
assert(
  ver.status === 0 && ver.stdout.trim() === "0.2.0-dev",
  `unexpected --version: ${ver.stdout}`,
);

const help = runCli(["help"]);
assert(
  help.status === 0 && help.stdout.includes("schema_version: 2") && help.stdout.includes("cmds["),
  `help not TOON: ${help.stdout}`,
);

const lint = runCli([
  "lint",
  "--text",
  "| a | b |\n|---|---|\n| 1. x | - y |\nPara\n---",
  "--fix",
  "--format",
  "json",
]);
assert(lint.status === 0, `lint failed: ${lint.stdout}`);
const lintObj = JSON.parse(lint.stdout);
assert(
  lintObj.schema_version === 2 && lintObj.fixed === true && lintObj.remaining_warning_count === 0,
  `lint unexpected: ${lint.stdout}`,
);

const badUsage = runCli(["nonexistent-cmd"]);
assert(badUsage.status === 2, `usage error should exit 2, got ${badUsage.status}`);

// Offline Phase 2 checks: plan validate, config set-team (comment-preserving), auth status (no secret leak)
const tmpDir = `/tmp/lebop-zig-e2e-${Date.now()}`;
const tmpHome = `${tmpDir}/home`;
const tmpPlan = `${tmpDir}/plan`;
mkdirSync(tmpHome, { recursive: true });
mkdirSync(tmpPlan, { recursive: true });
writeFileSync(
  `${tmpHome}/config.yaml`,
  "# User comment must survive\nworkspace_team_defaults:\n  lebop-playground: OLD\n",
);
const cfgSet = runCli(["config", "set-team", "lebop-playground", "LEB", "--format", "json"], {
  LEBOP_HOME: tmpHome,
});
assert(cfgSet.status === 0, `config set-team failed: ${cfgSet.stdout}`);
const patchedYaml = readFileSync(`${tmpHome}/config.yaml`, "utf8");
assert(
  patchedYaml.includes("# User comment must survive") &&
    patchedYaml.includes("lebop-playground: LEB"),
  `yaml patch broken: ${patchedYaml}`,
);

const authSt = runCli(["auth", "status", "--format", "json"], {
  LEBOP_HOME: tmpHome,
  LINEAR_API_KEY: "lin_api_dummy_never_echo",
});
assert(
  authSt.status === 0 && !authSt.stdout.includes("lin_api_dummy"),
  `auth status leaked or failed: ${authSt.stdout}`,
);

writeFileSync(`${tmpPlan}/_project.md`, "---\nname: E2E Plan\nteam: LEB\n---\n\nOverview.\n");
writeFileSync(`${tmpPlan}/epic.md`, "---\ntitle: Epic\n---\n\nTop-level.\n");
writeFileSync(`${tmpPlan}/child.md`, "---\ntitle: Child\nparent: epic\n---\n\nSubtask.\n");
const planVal = runCli(["plan", "validate", tmpPlan, "--format", "json"]);
assert(planVal.status === 0, `plan validate failed: ${planVal.stdout}`);
const planObj = JSON.parse(planVal.stdout);
assert(
  planObj.valid === true && planObj.topo_order[0] === "epic" && planObj.topo_order[1] === "child",
  `plan validate wrong: ${planVal.stdout}`,
);

// Offline Core-17 MCP profile check
const mcpCoreList = await runMcpSession(
  [
    {
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "e2e", version: "1" },
      },
    },
    { jsonrpc: "2.0", id: 2, method: "tools/list" },
  ],
  {},
  "core",
);
assert(
  mcpCoreList.responses[1].result.tools.length === 17,
  `core profile must expose exactly 17 tools, got ${mcpCoreList.responses[1].result.tools.length}`,
);

// Offline Full MCP profile check (Core-17 + Phase 3 extended ops = 39 tools)
const mcpFullList = await runMcpSession(
  [
    {
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "e2e", version: "1" },
      },
    },
    { jsonrpc: "2.0", id: 2, method: "tools/list" },
  ],
  {},
  "full",
);
assert(
  mcpFullList.responses[1].result.tools.length === 39,
  `full profile must expose 39 tools, got ${mcpFullList.responses[1].result.tools.length}`,
);

// --- 2. Offline MCP stdio checks (compact + core + error envelopes) ---
const mcpCompact = await runMcpSession(
  [
    {
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "e2e", version: "1" },
      },
    },
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { jsonrpc: "2.0", id: 2, method: "ping" },
    { jsonrpc: "2.0", id: 3, method: "tools/list" },
    {
      jsonrpc: "2.0",
      id: 4,
      method: "tools/call",
      params: {
        name: "lebop_call",
        arguments: { op: "lint_text", arguments: { content: "A\n---", fix: true } },
      },
    },
    {
      jsonrpc: "2.0",
      id: 5,
      method: "tools/call",
      params: { name: "no_such_tool", arguments: {} },
    },
    {
      jsonrpc: "2.0",
      id: 6,
      method: "tools/call",
      params: { name: "list_issues", arguments: { bogus_param: true } },
    },
  ],
  {},
  "compact",
);
assert(
  mcpCompact.responses[0].result.protocolVersion === "2024-11-05",
  "MCP init protocol mismatch",
);
assert(mcpCompact.responses[2].result.tools.length === 3, "compact profile should list 3 tools");
const lintToolBody = JSON.parse(mcpCompact.responses[3].result.content[0].text);
assert(
  lintToolBody.fixed === true && lintToolBody.remaining_warning_count === 0,
  "MCP lebop_call lint_text failed",
);
assert(mcpCompact.responses[4].result.isError === true, "unknown tool should set isError");
const badParamBody = JSON.parse(mcpCompact.responses[5].result.content[0].text);
assert(
  badParamBody.error.code === "invalid_arguments" &&
    badParamBody.error.issues[0].code === "unrecognized_keys",
  "unrecognized key envelope mismatch",
);

// --- 3. Artifact sizes & startup latency ---
const nativeBytes = statSync(binPath).size;
const wasmBytes = statSync(wasmPath).size;
const wasmOptBytes = existsSync(wasmOptPath) ? statSync(wasmOptPath).size : null;
const wasmOptGzipBytes = existsSync(wasmOptPath)
  ? gzipSync(readFileSync(wasmOptPath), { level: 9 }).length
  : null;

const startupSamples = [];
for (let i = 0; i < 10; i++) startupSamples.push(runCli(["--version"]).ms);
startupSamples.sort((a, b) => a - b);
const medianStartupMs = startupSamples[Math.floor(startupSamples.length / 2)];

const report = {
  ok: true,
  offline_cli_passed: true,
  offline_mcp_passed: true,
  sizes: {
    native_bytes: nativeBytes,
    native_kb: Number((nativeBytes / 1024).toFixed(1)),
    wasm_raw_bytes: wasmBytes,
    wasm_raw_kb: Number((wasmBytes / 1024).toFixed(1)),
    wasm_opt_bytes: wasmOptBytes,
    wasm_opt_kb: wasmOptBytes ? Number((wasmOptBytes / 1024).toFixed(1)) : null,
    wasm_opt_gzip_bytes: wasmOptGzipBytes,
    wasm_opt_gzip_kb: wasmOptGzipBytes ? Number((wasmOptGzipBytes / 1024).toFixed(1)) : null,
  },
  median_cold_startup_ms: medianStartupMs,
  live: { skipped: true },
};

// --- 4. Optional Live Linear Sandbox E2E (enabled via --live) ---
if (process.argv.includes("--live")) {
  const localEnv = loadDotEnvLocal();
  const tok1 = process.env.LEBOP_SANDBOX_TOKEN || localEnv.LEBOP_SANDBOX_TOKEN;
  const tok2 = process.env.LEBOP_2ND_SANDBOX_TOKEN || localEnv.LEBOP_2ND_SANDBOX_TOKEN;
  const team = process.env.LEBOP_LIVE_TEAM || localEnv.LEBOP_LIVE_TEAM || "LEB";
  assert(tok1, "LEBOP_SANDBOX_TOKEN required for --live");

  const cleanEnv = {
    LEBOP_HOME: "/tmp/lebop-zig-e2e-empty",
    LINEAR_API_KEY: tok1,
    LEBOP_SANDBOX_TOKEN: tok1,
  };

  // Live CLI: teams
  const teamsRes = runCli(["teams", "--format", "json"], cleanEnv);
  assert(teamsRes.status === 0, `live teams failed: ${teamsRes.stdout} ${teamsRes.stderr}`);
  const teamsObj = JSON.parse(teamsRes.stdout);
  assert(
    Array.isArray(teamsObj.teams) && teamsObj.teams.length > 0,
    "expected >=1 team in sandbox",
  );
  assert(teamsObj._meta?.linear_api?.request_count === 1, "expected _meta.linear_api telemetry");

  // Live CLI: list
  const listRes = runCli(["list", "--team", team, "--limit", "5", "--format", "json"], cleanEnv);
  assert(listRes.status === 0, `live list failed: ${listRes.stdout}`);
  const listObj = JSON.parse(listRes.stdout);
  assert(
    listObj.schema_version === 2 && Array.isArray(listObj.issues),
    "live list schema mismatch",
  );

  // Live CLI: list in default TOON format
  const listToon = runCli(["list", "--team", team, "--limit", "3"], cleanEnv);
  assert(
    listToon.status === 0 && listToon.stdout.includes("schema_version: 2"),
    `live TOON list failed: ${listToon.stdout}`,
  );

  // Live CLI: raw viewer query
  const rawRes = runCli(
    ["raw", "query { viewer { id email } organization { urlKey name } }", "--format", "json"],
    cleanEnv,
  );
  assert(rawRes.status === 0, `live raw failed: ${rawRes.stdout}`);
  const rawObj = JSON.parse(rawRes.stdout);
  const org1 = rawObj.data?.organization?.urlKey;

  // Live CLI: show single + batched (if >=1 issue exists)
  let showSingleMs = null;
  let showBatchMs = null;
  if (listObj.issues.length > 0) {
    const firstId = listObj.issues[0].identifier;
    const show1 = runCli(["show", firstId, "--max-bytes", "1024", "--format", "json"], cleanEnv);
    assert(show1.status === 0, `live show failed: ${show1.stdout}`);
    const show1Obj = JSON.parse(show1.stdout);
    assert(show1Obj.issue?.metadata?.identifier === firstId, "live show identifier mismatch");
    showSingleMs = show1.ms;

    if (listObj.issues.length >= 2) {
      const ids = listObj.issues.slice(0, 2).map((x) => x.identifier);
      const showBatch = runCli(
        ["show", ...ids, "--fields", "identifier,title,state,priority", "--format", "json"],
        cleanEnv,
      );
      assert(showBatch.status === 0, `live batch show failed: ${showBatch.stdout}`);
      const batchObj = JSON.parse(showBatch.stdout);
      assert(
        batchObj.count === 2 && batchObj.issues.length === 2,
        "live batch show count mismatch",
      );
      showBatchMs = showBatch.ms;
    }
  }

  // Live MCP stdio: persistent process executing 2 live Linear calls back-to-back (warm TLS pool!)
  const mcpLive = await runMcpSession(
    [
      {
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: {
          protocolVersion: "2024-11-05",
          capabilities: {},
          clientInfo: { name: "live-e2e", version: "1" },
        },
      },
      { jsonrpc: "2.0", method: "notifications/initialized" },
      {
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: { name: "list_teams", arguments: {} },
      },
      {
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: { name: "list_issues", arguments: { team, limit: 3 } },
      },
    ],
    cleanEnv,
    "full",
  );
  const mcpTeams = JSON.parse(mcpLive.responses[1].result.content[0].text);
  const mcpIssues = JSON.parse(mcpLive.responses[2].result.content[0].text);
  assert(
    !mcpLive.responses[1].result.isError && mcpTeams.teams.length > 0,
    "live MCP list_teams failed",
  );
  assert(
    !mcpLive.responses[2].result.isError && Array.isArray(mcpIssues.issues),
    "live MCP list_issues failed",
  );

  // Live Phase 2 full Core-17 lifecycle (create -> set/patch+lint-fix -> comment -> search -> history -> explore -> fetch -> pull -> status -> diff -> publish review/apply -> archive cleanup!)
  const liveCacheHome = `${tmpDir}/live-home`;
  mkdirSync(liveCacheHome, { recursive: true });
  const liveEnv = {
    LEBOP_HOME: liveCacheHome,
    LINEAR_API_KEY: tok1,
    LEBOP_SANDBOX_TOKEN: tok1,
    LEBOP_LIVE_WORKSPACE: org1 || "lebop-playground",
  };

  // Explore root + /issues + projects
  const expRoot = runCli(["workspace", "explore", "/", "--format", "json"], liveEnv);
  assert(
    expRoot.status === 0 && JSON.parse(expRoot.stdout).count === 6,
    `explore / failed: ${expRoot.stdout}`,
  );
  const expIssues = runCli(
    ["workspace", "explore", "/issues", "--team", team, "--limit", "3", "--format", "json"],
    liveEnv,
  );
  assert(
    expIssues.status === 0 && Array.isArray(JSON.parse(expIssues.stdout).items),
    `explore /issues failed: ${expIssues.stdout}`,
  );
  const projs = runCli(["projects", "--team", team, "--limit", "5", "--format", "json"], liveEnv);
  assert(
    projs.status === 0 && Array.isArray(JSON.parse(projs.stdout).projects),
    `projects failed: ${projs.stdout}`,
  );

  let scratchId = null;
  let phase2LifecycleOk = false;
  try {
    const marker = `zig-e2e-${Date.now()}`;
    const created = runCli(
      [
        "new",
        "--team",
        team,
        "--title",
        `[${marker}] Zig Phase 2 E2E`,
        "--description",
        "Line 1\nOLD_TOKEN\n---",
        "--lint-fix",
        "--priority",
        "3",
        "--format",
        "json",
      ],
      liveEnv,
    );
    assert(created.status === 0, `new failed: ${created.stdout} ${created.stderr}`);
    const createdObj = JSON.parse(created.stdout);
    scratchId = createdObj.issue?.identifier;
    assert(scratchId, `missing created identifier: ${created.stdout}`);

    // Surgical description_patch + priority update
    const patched = runCli(
      [
        "set",
        scratchId,
        "--patch-old",
        "OLD_TOKEN",
        "--patch-new",
        "NEW_TOKEN",
        "--priority",
        "2",
        "--format",
        "json",
      ],
      liveEnv,
    );
    assert(
      patched.status === 0 && JSON.parse(patched.stdout).success === true,
      `set patch failed: ${patched.stdout}`,
    );

    // Add comment + list comments
    const cAdd = runCli(
      ["comment", "add", scratchId, "--body", "Automated Zig Phase 2 comment", "--format", "json"],
      liveEnv,
    );
    assert(
      cAdd.status === 0 && JSON.parse(cAdd.stdout).comment?.id,
      `comment add failed: ${cAdd.stdout}`,
    );
    const cList = runCli(["comment", "list", scratchId, "--format", "json"], liveEnv);
    assert(
      cList.status === 0 && JSON.parse(cList.stdout).count >= 1,
      `comment list failed: ${cList.stdout}`,
    );

    // History + workspace fetch + search
    const hist = runCli(["history", scratchId, "--format", "json"], liveEnv);
    assert(
      hist.status === 0 && Array.isArray(JSON.parse(hist.stdout).history),
      `history failed: ${hist.stdout}`,
    );
    const wFetch = runCli(
      ["workspace", "fetch", `/issues/${scratchId}`, "--format", "json"],
      liveEnv,
    );
    assert(
      wFetch.status === 0 && JSON.parse(wFetch.stdout).identifier === scratchId,
      `workspace fetch failed: ${wFetch.stdout}`,
    );
    const srch = runCli(["search", marker, "--team", team, "--format", "json"], liveEnv);
    assert(
      srch.status === 0 && Array.isArray(JSON.parse(srch.stdout).hits),
      `search failed: ${srch.stdout}`,
    );

    // Pull -> cache status -> local edit -> Myers diff!
    const pulled = runCli(["pull", scratchId, "--format", "json"], liveEnv);
    assert(
      pulled.status === 0 && JSON.parse(pulled.stdout).count === 1,
      `pull failed: ${pulled.stdout}`,
    );
    const st1 = runCli(["status", "--format", "json"], liveEnv);
    assert(
      st1.status === 0 && JSON.parse(st1.stdout).clean.includes(scratchId),
      `status clean failed: ${st1.stdout}`,
    );

    const cachedDescPath = `${liveCacheHome}/cache/${org1 || "lebop-playground"}/issues/${scratchId}/description.md`;
    writeFileSync(cachedDescPath, "Line 1\nNEW_TOKEN\nLocal edit line\n");
    const st2 = runCli(["status", "--format", "json"], liveEnv);
    assert(
      st2.status === 0 && JSON.parse(st2.stdout).modified.includes(scratchId),
      `status modified failed: ${st2.stdout}`,
    );
    const diffRes = runCli(["diff", scratchId, "--format", "json"], liveEnv);
    const diffObj = JSON.parse(diffRes.stdout);
    assert(
      diffRes.status === 0 && diffObj.changed === true && diffObj.diff.includes("+Local edit line"),
      `diff failed: ${diffRes.stdout}`,
    );

    // Publish review -> publish apply (Myers diff + SHA-256 content_hash guard!)
    const changesPath = `${tmpDir}/changes.json`;
    writeFileSync(
      changesPath,
      JSON.stringify([
        {
          op: "update",
          identifier: scratchId,
          description: "Line 1\nNEW_TOKEN\nPublished via review/apply\n",
        },
      ]),
    );
    const revRes = runCli(
      ["publish", "review", "--changes-file", changesPath, "--format", "json"],
      liveEnv,
    );
    assert(revRes.status === 0, `publish review failed: ${revRes.stdout}`);
    const revObj = JSON.parse(revRes.stdout);
    assert(
      revObj.valid === true &&
        revObj.review_id.startsWith("pub_") &&
        revObj.items[0].diff.includes("+Published via review/apply"),
      `publish review wrong: ${revRes.stdout}`,
    );

    const appRes = runCli(
      [
        "publish",
        "apply",
        "--review-id",
        revObj.review_id,
        "--hash",
        revObj.content_hash,
        "--yes",
        "--format",
        "json",
      ],
      liveEnv,
    );
    assert(
      appRes.status === 0 && JSON.parse(appRes.stdout).applied === 1,
      `publish apply failed: ${appRes.stdout}`,
    );

    // Phase 3 live extended surface checks: team view, whoami, users, cycles, labels, milestones, docs, initiatives, auth login/switch, label create/delete
    const teamV = runCli(["team", "view", team, "--format", "json"], liveEnv);
    assert(
      teamV.status === 0 && JSON.parse(teamV.stdout).team?.key === team,
      `team view failed: ${teamV.stdout}`,
    );
    const who = runCli(["whoami", "--format", "json"], liveEnv);
    assert(
      who.status === 0 && JSON.parse(who.stdout).organization?.urlKey,
      `whoami failed: ${who.stdout}`,
    );
    const usrs = runCli(["users", "--limit", "5", "--format", "json"], liveEnv);
    assert(
      usrs.status === 0 && Array.isArray(JSON.parse(usrs.stdout).users),
      `users failed: ${usrs.stdout}`,
    );
    const cycs = runCli(["cycles", "--team", team, "--limit", "5", "--format", "json"], liveEnv);
    assert(
      cycs.status === 0 && Array.isArray(JSON.parse(cycs.stdout).cycles),
      `cycles failed: ${cycs.stdout}`,
    );
    const lbls = runCli(["labels", "--team", team, "--limit", "10", "--format", "json"], liveEnv);
    assert(
      lbls.status === 0 && Array.isArray(JSON.parse(lbls.stdout).labels),
      `labels failed: ${lbls.stdout}`,
    );
    const docsL = runCli(["docs", "--limit", "5", "--format", "json"], liveEnv);
    assert(
      docsL.status === 0 && Array.isArray(JSON.parse(docsL.stdout).documents),
      `docs failed: ${docsL.stdout}`,
    );
    const inits = runCli(["initiatives", "--limit", "5", "--format", "json"], liveEnv);
    assert(
      inits.status === 0 && Array.isArray(JSON.parse(inits.stdout).initiatives),
      `initiatives failed: ${inits.stdout}`,
    );

    // Create + delete scratch label (clean teardown)
    const lCreate = runCli(
      [
        "label",
        "create",
        `e2e-lbl-${Date.now()}`,
        "--team",
        team,
        "--color",
        "#2563EB",
        "--format",
        "json",
      ],
      liveEnv,
    );
    assert(
      lCreate.status === 0 && JSON.parse(lCreate.stdout).label?.id,
      `label create failed: ${lCreate.stdout}`,
    );
    const createdLblId = JSON.parse(lCreate.stdout).label.id;
    const lDel = runCli(["label", "delete", createdLblId, "--yes", "--format", "json"], liveEnv);
    assert(
      lDel.status === 0 && JSON.parse(lDel.stdout).success === true,
      `label delete failed: ${lDel.stdout}`,
    );

    // Auth login (via --token-env, zero secret in argv!) + auth switch into temp LEBOP_HOME
    const authHome = `${tmpDir}/auth-home`;
    mkdirSync(authHome, { recursive: true });
    const aLogin = runCli(["auth", "login", "--token-env", "LINEAR_API_KEY", "--format", "json"], {
      LEBOP_HOME: authHome,
      LINEAR_API_KEY: tok1,
    });
    assert(
      aLogin.status === 0 &&
        JSON.parse(aLogin.stdout).authenticated === true &&
        !aLogin.stdout.includes(tok1),
      `auth login failed or leaked: ${aLogin.stdout}`,
    );
    const aSwitch = runCli(
      ["auth", "switch", JSON.parse(aLogin.stdout).workspace, "--format", "json"],
      { LEBOP_HOME: authHome },
    );
    assert(
      aSwitch.status === 0 && JSON.parse(aSwitch.stdout).switched === true,
      `auth switch failed: ${aSwitch.stdout}`,
    );

    phase2LifecycleOk = true;
  } finally {
    if (scratchId) {
      const arch = runCli(["archive", scratchId, "--yes", "--format", "json"], liveEnv);
      assert(
        arch.status === 0 && JSON.parse(arch.stdout).archived === true,
        `cleanup archive failed for ${scratchId}: ${arch.stdout}`,
      );
    }
  }

  // Optional 2nd sandbox workspace verification
  let org2 = null;
  if (tok2) {
    const raw2 = runCli(["raw", "query { organization { urlKey name } }", "--format", "json"], {
      LEBOP_HOME: "/tmp/lebop-zig-e2e-empty",
      LINEAR_API_KEY: tok2,
      LEBOP_SANDBOX_TOKEN: tok2,
    });
    assert(raw2.status === 0, `2nd workspace raw failed: ${raw2.stdout}`);
    org2 = JSON.parse(raw2.stdout).data?.organization?.urlKey ?? null;
  }

  report.live = {
    skipped: false,
    workspace_1: org1,
    workspace_2: org2,
    teams_count: teamsObj.teams.length,
    issues_listed: listObj.issues.length,
    teams_ms: teamsRes.ms,
    list_ms: listRes.ms,
    show_single_ms: showSingleMs,
    show_batch_ms: showBatchMs,
    phase2_full_lifecycle_and_cleanup_passed: phase2LifecycleOk,
    mcp_live_calls_passed: true,
    rate_limit_remaining: teamsObj._meta?.linear_api?.rate_limit?.requests?.remaining ?? null,
  };
}

rmSync(tmpDir, { recursive: true, force: true });
console.log(JSON.stringify(report, null, 2));
