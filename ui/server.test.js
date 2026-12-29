"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { EventEmitter, once } = require("node:events");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { PassThrough } = require("node:stream");
const test = require("node:test");
const { createPerformanceMonitor, createPoolTrend } = require("./performance-monitor");

const POWERSHELL_TEST_TIMEOUT_MS = 15_000;

function request(port, pathname, options = {}) {
  return new Promise((resolve, reject) => {
    const body = options.body ? JSON.stringify(options.body) : null;
    const req = http.request({
      hostname: "127.0.0.1",
      port,
      path: pathname,
      method: options.method || "GET",
      headers: {
        ...(body ? { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) } : {}),
        ...options.headers,
      },
    }, (res) => {
      const chunks = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolve({
        status: res.statusCode,
        headers: res.headers,
        body: Buffer.concat(chunks).toString("utf8"),
      }));
    });
    req.once("error", reject);
    if (body) req.write(body);
    req.end();
  });
}

function isProcessRunning(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    if (error.code === "ESRCH") return false;
    throw error;
  }
}

async function waitForProcessExit(pid, timeoutMs = 5_000) {
  const deadline = Date.now() + timeoutMs;
  while (isProcessRunning(pid) && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  return !isProcessRunning(pid);
}

test("backend safety behaviors", { timeout: 75_000 }, async (context) => {
  const serverSource = fs.readFileSync(path.join(__dirname, "server.js"), "utf8");
  assert.equal(fs.existsSync(path.join(__dirname, "fix-encoding.js")), false);
  const runtimeInfoStart = serverSource.indexOf("async function detectRuntimeInfo()");
  const runtimeInfoEnd = serverSource.indexOf("function mutationsEnabled()", runtimeInfoStart);
  assert.ok(runtimeInfoStart >= 0 && runtimeInfoEnd > runtimeInfoStart);
  const runtimeInfoSource = serverSource.slice(runtimeInfoStart, runtimeInfoEnd);
  assert.match(runtimeInfoSource, /\$OutputEncoding = \[Console\]::OutputEncoding = \[System\.Text\.UTF8Encoding\]::new\(\$false\);/);
  assert.match(serverSource, /Directory\]::CreateDirectory\(\$root, \$security\)/);
  assert.match(serverSource, /Win11Optimizer-Protected/);
  assert.doesNotMatch(serverSource, /\/setowner|\/inheritance:r/);
  assert.doesNotMatch(serverSource, /killer\.(?:stdout|stderr)\.on/);

  const invalidPort = spawnSync(process.execPath, ["-e", "require('./server')"], {
    cwd: __dirname,
    env: {
      ...process.env,
      PORT: "3108abc",
      OPTIMIZER_NO_BROWSER: "1",
      WIN11OPT_TEST_MODE: "1",
    },
    encoding: "utf8",
    windowsHide: true,
  });
  assert.notEqual(invalidPort.status, 0);
  assert.match(invalidPort.stderr, /PORT must be an integer between 1 and 65535/);

  const testEnvironment = {
    PORT: "1",
    OPTIMIZER_NO_BROWSER: "1",
    WIN11OPT_TEST_MODE: "1",
    SystemRoot: path.join(__dirname, "untrusted-system-root"),
    WINDIR: path.join(__dirname, "untrusted-windir"),
    SystemDrive: "Z:",
    ProgramFiles: "Z:\\Untrusted Program Files",
    "ProgramFiles(x86)": "Z:\\Untrusted Program Files (x86)",
    USERPROFILE: "Z:\\Untrusted User",
  };
  const originalEnvironment = Object.fromEntries(Object.keys(testEnvironment).map((key) => [key, process.env[key]]));
  context.after(() => {
    for (const [key, value] of Object.entries(originalEnvironment)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  Object.assign(process.env, testEnvironment);

  const app = require("./server");
  const runtimeDataDirectory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-runtime-"));
  context.after(() => fs.rmSync(runtimeDataDirectory, { recursive: true, force: true }));
  assert.equal(app.getRuntimePayload().state, "initializing");
  assert.equal(app.getRuntimePayload().packageVersion, app.PACKAGE_VERSION);
  await app.initializeRuntime({
    dataDirectory: runtimeDataDirectory,
    runtimeInfo: {
      administrator: true,
      commonApplicationData: runtimeDataDirectory,
      operatingSystem: {
        Caption: "Microsoft Windows 11 Pro",
        Version: "10.0.26100",
        BuildNumber: "26100",
        ProductType: 1,
      },
    },
  });
  const childEnvironment = app.buildChildEnvironment(runtimeDataDirectory);
  assert.equal(app.TEST_MODE, true);
  assert.equal(app.MUTATIONS_ENABLED, false);
  assert.equal(app.HAS_ADMIN_PRIVILEGES, true);
  assert.equal(app.SUPPORTED_WINDOWS_11, true);
  assert.notEqual(app.SYSTEM_ROOT, process.env.SystemRoot);
  assert.equal(childEnvironment.SystemRoot, app.SYSTEM_ROOT);
  assert.equal(childEnvironment.SystemDrive, path.parse(app.SYSTEM_ROOT).root.replace(/[\\/]$/, ""));
  assert.equal(childEnvironment.ProgramFiles, path.join(childEnvironment.SystemDrive, "Program Files"));
  assert.equal(childEnvironment["ProgramFiles(x86)"], path.join(childEnvironment.SystemDrive, "Program Files (x86)"));
  assert.equal(Object.hasOwn(childEnvironment, "USERPROFILE"), false);
  const expectedTestCachePath = path.win32.isAbsolute(process.env.PSModuleAnalysisCachePath || "")
    ? process.env.PSModuleAnalysisCachePath
    : undefined;
  assert.equal(childEnvironment.PSModuleAnalysisCachePath, expectedTestCachePath);
  assert.deepEqual(app.getRuntimePayload().windows, {
    caption: "Microsoft Windows 11 Pro",
    version: "10.0.26100",
    buildNumber: "26100",
    displayName: "Microsoft Windows 11 Pro 10.0.26100 (Build 26100)",
  });
  assert.equal(app.isWindows11Workstation({ BuildNumber: "22000", ProductType: 1 }), true);
  assert.equal(app.isWindows11Workstation({ BuildNumber: "21999", ProductType: 1 }), false);
  assert.equal(app.isWindows11Workstation({ BuildNumber: "26100", ProductType: 3 }), false);
  assert.equal(app.isWindows11Workstation({ BuildNumber: "invalid", ProductType: 1 }), false);
  assert.doesNotThrow(() => app.assertMutationCapabilities(true, true, true));
  assert.throws(() => app.assertMutationCapabilities(true, true, false), /Windows 11 client edition/);

  const restoreAvailabilityDirectory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-restore-availability-"));
  try {
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false });
    const changeManifestPath = path.join(restoreAvailabilityDirectory, "changes_20260803_120000.json");
    const changeManifest = {
      Tool: "Win11Optimizer",
      SchemaVersion: 2,
      SessionId: "test-session",
      CreatedAt: "2026-08-03T04:00:00.000Z",
      Status: "Completed",
      RegistryChanges: [],
      ServiceChanges: [],
      Operations: [],
    };
    fs.writeFileSync(changeManifestPath, JSON.stringify(changeManifest), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false });
    const appliedManifest = {
      ...changeManifest,
      RegistryChanges: [{ Id: "registry-1", Sequence: 1, Status: "Applied", Metadata: { Path: "HKLM:\\Software\\Example" } }],
    };
    const userManifest = { ...appliedManifest, RegistryChanges: [{ ...appliedManifest.RegistryChanges[0], Metadata: { Path: "HKCU:\\Software\\Example" } }] };
    fs.writeFileSync(changeManifestPath, JSON.stringify(userManifest));
    assert.equal(app.getRestoreAvailability(restoreAvailabilityDirectory, "S-1-5-21-1").available, false);
    fs.writeFileSync(changeManifestPath, JSON.stringify({ ...userManifest, SchemaVersion: 3, UserSid: "S-1-5-21-1" }));
    assert.equal(app.getRestoreAvailability(restoreAvailabilityDirectory, "S-1-5-21-1").available, true);
    assert.equal(app.getRestoreAvailability(restoreAvailabilityDirectory, "S-1-5-21-2").available, false);
    const damaged = path.join(restoreAvailabilityDirectory, "changes_20260803_160000.json");
    for (const owner of [undefined, "bad", null, "S-1-5-99999999999"]) {
      fs.writeFileSync(damaged, JSON.stringify({ ...userManifest, SchemaVersion: 3, UserSid: owner }));
      assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory, "S-1-5-21-1"),
        { available: false, invalidCount: 1, code: "INVALID_RESTORE_HISTORY" });
    }
    fs.unlinkSync(damaged);
    fs.writeFileSync(changeManifestPath, JSON.stringify(appliedManifest), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: true });
    fs.writeFileSync(path.join(restoreAvailabilityDirectory, "changes_bad.json"), "not-json", "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: true });
    const malformedCanonicalPath = path.join(restoreAvailabilityDirectory, "changes_20260803_120001.json");
    fs.writeFileSync(malformedCanonicalPath, "not-json", "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false, invalidCount: 1, code: "INVALID_RESTORE_HISTORY" });
    fs.writeFileSync(malformedCanonicalPath, JSON.stringify({ ...changeManifest, ServiceChanges: {} }), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false, invalidCount: 1, code: "INVALID_RESTORE_HISTORY" });
    fs.writeFileSync(malformedCanonicalPath, JSON.stringify({ ...appliedManifest, OperationCount: 1 }), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false, invalidCount: 1, code: "INVALID_RESTORE_HISTORY" });
    fs.unlinkSync(malformedCanonicalPath);
    fs.writeFileSync(changeManifestPath, JSON.stringify({
      ...appliedManifest,
      Status: "Restored",
      RegistryChanges: [{ ...appliedManifest.RegistryChanges[0], Status: "Restored" }],
    }), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false });

    const backupName = "backup_20260803_120000";
    const backupDirectory = path.join(restoreAvailabilityDirectory, backupName);
    fs.mkdirSync(backupDirectory);
    fs.writeFileSync(path.join(backupDirectory, "backup_manifest.json"), JSON.stringify({
      Tool: "Win11Optimizer",
      SchemaVersion: 2,
      Kind: "PreApplyBackup",
      BackupId: backupName,
    }), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: false });
  } finally {
    fs.rmSync(restoreAvailabilityDirectory, { recursive: true, force: true });
  }

  const suffixedJournalName = `changes_00000000_000000_${process.pid.toString(16).padStart(8, "0")}.json`;
  const suffixedJournalPath = path.join(app.CONFIG_DIR, suffixedJournalName);
  fs.writeFileSync(suffixedJournalPath, "{}", "utf8");
  try {
    assert.equal(app.resolveChangesFile(suffixedJournalName), path.resolve(suffixedJournalPath));
    assert.throws(() => app.resolveChangesFile("../changes_00000000_000000.json"), /Invalid changes file/);
  } finally {
    fs.unlinkSync(suffixedJournalPath);
  }

  await assert.rejects(
    app.startServer({ port: -1, openBrowser: false, installShutdownHandlers: false }),
    /between 0 and 65535/,
  );
  const startedServer = await app.startServer({ port: 0, openBrowser: false, installShutdownHandlers: false });
  const { port } = startedServer;
  assert.ok(Number.isInteger(port) && port > 0);
  assert.notEqual(port, app.PORT);
  assert.equal(startedServer.url, `http://${app.HOST}:${port}/#session=${app.SESSION_TOKEN}`);
  assert.equal(startedServer.sessionToken, app.SESSION_TOKEN);
  assert.equal(startedServer.busy, false, "idle reads must not block the native window close");

  try {
    const unauthenticated = await request(port, "/api/status");
    assert.equal(unauthenticated.status, 401);

    const invalidHost = await request(port, "/", {
      headers: { Host: `example.invalid:${port}` },
    });
    assert.equal(invalidHost.status, 403);

    const authHeaders = { [app.SESSION_HEADER]: app.SESSION_TOKEN };
    const invalidApiHost = await request(port, "/api/status", {
      headers: { ...authHeaders, Host: `example.invalid:${port}` },
    });
    assert.equal(invalidApiHost.status, 403);

    const cookieOnly = await request(port, "/api/status", {
      headers: { Cookie: `win11opt_session=${app.SESSION_TOKEN}` },
    });
    assert.equal(cookieOnly.status, 401);

    const invalidOrigin = await request(port, "/api/status", {
      headers: { ...authHeaders, Origin: "http://example.invalid" },
    });
    assert.equal(invalidOrigin.status, 403);

    const validOrigin = await request(port, "/api/status", {
      headers: { ...authHeaders, Origin: `http://${app.HOST}:${port}` },
    });
    assert.equal(validOrigin.status, 200);

    const authenticated = await request(port, "/api/status", { headers: authHeaders });
    assert.equal(authenticated.status, 200);
    const initialStatus = JSON.parse(authenticated.body);
    assert.equal(initialStatus.operationId, null);
    assert.equal(initialStatus.operation, null);
    const mismatchedStatus = await request(port, "/api/status?operationId=00000000-0000-4000-8000-000000000000", { headers: authHeaders });
    assert.equal(mismatchedStatus.status, 409);
    const runtime = await request(port, "/api/runtime", { headers: authHeaders });
    assert.equal(runtime.status, 200);
    const runtimeBody = JSON.parse(runtime.body);
    assert.equal(typeof runtimeBody.administrator, "boolean");
    assert.equal(typeof runtimeBody.secureRuntime, "boolean");
    assert.equal(typeof runtimeBody.supportedWindows11, "boolean");
    assert.equal(runtimeBody.mutationsEnabled, false);
    assert.equal(runtimeBody.state, "ready");
    assert.equal(runtimeBody.packageVersion, app.PACKAGE_VERSION);
    assert.equal(runtimeBody.windows.buildNumber, "26100");
    assert.equal((await request(port, "/api/runtime/retry", { method: "POST" })).status, 401);
    const retry = await request(port, "/api/runtime/retry", { method: "POST", headers: authHeaders });
    assert.deepEqual(JSON.parse(retry.body), runtimeBody);
    assert.equal((await request(port, "/api/quick-optimize/00000000-0000-4000-8000-000000000000", { headers: authHeaders })).status, 404);

    const manualPerformance = { method: "POST", headers: authHeaders };
    assert.equal((await request(port, "/api/performance/refresh", { method: "POST" })).status, 401);
    assert.equal((await request(port, "/api/performance/refresh", { ...manualPerformance, body: { sample: 42 } })).status, 400);
    const initialPerformance = await request(port, "/api/performance", { headers: authHeaders });
    assert.equal(initialPerformance.status, 200, initialPerformance.body);
    assert.equal(initialPerformance.headers["cache-control"], "no-store");
    const refreshedPerformance = await request(port, "/api/performance/refresh", manualPerformance);
    assert.equal(refreshedPerformance.status, 200, refreshedPerformance.body);
    const initialSample = JSON.parse(initialPerformance.body);
    const refreshedSample = JSON.parse(refreshedPerformance.body);
    assert.ok(Date.parse(refreshedSample.timestamp) >= Date.parse(initialSample.timestamp));
    assert.ok(refreshedSample.memory.totalMB > 0);
    assert.ok(Array.isArray(refreshedSample.topProcesses));
    assert.equal(startedServer.busy, false, "performance sampling must not block closing the app");

    const home = await request(port, "/");
    assert.equal(home.status, 200);
    assert.equal(home.headers["cache-control"], "no-cache");
    const assetPath = home.body.match(/src="([^\"]+\.js)"/)?.[1];
    assert.ok(assetPath, "built page should reference a JavaScript asset");
    const asset = await request(port, assetPath);
    assert.equal(asset.status, 200);
    assert.equal(asset.headers["cache-control"], "public, max-age=31536000, immutable");

    const missingAsset = await request(port, "/_next/static/missing.js");
    assert.equal(missingAsset.status, 404);

    const config = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "config", "presets", "balanced.json"), "utf8"));
    const invalidSnapshot = await request(port, "/api/snapshot", {
      method: "POST",
      headers: authHeaders,
      body: { timestamp: new Date().toISOString(), preset: "invalid", config },
    });
    assert.equal(invalidSnapshot.status, 400);

    const invalidPowerPlanConfig = structuredClone(config);
    invalidPowerPlanConfig.categories.powerManagement.items.ultimatePerformancePlan.target = "------------------------------------";
    const invalidPowerPlanSnapshot = await request(port, "/api/snapshot", {
      method: "POST",
      headers: authHeaders,
      body: { timestamp: new Date().toISOString(), preset: "balanced", config: invalidPowerPlanConfig },
    });
    assert.equal(invalidPowerPlanSnapshot.status, 400);

    const invalidOptimize = await request(port, "/api/optimize", {
      method: "POST",
      headers: authHeaders,
      body: { config: null },
    });
    assert.equal(invalidOptimize.status, 400);
    const invalidOperationId = await request(port, "/api/optimize", {
      method: "POST",
      headers: authHeaders,
      body: { config, operationId: "invalid" },
    });
    assert.equal(invalidOperationId.status, 400);
    const deniedMutation = await request(port, "/api/optimize", {
      method: "POST",
      headers: authHeaders,
      body: { config, operationId: "00000000-0000-4000-8000-000000000001" },
    });
    assert.equal(deniedMutation.status, 503);
    const unauthenticatedQuickOptimize = await request(port, "/api/quick-optimize", { method: "POST" });
    assert.equal(unauthenticatedQuickOptimize.status, 401);
    const quickOptimizeRequest = { method: "POST", headers: authHeaders };
    for (const body of [{ preset: "balanced" }, { pid: 123 }, { operationId: "anything" }, []]) {
      const invalidQuickOptimize = await request(port, "/api/quick-optimize", { ...quickOptimizeRequest, body });
      assert.equal(invalidQuickOptimize.status, 400);
    }
    const quickOptimizeWithQuery = await request(port, "/api/quick-optimize?pid=123", quickOptimizeRequest);
    assert.equal(quickOptimizeWithQuery.status, 400);
    assert.equal((await request(port, "/api/quick-optimize", quickOptimizeRequest)).status, 503);
    assert.equal((await request(port, "/api/quick-optimize", { ...quickOptimizeRequest, body: {} })).status, 503);
    const invalidResourceAction = await request(port, "/api/resource-action", {
      method: "POST",
      headers: authHeaders,
      body: { action: "unknown" },
    });
    assert.equal(invalidResourceAction.status, 400);
    const deniedResourceAction = await request(port, "/api/resource-action", {
      method: "POST",
      headers: authHeaders,
      body: { action: "wslShutdown", operationId: "00000000-0000-4000-8000-000000000002" },
    });
    assert.equal(deniedResourceAction.status, 503);
    const emptyUninstall = await request(port, "/api/uninstall", {
      method: "POST",
      headers: authHeaders,
    });
    assert.equal(emptyUninstall.status, 409);
    assert.equal(JSON.parse(emptyUninstall.body).code, "NO_RESTORE_RECORD");
    const status = JSON.parse((await request(port, "/api/status", { headers: authHeaders })).body);
    assert.equal(status.running, false);
    assert.equal(startedServer.busy, false, "denied operations must release the close guard");
  } finally {
    await Promise.all([startedServer.close(), startedServer.close()]);
  }
  await assert.rejects(request(port, "/api/status"), /ECONN(?:REFUSED|RESET)/);

  const cleanupServer = await app.startServer({ port: 0, openBrowser: false, installShutdownHandlers: false });
  const interruptedPowerShell = app.runPowerShell("Start-Sleep -Seconds 30", 30_000);
  await new Promise((resolve) => setTimeout(resolve, 100));
  await cleanupServer.close();
  assert.notEqual((await interruptedPowerShell).code, 0);

  let taskCalls = 0;
  let releaseTask;
  const deferred = new Promise((resolve) => { releaseTask = resolve; });
  const flightKey = `test-${process.pid}`;
  const firstFlight = app.runSingleFlight(flightKey, () => {
    taskCalls++;
    return deferred;
  });
  const secondFlight = app.runSingleFlight(flightKey, () => {
    taskCalls++;
    return Promise.resolve("unexpected");
  });
  assert.strictEqual(firstFlight, secondFlight);
  assert.equal(taskCalls, 0);
  releaseTask("shared");
  assert.deepEqual(await Promise.all([firstFlight, secondFlight]), ["shared", "shared"]);
  assert.equal(taskCalls, 1);
  assert.equal(await app.runSingleFlight(flightKey, () => Promise.resolve("new")), "new");

  const normal = await app.runPowerShell("Write-Output 'ok'; exit 0", POWERSHELL_TEST_TIMEOUT_MS);
  assert.equal(normal.code, 0);
  assert.match(normal.stdout, /ok/);

  const unicodeCommand = [
    "$stream = [Console]::OpenStandardOutput()",
    "$bytes = [Text.Encoding]::UTF8.GetBytes('中文状态')",
    "foreach ($byte in $bytes) { $stream.WriteByte($byte); $stream.Flush(); Start-Sleep -Milliseconds 10 }",
  ].join("; ");
  const unicode = await app.runPowerShell(unicodeCommand, POWERSHELL_TEST_TIMEOUT_MS);
  assert.equal(unicode.code, 0);
  assert.equal(unicode.stdout, "中文状态");

  const unicodeJson = await app.runPowerShell([
    "$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)",
    "$value = [ordered]@{ Caption = 'Microsoft Windows 11 专业版' }",
    "[Console]::Out.Write(($value | ConvertTo-Json -Compress))",
  ].join("; "), POWERSHELL_TEST_TIMEOUT_MS);
  assert.equal(unicodeJson.code, 0);
  assert.doesNotMatch(unicodeJson.stdout, /\uFFFD/);
  assert.equal(JSON.parse(unicodeJson.stdout).Caption, "Microsoft Windows 11 专业版");

  const streamScript = path.join(os.tmpdir(), `win11opt-streams-${process.pid}-${Date.now()}.ps1`);
  fs.writeFileSync(streamScript, [
    "Write-Output '[INFO] hello'",
    "Write-Host '[INFO] host line' -ForegroundColor Cyan",
    "Write-Warning 'native warning'",
    "Write-Information 'context line' -InformationAction Continue",
    "Write-Progress -Activity 'test' -Status 'working'",
    "Write-Error 'actual failure' -ErrorAction Continue",
    "exit 7",
  ].join("\r\n"), "utf8");
  try {
    const classified = await app.runPowerShell(app.buildScriptCommand(streamScript), POWERSHELL_TEST_TIMEOUT_MS);
    assert.equal(classified.code, 7);
    assert.match(classified.stdout, /\[INFO\] hello/);
    assert.match(classified.stdout, /\[INFO\] host line/);
    assert.match(classified.stdout, /\[WARN\] native warning/);
    assert.match(classified.stdout, /context line/);
    assert.match(classified.stdout, /\[ERR\].*actual failure/);
    assert.doesNotMatch(classified.stdout, /CLIXML|working/);
    assert.equal(classified.stderr, "");
  } finally {
    fs.unlinkSync(streamScript);
  }

  const startedAt = Date.now();
  await assert.rejects(app.runPowerShell("Start-Sleep -Seconds 30", 100), /timed out/);
  assert.ok(Date.now() - startedAt < 10_000);
});

