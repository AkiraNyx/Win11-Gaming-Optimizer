"use strict";

const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const path = require("path");
const { spawn, spawnSync } = require("child_process");
const { StringDecoder } = require("string_decoder");
const { validateConfig, validateHardware } = require("./config-validator");
const { createPerformanceMonitor } = require("./performance-monitor");
const { version: PACKAGE_VERSION } = require("./package.json");

const portText = process.env.PORT || "3000";
const parsedPort = /^\d+$/.test(portText) ? Number(portText) : Number.NaN;
if (!Number.isInteger(parsedPort) || parsedPort < 1 || parsedPort > 65535) {
  throw new Error("PORT must be an integer between 1 and 65535");
}

const PORT = parsedPort;
const HOST = "127.0.0.1";
const TEST_MODE = process.env.WIN11OPT_TEST_MODE === "1";
const ELECTRON_PACKAGED_REQUESTED = process.env.WIN11OPT_ELECTRON_PACKAGED === "1";
const ELECTRON_RESOURCES_DIR = typeof process.resourcesPath === "string" && path.isAbsolute(process.resourcesPath)
  ? path.resolve(process.resourcesPath)
  : null;
const IS_PACKAGED = ELECTRON_PACKAGED_REQUESTED && ELECTRON_RESOURCES_DIR !== null;
const SYSTEM_ROOT = resolveTrustedSystemRoot();
const SYSTEM32_DIR = path.join(SYSTEM_ROOT, "System32");
const WINDOWS_POWERSHELL_DIR = path.join(SYSTEM32_DIR, "WindowsPowerShell", "v1.0");
const POWERSHELL_EXE = path.join(WINDOWS_POWERSHELL_DIR, "powershell.exe");
const TASKKILL_EXE = path.join(SYSTEM32_DIR, "taskkill.exe");
const SHUTDOWN_EXE = path.join(SYSTEM32_DIR, "shutdown.exe");
const WSL_EXE = path.join(SYSTEM32_DIR, "wsl.exe");
const RUNDLL32_EXE = path.join(SYSTEM32_DIR, "rundll32.exe");
const CMD_EXE = path.join(SYSTEM32_DIR, "cmd.exe");
const PROJECT_ROOT = path.resolve(__dirname, "..");
const UI_DIR = path.join(__dirname, "out");
const SESSION_HEADER = "x-win11opt-session";
const SESSION_TOKEN = crypto.randomBytes(32).toString("hex");
const MAX_BODY_BYTES = 1024 * 1024;
const MAX_LOG_LINES = 500;
const MAX_PROCESS_OUTPUT_BYTES = 5 * 1024 * 1024;
const DEFAULT_POWERSHELL_TIMEOUT_MS = 10 * 60 * 1000;
const OPTIMIZE_TIMEOUT_MS = 30 * 60 * 1000;
const QUICK_OPTIMIZE_REPORT_TIMEOUT_MS = 20_000;
const QUICK_RESTORE_ON_CLOSE_TIMEOUT_MS = 5_000;
const MAX_QUICK_OPTIMIZE_REPORT_BYTES = 1024 * 1024;
const PROCESS_TREE_KILL_TIMEOUT_MS = 5_000;
const SNAPSHOT_PRESETS = new Set(["current", "conservative", "balanced", "extreme", "custom"]);
const CHANGES_FILE_PATTERN = /^changes_\d{8}_\d{6}(?:_[0-9a-f]{8})?\.json$/i;

let CONFIG_DIR = path.join(PROJECT_ROOT, "config", "output");
let SCRIPTS_DIR = path.join(PROJECT_ROOT, "scripts");
let runtimeInitialization = null;
let runtimeOptions;
let runtimeState = {
  state: "initializing",
  administrator: false,
  secureRuntime: false,
  supportedWindows11: false,
  windows: null,
  error: null,
};

let activeOperation = null;
let quickOptimizationWorker = null;
let latestQuickExecution = null;
let execState = { operationId: null, operation: null, running: false, phase: "", progress: 0, message: "", log: [], result: null };
let cleanupFailure = null;
const inFlightTasks = new Map();
const activeChildProcesses = new Set();

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".png": "image/png",
  ".svg": "image/svg+xml",
  ".ico": "image/x-icon",
  ".woff": "font/woff",
  ".woff2": "font/woff2",
};

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function buildChildEnvironment(dataDirectory) {
  const systemDrive = path.parse(SYSTEM_ROOT).root.replace(/[\\/]$/, "");
  const environment = {
    SystemRoot: SYSTEM_ROOT,
    WINDIR: SYSTEM_ROOT,
    SystemDrive: systemDrive,
    ProgramFiles: path.join(systemDrive, "Program Files"),
    "ProgramFiles(x86)": path.join(systemDrive, "Program Files (x86)"),
    ComSpec: CMD_EXE,
    PATH: [SYSTEM32_DIR, SYSTEM_ROOT, WINDOWS_POWERSHELL_DIR].join(path.delimiter),
    PATHEXT: ".COM;.EXE;.BAT;.CMD",
    PSModulePath: path.join(WINDOWS_POWERSHELL_DIR, "Modules"),
  };
  if (dataDirectory) {
    environment.WIN11OPTIMIZER_DATA_DIR = dataDirectory;
    if (TEST_MODE && path.win32.isAbsolute(process.env.PSModuleAnalysisCachePath || "")) {
      environment.PSModuleAnalysisCachePath = process.env.PSModuleAnalysisCachePath;
    }
  }
  return environment;
}

function resolveTrustedSystemRoot() {
  if (process.platform !== "win32") return path.parse(process.execPath).root;
  const trustedRoot = "\\\\?\\GLOBALROOT\\SystemRoot";
  const resolved = IS_PACKAGED
    ? fs.realpathSync.native(process.env.SystemRoot || "")
    : fs.realpathSync.native(trustedRoot);
  if (!path.win32.isAbsolute(resolved)) throw new Error("Unable to resolve the Windows system directory");
  if (IS_PACKAGED) {
    const trustedStats = fs.statSync(path.win32.join(trustedRoot, "System32", "kernel32.dll"), { bigint: true });
    const resolvedStats = fs.statSync(path.win32.join(resolved, "System32", "kernel32.dll"), { bigint: true });
    if (!trustedStats.isFile() || !resolvedStats.isFile() || trustedStats.dev !== resolvedStats.dev || trustedStats.ino !== resolvedStats.ino) {
      throw new Error("Unable to verify the Windows system directory");
    }
  }
  return path.win32.resolve(resolved);
}

function isWindows11Workstation(info) {
  if (!info || typeof info !== "object") return false;
  const buildNumber = Number.parseInt(info.BuildNumber, 10);
  const productType = Number.parseInt(info.ProductType, 10);
  return Number.isInteger(buildNumber) && buildNumber >= 22000 && productType === 1;
}

function normalizeResolvedPath(value) {
  const resolved = path.resolve(value);
  return process.platform === "win32" ? resolved.toLowerCase() : resolved;
}

async function assertCanonicalFileSystemEntry(entryPath) {
  const stats = await fs.promises.lstat(entryPath);
  if (stats.isSymbolicLink()) throw new Error(`Reparse points are not allowed: ${entryPath}`);
  const realPath = await fs.promises.realpath(entryPath);
  if (normalizeResolvedPath(entryPath) !== normalizeResolvedPath(realPath)) {
    throw new Error(`Reparse points are not allowed: ${entryPath}`);
  }
  return stats;
}

function buildSecureDirectoryCommand(directory, sealedRoot) {
  return [
    "$ErrorActionPreference = 'Stop'",
    "$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)",
    `$root = ${quotePowerShell(directory)}`,
    `$sealedRoot = ${sealedRoot ? "$true" : "$false"}`,
    "$trusted = @('S-1-5-18', 'S-1-5-32-544')",
    "$ownerRights = 'S-1-3-4'",
    "$security = [Security.AccessControl.DirectorySecurity]::new()",
    // Set the restrictive descriptor at creation and never repair an existing directory into trust.
    "$security.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;S-1-3-4)')",
    "if (-not [IO.Directory]::Exists($root)) { [void][IO.Directory]::CreateDirectory($root, $security) }",
    "$pending = [Collections.Generic.Stack[IO.FileSystemInfo]]::new()",
    "$pending.Push([IO.DirectoryInfo]::new($root))",
    "while ($pending.Count -gt 0) {",
    "  $item = $pending.Pop()",
    "  if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('Reparse point in protected storage: ' + $item.FullName) }",
    "  $acl = $item.GetAccessControl([Security.AccessControl.AccessControlSections]'Owner,Access')",
    "  $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value",
    "  if ($sealedRoot -and $item.FullName -eq $root -and ($trusted -notcontains $owner -or -not $acl.AreAccessRulesProtected)) {",
    "    throw 'Protected storage requires an administrator-owned, inheritance-protected root.'",
    "  }",
    "  $effective = @{}",
    "  $inheritable = @{}",
    "  foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {",
    "    $sid = $rule.IdentityReference.Value",
    "    $mask = [int]$rule.FileSystemRights",
    "    if ($rule.AccessControlType -ne 'Allow' -or ($trusted -notcontains $sid -and ($sid -ne $ownerRights -or $mask -ne 131072))) {",
    "      throw ('Untrusted access rule in protected storage: ' + $item.FullName)",
    "    }",
    "    if (-not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) {",
    "      $effective[$sid] = [int]$effective[$sid] -bor $mask",
    "      if ([int]$rule.InheritanceFlags -eq 3 -and [int]$rule.PropagationFlags -eq 0) {",
    "        $inheritable[$sid] = [int]$inheritable[$sid] -bor $mask",
    "      }",
    "    }",
    "  }",
    // The Owner Rights ACE removes the owner's implicit right to change the DACL.
    "  if ($effective[$ownerRights] -ne 131072 -or $effective[$trusted[0]] -ne 2032127 -or $effective[$trusted[1]] -ne 2032127) {",
    "    throw ('Missing protected storage permissions: ' + $item.FullName)",
    "  }",
    "  if ($item -is [IO.DirectoryInfo]) {",
    "    if ($inheritable[$ownerRights] -ne 131072 -or $inheritable[$trusted[0]] -ne 2032127 -or $inheritable[$trusted[1]] -ne 2032127) {",
    "      throw ('Missing permissions for new children: ' + $item.FullName)",
    "    }",
    "    foreach ($child in $item.EnumerateFileSystemInfos()) { $pending.Push($child) }",
    "  }",
    "}",
  ].join("\n");
}

async function ensureSecureRuntimeDirectory(directory, administrator, sealedRoot = false) {
  if (!administrator) throw new Error("Secure runtime initialization requires administrator privileges");
  await assertCanonicalFileSystemEntry(path.dirname(directory));
  const result = await runPowerShell(buildSecureDirectoryCommand(directory, sealedRoot), 30_000);
  if (result.code !== 0) throw new Error(`Unable to verify protected runtime storage: ${String(result.stderr || result.stdout).trim()}`);
  const stats = await assertCanonicalFileSystemEntry(directory);
  if (!stats.isDirectory()) throw new Error("Secure runtime path must be a directory");
}

