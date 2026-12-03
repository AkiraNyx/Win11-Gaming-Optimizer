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
const { createPerformanceMonitor } = require("./performance-monitor");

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
  const rootSetOwner = serverSource.indexOf('[directory, "/setowner"');
  const rootReset = serverSource.indexOf('[directory, "/reset"');
  const rootInheritance = serverSource.indexOf('[directory, "/inheritance:r"');
  assert.ok(rootSetOwner >= 0 && rootSetOwner < rootReset && rootReset < rootInheritance);
  const contentsAclStart = serverSource.indexOf('const contents = path.join(directory, "*")');
  const contentsAclEnd = serverSource.indexOf("assertNoReparsePoints(directory);", contentsAclStart);
  const contentsAcl = serverSource.slice(contentsAclStart, contentsAclEnd);
  assert.match(contentsAcl, /S-1-5-32-544:F/);
  assert.match(contentsAcl, /"\/reset", "\/T"/);
  assert.doesNotMatch(contentsAcl, /inheritance:r/);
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

  process.env.PORT = "1";
  process.env.OPTIMIZER_NO_BROWSER = "1";
  process.env.WIN11OPT_TEST_MODE = "1";
  process.env.SystemRoot = path.join(__dirname, "untrusted-system-root");
  process.env.WINDIR = path.join(__dirname, "untrusted-windir");
  process.env.SystemDrive = "Z:";
  process.env.ProgramFiles = "Z:\\Untrusted Program Files";
  process.env["ProgramFiles(x86)"] = "Z:\\Untrusted Program Files (x86)";
  process.env.USERPROFILE = "Z:\\Untrusted User";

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
      RegistryChanges: [{ Status: "Applied" }],
    };
    fs.writeFileSync(changeManifestPath, JSON.stringify(appliedManifest), "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: true });
    fs.writeFileSync(path.join(restoreAvailabilityDirectory, "changes_bad.json"), "not-json", "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: true });
    const malformedCanonicalPath = path.join(restoreAvailabilityDirectory, "changes_20260803_120001.json");
    fs.writeFileSync(malformedCanonicalPath, "not-json", "utf8");
    assert.deepEqual(app.getRestoreAvailability(restoreAvailabilityDirectory), { available: true, invalidCount: 1 });
    fs.unlinkSync(malformedCanonicalPath);
    fs.writeFileSync(changeManifestPath, JSON.stringify({
      ...appliedManifest,
      Status: "Restored",
      RegistryChanges: [{ Status: "Restored" }],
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
  }, async () => {}, { intervalMs: 20 });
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

test("the Windows quick optimization launcher delivers its report separately from diagnostics", { timeout: 12_000 }, async (context) => {
  const { readQuickOptimizationResult, spawnQuickOptimizationWorker } = require("./server");
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "win11opt-quick ' &%-"));
  const script = path.join(directory, "report.ps1");
  const reportPath = path.join(directory, "result.json");
  const report = { outcome: "no-pressure", cpuPercent: 24.5, availableMB: 4000, cpuPressure: false, memoryPressure: false, adjustments: [], durationSeconds: 0 };
  fs.writeFileSync(script, [
    "param([int]$OwnerProcessId, [string]$ReportPath)",
    `if ($OwnerProcessId -ne ${process.pid}) { throw 'Unexpected owner process ID' }`,
    "[IO.File]::WriteAllText(\"$ReportPath.log\", 'fixture diagnostic')",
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
  assert.equal(code, 0);
  assert.deepEqual(actual, report);
  assert.equal(fs.readFileSync(`${reportPath}.log`, "utf8"), "fixture diagnostic");
});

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
  const child = Object.assign(new EventEmitter(), { exitCode: null, signalCode: null });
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
  await assert.rejects(readQuickOptimizationResult(child, reportPath, 5), /timed out/);
  fs.renameSync(tempPath, reportPath);
  assert.deepEqual(await readQuickOptimizationResult(child, reportPath), result);
  fs.writeFileSync(reportPath, JSON.stringify({ ...result, adjustments: [] }));
  await assert.rejects(readQuickOptimizationResult(child, reportPath), /invalid result/);
  fs.writeFileSync(reportPath, JSON.stringify({ ...result, coverage: { scanned: 10, protected: 9, eligible: 2 } }));
  await assert.rejects(readQuickOptimizationResult(child, reportPath), /invalid result/);
  fs.writeFileSync(reportPath, Buffer.alloc(1024 * 1024 + 1, 0x20));
  await assert.rejects(readQuickOptimizationResult(child, reportPath), /size limit/);
  fs.unlinkSync(reportPath);
  child.exitCode = 1;
  await assert.rejects(readQuickOptimizationResult(child, reportPath), /exited without a report/);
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