test("nonpaged trend requires sustained growth across complete minutes and resets after gaps", () => {
  const trace = (read) => {
    const trend = createPoolTrend();
    for (let second = 0; second < 600; second++) {
      assert.equal(trend(second * 1000, read(Math.floor(second / 60))).warning, undefined);
    }
    return trend;
  };
  const rising = trace(minute => 1000 + minute * 16);
  assert.deepEqual(rising(600000, 1160), { minutes: 10, rises: 9, deltaMB: 144, warning: true });
  assert.equal(rising(601000, 1000).warning, false);
  assert.equal(rising(630000, 1500).minutes, 0);
  assert.equal(rising(631000, null), null);
  assert.equal(rising(632000, 1500).minutes, 0);
  assert.equal(trace(minute => minute === 9 ? 1800 : 1000)(600000, 1800).warning, false);
  assert.equal(trace(minute => 3000 + minute * 20)(600000, 3200).warning, false);
  assert.equal(trace(minute => 500 + minute * 10)(600000, 600).warning, false);
});

test("manual performance refresh waits for the automatic sample and resumes after a fresh result", async (context) => {
  const child = Object.assign(new EventEmitter(), { exitCode: null, stdin: new PassThrough(), stdout: new PassThrough(), stderr: new PassThrough() });
  const commands = [];
  const receivedCommand = new EventEmitter();
  child.stdin.on("data", (data) => {
    commands.push(data.toString("utf8"));
    receivedCommand.emit("command");
  });
  child.stdin.on("end", () => {
    child.exitCode = 0;
    child.emit("close", 0);
  });
  const monitor = createPerformanceMonitor(() => child, async () => {}, { intervalMs: 20 });
  context.after(() => monitor.close());
  const report = (timestamp) => ({ timestamp, cpu: {}, memory: {}, commit: {}, paging: {}, topProcesses: [] });
  const deliver = (result) => child.stdout.write(`${JSON.stringify(result)}\n`);

  const automatic = monitor.read();
  assert.deepEqual(commands, ["sample\n"]);
  const manual = monitor.refresh();
  assert.strictEqual(monitor.refresh(), manual);
  const requestForFresh = once(receivedCommand, "command");
  const first = report("2026-12-01T07:00:00.000Z");
  deliver(first);
  assert.deepEqual(await automatic, first);
  await requestForFresh;
  assert.deepEqual(commands, ["sample\n", "sample-now\n"]);
  await new Promise((resolve) => setTimeout(resolve, 45));
  assert.deepEqual(commands, ["sample\n", "sample-now\n"]);

  const fresh = report("2026-12-01T07:00:01.000Z");
  deliver(fresh);
  assert.deepEqual(await manual, fresh);
  assert.deepEqual(await monitor.read(), fresh);
  // The production interval is unref'ed. Keep the fake worker's test alive until its next tick.
  const resume = new AbortController();
  const deadline = setTimeout(() => resume.abort(), 2_000);
  try {
    await once(receivedCommand, "command", { signal: resume.signal });
  } finally {
    clearTimeout(deadline);
  }
  assert.deepEqual(commands, ["sample\n", "sample-now\n", "sample\n"]);
});