async function inspectScriptBundle(directory, includeContents = false, trustedEmbeddedAssets = false) {
  const root = path.resolve(directory);
  const rootStats = trustedEmbeddedAssets ? await fs.promises.lstat(root) : await assertCanonicalFileSystemEntry(root);
  if (rootStats.isSymbolicLink() || !rootStats.isDirectory()) throw new Error(`Script bundle is not a regular directory: ${root}`);

  const entries = [];
  const visit = async (currentDirectory, relativeDirectory) => {
    const names = (await fs.promises.readdir(currentDirectory)).sort((left, right) => left < right ? -1 : left > right ? 1 : 0);
    for (const name of names) {
      const fullPath = path.join(currentDirectory, name);
      const relativePath = relativeDirectory ? path.join(relativeDirectory, name) : name;
      if (!isPathInside(root, fullPath)) throw new Error(`Script bundle entry escapes its root: ${relativePath}`);
      const stats = trustedEmbeddedAssets ? await fs.promises.lstat(fullPath) : await assertCanonicalFileSystemEntry(fullPath);
      if (stats.isSymbolicLink()) throw new Error(`Reparse points are not allowed in script bundles: ${relativePath}`);
      if (stats.isDirectory()) {
        await visit(fullPath, relativePath);
        continue;
      }
      if (!stats.isFile()) throw new Error(`Special entries are not allowed in script bundles: ${relativePath}`);
      if (!/\.psm?1$/i.test(name)) throw new Error(`Unexpected script bundle file type: ${relativePath}`);
      const content = await fs.promises.readFile(fullPath);
      entries.push({
        relativePath: relativePath.split(path.sep).join("/"),
        sha256: crypto.createHash("sha256").update(content).digest("hex"),
        size: content.length,
        ...(includeContents ? { content } : {}),
      });
    }
  };
  await visit(root, "");
  if (!entries.length) throw new Error("Embedded PowerShell bundle is empty");

  const digest = crypto.createHash("sha256");
  for (const entry of entries) {
    digest.update(entry.relativePath, "utf8");
    digest.update("\0");
    digest.update(entry.sha256, "ascii");
    digest.update("\0");
    digest.update(String(entry.size), "ascii");
    digest.update("\n");
  }
  return { digest: digest.digest("hex"), entries };
}

function assertMatchingScriptBundle(actual, expected, directory) {
  const sameEntries = actual.entries.length === expected.entries.length
    && actual.entries.every((entry, index) => {
      const expectedEntry = expected.entries[index];
      return entry.relativePath === expectedEntry.relativePath
        && entry.sha256 === expectedEntry.sha256
        && entry.size === expectedEntry.size;
    });
  if (actual.digest !== expected.digest || !sameEntries) {
    throw new Error(`Extracted PowerShell bundle failed integrity verification: ${directory}`);
  }
}

async function pathExists(targetPath) {
  try {
    await fs.promises.access(targetPath);
    return true;
  } catch (error) {
    if (error?.code === "ENOENT") return false;
    throw error;
  }
}

async function extractPackagedScripts(embeddedDirectory, runtimeDirectory, administrator) {
  const expected = await inspectScriptBundle(embeddedDirectory, true, true);
  await ensureSecureRuntimeDirectory(runtimeDirectory, administrator);

  const targetDirectory = path.join(runtimeDirectory, `scripts-${expected.digest}`);
  if (await pathExists(targetDirectory)) {
    assertMatchingScriptBundle(await inspectScriptBundle(targetDirectory), expected, targetDirectory);
    return targetDirectory;
  }

  const temporaryDirectory = path.join(runtimeDirectory, `scripts-${expected.digest}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`);
  try {
    await fs.promises.mkdir(temporaryDirectory, { recursive: false });
    for (const entry of expected.entries) {
      const outputPath = path.join(temporaryDirectory, ...entry.relativePath.split("/"));
      if (!isPathInside(temporaryDirectory, outputPath)) throw new Error(`Invalid embedded script path: ${entry.relativePath}`);
      await fs.promises.mkdir(path.dirname(outputPath), { recursive: true });
      await fs.promises.writeFile(outputPath, entry.content, { flag: "wx" });
    }
    assertMatchingScriptBundle(await inspectScriptBundle(temporaryDirectory), expected, temporaryDirectory);
    try {
      await fs.promises.rename(temporaryDirectory, targetDirectory);
    } catch (error) {
      if (!await pathExists(targetDirectory)) throw error;
    }
  } finally {
    if (await pathExists(temporaryDirectory)) await fs.promises.rm(temporaryDirectory, { recursive: true, force: true });
  }

  await ensureSecureRuntimeDirectory(targetDirectory, administrator);
  assertMatchingScriptBundle(await inspectScriptBundle(targetDirectory), expected, targetDirectory);
  return targetDirectory;
}

function assertMutationRuntime() {
  if (cleanupFailure) throw new HttpError(503, `A previous operation could not be stopped safely: ${cleanupFailure.message}`);
  if (runtimeState.state !== "ready") throw new HttpError(503, "Runtime initialization is not ready");
  assertMutationCapabilities(runtimeState.administrator, runtimeState.secureRuntime, runtimeState.supportedWindows11);
  if (quickOptimizationWorker && !quickOptimizationWorker.reported) {
    throw new HttpError(409, "Quick optimization is still checking system resources");
  }
}

function assertMutationCapabilities(administrator, secureRuntime, supportedWindows11) {
  if (!supportedWindows11) throw new HttpError(503, "Windows 11 client edition is required for system changes");
  if (!administrator) throw new HttpError(503, "Administrator privileges are required for system changes");
  if (!secureRuntime) throw new HttpError(503, "Secure runtime storage is required for system changes");
}

function appendExecutionLog(status, ...lines) {
  status.log.push(...lines);
  if (status.log.length > MAX_LOG_LINES) {
    status.log.splice(0, status.log.length - MAX_LOG_LINES);
  }
}

function appendLog(...lines) {
  appendExecutionLog(execState, ...lines);
}

function isPathInside(basePath, candidatePath) {
  const relative = path.relative(path.resolve(basePath), path.resolve(candidatePath));
  return relative === "" || (!relative.startsWith(`..${path.sep}`) && relative !== ".." && !path.isAbsolute(relative));
}

function safeEqual(left, right) {
  const leftBuffer = Buffer.from(String(left || ""));
  const rightBuffer = Buffer.from(String(right || ""));
  return leftBuffer.length === rightBuffer.length && crypto.timingSafeEqual(leftBuffer, rightBuffer);
}

function isLoopbackAddress(address) {
  return address === "127.0.0.1" || address === "::1" || address === "::ffff:127.0.0.1";
}

function authorizeLoopbackHost(req) {
  if (!isLoopbackAddress(req.socket.remoteAddress || "")) throw new HttpError(403, "Loopback access only");

  const localPort = req.socket.localPort;
  if (!Number.isInteger(localPort) || localPort < 1 || localPort > 65535) throw new HttpError(403, "Invalid local port");
  const allowedHosts = new Set([`${HOST}:${localPort}`, `localhost:${localPort}`]);
  if (!allowedHosts.has(String(req.headers.host || "").toLowerCase())) throw new HttpError(403, "Invalid host");
  return localPort;
}

function authorizeAPI(req) {
  const localPort = authorizeLoopbackHost(req);

  const origin = req.headers.origin;
  if (origin && origin !== `http://${HOST}:${localPort}` && origin !== `http://localhost:${localPort}`) {
    throw new HttpError(403, "Invalid origin");
  }

  const session = req.headers[SESSION_HEADER];
  if (!safeEqual(session, SESSION_TOKEN)) throw new HttpError(401, "Unauthorized session");
}

function securityHeaders(contentType) {
  return {
    "Content-Type": contentType,
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; font-src 'self'; script-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'",
  };
}

function json(res, status, data) {
  res.writeHead(status, securityHeaders("application/json; charset=utf-8"));
  res.end(JSON.stringify(data));
}