test("a failed performance sample recovers with a new worker", async (context) => {
  const workers = [];
  const monitor = createPerformanceMonitor(() => {
    const child = Object.assign(new EventEmitter(), { exitCode: null, stdin: new PassThrough(), stdout: new PassThrough(), stderr: new PassThrough() });
    child.stdin.resume();
    child.stdin.on("end", () => {
      child.exitCode = 0;
      child.emit("close", 0);
    });
    workers.push(child);
    return child;
  }, async child => { child.exitCode = 1; child.emit("close", 1); }, { intervalMs: 20 });
  context.after(() => monitor.close());

  const failure = monitor.read();
  workers[0].stdout.write("invalid\n");
  await assert.rejects(failure, /JSON|Unexpected token/);
  const refresh = monitor.refresh();
  await Promise.resolve();
  assert.equal(workers.length, 2);
  const result = { timestamp: "2026-12-01T07:00:00.000Z", cpu: {}, memory: {}, commit: {}, paging: {}, topProcesses: [] };
  workers[1].stdout.write(`${JSON.stringify(result)}\n`);
  assert.deepEqual(await refresh, result);
});

test("the Windows quick optimization launcher runs without a console and publishes separate reports", { timeout: 12_000 }, async (context) => {
  const { POWERSHELL_EXE, readQuickOptimizationResult, spawnQuickOptimizationWorker } = require("./server");
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-quick ' &%-"));
  const script = path.join(directory, "report.ps1");
  const reportPath = path.join(directory, "result.json");
  const report = { outcome: "no-pressure", cpuPercent: 24.5, availableMB: 4000, cpuPressure: false, memoryPressure: false, adjustments: [], durationSeconds: 0 };
  fs.writeFileSync(script, [
    "param([int]$OwnerProcessId, [string]$ReportPath)",
    `if ($OwnerProcessId -ne ${process.pid}) { throw 'Unexpected owner process ID' }`,
    "Add-Type -Name ConsoleProbe -Namespace QuickOptimizeFixture -MemberDefinition '[System.Runtime.InteropServices.DllImport(\"kernel32.dll\")] public static extern System.IntPtr GetConsoleWindow();'",
    "if ([QuickOptimizeFixture.ConsoleProbe]::GetConsoleWindow() -ne [IntPtr]::Zero) { throw 'The worker has an attached console' }",
    '[IO.File]::WriteAllText("$ReportPath.log", "$PID fixture diagnostic")',
    `[IO.File]::WriteAllText("$ReportPath.tmp", '${JSON.stringify(report)}')`,
    '[IO.File]::Move("$ReportPath.tmp", $ReportPath)',
  ].join("\r\n"));
  const child = spawnQuickOptimizationWorker(script, reportPath);
  context.after(() => {
    if (child.pid && child.exitCode === null) child.kill();
    for (const filename of [script, reportPath, `${reportPath}.tmp`, `${reportPath}.log`]) fs.rmSync(filename, { force: true });
    fs.rmdirSync(directory);
  });
  const [actual, [code]] = await Promise.all([readQuickOptimizationResult(child, reportPath, 8_000), once(child, "close")]);
  assert.equal(child.spawnfile, POWERSHELL_EXE);
  assert.equal(code, 0);
  assert.deepEqual(actual, report);
  assert.equal(fs.readFileSync(`${reportPath}.log`, "utf8"), `${child.pid} fixture diagnostic`);
});

const quickMemoryFixture = {
  physicalLevel: "high", physicalReason: "usage-above-half", lowMemory: true,
  totalBytes: 16 * 1024 ** 3, availableBytes: 1000 * 1024 ** 2, previousAvailableBytes: 1250 * 1024 ** 2, availableRatio: 1000 / 16384,
  thresholdBytes: 8 * 1024 ** 3,
  recoveryThresholdBytes: 8 * 1024 ** 3 + 384 * 1024 ** 2,
  pagesInputPerSecond: 0, pagesOutputPerSecond: null,
  commitLevel: "high", commitChargeBytes: 23 * 1024 ** 3, commitLimitBytes: 22 * 1024 ** 3,
  commitHeadroomBytes: -(1024 ** 3), commitUsageRatio: 23 / 22, eligibleProcessCount: 1,
  fileCacheResidentBytes: 2 * 1024 ** 3, standbyBytes: 768 * 1024 ** 2, nonpagedBytes: 512 * 1024 ** 2,
};

const reclaimSample = (availableMiB, cacheMiB) => ({
  availableBytes: availableMiB * 1024 ** 2,
  commitChargeBytes: 23 * 1024 ** 3,
  fileCacheResidentBytes: cacheMiB * 1024 ** 2,
});
const quickReclaimFixture = {
  trimAttempts: 2, trimmed: [{ name: "Test process", pid: 123 }], fileCache: "flushed",
  before: reclaimSample(1000, 2048), after: reclaimSample(2000, 600), followUp: reclaimSample(1750, 700),
};