function parseBody(req) {
  return new Promise((resolve, reject) => {
    const declaredLength = Number.parseInt(req.headers["content-length"] || "0", 10);
    if (declaredLength > MAX_BODY_BYTES) {
      req.resume();
      reject(new HttpError(413, "Request body too large"));
      return;
    }

    const chunks = [];
    let totalBytes = 0;
    let rejected = false;
    req.on("data", (chunk) => {
      if (rejected) return;
      totalBytes += chunk.length;
      if (totalBytes > MAX_BODY_BYTES) {
        rejected = true;
        reject(new HttpError(413, "Request body too large"));
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      if (rejected) return;
      try {
        const raw = Buffer.concat(chunks).toString("utf8");
        const body = raw ? JSON.parse(raw) : {};
        if (!body || typeof body !== "object" || Array.isArray(body)) {
          reject(new HttpError(400, "JSON body must be an object"));
          return;
        }
        resolve(body);
      } catch {
        reject(new HttpError(400, "Invalid JSON body"));
      }
    });
    req.on("error", reject);
  });
}

function writeJsonAtomic(filePath, value) {
  const tempPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  fs.writeFileSync(tempPath, JSON.stringify(value, null, 2), "utf8");
  fs.renameSync(tempPath, filePath);
}

function quotePowerShell(value) {
  return `'${String(value).replace(/'/g, "''")}'`;
}

function encodePowerShell(command) {
  return Buffer.from(command, "utf16le").toString("base64");
}

function buildScriptCommand(script, args = []) {
  const renderedArgs = args.map((arg) => (/^-[A-Za-z][A-Za-z0-9]*$/.test(arg) ? arg : quotePowerShell(arg)));
  const invocation = `& ${quotePowerShell(script)} ${renderedArgs.join(" ")}`.trim();
  return [
    "$ErrorActionPreference = 'Stop';",
    "$ProgressPreference = 'SilentlyContinue';",
    "$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false);",
    "$exitCode = 0;",
    "try {",
    `${invocation} *>&1 | ForEach-Object {`,
    "if ($_ -is [System.Management.Automation.ErrorRecord]) { [Console]::Out.WriteLine('[ERR] ' + [string]$_) }",
    "elseif ($_ -is [System.Management.Automation.WarningRecord]) { [Console]::Out.WriteLine('[WARN] ' + [string]$_) }",
    "elseif ($_ -isnot [System.Management.Automation.ProgressRecord]) { [Console]::Out.WriteLine([string]$_) }",
    "};",
    "if ($null -ne $LASTEXITCODE) { $exitCode = $LASTEXITCODE };",
    "} catch {",
    "[Console]::Out.WriteLine('[ERR] ' + $_.Exception.Message);",
    "$exitCode = 1;",
    "};",
    "exit $exitCode",
  ].join(" ");
}

function trackChildProcess(child) {
  activeChildProcesses.add(child);
  const forget = () => activeChildProcesses.delete(child);
  child.once("error", forget);
  child.once("close", forget);
  return child;
}

function spawnPowerShell(command) {
  return trackChildProcess(spawn(POWERSHELL_EXE, ["-ExecutionPolicy", "Bypass", "-NoProfile", "-EncodedCommand", encodePowerShell(command)], {
    env: buildChildEnvironment(CONFIG_DIR),
    windowsHide: true,
    stdio: ["ignore", "pipe", "pipe"],
  }));
}

function runNative(executable, args, timeoutMs = 30_000) {
  return new Promise((resolve, reject) => {
    const child = trackChildProcess(spawn(executable, args, {
      env: buildChildEnvironment(),
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"],
    }));
    const stdout = [];
    const stderr = [];
    let outputBytes = 0;
    let settled = false;
    const finish = (error, result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      if (error) reject(error);
      else resolve(result);
    };
    const collect = (target, chunk) => {
      outputBytes += chunk.length;
      if (outputBytes > MAX_PROCESS_OUTPUT_BYTES) {
        void terminateProcessTree(child).then(
          () => finish(new Error(`Process output exceeded ${MAX_PROCESS_OUTPUT_BYTES} bytes`)),
          (error) => finish(error),
        );
        return;
      }
      target.push(chunk);
    };
    const timeout = setTimeout(() => {
      void terminateProcessTree(child).then(
        () => finish(new Error(`Process timed out after ${timeoutMs} ms`)),
        (error) => finish(error),
      );
    }, timeoutMs);
    child.stdout.on("data", (chunk) => collect(stdout, chunk));
    child.stderr.on("data", (chunk) => collect(stderr, chunk));
    child.once("error", (error) => finish(error));
    child.once("close", (code) => finish(null, {
      stdout: Buffer.concat(stdout).toString("utf8"),
      stderr: Buffer.concat(stderr).toString("utf8"),
      code: Number.isInteger(code) ? code : 1,
    }));
  });
}

function terminateProcessTree(child) {
  if (!child.pid || child.exitCode !== null) return Promise.resolve();

  if (process.platform !== "win32") {
    try { child.kill("SIGKILL"); } catch {}
    return Promise.resolve();
  }

  return new Promise((resolve, reject) => {
    let finished = false;
    let fallbackTimeout = null;
    let killer = null;
    const finish = (error = null) => {
      if (finished) return;
      finished = true;
      if (fallbackTimeout) clearTimeout(fallbackTimeout);
      if (child.exitCode === null) {
        try { child.kill(); } catch {}
      }
      if (error) reject(error);
      else resolve();
    };

    try {
      killer = spawn(TASKKILL_EXE, ["/PID", String(child.pid), "/T", "/F"], {
        env: buildChildEnvironment(),
        windowsHide: true,
        stdio: "ignore",
      });
      killer.once("error", (error) => finish(new Error(`Unable to start process-tree cleanup: ${error.message}`)));
      killer.once("close", (code) => {
        if (code === 0) {
          finish();
          return;
        }
        finish(new Error(`Unable to terminate the PowerShell process tree: taskkill exited with code ${code}`));
      });
      fallbackTimeout = setTimeout(() => {
        if (killer?.exitCode === null) {
          try { killer.kill(); } catch {}
        }
        finish(new Error(`Process-tree cleanup timed out after ${PROCESS_TREE_KILL_TIMEOUT_MS} ms`));
      }, PROCESS_TREE_KILL_TIMEOUT_MS);
    } catch (error) {
      finish(new Error(`Unable to start process-tree cleanup: ${error.message}`));
    }
  });
}

async function terminateAllPowerShellTrees() {
  await Promise.all(Array.from(activeChildProcesses, (child) => terminateProcessTree(child)));
}

function terminateAllPowerShellTreesSync() {
  for (const child of activeChildProcesses) {
    if (!child.pid || child.exitCode !== null) continue;
    if (process.platform === "win32") {
      spawnSync(TASKKILL_EXE, ["/PID", String(child.pid), "/T", "/F"], {
        env: buildChildEnvironment(),
        windowsHide: true,
        stdio: "ignore",
        timeout: PROCESS_TREE_KILL_TIMEOUT_MS,
      });
    } else {
      try { child.kill("SIGKILL"); } catch {}
    }
  }
}

function runPowerShell(command, timeoutMs = DEFAULT_POWERSHELL_TIMEOUT_MS, handlers = {}) {
  return new Promise((resolve, reject) => {
    const child = spawnPowerShell(command);
    const stdoutDecoder = new StringDecoder("utf8");
    const stderrDecoder = new StringDecoder("utf8");
    let stdout = "";
    let stderr = "";
    let outputBytes = 0;
    let settled = false;
    let terminationError = null;
    let terminationPromise = null;
    let timeout = null;

    const settle = (error, result) => {
      if (settled) return;
      settled = true;
      if (timeout) clearTimeout(timeout);
      if (error) reject(error);
      else resolve(result);
    };

    const requestTermination = (error) => {
      if (terminationError) return;
      terminationError = error;
      if (timeout) clearTimeout(timeout);
      terminationPromise = terminateProcessTree(child);
      void terminationPromise.then(
        () => settle(terminationError),
        (cleanupError) => {
          cleanupFailure = cleanupError;
          settle(new Error(`${terminationError.message}; cleanup failed: ${cleanupError.message}`));
        },
      );
    };

    timeout = setTimeout(() => {
      if (!settled) requestTermination(new Error(`PowerShell operation timed out after ${timeoutMs} ms`));
    }, timeoutMs);

    const collectText = (target, text, handler) => {
      if (terminationError) return target;
      try {
        handler?.(text);
      } catch (error) {
        requestTermination(error);
      }
      return target + text;
    };

    const collect = (target, chunk, handler, decoder) => {
      if (terminationError) return target;
      outputBytes += chunk.length;
      if (outputBytes > MAX_PROCESS_OUTPUT_BYTES) {
        requestTermination(new Error(`PowerShell output exceeded ${MAX_PROCESS_OUTPUT_BYTES} bytes`));
        return `${target}\n[output limit exceeded]`;
      }
      return collectText(target, decoder.write(chunk), handler);
    };

    child.stdout.on("data", (chunk) => { stdout = collect(stdout, chunk, handlers.onStdout, stdoutDecoder); });
    child.stderr.on("data", (chunk) => { stderr = collect(stderr, chunk, handlers.onStderr, stderrDecoder); });
    child.once("error", (error) => {
      if (settled) return;
      if (child.pid && child.exitCode === null) requestTermination(error);
      else settle(error);
    });
    child.once("close", (code) => {
      if (settled) return;
      stdout = collectText(stdout, stdoutDecoder.end(), handlers.onStdout);
      stderr = collectText(stderr, stderrDecoder.end(), handlers.onStderr);
      if (!terminationError) settle(null, { stdout, stderr, code: Number.isInteger(code) ? code : 1 });
    });
  });
}

function normalizeWindowsInfo(info) {
  if (!info || typeof info !== "object") throw new Error("Windows version detection returned no operating system data");
  const caption = String(info.Caption || "").trim();
  const version = String(info.Version || "").trim();
  const buildNumber = String(info.BuildNumber || "").trim();
  if (!caption || !version || !/^\d+$/.test(buildNumber)) {
    throw new Error("Windows version detection returned incomplete operating system data");
  }
  return {
    caption,
    version,
    buildNumber,
    displayName: `${caption} ${version} (Build ${buildNumber})`,
  };
}

async function detectRuntimeInfo() {
  if (process.platform !== "win32") throw new Error("Windows runtime detection is only available on Windows");
  const command = [
    "$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false);",
    "$identity = [Security.Principal.WindowsIdentity]::GetCurrent()",
    "$principal = [Security.Principal.WindowsPrincipal]::new($identity)",
    "$os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop",
    "$result = [ordered]@{",
    "Administrator = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)",
    "UserSid = $identity.User.Value",
    "CommonApplicationData = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)",
    "OperatingSystem = [ordered]@{ Caption = [string]$os.Caption; Version = [string]$os.Version; BuildNumber = [string]$os.BuildNumber; ProductType = [int]$os.ProductType }",
    "}",
    "[Console]::Out.Write(($result | ConvertTo-Json -Depth 4 -Compress))",
  ].join("\n");
  const result = await runPowerShell(command, 30_000);
  if (result.code !== 0) throw new Error(result.stderr || result.stdout || "Windows runtime detection failed");
  let parsed;
  try {
    parsed = JSON.parse(result.stdout.trim());
  } catch {
    throw new Error("Windows runtime detection returned invalid JSON");
  }
  return {
    administrator: parsed.Administrator === true,
    userSid: parsed.UserSid,
    commonApplicationData: String(parsed.CommonApplicationData || "").trim(),
    operatingSystem: parsed.OperatingSystem,
  };
}

function mutationsEnabled() {
  return IS_PACKAGED
    && !TEST_MODE
    && runtimeState.state === "ready"
    && runtimeState.administrator
    && runtimeState.secureRuntime
    && runtimeState.supportedWindows11
    && cleanupFailure === null;
}

function getRuntimePayload() {
  return {
    state: runtimeState.state,
    administrator: runtimeState.administrator,
    secureRuntime: runtimeState.secureRuntime,
    supportedWindows11: runtimeState.supportedWindows11,
    mutationsEnabled: mutationsEnabled(),
    packageVersion: PACKAGE_VERSION,
    windows: runtimeState.windows,
    ...(runtimeState.quickRestoration ? { quickRestoration: runtimeState.quickRestoration } : {}),
    ...(runtimeState.error ? { error: runtimeState.error } : {}),
  };
}

function initializeRuntime(options = {}) {
  if (runtimeInitialization) return runtimeInitialization;
  runtimeOptions = options;

  runtimeInitialization = (async () => {
    if (ELECTRON_PACKAGED_REQUESTED && !ELECTRON_RESOURCES_DIR) {
      throw new Error("Electron packaged runtime resources are unavailable");
    }
    if (TEST_MODE && options.dataDirectory) {
      if (!path.isAbsolute(options.dataDirectory)) throw new Error("Test runtime data directory must be absolute");
      CONFIG_DIR = path.resolve(options.dataDirectory);
    }

    const detected = TEST_MODE
      ? (options.runtimeInfo || { administrator: false, commonApplicationData: "", operatingSystem: null })
      : await detectRuntimeInfo();
    const windows = detected.operatingSystem ? normalizeWindowsInfo(detected.operatingSystem) : null;
    const supportedWindows11 = detected.operatingSystem ? isWindows11Workstation(detected.operatingSystem) : false;
    let secureRuntime = false;
    let quickRestoration = null;
    runtimeState = {
      ...runtimeState,
      administrator: detected.administrator === true,
      supportedWindows11,
      windows,
    };

    if (IS_PACKAGED) {
      if (!path.isAbsolute(detected.commonApplicationData || "")) {
        throw new Error("Unable to resolve the common application data directory");
      }
      CONFIG_DIR = path.resolve(detected.commonApplicationData, "Win11Optimizer-Protected");
      await ensureSecureRuntimeDirectory(CONFIG_DIR, detected.administrator === true, true);
      SCRIPTS_DIR = await extractPackagedScripts(
        path.join(ELECTRON_RESOURCES_DIR, "scripts"),
        path.join(CONFIG_DIR, "runtime"),
        detected.administrator === true,
      );
      secureRuntime = true;
      if (supportedWindows11) quickRestoration = await recoverQuickOptimizationAtStartup();
    } else {
      await fs.promises.mkdir(CONFIG_DIR, { recursive: true });
    }

    runtimeState = {
      state: "ready",
      userSid: detected.userSid,
      administrator: detected.administrator === true,
      secureRuntime,
      supportedWindows11,
      windows,
      quickRestoration,
      error: null,
    };
    return getRuntimePayload();
  })().catch((error) => {
    runtimeState = {
      ...runtimeState,
      state: "error",
      secureRuntime: false,
      error: error.message || "Runtime initialization failed",
    };
    throw error;
  });

  return runtimeInitialization;
}

async function retryRuntimeInitialization() {
  if (runtimeState.state === "error") {
    runtimeInitialization = null;
    runtimeState = { ...runtimeState, state: "initializing", secureRuntime: false, error: null };
  }
  try {
    await initializeRuntime(runtimeOptions);
  } catch {
    // Return the current failure through the same runtime payload as the GET endpoint.
  }
  return getRuntimePayload();
}

async function awaitRuntimeReady() {
  try {
    await initializeRuntime();
  } catch {
    throw new HttpError(503, runtimeState.error || "Runtime initialization failed");
  }
  if (runtimeState.state !== "ready") throw new HttpError(503, "Runtime initialization is not ready");
}

function runSingleFlight(key, task) {
  const current = inFlightTasks.get(key);
  if (current) return current;

  const promise = Promise.resolve().then(task).finally(() => {
    if (inFlightTasks.get(key) === promise) inFlightTasks.delete(key);
  });
  inFlightTasks.set(key, promise);
  return promise;
}

function runPS(script, args = [], timeoutMs) {
  return runPowerShell(buildScriptCommand(script, args), timeoutMs);
}

async function recoverQuickOptimizationAtStartup() {
  try {
    const entries = await fs.promises.readdir(CONFIG_DIR, { withFileTypes: true });
    if (!entries.some((entry) => entry.isFile() && /^quick-optimization-[0-9a-f-]{36}\.json\.recovery$/i.test(entry.name))) return null;
    const result = await runPS(path.join(SCRIPTS_DIR, "quick-optimize.ps1"), ["-RecoverOnly"], 20_000);
    if (result.stderr.trim()) console.error("[quick-optimize recovery]", result.stderr.trim());
    if (result.code !== 0 || result.stdout.length > MAX_QUICK_OPTIMIZE_REPORT_BYTES) {
      throw new Error("The recovery worker did not return a valid status");
    }
    const status = parseQuickRecoveryStatus(result.stdout, ["restored", "restore-failed", "nothing-to-restore", "deferred"]);
    if (status.outcome === "nothing-to-restore") return null;
    // Retain the startup report in the same log surface as interactive quick optimization.
    const operation = beginOperation("quick-optimize", "Checking pending quick optimization restoration...");
    if (operation) {
      if (result.stderr.trim()) appendLog(`[ERR] ${result.stderr.trim().slice(0, 4096)}`);
      const failed = status.outcome === "restore-failed";
      const message = `Startup restoration: ${status.outcome}`;
      appendLog(message);
      finishOperation(operation, failed ? 1 : 0, message, { restoration: status });
      return { ...status, operationId: operation.id };
    }
    return status;
  } catch (error) {
    console.error("[quick-optimize recovery]", error);
    const operation = beginOperation("quick-optimize", "Checking pending quick optimization restoration...");
    if (operation) {
      appendLog(`[ERR] ${error.message}`);
      finishOperation(operation, 1, "Startup restoration could not be verified");
      return { outcome: "restore-failed", remaining: [], operationId: operation.id };
    }
    return { outcome: "restore-failed", remaining: [] };
  }
}

const QUICK_OPTIMIZE_MESSAGES = new Map([
  ["applied", "Temporary background process adjustments applied"],
  ["reclaimed", "Active memory reclamation completed"],
  ["no-pressure", "CPU and memory scheduling conditions were not met"],
  ["no-eligible-process", "No eligible background process found"],
  ["no-applicable-adjustment", "No scheduling change could be applied to the eligible background processes"],
  ["sample-unavailable", "System load or application activity could not be fully sampled"],
  ["failed", "Quick optimization failed"],
]);

const MEMORY_PRESSURE_LEVELS = ["normal", "warning", "high", "unknown"];
const PHYSICAL_PRESSURE_REASONS = {
  normal: ["available"],
  warning: ["windows-low", "near-threshold-page-activity"],
  high: ["usage-above-half"],
  unknown: ["sample-incomplete"],
};

function isNullableQuickMetric(value) {
  return value === null || (Number.isFinite(value) && value >= 0);
}

function isQuickMemoryDiagnostics(memory, memoryPressure, coverage) {
  return memory && MEMORY_PRESSURE_LEVELS.includes(memory.physicalLevel)
    && PHYSICAL_PRESSURE_REASONS[memory.physicalLevel].includes(memory.physicalReason)
    && (memory.physicalLevel === "high") === memoryPressure
    && MEMORY_PRESSURE_LEVELS.includes(memory.commitLevel)
    && [
      memory.totalBytes, memory.availableBytes, memory.previousAvailableBytes, memory.availableRatio,
      memory.thresholdBytes, memory.recoveryThresholdBytes,
      memory.pagesInputPerSecond, memory.pagesOutputPerSecond, memory.commitChargeBytes, memory.commitLimitBytes, memory.commitUsageRatio,
      memory.fileCacheResidentBytes, memory.standbyBytes, memory.nonpagedBytes,
    ].every(isNullableQuickMetric)
    && !(memory.availableRatio > 1)
    && (memory.lowMemory === null || typeof memory.lowMemory === "boolean")
    && (memory.commitHeadroomBytes === null || Number.isFinite(memory.commitHeadroomBytes))
    && (memory.eligibleProcessCount === null || (memoryPressure && coverage
      && Number.isSafeInteger(memory.eligibleProcessCount) && memory.eligibleProcessCount >= 0
      && memory.eligibleProcessCount <= coverage.eligible));
}

function isQuickMemoryReclaim(reclaim) {
  const validSample = (sample) => sample && [sample.availableBytes, sample.commitChargeBytes, sample.fileCacheResidentBytes]
    .every(isNullableQuickMetric);
  return reclaim && Number.isInteger(reclaim.trimAttempts) && reclaim.trimAttempts >= 0 && reclaim.trimAttempts <= 3
    && ["not-needed", "not-confirmed", "flushed", "failed"].includes(reclaim.fileCache)
    && Array.isArray(reclaim.trimmed) && reclaim.trimmed.length <= reclaim.trimAttempts
    && reclaim.trimmed.every((entry) => entry && typeof entry.name === "string" && entry.name.length > 0
      && Number.isSafeInteger(entry.pid) && entry.pid > 0)
    && new Set(reclaim.trimmed.map(({ pid }) => pid)).size === reclaim.trimmed.length
    && validSample(reclaim.before)
    && (reclaim.after === null || validSample(reclaim.after))
    && (reclaim.followUp === null || (reclaim.after !== null && validSample(reclaim.followUp)));
}

function formatQuickMemoryMiB(bytes) {
  return bytes == null ? "unknown" : `${(bytes / 1024 ** 2).toFixed(1)} MiB`;
}

function describeQuickMemoryDiagnostics(memory) {
  const size = formatQuickMemoryMiB;
  const ratio = (value) => value === null ? "unknown" : `${(value * 100).toFixed(1)}%`;
  return [
    `Physical memory ${memory.physicalLevel} (${memory.physicalReason}). Available ${size(memory.previousAvailableBytes)} → ${size(memory.availableBytes)} of ${size(memory.totalBytes)} (${ratio(memory.availableRatio)}), usage > 50% when available below ${size(memory.thresholdBytes)}, recovery ${size(memory.recoveryThresholdBytes)}.`,
    `Windows low memory ${memory.lowMemory ?? "unknown"}, page input ${memory.pagesInputPerSecond ?? "unknown"} pages/s, page output ${memory.pagesOutputPerSecond ?? "unknown"} pages/s, eligible processes ${memory.eligibleProcessCount ?? "unknown"}.`,
    `Commit ${memory.commitLevel}. Charge ${size(memory.commitChargeBytes)} / ${size(memory.commitLimitBytes)} (${ratio(memory.commitUsageRatio)}), headroom ${size(memory.commitHeadroomBytes)}.`,
    `Resident file cache ${size(memory.fileCacheResidentBytes)}, standby ${size(memory.standbyBytes)}, nonpaged pool ${size(memory.nonpagedBytes)}.`,
  ];
}

function describeQuickMemoryReclaim(reclaim) {
  const samples = [reclaim.before, reclaim.after, reclaim.followUp];
  const series = (key) => samples.map((sample) => formatQuickMemoryMiB(sample?.[key])).join(" → ");
  const targets = reclaim.trimmed.map(({ name, pid }) => `${name} (PID ${pid})`).join(", ");
  const after = reclaim.after?.availableBytes;
  const followUp = reclaim.followUp?.availableBytes;
  const rebound = after == null || followUp == null ? null : Math.max(after - followUp, 0);
  return [
    `Working-set trims ${reclaim.trimmed.length}/${reclaim.trimAttempts}${targets ? `: ${targets}` : ""}. System file cache: ${reclaim.fileCache}.`,
    `System samples (before → after → follow-up): available RAM ${series("availableBytes")}; commit charge ${series("commitChargeBytes")}; resident file cache ${series("fileCacheResidentBytes")}. Available RAM drop at follow-up: ${formatQuickMemoryMiB(rebound)}.`,
  ];
}

async function readQuickWorkerFile(filename, limit) {
  const file = await fs.promises.open(filename, "r").catch((error) => {
    if (error.code !== "ENOENT") throw error;
    return null;
  });
  if (!file) return null;
  try {
    const buffer = Buffer.alloc(limit);
    let size = 0;
    while (size < limit) {
      const { bytesRead } = await file.read(buffer, size, limit - size, size);
      if (bytesRead === 0) break;
      size += bytesRead;
    }
    return buffer.subarray(0, size);
  } finally {
    await file.close();
  }
}

function parseQuickOptimizationResult(contents) {
  if (contents.length > MAX_QUICK_OPTIMIZE_REPORT_BYTES) throw new Error("Quick optimization worker report exceeded its size limit");
  try {
    const result = JSON.parse(contents.toString("utf8"));
    const coverage = result?.coverage;
    const validCoverage = coverage === undefined || (coverage
      && [coverage.scanned, coverage.protected, coverage.eligible].every((value) => Number.isSafeInteger(value) && value >= 0)
      && coverage.protected + coverage.eligible <= coverage.scanned);
    const validPendingRecovery = result?.reason === "pending-restoration"
      ? result.outcome === "failed" && isQuickRecoveryStatus(result.pendingRecovery, ["restore-failed"])
      : result?.reason === undefined && result?.pendingRecovery === undefined;
    const reclaim = result?.memoryReclaim;
    const reclaimSucceeded = reclaim?.trimmed?.length > 0 || reclaim?.fileCache === "flushed";
    if (QUICK_OPTIMIZE_MESSAGES.has(result?.outcome)
      && validPendingRecovery
      && result.operationId === undefined && result.restorationPending === undefined
      && isNullableQuickMetric(result.cpuPercent) && !(result.cpuPercent > 100)
      && isNullableQuickMetric(result.availableMB)
      && validCoverage
      && typeof result.memoryPressure === "boolean" && typeof result.cpuPressure === "boolean"
      && (result.memoryDiagnostics === undefined || isQuickMemoryDiagnostics(result.memoryDiagnostics, result.memoryPressure, coverage))
      && (reclaim === undefined || (result.memoryPressure && isQuickMemoryReclaim(reclaim)))
      && (result.outcome === "reclaimed" ? reclaimSucceeded : (!reclaimSucceeded || ["applied", "failed"].includes(result.outcome)))
      && Array.isArray(result.adjustments) && (coverage === undefined || result.adjustments.length <= coverage.eligible)
      && Number.isInteger(result.durationSeconds) && result.durationSeconds >= 0 && result.durationSeconds <= 45
      && result.adjustments.every((entry) => entry && typeof entry.name === "string" && entry.name.length > 0
        && Number.isSafeInteger(entry.pid) && entry.pid > 0
        && typeof entry.cpu === "boolean" && typeof entry.memory === "boolean" && (entry.cpu || entry.memory))
      && (result.outcome === "applied" ? result.adjustments.length > 0 && result.durationSeconds > 0
        : result.adjustments.length === 0 && result.durationSeconds === 0)) {
      return result;
    }
  } catch {
    // Invalid UTF-8 JSON and invalid result objects use the same error.
  }
  throw new Error("Quick optimization worker returned an invalid result");
}

async function readQuickOptimizationResult(child, reportPath, timeoutMs = QUICK_OPTIMIZE_REPORT_TIMEOUT_MS) {
  const deadline = performance.now() + timeoutMs;
  let spawnError = null;
  child.once("error", (error) => { spawnError = error; });
  for (;;) {
    if (spawnError) throw spawnError;
    const exited = child.exitCode !== null || child.signalCode !== null;
    const contents = await readQuickWorkerFile(reportPath, MAX_QUICK_OPTIMIZE_REPORT_BYTES + 1);
    if (contents) return parseQuickOptimizationResult(contents);
    if (exited) throw new Error(`Quick optimization worker exited without a report (exit code ${child.exitCode ?? "unknown"})`);
    if (performance.now() >= deadline) throw new Error("Quick optimization worker report timed out");
    await new Promise((resolve) => setTimeout(resolve, 75));
  }
}

async function cancelQuickOptimizationBeforeApply(reportPath) {
  try {
    await fs.promises.writeFile(`${reportPath}.gate`, "cancel", { encoding: "ascii", flag: "wx" });
    return true;
  } catch (error) {
    if (error.code === "EEXIST") return false;
    throw error;
  }
}

function isQuickRecoveryStatus(result, acceptedOutcomes) {
  return acceptedOutcomes.includes(result?.outcome) && Array.isArray(result.remaining)
    && (result.outcome === "restore-failed" || result.remaining.length === 0)
    && result.remaining.every((entry) => entry && typeof entry.name === "string" && entry.name.length > 0
      && Number.isSafeInteger(entry.pid) && entry.pid > 0);
}

function parseQuickRecoveryStatus(contents, acceptedOutcomes) {
  const result = JSON.parse(contents);
  if (!isQuickRecoveryStatus(result, acceptedOutcomes)) throw new Error("Invalid quick restoration report");
  return result;
}

async function readQuickRestorationStatus(reportPath) {
  const contents = await readQuickWorkerFile(`${reportPath}.restore`, MAX_QUICK_OPTIMIZE_REPORT_BYTES + 1);
  if (!contents || contents.length > MAX_QUICK_OPTIMIZE_REPORT_BYTES) throw new Error("Missing or oversized quick restoration report");
  const result = parseQuickRecoveryStatus(contents.toString("utf8"), ["restored", "restore-failed"]);
  if (result.memoryRelieved !== undefined && result.memoryRelieved !== true) throw new Error("Invalid quick restoration report");
  return result;
}

function spawnQuickOptimizationWorker(script, reportPath) {
  const command = [
    "$ErrorActionPreference = 'Stop';",
    "$ProgressPreference = 'SilentlyContinue';",
    "try {",
    `& ${quotePowerShell(script)} -OwnerProcessId ${process.pid} -ReportPath ${quotePowerShell(reportPath)};`,
    `} catch { [IO.File]::AppendAllText(${quotePowerShell(`${reportPath}.log`)}, $_.Exception.Message + [Environment]::NewLine); exit 1 };`,
  ].join(" ");
  return spawn(POWERSHELL_EXE, [
    "-ExecutionPolicy", "Bypass", "-NoProfile", "-NonInteractive", "-EncodedCommand", encodePowerShell(command),
  ], {
    env: buildChildEnvironment(CONFIG_DIR),
    windowsHide: true,
    stdio: "ignore",
  });
}

async function runQuickOptimization(operation, spawnWorker = spawnQuickOptimizationWorker) {
  const script = path.join(SCRIPTS_DIR, "quick-optimize.ps1");
  const reportPath = path.join(CONFIG_DIR, `quick-optimization-${operation.id}.json`);
  const diagnosticPath = `${reportPath}.log`;
  const child = spawnWorker(script, reportPath);
  const status = execState;
  const worker = { reportPath, reported: false };
  quickOptimizationWorker = worker;
  const closed = new Promise((resolve) => child.once("close", resolve));
  let keepCancellationGate = false;
  let diagnosticOffset = 0;
  const recordDiagnostics = async () => {
    try {
      const contents = await readQuickWorkerFile(diagnosticPath, 4_096);
      if (!contents || contents.length <= diagnosticOffset) return;
      const messages = contents.subarray(diagnosticOffset).toString("utf8").trim();
      diagnosticOffset = contents.length;
      if (!messages) return;
      console.error("[quick-optimize worker]", messages);
      appendExecutionLog(status, `[ERR] ${messages}`);
    } catch (error) {
      console.error("[quick-optimize diagnostics]", error);
    }
  };
  const trackRestoration = (result) => ({ ...result, restorationPending: true });
  const report = (async () => {
    try {
      const result = await readQuickOptimizationResult(child, reportPath);
      if (result.outcome === "applied") {
        worker.reported = true;
        return trackRestoration(result);
      }
      if (result.outcome === "failed" && await pathExists(`${reportPath}.active`)) return trackRestoration(result);
      worker.reported = true;
      return result;
    } catch (error) {
      appendExecutionLog(status, `[ERR] ${error.message}`);
      let cancelled = false;
      try {
        cancelled = await cancelQuickOptimizationBeforeApply(reportPath);
      } catch (gateError) {
        appendExecutionLog(status, `[ERR] Unable to confirm quick optimization cancellation: ${gateError.message}`);
      }
      if (cancelled) {
        // The launcher may exit before a delayed PowerShell worker. Keep the cancellation decision.
        keepCancellationGate = true;
        worker.reported = true;
        await terminateProcessTree(child).catch((cleanupError) => appendExecutionLog(status, `[ERR] ${cleanupError.message}`));
        throw error;
      }
      return trackRestoration({ outcome: "failed", cpuPercent: null, availableMB: null, cpuPressure: false,
        memoryPressure: false, adjustments: [], durationSeconds: 0 });
    }
  })().finally(recordDiagnostics).then((workerResult) => {
    const result = { ...workerResult, operationId: operation.id };
    const message = QUICK_OPTIMIZE_MESSAGES.get(result.outcome);
    appendExecutionLog(status, message);
    if (result.memoryDiagnostics) appendExecutionLog(status, ...describeQuickMemoryDiagnostics(result.memoryDiagnostics));
    if (result.memoryReclaim) appendExecutionLog(status, ...describeQuickMemoryReclaim(result.memoryReclaim));
    const code = result.outcome === "failed" ? 1 : 0;
    if (result.restorationPending && activeOperation?.id === operation.id) {
      activeOperation = null;
      status.phase = "restoring";
      status.message = "Waiting for quick optimization restoration";
      status.result = { ...result, exitCode: code, restoration: { outcome: "restoring", remaining: [] } };
    } else {
      finishOperation(operation, code, message, result);
    }
    return result;
  });
  worker.completed = Promise.allSettled([report, closed]).then(async () => {
    try {
      await recordDiagnostics();
      if (status.result?.restorationPending) {
        let restoration;
        try {
          restoration = await readQuickRestorationStatus(reportPath);
        } catch (error) {
          appendExecutionLog(status, `[ERR] ${error.message}`);
          restoration = { outcome: "restore-failed", remaining: status.result.adjustments.map(({ name, pid }) => ({ name, pid })) };
        }
        const failed = restoration.outcome === "restore-failed";
        const message = failed ? "Some quick optimization adjustments could not be restored" : "Quick optimization adjustments restored";
        appendExecutionLog(status, `${failed ? "[ERR]" : "[OK]"} ${message}`);
        if (restoration.memoryRelieved) appendExecutionLog(status, "[OK] Physical memory pressure eased and the thread priority adjustments were restored");
        finishExecutionStatus(status, failed ? 1 : status.result.exitCode, message, {
          ...status.result,
          restorationPending: false,
          restoration,
        });
      }
      await Promise.allSettled(["", ".tmp", ".log", ".gate", ".active", ".active.tmp", ".restore", ".restore.tmp", ".release"]
        .filter((suffix) => suffix !== ".gate" || !keepCancellationGate)
        .map((suffix) => fs.promises.unlink(reportPath + suffix)));
    } finally {
      if (quickOptimizationWorker === worker) quickOptimizationWorker = null;
    }
  });
  child.unref();
  return report;
}

async function requestQuickRestoration(worker, timeoutMs = QUICK_RESTORE_ON_CLOSE_TIMEOUT_MS) {
  if (!worker) return;
  let timer;
  try {
    const request = fs.promises.writeFile(`${worker.reportPath}.release`, "release", { encoding: "ascii", flag: "wx" })
      .catch((error) => { if (error.code !== "EEXIST") console.error("[quick-optimize release]", error); });
    await Promise.race([
      Promise.all([request, worker.completed]),
      new Promise((resolve) => { timer = setTimeout(resolve, timeoutMs); }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

function spawnPerformanceWorker() {
  return spawn(POWERSHELL_EXE, [
    "-ExecutionPolicy", "Bypass", "-NoProfile", "-NonInteractive", "-File", path.join(SCRIPTS_DIR, "performance-monitor.ps1"),
  ], {
    env: buildChildEnvironment(CONFIG_DIR),
    windowsHide: true,
    stdio: ["pipe", "pipe", "pipe"],
  });
}

function normalizeOperationId(value) {
  if (value === undefined) return crypto.randomUUID();
  if (typeof value !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value)) {
    throw new HttpError(400, "Invalid operation id");
  }
  return value.toLowerCase();
}

function beginOperation(name, initialMessage, requestedId) {
  if (activeOperation) return null;
  const operation = { id: normalizeOperationId(requestedId), name };
  activeOperation = operation;
  execState = { operationId: operation.id, operation: name, running: true, phase: name, progress: 5, message: initialMessage, log: [], result: null };
  if (name === "quick-optimize") latestQuickExecution = execState;
  return operation;
}

function finishExecutionStatus(status, code, message, result) {
  status.running = false;
  status.phase = code === 0 ? "done" : "error";
  status.progress = code === 0 ? 100 : status.progress;
  status.message = message;
  status.result = { ...result, exitCode: code };
}

function finishOperation(operation, code, message, result = null) {
  if (!activeOperation || activeOperation.id !== operation.id) return false;
  activeOperation = null;
  finishExecutionStatus(execState, code, message, result);
  return true;
}

async function runExclusive(name, message, script, args = []) {
  const operation = beginOperation(name, message);
  if (!operation) throw new HttpError(409, `Another operation is running: ${activeOperation.name}`);
  try {
    const result = await runPS(script, args);
    appendLog(...result.stdout.split(/\r?\n/).filter(Boolean));
    if (result.stderr) appendLog(...result.stderr.split(/\r?\n/).filter(Boolean).map((line) => `[ERR] ${line}`));
    finishOperation(operation, result.code, result.code === 0 ? `${name} completed` : `${name} failed`);
    return result;
  } catch (error) {
    appendLog(`[ERR] ${error.message}`);
    finishOperation(operation, 1, `${name} failed`);
    throw error;
  }
}

async function serveStatic(req, res, url) {
  let urlPath;
  try {
    urlPath = decodeURIComponent(url.pathname);
  } catch {
    throw new HttpError(400, "Invalid URL encoding");
  }

  const relativeRequest = urlPath === "/" ? "index.html" : urlPath.replace(/^[/\\]+/, "");
  let filePath = path.resolve(UI_DIR, relativeRequest);
  if (!isPathInside(UI_DIR, filePath)) throw new HttpError(403, "Forbidden");

  try {
    const stat = await fs.promises.stat(filePath);
    if (stat.isDirectory()) filePath = path.join(filePath, "index.html");
  } catch {
    throw new HttpError(404, "Not Found");
  }

  try {
    const content = await fs.promises.readFile(filePath);
    const extension = path.extname(filePath).toLowerCase();
    const immutable = urlPath.startsWith("/_next/static/");
    res.writeHead(200, {
      ...securityHeaders(MIME[extension] || "application/octet-stream"),
      "Cache-Control": immutable ? "public, max-age=31536000, immutable" : "no-cache",
    });
    res.end(content);
  } catch {
    throw new HttpError(404, "Not Found");
  }
}

function reviewedPlanArgs({ config, reviewedItems }) {
  if (!Array.isArray(reviewedItems) || !reviewedItems.length) throw new HttpError(400, "Missing optimization review");
  const seen = new Set();
  const plan = reviewedItems.map(entry => {
    const { key, current, repair } = entry ?? {};
    if (typeof key !== "string" || !/^[a-zA-Z0-9]+\.[a-zA-Z0-9]+$/.test(key) || seen.has(key)
      || typeof repair !== "boolean" || !(current === null || typeof current === "boolean" || Number.isFinite(current)
        || (typeof current === "string" && /^[a-zA-Z0-9_-]{1,64}$/.test(current)))) {
      throw new HttpError(400, "Invalid optimization review");
    }
    seen.add(key);
    const [category, id] = key.split(".");
    const item = config.categories[category]?.items?.[id];
    if (!item || !(Object.hasOwn(item, "target") || item.execute === true)) throw new HttpError(400, "Unknown reviewed item");
    if (category === "networkOptimization" && ["optimizeDns", "disableNagle", "disableNicPowerSave"].includes(id)) {
      const guids = entry.adapterGuids;
      if (!Array.isArray(guids) || !guids.length || !guids.every(guid =>
        typeof guid === "string" && /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(guid)
        && guid !== "00000000-0000-0000-0000-000000000000")
        || new Set(guids.map(guid => guid.toLowerCase())).size !== guids.length) {
        throw new HttpError(400, "Invalid adapter review");
      }
      return { key, current, repair, adapterGuids: guids };
    }
    return { key, current, repair };
  });
  return ["-ReviewedPlan", JSON.stringify(plan)];
}

function validateSnapshotBody(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) throw new HttpError(400, "Invalid snapshot");
  if (typeof body.timestamp !== "string" || Number.isNaN(Date.parse(body.timestamp))) throw new HttpError(400, "Invalid timestamp");
  const configResult = validateConfig(body.config);
  if (!configResult.valid) throw new HttpError(400, `Invalid config: ${configResult.errors.slice(0, 3).join("; ")}`);
  const preset = body.preset === undefined ? body.config.preset : body.preset;
  if (typeof preset !== "string" || !SNAPSHOT_PRESETS.has(preset)) throw new HttpError(400, "Invalid snapshot preset");
  if (body.hardware !== undefined) {
    const hardwareErrors = [];
    validateHardware(body.hardware, hardwareErrors);
    if (hardwareErrors.length) throw new HttpError(400, `Invalid hardware: ${hardwareErrors.slice(0, 3).join("; ")}`);
  }
  return {
    timestamp: new Date(body.timestamp).toISOString(),
    preset,
    hardware: body.hardware,
    config: body.config,
  };
}

function timestampFilePart(timestamp, includeMilliseconds = true) {
  const iso = new Date(timestamp).toISOString();
  return iso.replace(/[:.]/g, "-").replace("T", "_").slice(0, includeMilliseconds ? 23 : 19);
}

function resolveChangesFile(fileName) {
  if (!CHANGES_FILE_PATTERN.test(fileName)) throw new HttpError(400, "Invalid changes file");
  const resolved = path.resolve(CONFIG_DIR, fileName);
  if (!isPathInside(CONFIG_DIR, resolved) || !fs.existsSync(resolved)) throw new HttpError(404, "Changes file not found");
  return resolved;
}

const RESTORE_SESSION_STATES = new Set(["initializing", "ready", "applying", "completed", "partiallyfailed", "backupfailed", "restorefailed", "restored"]);
const RESTORE_RECORD_STATES = new Set(["pending", "applied", "failed", "restored"]);

function hasUnrestoredManifestRecords(manifest) {
  const schemaVersion = Number(manifest?.SchemaVersion);
  const sessionState = String(manifest?.Status).toLowerCase();
  if (String(manifest?.Tool).toLowerCase() !== "win11optimizer" || !Number.isInteger(schemaVersion) || schemaVersion < 2
    || !manifest.SessionId || !RESTORE_SESSION_STATES.has(sessionState)
    || typeof manifest.CreatedAt !== "string" || !Number.isFinite(Date.parse(manifest.CreatedAt))) {
    throw new Error("Invalid change manifest metadata");
  }

  const ids = new Set();
  const sequences = new Set();
  let unrestored = false;
  const registryKey = Object.hasOwn(manifest, "RegistryChanges") ? "RegistryChanges" : "Changes";
  for (const [key, countKey] of [[registryKey, "RegistryChangeCount"], ["ServiceChanges", "ServiceChangeCount"], ["Operations", "OperationCount"]]) {
    const records = Object.hasOwn(manifest, key) ? manifest[key] : [];
    if (!Array.isArray(records) || (Object.hasOwn(manifest, countKey) && String(manifest[countKey]) !== String(records.length))) {
      throw new Error("Invalid change manifest collection");
    }
    for (const record of records) {
      const id = String(record?.Id ?? "").toLowerCase();
      const rawSequence = String(record?.Sequence ?? "").trim();
      const sequence = Number(rawSequence);
      const state = String(record?.Status).toLowerCase();
      if (!id.trim() || ids.has(id) || !/^\+?\d+$/.test(rawSequence) || sequence < 1 || sequence > 0x7fffffff
        || sequences.has(sequence) || !RESTORE_RECORD_STATES.has(state)) throw new Error("Invalid change manifest record");
      ids.add(id);
      sequences.add(sequence);
      if (state !== "restored") unrestored = true;
    }
  }
  if ((Object.hasOwn(manifest, "ChangeCount") && String(manifest.ChangeCount) !== String(ids.size))
    || (sessionState === "restored" && unrestored)) throw new Error("Inconsistent change manifest");
  return unrestored;
}

function getRestoreAvailability(dataDirectory = CONFIG_DIR, userSid = runtimeState.userSid) {
  if (!fs.existsSync(dataDirectory)) return { available: false };

  const entries = fs.readdirSync(dataDirectory, { withFileTypes: true });
  let available = false;
  let invalidCount = 0;
  for (const entry of entries) {
    if (!entry.isFile() || !CHANGES_FILE_PATTERN.test(entry.name)) continue;
    try {
      const manifest = JSON.parse(fs.readFileSync(path.join(dataDirectory, entry.name), "utf8"));
      if (![2, 3].includes(manifest?.SchemaVersion)) throw new Error("Unsupported history version");
      if (Object.hasOwn(manifest, "UserSid")) {
        const sid = manifest.UserSid;
        if (!userSid || typeof sid !== "string" || !/^S-1-(?:0|[1-9]\d*)(?:-(?:0|[1-9]\d*)){1,15}$/.test(sid)
          || sid.split("-").slice(2).some((part, index) => Number(part) > (index ? 0xffffffff : 0xffffffffffff))) {
          throw new Error("Invalid history owner");
        }
        if (sid !== userSid) continue;
      } else if (Number(manifest.SchemaVersion) === 2) {
        const records = [...(manifest.RegistryChanges ?? []), ...(manifest.Changes ?? [])];
        if (records.some(record => !/^HKLM:\\/i.test(record?.Metadata?.Path))) continue;
      } else throw new Error("Missing history owner");
      if (hasUnrestoredManifestRecords(manifest)) available = true;
    } catch {
      invalidCount++;
    }
  }

  if (invalidCount > 0) return { available: false, invalidCount, code: "INVALID_RESTORE_HISTORY" };
  return { available };
}

function respondUnavailableRestore(res, { allowEmpty = false } = {}) {
  const availability = getRestoreAvailability();
  const invalid = availability.code === "INVALID_RESTORE_HISTORY";
  if (availability.available || (allowEmpty && !invalid)) return false;
  json(res, 409, {
    success: false,
    code: invalid ? availability.code : "NO_RESTORE_RECORD",
    error: invalid ? "Optimization history could not be verified" : "No restorable optimization record was found",
  });
  return true;
}

async function handleAPI(req, res, url, monitor) {
  authorizeAPI(req);

  if (req.method === "OPTIONS") {
    res.writeHead(204, { Allow: "GET, POST, DELETE, OPTIONS" });
    res.end();
    return;
  }

  if (url.pathname === "/api/status" && req.method === "GET") {
    res.setHeader("Cache-Control", "no-store");
    const requestedOperationId = url.searchParams.get("operationId");
    const status = requestedOperationId && requestedOperationId === latestQuickExecution?.operationId ? latestQuickExecution : execState;
    if (requestedOperationId && requestedOperationId !== status.operationId) {
      throw new HttpError(409, "Operation status is no longer available");
    }
    json(res, 200, status);
    return;
  }

  if (url.pathname === "/api/runtime" && req.method === "GET") {
    json(res, 200, getRuntimePayload());
    return;
  }
  if (url.pathname === "/api/runtime/retry" && req.method === "POST") {
    if (url.search || Object.keys(await parseBody(req)).length) throw new HttpError(400, "Runtime retry does not accept parameters");
    res.setHeader("Cache-Control", "no-store");
    json(res, 200, await retryRuntimeInitialization());
    return;
  }

  if (url.pathname === "/api/hardware" && req.method === "GET") {
    await awaitRuntimeReady();
    const modulePath = path.join(SCRIPTS_DIR, "utils", "HardwareDetect.psm1");
    const command = `$ErrorActionPreference='Stop'; $OutputEncoding=[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); Import-Module -Name ${quotePowerShell(modulePath)} -Force; Get-HardwareInfo | ConvertTo-Json -Depth 5 -Compress`;
    try {
      const result = await runSingleFlight("hardware", () => runPowerShell(command, 30_000));
      if (result.code !== 0) throw new Error(result.stderr || "Hardware detection failed");
      const raw = JSON.parse(result.stdout.trim());
      json(res, 200, {
        hasSSD: raw.HasSSD ?? raw.hasSSD ?? false,
        hasHDD: raw.HasHDD ?? raw.hasHDD ?? false,
        ramGB: raw.RAMGB ?? raw.ramGB ?? 0,
        cpuCores: raw.CPUCores ?? raw.cpuCores ?? 0,
        cpuName: raw.CPUName ?? raw.cpuName ?? "Unknown",
        gpuName: raw.GPUName ?? raw.gpuName ?? "Unknown",
        gpuBrand: raw.GPUBrand ?? raw.gpuBrand ?? "Unknown",
      });
    } catch (error) {
      json(res, 503, { error: "Hardware detection failed", detail: error.message });
    }
    return;
  }

  const readPerformance = url.pathname === "/api/performance" && req.method === "GET";
  const refreshPerformance = url.pathname === "/api/performance/refresh" && req.method === "POST";
  if (readPerformance || refreshPerformance) {
    if (refreshPerformance && (url.search || Object.keys(await parseBody(req)).length)) {
      throw new HttpError(400, "Performance refresh does not accept parameters");
    }
    await awaitRuntimeReady();
    res.setHeader("Cache-Control", "no-store");
    try {
      json(res, 200, await (refreshPerformance ? monitor.refresh() : monitor.read()));
    } catch (error) {
      json(res, 503, { error: "Performance detection failed", detail: error.message });
    }
    return;
  }

  if (url.pathname === "/api/status/all" && req.method === "GET") {
    await awaitRuntimeReady();
    const modulePath = path.join(SCRIPTS_DIR, "modules", "SystemStatus.psm1");
    const command = `$ErrorActionPreference='Stop'; $OutputEncoding=[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); Import-Module -Name ${quotePowerShell(modulePath)} -Force; Get-SystemStatus | ConvertTo-Json -Depth 5 -Compress`;
    try {
      const result = await runSingleFlight("system-status", () => runPowerShell(command, 60_000));
      if (result.code !== 0) throw new Error(result.stderr || "Status detection failed");
      json(res, 200, JSON.parse(result.stdout.trim()));
    } catch (error) {
      json(res, 503, { error: "System status detection failed", detail: error.message });
    }
    return;
  }

  if (url.pathname === "/api/quick-optimize" && req.method === "POST") {
    const body = await parseBody(req);
    if (url.search || Object.keys(body).length) throw new HttpError(400, "Quick optimization does not accept parameters");
    assertMutationRuntime();
    if (!mutationsEnabled()) throw new HttpError(503, "Quick optimization requires the packaged application");
    if (quickOptimizationWorker) throw new HttpError(409, "A temporary quick optimization is still active");

    const operation = beginOperation("quick-optimize", "Checking CPU and memory pressure...");
    if (!operation) throw new HttpError(409, `Another operation is running: ${activeOperation.name}`);
    try {
      json(res, 200, await runQuickOptimization(operation));
    } catch (error) {
      appendLog(`[ERR] ${error.message}`);
      finishOperation(operation, 1, QUICK_OPTIMIZE_MESSAGES.get("failed"));
      console.error("[server]", error);
      json(res, 500, { error: error.message || "Internal server error", operationId: operation.id });
    }
    return;
  }

  const quickStatus = url.pathname.match(/^\/api\/quick-optimize\/([0-9a-f-]+)$/i);
  if (quickStatus && req.method === "GET") {
    res.setHeader("Cache-Control", "no-store");
    const result = latestQuickExecution?.result;
    if (latestQuickExecution?.operationId !== quickStatus[1] || typeof result?.restorationPending !== "boolean") {
      throw new HttpError(404, "Quick optimization restoration status is unavailable");
    }
    json(res, 200, result.restoration);
    return;
  }

  if (url.pathname === "/api/resource-action" && req.method === "POST") {
    const body = await parseBody(req);
    if (!new Set(["wslShutdown", "memReductStop"]).has(body.action)) throw new HttpError(400, "Unsupported resource action");
    assertMutationRuntime();
    const message = body.action === "wslShutdown" ? "Stopping WSL and Docker resources..." : "Stopping Mem Reduct...";
    const operation = beginOperation("resource", message, body.operationId);
    if (!operation) throw new HttpError(409, `Another operation is running: ${activeOperation.name}`);
    try {
      const result = body.action === "wslShutdown"
        ? await runNative(WSL_EXE, ["--shutdown"], 30_000)
        : await runPS(path.join(SCRIPTS_DIR, "stop-mem-reduct.ps1"), [], 30_000);
      appendLog(...result.stdout.split(/\r?\n/).filter(Boolean));
      if (result.stderr) appendLog(...result.stderr.split(/\r?\n/).filter(Boolean).map((line) => `[ERR] ${line}`));
      const successMessage = body.action === "wslShutdown" ? "WSL and Docker resources stopped" : "Mem Reduct stopped";
      const errorMessage = body.action === "wslShutdown" ? "Unable to stop WSL resources" : "Unable to stop Mem Reduct";
      finishOperation(operation, result.code, result.code === 0 ? successMessage : errorMessage);
      json(res, result.code === 0 ? 200 : 500, {
        success: result.code === 0,
        action: body.action,
        output: result.stdout,
        error: result.code === 0 ? undefined : result.stderr,
      });
    } catch (error) {
      appendLog(`[ERR] ${error.message}`);
      finishOperation(operation, 1, body.action === "wslShutdown" ? "Unable to stop WSL resources" : "Unable to stop Mem Reduct");
      throw error;
    }
    return;
  }

  if (url.pathname === "/api/optimize" && req.method === "POST") {
    const body = await parseBody(req);
    if (body.restart === true) {
      assertMutationRuntime();
      if (activeOperation) throw new HttpError(409, "Cannot restart while an operation is running");
      await new Promise((resolve, reject) => {
        const restart = spawn(SHUTDOWN_EXE, ["/r", "/t", "5", "/c", "Restarting for optimization"], {
          env: buildChildEnvironment(),
          windowsHide: true,
          stdio: "ignore",
        });
        restart.once("error", reject);
        restart.once("close", (code) => {
          if (code === 0) resolve();
          else reject(new Error(`Unable to schedule restart (exit code ${Number.isInteger(code) ? code : "unknown"})`));
        });
      });
      json(res, 200, { message: "Restart scheduled in 5 seconds" });
      return;
    }

    const validation = validateConfig(body.config);
    if (!validation.valid) throw new HttpError(400, `Invalid config: ${validation.errors.slice(0, 5).join("; ")}`);
    normalizeOperationId(body.operationId);
    assertMutationRuntime();
    const scope = reviewedPlanArgs(body);
    const operation = beginOperation("optimize", "Starting optimization...", body.operationId);
    if (!operation) throw new HttpError(409, `Another operation is running: ${activeOperation.name}`);

    const timestamp = new Date().toISOString().replace(/[:.]/g, "-");
    const configFile = path.join(CONFIG_DIR, `config_${timestamp}.json`);
    try {
      writeJsonAtomic(configFile, body.config);
      appendLog(`Configuration saved: ${configFile}`);
      const mainScript = path.join(SCRIPTS_DIR, "main.ps1");
      const processPromise = runPowerShell(
        buildScriptCommand(mainScript, ["-ConfigPath", configFile, "-AutoConfirm", "-LogDir", CONFIG_DIR, ...scope]),
        OPTIMIZE_TIMEOUT_MS,
        {
          onStdout: (text) => {
            for (const line of text.split(/\r?\n/).filter(Boolean)) {
              appendLog(line);
              if (/backup|journal/i.test(line)) {
                execState.phase = "backup";
                execState.progress = Math.max(execState.progress, 15);
                execState.message = "Creating rollback journal...";
              } else if (/hardware/i.test(line)) {
                execState.phase = "detect";
                execState.progress = Math.max(execState.progress, 20);
                execState.message = "Detecting hardware...";
              } else if (/^.*(?:===|---)/.test(line)) {
                execState.progress = Math.min(execState.progress + 5, 90);
              }
            }
          },
          onStderr: (text) => {
            appendLog(...text.split(/\r?\n/).filter(Boolean).map((line) => `[ERR] ${line}`));
          },
        },
      );
      void processPromise.then(
        (result) => {
          finishOperation(
            operation,
            result.code,
            result.code === 0 ? "Optimization completed successfully" : "Optimization failed",
            { configFile },
          );
        },
        (error) => {
          appendLog(`[ERR] ${error.message}`);
          finishOperation(operation, 1, /timed out/i.test(error.message) ? "Optimization timed out" : "Optimization failed", { configFile });
        },
      );
    } catch (error) {
      finishOperation(operation, 1, "Unable to start optimization", { configFile });
      throw error;
    }

    json(res, 202, { message: "Started", operationId: operation.id });
    return;
  }

  if (url.pathname === "/api/backup" && req.method === "POST") {
    assertMutationRuntime();
    const result = await runExclusive("backup", "Creating backup...", path.join(SCRIPTS_DIR, "backup.ps1"), ["-OutputDir", CONFIG_DIR, "-LogDir", CONFIG_DIR]);
    json(res, result.code === 0 ? 200 : 500, { success: result.code === 0, output: result.stdout, error: result.code === 0 ? undefined : result.stderr });
    return;
  }

  if (url.pathname === "/api/restore/availability" && req.method === "GET") {
    await awaitRuntimeReady();
    json(res, 200, getRestoreAvailability());
    return;
  }

  if (url.pathname === "/api/restore" && req.method === "POST") {
    const body = await parseBody(req);
    assertMutationRuntime();
    let args;
    if (body.useSystemRestore === true) {
      if (!body.changesFile && respondUnavailableRestore(res, { allowEmpty: true })) return;
      args = ["-UseSystemRestore"];
      if (body.changesFile) args.push("-ChangesJsonPath", resolveChangesFile(body.changesFile));
    } else if (body.changesFile) {
      args = ["-ChangesJsonPath", resolveChangesFile(body.changesFile)];
    } else {
      if (respondUnavailableRestore(res)) return;
      args = [];
    }
    args.push("-LogDir", CONFIG_DIR);
    const result = await runExclusive("restore", "Restoring system settings...", path.join(SCRIPTS_DIR, "restore.ps1"), args);
    json(res, result.code === 0 ? 200 : 500, { success: result.code === 0, output: result.stdout, error: result.code === 0 ? undefined : result.stderr });
    return;
  }

  if (url.pathname === "/api/uninstall" && req.method === "POST") {
    await awaitRuntimeReady();
    if (respondUnavailableRestore(res)) return;
    assertMutationRuntime();
    const result = await runExclusive("uninstall", "Removing optimizer changes...", path.join(SCRIPTS_DIR, "uninstall.ps1"), ["-Confirm", "-LogDir", CONFIG_DIR]);
    json(res, result.code === 0 ? 200 : 500, { success: result.code === 0, output: result.stdout, error: result.code === 0 ? undefined : result.stderr });
    return;
  }

  if (url.pathname === "/api/snapshots" && req.method === "GET") {
    await awaitRuntimeReady();
    const files = fs.existsSync(CONFIG_DIR)
      ? fs.readdirSync(CONFIG_DIR).filter((name) => /^pre_optimize_[\d_-]+\.json$/i.test(name))
      : [];
    const snapshots = files.map((fileName) => {
      try {
        const data = JSON.parse(fs.readFileSync(path.join(CONFIG_DIR, fileName), "utf8"));
        const hardware = data.hardware || {};
        return {
          timestamp: data.timestamp,
          preset: data.preset,
          hardwareSummary: `${hardware.gpuName || "Unknown"} / ${hardware.ramGB || "?"}GB${hardware.hasSSD ? " / SSD" : ""}`,
          fileName,
        };
      } catch {
        return null;
      }
    }).filter(Boolean).sort((left, right) => String(right.timestamp).localeCompare(String(left.timestamp)));
    json(res, 200, snapshots);
    return;
  }

  if (url.pathname === "/api/snapshot" && req.method === "POST") {
    await awaitRuntimeReady();
    const snapshot = validateSnapshotBody(await parseBody(req));
    const fileName = `pre_optimize_${timestampFilePart(snapshot.timestamp)}.json`;
    writeJsonAtomic(path.join(CONFIG_DIR, fileName), snapshot);
    json(res, 200, { success: true, fileName });
    return;
  }

  const deleteMatch = url.pathname.match(/^\/api\/snapshots\/([^/]+)$/);
  if (deleteMatch && req.method === "DELETE") {
    await awaitRuntimeReady();
    let timestamp;
    try {
      timestamp = decodeURIComponent(deleteMatch[1]);
    } catch {
      throw new HttpError(400, "Invalid snapshot timestamp");
    }
    if (Number.isNaN(Date.parse(timestamp))) throw new HttpError(400, "Invalid snapshot timestamp");
    const candidates = [
      `pre_optimize_${timestampFilePart(timestamp, true)}.json`,
      `pre_optimize_${timestampFilePart(timestamp, false)}.json`,
    ];
    const target = candidates.map((name) => path.join(CONFIG_DIR, name)).find((filePath) => fs.existsSync(filePath));
    if (!target) throw new HttpError(404, "Snapshot not found");
    fs.unlinkSync(target);
    json(res, 200, { success: true });
    return;
  }

  throw new HttpError(404, "API endpoint not found");
}

async function handleRequest(req, res, monitor) {
  const localPort = authorizeLoopbackHost(req);
  const url = new URL(req.url || "/", `http://${HOST}:${localPort}`);

  if (url.pathname.startsWith("/api/")) {
    await handleAPI(req, res, url, monitor);
    return;
  }

  await serveStatic(req, res, url);
}

function createServer(monitor = createPerformanceMonitor(spawnPerformanceWorker, terminateProcessTree)) {
  const server = http.createServer((req, res) => {
    handleRequest(req, res, monitor).catch((error) => {
      if (res.headersSent) {
        res.destroy();
        return;
      }
      const status = error instanceof HttpError ? error.status : 500;
      if (status >= 500) console.error("[server]", error);
      json(res, status, { error: error.message || "Internal server error" });
    });
  });
  return server.once("close", () => { void monitor.close().catch(error => console.error("[monitor]", error)); });
}

function openBrowser(sessionUrl) {
  if (process.platform !== "win32" || process.env.OPTIMIZER_NO_BROWSER === "1") return false;
  try {
    const opener = spawn(RUNDLL32_EXE, ["url.dll,FileProtocolHandler", sessionUrl], {
      detached: true,
      env: buildChildEnvironment(),
      windowsHide: true,
      stdio: "ignore",
    });
    opener.once("error", (error) => console.error("[browser]", error.message));
    opener.unref();
    return true;
  } catch {
    return false;
  }
}

function createCloseHandler(server, monitor) {
  let closePromise = null;
  return () => {
    if (closePromise) return closePromise;
    const closeMonitor = monitor.close();
    const closeServer = server.listening
      ? new Promise((resolve, reject) => {
        server.close((error) => error ? reject(error) : resolve());
        // A stalled local HTTP client must not keep the desktop app open.
        server.closeAllConnections();
      })
      : Promise.resolve();
    closePromise = Promise.allSettled([closeServer, closeMonitor, terminateAllPowerShellTrees(), requestQuickRestoration(quickOptimizationWorker)])
      .then((results) => {
        const errors = results.filter(({ status }) => status === "rejected").map(({ reason }) => reason);
        if (errors.length) throw new AggregateError(errors, "Unable to close all optimizer operations");
      });
    return closePromise;
  };
}

function installShutdownHandlers(server, close) {
  let shuttingDown = false;
  const terminateOnExit = () => terminateAllPowerShellTreesSync();
  const removeHandlers = () => {
    process.removeListener("SIGINT", handleSigint);
    process.removeListener("SIGTERM", handleSigterm);
    process.removeListener("exit", terminateOnExit);
  };
  const shutdown = (signal) => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log(`\n  ${signal} received. Stopping active operations...`);
    void close().then(
      () => process.exit(0),
      (error) => {
        console.error("[shutdown]", error);
        process.exit(1);
      },
    );
  };
  const handleSigint = () => shutdown("SIGINT");
  const handleSigterm = () => shutdown("SIGTERM");

  process.once("SIGINT", handleSigint);
  process.once("SIGTERM", handleSigterm);
  process.once("exit", terminateOnExit);
  server.once("close", () => {
    if (!shuttingDown) removeHandlers();
  });
}

function startServer(options = {}) {
  const listenPort = options.port === undefined ? PORT : options.port;
  if (!Number.isInteger(listenPort) || listenPort < 0 || listenPort > 65535) {
    return Promise.reject(new Error("Server port must be an integer between 0 and 65535"));
  }
  const shouldOpenBrowser = options.openBrowser !== false;
  const shouldInstallShutdownHandlers = options.installShutdownHandlers !== false;
  const monitor = createPerformanceMonitor(spawnPerformanceWorker, terminateProcessTree);
  const server = createServer(monitor);
  const close = createCloseHandler(server, monitor);

  return new Promise((resolve, reject) => {
    const handleError = (error) => reject(error);
    server.once("error", handleError);
    server.listen(listenPort, HOST, () => {
      server.removeListener("error", handleError);
      const address = server.address();
      if (!address || typeof address === "string") {
        void close();
        reject(new Error("Unable to determine the local server port"));
        return;
      }
      const actualPort = address.port;
      const sessionUrl = `http://${HOST}:${actualPort}/#session=${SESSION_TOKEN}`;
      if (shouldInstallShutdownHandlers) installShutdownHandlers(server, close);
      void initializeRuntime(options.runtime).catch((error) => console.error("[runtime]", error));

      console.log("\n  ====================================");
      console.log("   Windows 11 Gaming Optimizer");
      console.log("  ====================================");
      console.log(`\n  Listening on http://${HOST}:${actualPort}`);
      if (shouldOpenBrowser && !openBrowser(sessionUrl)) console.log(`  Open this session URL:\n  ${sessionUrl}`);
      console.log("");
      resolve({ server, port: actualPort, url: sessionUrl, sessionToken: SESSION_TOKEN, close,
        get busy() { return activeOperation !== null; },
      });
    });
  });
}

if (require.main === module) {
  void startServer().catch((error) => {
    console.error("[startup]", error);
    process.exitCode = 1;
  });
}

module.exports = {
  get CONFIG_DIR() { return CONFIG_DIR; },
  SYSTEM_ROOT,
  get HAS_ADMIN_PRIVILEGES() { return runtimeState.administrator; },
  HOST,
  buildSecureDirectoryCommand,
  cancelQuickOptimizationBeforeApply,
  IS_PACKAGED,
  PACKAGE_VERSION,
  PORT,
  POWERSHELL_EXE,
  get SCRIPTS_DIR() { return SCRIPTS_DIR; },
  SESSION_HEADER,
  SESSION_TOKEN,
  SHUTDOWN_EXE,
  WSL_EXE,
  TASKKILL_EXE,
  TEST_MODE,
  get MUTATIONS_ENABLED() { return mutationsEnabled(); },
  get SECURE_RUNTIME() { return runtimeState.secureRuntime; },
  get SUPPORTED_WINDOWS_11() { return runtimeState.supportedWindows11; },
  assertMutationCapabilities,
  beginOperation,
  buildScriptCommand,
  buildChildEnvironment,
  createCloseHandler,
  createServer,
  getRuntimePayload,
  initializeRuntime,
  isPathInside,
  isWindows11Workstation,
  normalizeWindowsInfo,
  getRestoreAvailability,
  readQuickOptimizationResult,
  readQuickRestorationStatus,
  recoverQuickOptimizationAtStartup,
  requestQuickRestoration,
  retryRuntimeInitialization,
  spawnQuickOptimizationWorker,
  resolveChangesFile,
  reviewedPlanArgs,
  runQuickOptimization,
  runPowerShell,
  runSingleFlight,
  startServer,
  terminateAllPowerShellTrees,
};