test("quick optimization reads only the published result and rejects invalid, missing, or oversized reports", async (context) => {
  const { readQuickOptimizationResult } = require("./server");
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-quick-report-"));
  const reportPath = path.join(directory, "report.json");
  const tempPath = `${reportPath}.tmp`;
  context.after(() => {
    fs.rmSync(reportPath, { force: true });
    fs.rmSync(tempPath, { force: true });
    fs.rmdirSync(directory);
  });
  const readReport = (timeout, exitCode = null) => readQuickOptimizationResult(
    Object.assign(new EventEmitter(), { exitCode, signalCode: null }), reportPath, timeout,
  );
  const result = {
    outcome: "applied",
    cpuPercent: 85,
    availableMB: 1000,
    memoryPressure: true,
    cpuPressure: true,
    coverage: { scanned: 150, protected: 100, eligible: 12 },
    adjustments: [{ name: "后台进程", pid: 123, cpu: true, memory: true }],
    durationSeconds: 45,
  };
  fs.writeFileSync(tempPath, JSON.stringify(result));
  await assert.rejects(readReport(5), /timed out/);
  fs.renameSync(tempPath, reportPath);
  assert.deepEqual(await readReport(), result);
  const measured = { ...result, memoryDiagnostics: quickMemoryFixture };
  fs.writeFileSync(reportPath, JSON.stringify(measured));
  assert.deepEqual(await readReport(), measured);
  const sustained = { ...result, memoryDiagnostics: {
    ...quickMemoryFixture, physicalReason: "usage-above-half", lowMemory: false,
  } };
  fs.writeFileSync(reportPath, JSON.stringify(sustained));
  assert.deepEqual(await readReport(), sustained);
  for (const altered of [
    { physicalLevel: "normal", physicalReason: "available" },
    { availableRatio: 1.01 }, { lowMemory: 0 }, { pagesInputPerSecond: -1 },
    { pagesOutputPerSecond: undefined }, { eligibleProcessCount: 13 }, { thresholdBytes: -1 },
  ]) {
    fs.writeFileSync(reportPath, JSON.stringify({ ...result, memoryDiagnostics: { ...quickMemoryFixture, ...altered } }));
    await assert.rejects(readReport(), /invalid result/);
  }
  const noAdjustment = { ...result, outcome: "no-applicable-adjustment", adjustments: [], durationSeconds: 0 };
  fs.writeFileSync(reportPath, JSON.stringify(noAdjustment));
  assert.deepEqual(await readReport(), noAdjustment);
  const reclaimed = { ...noAdjustment, outcome: "reclaimed", memoryDiagnostics: quickMemoryFixture, memoryReclaim: quickReclaimFixture };
  fs.writeFileSync(reportPath, JSON.stringify(reclaimed));
  assert.deepEqual(await readReport(), reclaimed);
  const interruptedMeasurement = { ...reclaimed, outcome: "failed", memoryReclaim: {
    ...quickReclaimFixture, after: null, followUp: null,
  } };
  fs.writeFileSync(reportPath, JSON.stringify(interruptedMeasurement));
  assert.deepEqual(await readReport(), interruptedMeasurement);
  for (const invalid of [
    { ...reclaimed, memoryReclaim: undefined },
    { ...reclaimed, outcome: "no-pressure" },
    { ...reclaimed, memoryPressure: false, memoryDiagnostics: undefined },
    { ...reclaimed, memoryReclaim: { ...quickReclaimFixture, trimAttempts: 4 } },
    { ...reclaimed, memoryReclaim: { ...quickReclaimFixture, trimmed: [quickReclaimFixture.trimmed[0], quickReclaimFixture.trimmed[0]] } },
    { ...reclaimed, memoryReclaim: { ...quickReclaimFixture, after: null } },
    { ...reclaimed, memoryReclaim: { ...quickReclaimFixture, trimmed: [], fileCache: "failed" } },
  ]) {
    fs.writeFileSync(reportPath, JSON.stringify(invalid));
    await assert.rejects(readReport(), /invalid result/);
  }
  const pending = {
    ...noAdjustment,
    outcome: "failed",
    reason: "pending-restoration",
    pendingRecovery: { outcome: "restore-failed", remaining: [{ name: "Test process", pid: 123 }] },
  };
  fs.writeFileSync(reportPath, JSON.stringify(pending));
  assert.deepEqual(await readReport(), pending);
  fs.writeFileSync(reportPath, JSON.stringify({ ...pending, pendingRecovery: undefined }));
  await assert.rejects(readReport(), /invalid result/);
  fs.writeFileSync(reportPath, JSON.stringify({ ...pending, pendingRecovery: { outcome: "restored", remaining: [] } }));
  await assert.rejects(readReport(), /invalid result/);
  fs.writeFileSync(reportPath, JSON.stringify({ ...result, adjustments: [] }));
  await assert.rejects(readReport(), /invalid result/);
  fs.writeFileSync(reportPath, JSON.stringify({ ...result, coverage: { scanned: 10, protected: 9, eligible: 2 } }));
  await assert.rejects(readReport(), /invalid result/);
  fs.writeFileSync(reportPath, Buffer.alloc(1024 * 1024 + 1, 0x20));
  await assert.rejects(readReport(), /size limit/);
  fs.unlinkSync(reportPath);
  await assert.rejects(readReport(undefined, 1), /exited without a report/);
});

test("orderly server shutdown requests quick restoration and waits only a bounded time", async (context) => {
  const { requestQuickRestoration } = require("./server");
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-release-"));
  context.after(() => fs.rmSync(fixture, { recursive: true, force: true }));
  const reportPath = path.join(fixture, "result.json");
  let finish;
  const completed = new Promise((resolve) => { finish = resolve; });
  let closed = false;
  const shutdown = requestQuickRestoration({ reportPath, completed }, 2_000).then(() => { closed = true; });
  const marker = `${reportPath}.release`;
  const deadline = performance.now() + 1_000;
  let signal = "";
  while (signal !== "release" && performance.now() < deadline) {
    if (fs.existsSync(marker)) signal = await fs.promises.readFile(marker, "ascii");
    if (signal !== "release") await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert.equal(signal, "release");
  assert.equal(closed, false);
  finish();
  await shutdown;

  await requestQuickRestoration({ reportPath, completed: new Promise(() => {}) }, 20);
  assert.equal(fs.readFileSync(marker, "ascii"), "release");
});

test("startup quick recovery reports an unreadable journal and preserves it", async (context) => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-startup-recovery-"));
  context.after(() => fs.rmSync(fixture, { recursive: true, force: true }));
  const result = spawnSync(process.execPath, ["-e", `
    const assert = require('node:assert/strict');
    const fs = require('node:fs');
    const path = require('node:path');
    const app = require('./server');
    (async () => {
      const directory = process.argv[1];
      await app.initializeRuntime({ dataDirectory: directory });
      assert.equal(await app.recoverQuickOptimizationAtStartup(), null);
      const file = path.join(directory, 'quick-optimization-00000000-0000-4000-8000-000000000001.json.recovery');
      fs.writeFileSync(file, 'invalid recovery journal');
      const result = await app.recoverQuickOptimizationAtStartup();
      assert.equal(result.outcome, 'restore-failed');
      assert.deepEqual(result.remaining, []);
      assert.match(result.operationId, /^[0-9a-f-]{36}$/);
      assert.equal(fs.readFileSync(file, 'utf8'), 'invalid recovery journal');
    })().catch((error) => { console.error(error); process.exitCode = 1; });
  `, fixture], { cwd: __dirname, env: { ...process.env, WIN11OPT_TEST_MODE: "1" }, encoding: "utf8", windowsHide: true, timeout: 15_000 });
  assert.equal(result.status, 0, result.stderr || result.error?.message);
});

test("quick restoration keeps its result and log through another operation and a shutdown error", (context) => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-quick-status-"));
  context.after(() => fs.rmSync(fixture, { recursive: true, force: true }));
  const child = spawnSync(process.execPath, ["-e", `
    const assert = require("node:assert/strict");
    const fs = require("node:fs");
    const { EventEmitter } = require("node:events");
    const app = require("./server");
    (async () => {
      const runtime = await app.startServer({ port: 0, openBrowser: false, installShutdownHandlers: false,
        runtime: { dataDirectory: process.argv[1] } });
      await app.initializeRuntime();
      const read = async (pathname) => {
        const response = await fetch(new URL(pathname, runtime.url), { headers: { [app.SESSION_HEADER]: app.SESSION_TOKEN } });
        assert.equal(response.status, 200);
        return response.json();
      };
      try {
        const quick = app.beginOperation("quick-optimize", "Sampling");
        const targets = [{ name: "Test process", pid: 123, cpu: true, memory: true }];
        const worker = Object.assign(new EventEmitter(), { exitCode: null, signalCode: null, unref() {} });
        let report;
        const result = await app.runQuickOptimization(quick, (_script, filename) => {
          report = filename;
          fs.writeFileSync(report, JSON.stringify({ outcome: "applied", cpuPercent: 90, availableMB: 1000,
            cpuPressure: true, memoryPressure: true, adjustments: targets, durationSeconds: 45,
            coverage: { scanned: 4, protected: 1, eligible: 1 }, memoryDiagnostics: ${JSON.stringify(quickMemoryFixture)},
            memoryReclaim: ${JSON.stringify(quickReclaimFixture)} }));
          return worker;
        });
        assert.deepEqual({ operationId: result.operationId, restorationPending: result.restorationPending },
          { operationId: quick.id, restorationPending: true });
        const statusRoute = "/api/status?operationId=" + quick.id;
        assert.equal((await read(statusRoute)).phase, "restoring");
        assert.equal(runtime.busy, false);
        const other = app.beginOperation("resource", "Reading a different operation");
        assert.equal((await read("/api/status")).operationId, other.id);

        const monitor = { close: async () => { throw new Error("Other cleanup failed"); } };
        const close = app.createCloseHandler({ listening: false }, monitor);
        let shutdownSettled = false;
        const shutdown = assert.rejects(close(), /Unable to close all optimizer operations/).finally(() => { shutdownSettled = true; });
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(shutdownSettled, false);

        const restoration = { outcome: "restore-failed", remaining: [{ name: targets[0].name, pid: targets[0].pid }], memoryRelieved: true };
        fs.writeFileSync(report + ".log", "Test restoration diagnostic");
        fs.writeFileSync(report + ".restore", JSON.stringify(restoration));
        worker.emit("close");
        await shutdown;
        const status = await read(statusRoute);
        assert.equal(status.phase, "error");
        assert.equal(status.running, false);
        assert.deepEqual(status.result.restoration, restoration);
        assert.ok(status.log.includes("[ERR] Test restoration diagnostic"));
        assert.ok(status.log.some(line => line.includes("Physical memory high (usage-above-half)")));
        assert.ok(status.log.some(line => line.includes("page input 0 pages/s, page output unknown")));
        assert.ok(status.log.some(line => line.includes("Working-set trims 1/2: Test process (PID 123). System file cache: flushed.")));
        assert.ok(status.log.some(line => line.includes("Available RAM drop at follow-up: 250.0 MiB")));
        assert.ok(status.log.some(line => line.includes("pressure eased and the thread priority adjustments were restored")));
        assert.deepEqual(await read("/api/quick-optimize/" + quick.id), restoration);
        assert.equal((await read("/api/status")).operationId, other.id);
      } finally {
        await runtime.close();
      }
    })().catch((error) => { console.error(error); process.exitCode = 1; });
  `, fixture], { cwd: __dirname, env: { ...process.env, WIN11OPT_TEST_MODE: "1" }, encoding: "utf8", windowsHide: true, timeout: 12_000 });
  assert.equal(child.status, 0, child.stderr || child.error?.message);
});

test("an unconfirmed monitor stop blocks both automatic and manual replacement until exit", async () => {
  for (const rejectStop of [true, false]) {
    const workers = [];
    const monitor = createPerformanceMonitor(() => {
      const child = Object.assign(new EventEmitter(), { exitCode: null, stdin: new PassThrough(), stdout: new PassThrough(), stderr: new PassThrough() });
      child.stdin.resume();
      child.stdin.on("end", () => { child.exitCode = 0; child.emit("close"); });
      workers.push(child);
      return child;
    }, async () => { if (rejectStop) throw Error("stop failed"); }, { intervalMs: 10 });
    try {
      const first = monitor.read();
      workers[0].stdout.write("invalid\n");
      await assert.rejects(first);
      await new Promise(resolve => setTimeout(resolve, 60));
      await assert.rejects(monitor.refresh(), /did not stop/);
      assert.equal(workers.length, 1);
      workers[0].exitCode = 1;
      workers[0].emit("close", 1);
      const next = monitor.refresh();
      assert.equal(workers.length, 2);
      workers[1].stdout.write(JSON.stringify({ timestamp: "2026-12-29T00:00:00Z", memory: {}, cpu: {}, commit: {}, paging: {}, topProcesses: [] }) + "\n");
      assert.equal((await next).timestamp, "2026-12-29T00:00:00Z");
    } finally { await monitor.close(); }
  }
});

test("only validated, unique review entries reach PowerShell", () => {
  const { reviewedPlanArgs, buildScriptCommand } = require("./server");
  const config = require("./public/presets/balanced.json");
  const adapterGuids = ["11111111-2222-3333-4444-555555555555"];
  const item = { key: "networkOptimization.disableNagle", current: null, repair: true, adapterGuids };
  assert.deepEqual(reviewedPlanArgs({ config, reviewedItems: [item] }), ["-ReviewedPlan", JSON.stringify([item])]);
  for (const reviewedItems of [undefined, [], [item, item], [{ ...item, key: "other.noSuchItem" }], [{ ...item, current: {} }],
    [{ ...item, adapterGuids: undefined }], [{ ...item, adapterGuids: ["invalid"] }], [{ ...item, adapterGuids: [...adapterGuids, ...adapterGuids] }],
    [{ ...item, key: "storageOptimization.disableSearchIndex" }], [{ ...item, repair: "true" }]]) {
    assert.throws(() => reviewedPlanArgs({ config, reviewedItems }), { status: 400 });
  }
  const reviewedItems = Object.entries(config.categories).flatMap(([category, { items }]) =>
    Object.entries(items).filter(([, value]) => "target" in value || value.execute).map(([id, value]) =>
      ({ key: category + "." + id, current: value.target ?? false, repair: false, adapterGuids })));
  const command = buildScriptCommand("main.ps1", ["-ConfigPath", "config.json", ...reviewedPlanArgs({ config, reviewedItems })]);
  assert.ok(Buffer.from(command, "utf16le").toString("base64").length < 30000);
});

test("a PowerShell cleanup failure disables further mutations without locking the window", () => {
  const result = spawnSync(process.execPath, ["-e", `
    const assert = require("node:assert/strict");
    const events = require("node:events");
    const { PassThrough } = require("node:stream");
    require("node:child_process").spawn = (command) => {
      const child = Object.assign(new events.EventEmitter(), {
        pid: 123, exitCode: null, stdout: new PassThrough(), stderr: new PassThrough(),
        kill() { this.exitCode = 1; this.emit("close", 1); },
      });
      if (command.endsWith("taskkill.exe")) setImmediate(() => child.emit("close", 1));
      return child;
    };
    const app = require("./server");
    (async () => {
      const runtime = await app.startServer({ port: 0, openBrowser: false, installShutdownHandlers: false });
      try {
        await assert.rejects(app.runPowerShell("fixture", 10), /cleanup failed/);
        assert.equal(runtime.busy, false);
        const response = await fetch(new URL("/api/quick-optimize", runtime.url), {
          method: "POST", headers: { [app.SESSION_HEADER]: app.SESSION_TOKEN },
        });
        assert.equal(response.status, 503);
        assert.match((await response.json()).error, /could not be stopped safely/);
      } finally { await runtime.close(); }
    })().catch(error => { console.error(error); process.exitCode = 1; });
  `], { cwd: __dirname, env: { ...process.env, WIN11OPT_TEST_MODE: "1" }, encoding: "utf8", windowsHide: true, timeout: 8000 });
  assert.equal(result.status, 0, result.stderr || result.error?.message);
});

test("shutdown closes stalled HTTP clients and still waits for resource cleanup", async () => {
  const calls = [];
  let complete;
  const server = {
    listening: true,
    close(done) { calls.push("close"); complete = done; },
    closeAllConnections() { calls.push("clients"); complete(); },
  };
  const close = require("./server").createCloseHandler(server, { close: async () => { calls.push("monitor"); } });
  assert.equal(close(), close());
  await close();
  assert.deepEqual(calls, ["monitor", "close", "clients"]);
});

test("PowerShell descendant cleanup baseline", { timeout: 25_000 }, async () => {
  const app = require("./server");
  let descendantPid = null;
  const quotedPowerShell = `'${app.POWERSHELL_EXE.replace(/'/g, "''")}'`;
  const descendantCommand = [
    `$child = Start-Process -FilePath ${quotedPowerShell} -ArgumentList '-NoProfile','-Command','Start-Sleep -Seconds 30' -PassThru`,
    "Write-Output ('DESCENDANT_PID=' + $child.Id)",
    "Wait-Process -Id $child.Id",
  ].join("; ");
  try {
    await assert.rejects(app.runPowerShell(descendantCommand, POWERSHELL_TEST_TIMEOUT_MS, {
      onStdout: (text) => {
        const match = text.match(/DESCENDANT_PID=(\d+)/);
        if (match) descendantPid = Number.parseInt(match[1], 10);
      },
    }), /timed out/);
    assert.ok(Number.isInteger(descendantPid));
    assert.equal(await waitForProcessExit(descendantPid), true);
  } finally {
    if (descendantPid && isProcessRunning(descendantPid)) {
      spawnSync(app.TASKKILL_EXE, ["/PID", String(descendantPid), "/T", "/F"], { windowsHide: true, stdio: "ignore" });
      if (isProcessRunning(descendantPid)) {
        try { process.kill(descendantPid); } catch {}
      }
    }
  }
});

test("protected storage refuses to adopt an existing inherited directory", async (context) => {
  const app = require("./server");
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-untrusted-storage-"));
  context.after(() => fs.rmdirSync(directory));
  const result = await app.runPowerShell(app.buildSecureDirectoryCommand(directory, true), POWERSHELL_TEST_TIMEOUT_MS);
  assert.notEqual(result.code, 0);
  // Depending on the temp parent's ACL, the fixture can fail the root or the ACE check first.
  assert.match(result.stderr || result.stdout, /Protected storage requires|Untrusted access rule in protected storage|Missing protected storage permissions/);
});

test("protected storage accepts its sealed descriptor and inherited children", { timeout: 30_000 }, async (context) => {
  const app = require("./server");
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-protected-storage-"));
  context.after(() => fs.rmSync(fixture, { force: true, recursive: true }));
  const owner = await app.runPowerShell("[Console]::Out.WriteLine([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)", POWERSHELL_TEST_TIMEOUT_MS);
  const sid = owner.stdout.trim();
  assert.match(sid, /^S-1-[0-9-]+$/);
  // Use the fixture's owner so the same creation and validation run without elevation.
  const directory = path.join(fixture, "protected");
  const check = app.buildSecureDirectoryCommand(directory, true)
    .replaceAll("S-1-5-32-544", sid).replace("O:BAG:BA", `O:${sid}`).replace(";;;BA)", `;;;${sid})`);
  const created = await app.runPowerShell(check, POWERSHELL_TEST_TIMEOUT_MS);
  assert.equal(created.code, 0, created.stderr);
  const child = path.join(directory, "backup-fixture");
  fs.mkdirSync(child);
  fs.writeFileSync(path.join(child, "data.json"), "{}");
  const verified = await app.runPowerShell(check, POWERSHELL_TEST_TIMEOUT_MS);
  assert.equal(verified.code, 0, verified.stderr);
});

test("explicit runtime retry discards a rejected initialization promise", () => {
  const result = spawnSync(process.execPath, ["-e", `
    const assert = require('node:assert/strict');
    const os = require('node:os');
    const app = require('./server');
    (async () => {
      const options = { dataDirectory: os.tmpdir(), runtimeInfo: { operatingSystem: {} } };
      await assert.rejects(app.initializeRuntime(options), /incomplete operating system data/);
      assert.equal(app.getRuntimePayload().state, 'error');
      options.runtimeInfo.operatingSystem = { Caption: 'Test Windows', Version: '10.0.26100', BuildNumber: '26100', ProductType: 1 };
      const results = await Promise.all([app.retryRuntimeInitialization(), app.retryRuntimeInitialization()]);
      assert.equal(results[0].state, 'ready');
      assert.deepEqual(results[0], results[1]);
    })().catch((error) => { console.error(error); process.exitCode = 1; });
  `], { cwd: __dirname, env: { ...process.env, WIN11OPT_TEST_MODE: "1" }, encoding: "utf8", windowsHide: true });
  assert.equal(result.status, 0, result.stderr || result.error?.message);
});

test("quick cancellation cannot replace a worker's apply gate and restoration reports are validated", async (context) => {
  const { cancelQuickOptimizationBeforeApply, readQuickRestorationStatus } = require("./server");
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-quick-gate-"));
  const reportPath = path.join(directory, "report.json");
  const gate = `${reportPath}.gate`;
  const restoration = `${reportPath}.restore`;
  context.after(() => {
    fs.rmSync(gate, { force: true });
    fs.rmSync(restoration, { force: true });
    fs.rmdirSync(directory);
  });
  assert.equal(await cancelQuickOptimizationBeforeApply(reportPath), true);
  assert.equal(fs.readFileSync(gate, "ascii"), "cancel");
  fs.unlinkSync(gate);
  fs.writeFileSync(gate, "apply", { flag: "wx" });
  assert.equal(await cancelQuickOptimizationBeforeApply(reportPath), false);
  assert.equal(fs.readFileSync(gate, "ascii"), "apply");
  await assert.rejects(readQuickRestorationStatus(reportPath), /Missing/);
  const result = { outcome: "restore-failed", remaining: [{ name: "test process", pid: 82 }] };
  fs.writeFileSync(restoration, JSON.stringify(result));
  assert.deepEqual(await readQuickRestorationStatus(reportPath), result);
  fs.writeFileSync(restoration, JSON.stringify({ ...result, memoryRelieved: false }));
  await assert.rejects(readQuickRestorationStatus(reportPath), /Invalid/);
  fs.writeFileSync(restoration, JSON.stringify({ ...result, outcome: "restored" }));
  await assert.rejects(readQuickRestorationStatus(reportPath), /Invalid/);
});

test("Mem Reduct checks identity, closes gracefully and propagates failed stops", async () => {
  const app = require("./server");
  const script = path.resolve(__dirname, "../scripts/stop-mem-reduct.ps1");
  const stub = String.raw`
    $fixture = @{ Closed=$false; Forced=0; Asked=0; Probe=0 }
    $mock = [PSCustomObject]@{
      SessionId=1; Id=42; Handle=1; HasExited=$false
      MainModule=@{ FileName='D:\Tools\memreduct.exe'; FileVersionInfo=@{ ProductName='Mem Reduct'; OriginalFilename='memreduct.exe'; CompanyName='Henry++' } }
    }
    $mock | Add-Member ScriptMethod CloseMainWindow { $fixture.Asked++; return $case -eq 'graceful' }
    $mock | Add-Member ScriptMethod WaitForExit { param($ms) $fixture.Closed=$true; return $true }
    $mock | Add-Member ScriptMethod Dispose {}
    function Get-Process { [CmdletBinding()]param([int]$Id,[string]$Name)
      if ($Id) { return [pscustomobject]@{SessionId=1} }
      if (!$fixture.Closed) { return $mock }
    }
    function Get-CimInstance { [CmdletBinding()]param($ClassName,$Filter) return @{SessionId=1;ExecutablePath=$mock.MainModule.FileName} }
    function Invoke-CimMethod { [CmdletBinding()]param($InputObject,$MethodName)
      $fixture.Probe++
      $owner=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
      if ($case -eq 'foreign' -or ($case -eq 'replaced' -and $fixture.Probe -gt 1)) { $owner='S-1-5-21-111-222-333-444' }
      return @{ ReturnValue=0; Sid=$owner }
    }
    function Test-Path { param($LiteralPath) return $case -eq 'wrongPath' }
    function Get-ItemProperty { [CmdletBinding()]param($LiteralPath) return @{InstallLocation='D:\Other'} }
    function Stop-Process { [CmdletBinding()]param($InputObject,[switch]$Force)
      $fixture.Forced++
      if ($case -eq 'failed') { throw 'fixture stop failure' }
      $fixture.Closed=$true
    }
    if ($case -eq 'otherApp') { $mock.MainModule.FileVersionInfo.CompanyName='Other' }
  `;
  for (const scenario of ["foreign", "otherApp", "wrongPath", "replaced", "graceful", "fallback", "failed"]) {
    const command = "$case='" + scenario + "'\n" + stub + "\n" + app.buildScriptCommand(script)
      .replace("exit $exitCode", "[Console]::Out.WriteLine('forced=' + $fixture.Forced + ' asked=' + $fixture.Asked); exit $exitCode");
    const result = await app.runPowerShell(command, POWERSHELL_TEST_TIMEOUT_MS);
    const success = ["graceful", "fallback"].includes(scenario);
    assert.equal(result.code, success ? 0 : 1, scenario + ": " + result.stdout + result.stderr);
    assert.ok(result.stdout.includes("forced=" + Number(["fallback", "failed"].includes(scenario))
      + " asked=" + Number(["replaced", "graceful", "fallback", "failed"].includes(scenario))), result.stdout);
    if (success) assert.match(result.stdout, /Mem Reduct stopped/);
    else assert.doesNotMatch(result.stdout, /Mem Reduct stopped/);
    if (scenario === "failed") assert.match(result.stdout, /fixture stop failure/);
  }
});

test("portable publication validates before replacing the latest and removes only previous app variants", (context) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-build-publish-"));
  const scriptDirectory = path.join(directory, "ui", "scripts");
  const staging = path.join(directory, "build-electron");
  const dist = path.join(directory, "dist");
  const script = path.join(scriptDirectory, "publish-portable.mjs");
  const source = path.join(staging, "Win11Optimizer.exe");
  const target = path.join(dist, "Win11Optimizer.exe");
  const older = path.join(dist, "Win11Optimizer-older.exe");
  const records = path.join(dist, "readme.txt");
  for (const folder of [scriptDirectory, staging, dist]) fs.mkdirSync(folder, { recursive: true });
  context.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  fs.copyFileSync(path.join(__dirname, "scripts", "publish-portable.mjs"), script);
  fs.writeFileSync(target, "prior package");
  fs.writeFileSync(older, "previous variant");
  fs.writeFileSync(records, "keep");
  fs.writeFileSync(source, "bad package");
  const publish = (...args) => spawnSync(process.execPath, [script, ...args], { encoding: "utf8", windowsHide: true });
  assert.notEqual(publish().status, 0);
  assert.equal(fs.readFileSync(target, "utf8"), "prior package");
  assert.equal(fs.existsSync(older), true);
  assert.equal(publish("--prepare").status, 0);
  assert.equal(fs.existsSync(source), false);
  const pe = Buffer.alloc(128);
  pe.writeUInt16LE(0x5a4d, 0);
  pe.writeUInt32LE(64, 0x3c);
  pe.writeUInt32LE(0x4550, 64);
  fs.writeFileSync(source, pe);
  const published = publish();
  assert.equal(published.status, 0, published.stderr);
  assert.deepEqual(fs.readFileSync(target), pe);
  assert.deepEqual(fs.readdirSync(dist).sort(), ["Win11Optimizer.exe", "readme.txt"].sort());
});
