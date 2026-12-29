import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import http from 'node:http';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { runFeedbackChecks } from './feedback-ui.mjs';
import { assertDialogOverlay } from './dialog-overlay.mjs';
import { runMotionChecks } from './motion-ui.mjs';
import { runInteractionStateChecks } from './interaction-state-ui.mjs';
const { chromium } = await import(process.env.PLAYWRIGHT_MODULE_PATH ? pathToFileURL(path.join(process.env.PLAYWRIGHT_MODULE_PATH, 'index.mjs')).href : 'playwright');

const repo = fileURLToPath(new URL('../..', import.meta.url));
const out = path.join(repo, 'ui/out');
const artifacts = path.join(repo, 'work/arinox-ui');
fs.mkdirSync(artifacts, { recursive: true });
const preset = JSON.parse(fs.readFileSync(path.join(repo, 'config/presets/conservative.json'), 'utf8'));
const packageVersion = JSON.parse(fs.readFileSync(path.join(repo, 'ui/package.json'), 'utf8')).version;
const status = Object.fromEntries(Object.entries(preset.categories).map(([category, value]) => [category,
  Object.fromEntries(Object.entries(value.items).map(([item, config]) => [item, {
    kind: Object.hasOwn(config, 'execute') ? 'command' : typeof config.target === 'boolean' ? 'boolean' : 'enum',
    currentValue: config.target ?? false, available: true, applicable: true, stateConsistent: true, description: '浏览器测试状态',
  }])),
]));
const performanceSample = {
  timestamp: '2026-12-03T10:15:30.000Z',
  cpu: { usagePercent: 36, logicalProcessors: 18 },
  memory: { availableMB: 3600, totalMB: 15900, usedMB: 12300, usagePercent: 77.4 },
  commit: { usedMB: 19200, limitMB: 41200, usagePercent: 46.6 },
  paging: { pagefileUsagePercent: 0.6, pagesPerSecond: 305, nonpagedPoolMB: 1126, pagedPoolMB: 480, modifiedMB: 72, nonpagedTrend: { minutes: 2 } },
  gpu: { name: 'NVIDIA GeForce RTX 5060 Laptop GPU', memoryUsedMB: 1500, memoryTotalMB: 8151, usagePercent: 7, temperatureC: 49, powerW: 14.8 },
  topProcesses: [
    { id: 701, name: 'Editor', workingSetMB: 1434, privateMB: 1126 },
    { id: 702, name: 'BACKGROUND-RENDER-HELPER-WITH-A-VERY-LONG-NAME', workingSetMB: 927, privateMB: 743 },
    { id: 703, name: 'TestBrowser', workingSetMB: 836, privateMB: 588 },
    { id: 704, name: 'SearchHost', workingSetMB: 724, privateMB: 504 },
    { id: 705, name: 'dwm', workingSetMB: 603, privateMB: 428 },
    { id: 706, name: 'TestWorkspace', workingSetMB: 524, privateMB: 399 },
    { id: 707, name: 'explorer', workingSetMB: 348, privateMB: 293 },
    { id: 708, name: 'System', workingSetMB: 240, privateMB: null },
  ],
};
const mime = { '.html': 'text/html', '.js': 'application/javascript', '.css': 'text/css', '.woff2': 'font/woff2', '.svg': 'image/svg+xml', '.json': 'application/json', '.ico': 'image/x-icon' };
const server = http.createServer((req, res) => {
  const file = path.resolve(out, '.' + decodeURIComponent(new URL(req.url, 'http://localhost').pathname));
  if (!file.startsWith(out + path.sep) && file !== out) { res.writeHead(403).end(); return; }
  const target = file === out ? path.join(out, 'index.html') : file;
  if (!fs.existsSync(target) || !fs.statSync(target).isFile()) { res.writeHead(404).end(); return; }
  res.writeHead(200, { 'Content-Type': mime[path.extname(target)] || 'application/octet-stream' });
  fs.createReadStream(target).pipe(res);
});

async function runDashboardChecks(page, performanceTraffic) {
  const originalViewport = page.viewportSize();
  const dashboard = page.getByRole('region', { name: '系统资源总览', exact: true });
  const workspace = page.getByRole('navigation', { name: '工作台', exact: true });
  const overview = workspace.getByRole('button', { name: '实时总览', exact: true });
  const optimization = page.getByRole('navigation', { name: '系统优化', exact: true });
  const firstCategory = optimization.getByRole('button', { name: 'Windows 更新', exact: true });
  const refresh = dashboard.getByRole('button', { name: '刷新', exact: true });
  await dashboard.getByRole('table', { name: '高占用进程', exact: true }).waitFor();
  await dashboard.getByText('72 MB', { exact: true }).waitFor();
  await dashboard.getByText('480 MB', { exact: true }).waitFor();
  await dashboard.getByText('趋势采样 2/10 分钟', { exact: true }).waitFor();
  assert.equal(await overview.getAttribute('aria-current'), 'page');
  assert.equal(await optimization.getByRole('button').count(), 14);
  await overview.focus();
  await page.keyboard.press('Tab');
  assert.equal(await firstCategory.evaluate(node => node === document.activeElement), true);
  await page.keyboard.press('Enter');
  await page.getByRole('heading', { name: 'Windows 更新', exact: true }).waitFor();
  assert.equal(await firstCategory.getAttribute('aria-current'), 'page');
  await overview.focus();
  await page.keyboard.press('Enter');
  await dashboard.waitFor();

  const geometry = () => dashboard.evaluate(node => {
    const workspace = document.querySelector('.optimizer-workspace').getBoundingClientRect();
    const actions = document.querySelector('.optimizer-actionbar').getBoundingClientRect();
    const grid = node.querySelector('.optimizer-dashboard-grid');
    const columns = node.querySelector('.optimizer-dashboard-columns');
    const largestNumericColumn = Math.max(...Array.from(node.querySelectorAll('th:not(:first-child)'), cell => cell.getBoundingClientRect().width));
    return {
      overflow: document.documentElement.scrollWidth > innerWidth,
      workspaceWidth: workspace.width,
      workspaceInset: workspace.left,
      actionInset: actions.left,
      metrics: getComputedStyle(grid).gridTemplateColumns.split(' ').length,
      columns: getComputedStyle(columns).gridTemplateColumns.split(' ').length,
      largestNumericColumn,
    };
  });
  for (const width of [1600, 1920]) {
    await page.setViewportSize({ width, height: 900 });
    const wide = await geometry();
    assert.equal(wide.overflow, false);
    assert.equal(wide.metrics, 4);
    assert.equal(wide.columns, 2);
    assert.ok(wide.largestNumericColumn <= 113);
    assert.ok(wide.workspaceWidth <= 1344 && wide.workspaceInset > 100);
    assert.ok(Math.abs(wide.actionInset - wide.workspaceInset - 24) < 2);
  }
  await page.screenshot({ path: path.join(artifacts, 'dashboard-wide-day.png'), fullPage: true });
  await page.getByRole('button', { name: '切换夜间主题' }).click();
  await page.waitForFunction(() => document.querySelector('.optimizer-theme').dataset.theme === 'night');
  await page.waitForFunction(() => document.querySelector('.optimizer-theme').dataset.themeMotion !== 'running');
  assert.equal((await geometry()).columns, 2);
  await page.screenshot({ path: path.join(artifacts, 'dashboard-wide-night.png'), fullPage: true });
  await page.setViewportSize({ width: 390, height: 844 });
  const narrow = await geometry();
  assert.equal(narrow.overflow, false);
  assert.equal(narrow.metrics, 2);
  assert.equal(narrow.columns, 1);
  assert.ok(narrow.largestNumericColumn <= 81);
  assert.equal(await optimization.evaluate(node => node.scrollWidth > node.clientWidth), true);
  await optimization.getByRole('button').last().focus();
  assert.ok(await optimization.evaluate(node => node.scrollLeft > 0));
  await overview.focus();
  await optimization.evaluate(node => { node.scrollLeft = 0; });
  await page.screenshot({ path: path.join(artifacts, 'dashboard-narrow-night.png'), fullPage: true });

  const manualRequest = page.waitForRequest(request => new URL(request.url()).pathname === '/api/performance/refresh');
  await refresh.focus();
  await page.keyboard.press('Space');
  assert.equal((await manualRequest).method(), 'POST');
  assert.equal(await refresh.getAttribute('aria-busy'), 'true');
  await page.waitForTimeout(1200);
  assert.equal(performanceTraffic.automaticDuringManual, 0);
  assert.equal(performanceTraffic.manualRequests, 1);
  const afterManual = page.waitForResponse(response => new URL(response.url()).pathname === '/api/performance');
  performanceTraffic.releaseManual();
  await dashboard.locator('time[datetime="2026-12-03T10:15:40.000Z"]').waitFor();
  await dashboard.getByText(/非分页池持续增长，最近 10 分钟/).waitFor();
  await afterManual;
  assert.equal(await refresh.getAttribute('aria-busy'), 'false');
  assert.equal(await refresh.evaluate(node => node === document.activeElement), true);

  await page.setViewportSize(originalViewport);
  await page.getByRole('button', { name: '切换日间主题' }).click();
  await firstCategory.click();
  await page.getByRole('heading', { name: 'Windows 更新', exact: true }).waitFor();
}

async function runNoticeChecks(page) {
  const quickPath = '**/api/quick-optimize';
  const operationId = '674553e4-61a9-4f7c-8fdd-5cdb1ec2ab59';
  const restorePath = `${quickPath}/${operationId}`;
  const statusPath = url => url.pathname === '/api/status';
  const gib = 1024 ** 3;
  const ampleMemory = {
    physicalLevel: 'normal', physicalReason: 'available', lowMemory: false,
    totalBytes: 16 * gib, availableBytes: 8 * gib, previousAvailableBytes: 9 * gib, availableRatio: 0.5,
    thresholdBytes: 8 * gib, recoveryThresholdBytes: 8.375 * gib,
    pagesInputPerSecond: 2400, pagesOutputPerSecond: 1400,
    commitLevel: 'normal', commitChargeBytes: 7 * gib, commitLimitBytes: 24 * gib,
    commitHeadroomBytes: 17 * gib, commitUsageRatio: 7 / 24, eligibleProcessCount: null,
    fileCacheResidentBytes: 1.5 * gib, standbyBytes: 0.75 * gib, nonpagedBytes: 0.5 * gib,
  };
  const pressuredMemory = {
    ...ampleMemory,
    physicalLevel: 'high', physicalReason: 'usage-above-half',
    availableBytes: Math.round(2.4 * gib), previousAvailableBytes: Math.round(2.45 * gib), availableRatio: 2.4 / 16,
    commitChargeBytes: Math.round(19.2 * gib), commitHeadroomBytes: Math.round(4.8 * gib), commitUsageRatio: 0.8,
    eligibleProcessCount: 1,
  };
  const tests = [
    { outcome: 'no-pressure', tone: 'info', message: '无需调整', token: '--ax-color-accent-text' },
    { outcome: 'applied', tone: 'success', message: '已临时调整 1 个后台进程', token: '--ax-color-success', eligible: 1, memoryDiagnostics: pressuredMemory },
    { outcome: 'no-applicable-adjustment', tone: 'info', message: '本次没有可应用的调整', token: '--ax-color-accent-text', eligible: 2 },
    { outcome: 'sample-unavailable', tone: 'warning', message: '负载或应用活动数据', token: '--ax-color-warning', availableMB: 8192 },
    { outcome: 'failed', tone: 'danger', message: '一键优化未完成', token: '--ax-color-danger' },
  ];
  let test;
  let restoreOutcome = 'restoring';
  let restorePolls = 0;
  let failedWithLease = false;
  const quickFixture = route => {
    assert.equal(route.request().method(), 'POST');
    if (test.httpError) return route.fulfill({ status: 500, json: { error: 'Mock worker startup failure', operationId } });
    const applied = test.outcome === 'applied';
    return route.fulfill({ json: {
      operationId,
      outcome: test.outcome,
      ...(test.eligible !== undefined ? { coverage: { scanned: 396, protected: 362, eligible: test.eligible } } : {}),
      cpuPercent: applied ? 88 : null,
      availableMB: applied || test.eligible ? 1900 : test.availableMB ?? null,
      memoryPressure: test.memoryDiagnostics ? test.memoryDiagnostics.physicalLevel === 'high' : applied || !!test.eligible,
      memoryDiagnostics: test.memoryDiagnostics,
      memoryReclaim: test.memoryReclaim,
      cpuPressure: applied,
      adjustments: applied ? [{ name: 'TestBackgroundApp', pid: 701, cpu: true, memory: true }] : [],
      durationSeconds: applied ? 45 : 0,
      ...(applied || failedWithLease ? { restorationPending: true } : {}),
    } });
  };
  const restoreFixture = route => {
    assert.equal(route.request().method(), 'GET');
    restorePolls++;
    if (restoreOutcome === 'expired') return route.fulfill({ status: 404, json: { error: 'No recent status' } });
    return route.fulfill({ json: {
      outcome: restoreOutcome,
      remaining: restoreOutcome === 'restore-failed' ? [{ name: 'TestRemainingApp', pid: 701 }] : [],
      ...(restoreOutcome === 'restored' && test.memoryDiagnostics?.physicalLevel === 'high' ? { memoryRelieved: true } : {}),
    } });
  };
  const logFixture = route => {
    const id = new URL(route.request().url()).searchParams.get('operationId');
    assert.ok(id === null || id === operationId);
    return route.fulfill({ json: id ? {
      operationId: id, operation: 'quick-optimize', running: false, phase: 'error', log: ['[ERR] Mock quick optimization failure'],
    } : {
      operation: 'optimize', running: false, phase: 'done', log: ['[OK] Newer unrelated operation'],
    } });
  };
  const viewport = page.viewportSize();
  await page.setViewportSize({ width: 1920, height: 900 });
  await page.route(quickPath, quickFixture);
  await page.route(restorePath, restoreFixture);
  await page.route(statusPath, logFixture);
  try {
    await page.getByRole('button', { name: '实时总览', exact: true }).click();
    const quick = page.locator('.optimizer-header').getByRole('button', { name: '一键优化', exact: true });
    const stopWsl = page.getByRole('button', { name: '停止 WSL / Docker', exact: true });
    const notice = page.locator('.optimizer-app-notice[data-slot="alert"]');
    const colors = [];
    for (const theme of ['day', 'night']) {
      const resultColors = [];
      await page.waitForFunction(value => document.querySelector('.optimizer-theme')?.dataset.theme === value, theme);
      await page.waitForFunction(() => document.querySelector('.optimizer-theme')?.dataset.themeMotion !== 'running');
      for (test of tests) {
        restoreOutcome = 'restoring';
        await quick.click();
        const result = notice.and(page.locator(`[data-tone="${test.tone}"]`)).filter({ hasText: test.message });
        await result.waitFor();
        const visual = await result.evaluate((node, token) => {
          const icon = node.querySelector('[data-slot="alert-icon"]');
          const probe = document.createElement('span');
          probe.style.color = `var(${token})`;
          node.appendChild(probe);
          const expected = getComputedStyle(probe).color;
          probe.remove();
          const bounds = node.getBoundingClientRect();
          const actionbar = document.querySelector('.optimizer-actionbar').getBoundingClientRect();
          return {
            expected,
            foreground: getComputedStyle(icon).color,
            tone: getComputedStyle(node).getPropertyValue('--notice-tone').trim(),
            token: getComputedStyle(node).getPropertyValue(token).trim(),
            left: Math.abs(bounds.left - actionbar.left),
            right: Math.abs(bounds.right - actionbar.right),
          };
        }, test.token);
        assert.equal(visual.tone, visual.token);
        assert.equal(visual.foreground, visual.expected);
        assert.ok(visual.left <= 2 && visual.right <= 2, 'Global notice must align with the wide actionbar');
        resultColors.push(visual.foreground);

        if (test.outcome === 'applied' && theme === 'day') {
          await result.getByText('异常结束后，下次在同一用户会话启动时会尝试恢复。', { exact: false }).waitFor();
          await result.getByText('物理内存使用率超过 50%，已达到调度条件。', { exact: false }).waitFor();
          await result.getByText('本次已临时降低线程内存优先级。', { exact: false }).waitFor();
          const details = result.locator('details');
          const summary = details.locator('summary');
          assert.equal(await details.getAttribute('open'), null);
          await summary.press('Enter');
          await details.getByText('TestBackgroundApp（PID 701）', { exact: true }).waitFor();
          await details.getByText('调度条件', { exact: true }).waitFor();
          await details.getByText('CPU 节能调度、降低线程内存优先级', { exact: false }).waitFor();
          await page.screenshot({ path: path.join(artifacts, 'notice-applied-day.png'), fullPage: true });
          await summary.press('Space');
          assert.equal(await details.getAttribute('open'), null);
        }
        if (test.outcome === 'applied') {
          assert.equal(await quick.getAttribute('aria-busy'), 'true');
          assert.equal(await stopWsl.isEnabled(), true);
          restoreOutcome = theme === 'day' ? 'restored' : 'restore-failed';
          if (theme === 'day') {
            await notice.getByText('一键优化的临时调整均已恢复。', { exact: true }).waitFor();
            await notice.getByText('内存压力已缓解，已恢复线程内存优先级。', { exact: true }).waitFor();
          } else {
            await notice.getByText('一键优化的临时调整未能全部恢复，请查看运行日志。', { exact: true }).waitFor();
            await notice.locator('summary').press('Enter');
            await notice.getByRole('list', { name: '尚未确认恢复的进程' }).getByText('TestRemainingApp（PID 701）').waitFor();
          }
          assert.equal(await quick.getAttribute('aria-busy'), 'false');
        } else {
          assert.equal(await quick.getAttribute('aria-busy'), 'false');
        }
      }
      colors.push(resultColors);
      if (theme === 'day') await page.getByRole('button', { name: '切换夜间主题' }).click();
    }
    assert.equal(colors[0].every((color, index) => color !== colors[1][index]), true);
    await page.screenshot({ path: path.join(artifacts, 'notice-failed-night.png'), fullPage: true });
    const logTrigger = notice.getByRole('button', { name: '查看运行日志', exact: true });
    await logTrigger.press('Enter');
    const logDialog = page.getByRole('dialog', { name: '运行日志' });
    await logDialog.getByText('一键优化', { exact: true }).waitFor();
    await logDialog.getByText('[ERR] Mock quick optimization failure', { exact: true }).waitFor();
    await page.keyboard.press('Escape');
    await logDialog.waitFor({ state: 'detached' });
    assert.equal(await logTrigger.evaluate(node => node === document.activeElement), true);
    await page.locator('.optimizer-sidebar').getByRole('button', { name: /^运行日志/ }).click();
    await logDialog.getByText('[OK] Newer unrelated operation', { exact: true }).waitFor();
    await page.keyboard.press('Escape');
    await logDialog.waitFor({ state: 'detached' });

    test = { outcome: 'no-applicable-adjustment', eligible: 2 };
    await quick.click();
    await notice.getByText('已找到符合条件的后台进程，本次没有可应用的调整。', { exact: true }).waitFor();
    await notice.locator('summary').press('Enter');
    await notice.getByText('扫描进程', { exact: true }).waitFor();
    await notice.getByText('396', { exact: true }).waitFor();
    await notice.getByText('符合调度条件', { exact: true }).waitFor();
    assert.equal(await quick.getAttribute('aria-busy'), 'false');

    test = { outcome: 'no-pressure', memoryDiagnostics: {
      ...ampleMemory, commitLevel: 'high', commitChargeBytes: 24 * gib, commitUsageRatio: 1, commitHeadroomBytes: 0,
    } };
    await page.getByRole('region', { name: '系统资源总览', exact: true }).getByRole('button', { name: '一键优化', exact: true }).click();
    await notice.getByText('本次采样的可用物理内存充足。', { exact: true }).waitFor();
    await notice.getByText('系统提交额度已达到上限。', { exact: true }).waitFor();
    assert.equal(await notice.getAttribute('data-tone'), 'warning');
    assert.equal(await quick.getAttribute('aria-busy'), 'false');

    test = { outcome: 'sample-unavailable', memoryDiagnostics: {
      ...ampleMemory, physicalLevel: 'unknown', physicalReason: 'sample-incomplete',
      previousAvailableBytes: null, lowMemory: null, pagesInputPerSecond: 0, pagesOutputPerSecond: null, eligibleProcessCount: null,
    } };
    await quick.click();
    await notice.getByText('物理内存采样不完整，无法判定压力。', { exact: true }).waitFor();
    await notice.locator('summary').press('Enter');
    await notice.getByText('0 页/秒', { exact: true }).waitFor();
    assert.equal(await notice.getByText('未知', { exact: true }).count(), 3);

    test = { outcome: 'no-eligible-process', eligible: 0, memoryDiagnostics: { ...pressuredMemory, eligibleProcessCount: 0 } };
    await quick.click();
    await notice.getByText('未找到安全的内存调度目标。', { exact: false }).waitFor();

    const sample = availableBytes => ({ availableBytes, commitChargeBytes: 19 * gib, fileCacheResidentBytes: 0.5 * gib });
    const pollsBeforeReclaim = restorePolls;
    test = { outcome: 'reclaimed', eligible: 1, memoryDiagnostics: pressuredMemory, memoryReclaim: {
      trimAttempts: 2, trimmed: [{ name: 'ReclaimFixture', pid: 761 }], fileCache: 'flushed',
      before: sample(2 * gib), after: sample(3 * gib), followUp: sample(2.75 * gib),
    } };
    await quick.click();
    await notice.getByText('已执行主动内存回收。', { exact: true }).waitFor();
    await notice.locator('summary').press('Enter');
    await notice.getByRole('list', { name: '已修剪工作集的进程' }).getByText('ReclaimFixture（PID 761）').waitFor();
    await notice.getByText('已刷新', { exact: true }).waitFor();
    await notice.getByText('2.00 GiB → 3.00 GiB → 2.75 GiB', { exact: true }).waitFor();
    await notice.getByText('19.00 GiB → 19.00 GiB → 19.00 GiB', { exact: true }).waitFor();
    await notice.getByText('256.0 MiB', { exact: true }).waitFor();
    assert.equal(await quick.getAttribute('aria-busy'), 'false');
    assert.equal(restorePolls, pollsBeforeReclaim);

    test = { httpError: true };
    await quick.click();
    await notice.getByText('暂时无法完成一键优化。', { exact: true }).waitFor();
    await logTrigger.press('Enter');
    await logDialog.getByText('[ERR] Mock quick optimization failure', { exact: true }).waitFor();
    await page.keyboard.press('Escape');
    await logDialog.waitFor({ state: 'detached' });

    test = tests.at(-1);
    failedWithLease = true;
    restoreOutcome = 'restoring';
    await quick.click();
    await notice.getByText('一键优化未完成，正在等待确认临时调整已恢复。', { exact: true }).waitFor();
    assert.equal(await quick.getAttribute('aria-busy'), 'true');
    assert.equal(await stopWsl.isDisabled(), true);
    restoreOutcome = 'restored';
    await notice.getByText('一键优化未完成。已开始的临时调整均已恢复。', { exact: true }).waitFor();
    assert.equal(await logTrigger.isVisible(), true);
    assert.equal(await stopWsl.isEnabled(), true);
    restoreOutcome = 'expired';
    await quick.click();
    await notice.getByText('无法确认一键优化的恢复结果。', { exact: true }).waitFor();
    assert.equal(await quick.getAttribute('aria-busy'), 'false');

    await page.getByRole('button', { name: '切换日间主题' }).click();
  } finally {
    await page.unroute(quickPath, quickFixture);
    await page.unroute(restorePath, restoreFixture);
    await page.unroute(statusPath, logFixture);
    await page.setViewportSize(viewport);
  }
  // Drop this fixture's last alert before the other workflows inspect global feedback.
  await page.reload();
  await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: 'Windows 更新', exact: true }).click();
  await page.getByRole('heading', { name: 'Windows 更新', exact: true }).waitFor();
}

async function runStartupRestorationChecks(page, setRestoration) {
  const entry = { name: 'TestRecoveredProcess', pid: 642 };
  const pending = { name: 'TestPendingProcess', pid: 653 };
  const cases = [
    { outcome: 'restored', tone: 'success', message: '已恢复上次调度留下的临时调整。' },
    { outcome: 'restore-failed', tone: 'danger', message: '上次调度的临时调整未能全部恢复。' },
    { outcome: 'deferred', tone: 'warning', message: '上次调度的临时调整仍在等待恢复。' },
  ];
  const quickPath = '**/api/quick-optimize';
  const pendingFixture = route => route.fulfill({ json: {
    outcome: 'failed', reason: 'pending-restoration', cpuPercent: null, availableMB: null,
    memoryPressure: false, cpuPressure: false, adjustments: [], durationSeconds: 0,
    pendingRecovery: { outcome: 'restore-failed', remaining: [pending] },
  } });
  await page.route(quickPath, pendingFixture);
  try {
    for (const { outcome, tone, message } of cases) {
      setRestoration({ outcome, remaining: outcome === 'restore-failed' ? [entry] : [] });
      await page.reload();
      const notice = page.locator(`.optimizer-app-notice[data-slot="alert"][data-tone="${tone}"]`).filter({ hasText: message });
      await notice.getByText(message, { exact: true }).waitFor();
      assert.equal(await notice.getByRole('button', { name: '查看运行日志', exact: true }).count(), outcome === 'restored' ? 0 : 1);
      if (outcome === 'restore-failed') {
        await notice.locator('summary').press('Enter');
        await notice.getByRole('list', { name: '尚未确认恢复的进程' }).getByText('TestRecoveredProcess（PID 642）', { exact: true }).waitFor();
        const quick = page.locator('.optimizer-header').getByRole('button', { name: '一键优化', exact: true });
        await quick.click();
        const blockedNotice = page.locator('.optimizer-app-notice[data-slot="alert"][data-tone="danger"]')
          .filter({ hasText: '上次调度的恢复尚未完成' });
        await blockedNotice.getByText('上次调度的恢复尚未完成，已暂停新的临时调整。', { exact: true }).waitFor();
        const blockedDetails = blockedNotice.locator('details');
        if (await blockedDetails.getAttribute('open') === null) await blockedDetails.locator('summary').press('Enter');
        await blockedNotice.getByRole('list', { name: '尚未确认恢复的进程' }).getByText('TestPendingProcess（PID 653）', { exact: true }).waitFor();
        assert.equal(await quick.getAttribute('aria-busy'), 'false');
      }
    }
  } finally {
    setRestoration(undefined);
    await page.unroute(quickPath, pendingFixture);
  }
  await page.reload();
  await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: 'Windows 更新', exact: true }).click();
  await page.getByRole('heading', { name: 'Windows 更新', exact: true }).waitFor();
}

async function observeExit(page) {
  await page.waitForFunction(() => document.querySelector('dialog')?.dataset.motionState === 'open');
  await page.evaluate(() => {
    const dialog = document.querySelector('dialog');
    const original = dialog.textContent;
    window.__exitTrace = { start: performance.now(), closing: false, contentStable: true };
    window.__exitObserver = new MutationObserver(records => {
      for (const record of records) {
        if (record.target === dialog && dialog.dataset.motionState === 'closing') {
          window.__exitTrace.closing = true;
          window.__exitTrace.contentStable &&= dialog.textContent === original;
        }
        if ([...record.removedNodes].includes(dialog)) {
          window.__exitTrace.elapsed = performance.now() - window.__exitTrace.start;
          window.__exitTrace.removedPhase = dialog.dataset.motionState;
        }
      }
    });
    window.__exitObserver.observe(document.body, { subtree: true, childList: true, attributes: true, attributeFilter: ['data-motion-state', 'inert'] });
  });
}
async function assertExit(page, label) {
  await page.locator('dialog').waitFor({ state: 'detached' });
  const trace = await page.evaluate(() => { window.__exitObserver.disconnect(); return window.__exitTrace; });
  assert.equal(trace.closing, true, label + ': component must enter closing');
  assert.equal(trace.contentStable, true, label + ': payload must remain during exit');
  assert.ok(trace.elapsed >= 120, label + ': exit must use milliseconds, got ' + trace.elapsed);
  return trace;
}

(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const browser = await chromium.launch(process.env.EDGE_EXECUTABLE_PATH ? { executablePath: process.env.EDGE_EXECUTABLE_PATH, headless: true } : { channel: 'msedge', headless: true });
  try {
    const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, acceptDownloads: true });
    const page = await context.newPage();
    page.setDefaultTimeout(15000);
    const errors = [], failedAssets = [], writes = [];
    const performanceTraffic = { manualRequests: 0, automaticDuringManual: 0, releaseManual: null };
    let currentPerformance = performanceSample, quickRestoration;
    let operationId, running = false, mutationsEnabled = true, failStatus = false, statusRequests = 0;
    page.on('pageerror', error => errors.push(error.message));
    page.on('response', response => { if (response.status() >= 400 && !response.url().includes('/api/')) failedAssets.push(response.url()); });
    const fixtureAPI = async route => {
      const req = route.request(), url = new URL(req.url());
      let data;
      if (req.method() !== 'GET' && url.pathname !== '/api/performance/refresh') writes.push(url.pathname);
      switch (url.pathname) {
        case '/api/hardware': data = { hasSSD: true, hasHDD: false, ramGB: 32, cpuCores: 16, cpuName: 'Test processor · 16 cores', gpuName: 'Test graphics adapter', gpuBrand: 'Unknown' }; break;
        case '/api/runtime': data = { state: 'ready', administrator: true, secureRuntime: true, supportedWindows11: true, mutationsEnabled, packageVersion, windows: { caption: 'Windows 11 Pro', version: '10.0', buildNumber: '26100' }, quickRestoration }; break;
        case '/api/status/all':
          statusRequests++;
          if (failStatus) { await route.fulfill({ status: 500, contentType: 'application/json', body: JSON.stringify({ error: 'Simulated status failure' }) }); return; }
          data = status; break;
        case '/api/restore/availability': data = { available: true }; break;
        case '/api/performance':
          if (performanceTraffic.releaseManual) performanceTraffic.automaticDuringManual++;
          data = currentPerformance;
          break;
        case '/api/performance/refresh':
          performanceTraffic.manualRequests++;
          await new Promise(resolve => { performanceTraffic.releaseManual = resolve; });
          performanceTraffic.releaseManual = null;
          currentPerformance = { ...performanceSample, timestamp: '2026-12-03T10:15:40.000Z',
            paging: { ...performanceSample.paging, nonpagedTrend: { minutes: 10, deltaMB: 180, rises: 9, warning: true } } };
          data = currentPerformance;
          break;
        case '/api/snapshot': data = { success: true }; break;
        case '/api/optimize': operationId = req.postDataJSON().operationId; running = true; data = { operationId }; break;
        case '/api/status': data = { operationId, operation: 'optimize', running, phase: running ? 'applying' : 'done', progress: running ? 35 : 100, log: ['[OK] Mocked UI operation only'], result: running ? null : { exitCode: 0 } }; break;
        default: throw new Error('Unexpected API: ' + url.pathname);
      }
      await route.fulfill({ contentType: 'application/json', body: JSON.stringify(data) });
    };
    await page.route('**/api/**', fixtureAPI);
    await page.goto(`http://127.0.0.1:${server.address().port}`);
    await page.getByRole('heading', { name: '系统资源总览', exact: true }).waitFor();
    await page.getByRole('button', { name: '当前预设：当前系统状态' }).waitFor({ state: 'visible' });
    await page.waitForFunction(() => !document.querySelector('main').getAttribute('aria-busy') || document.querySelector('main').getAttribute('aria-busy') === 'false');
    await page.evaluate(() => document.fonts.ready);
    await runDashboardChecks(page, performanceTraffic);
    console.log('Dashboard passed: independent keyboard navigation, 1600–1920 px layout, day/night, 390 px scroll, manual refresh pauses automatic polling');
    await runNoticeChecks(page);
    await runStartupRestorationChecks(page, result => { quickRestoration = result; });
    console.log('Notices passed: quick optimization tones, Arinox colors, wide alignment, disclosure, and log focus return');
    if (!process.env.ARINOX_NEW_ONLY) {
    const metrics = () => page.evaluate(() => ({ overflow: document.documentElement.scrollWidth > innerWidth, background: getComputedStyle(document.querySelector('.optimizer-theme')).backgroundColor, radius: getComputedStyle(document.querySelector('.ax-button')).borderRadius, font: getComputedStyle(document.querySelector('h1')).fontFamily }));
    const day = await metrics();
    assert.equal(day.overflow, false); assert.equal(day.radius, '11px');
    assert.match(day.font, /Newsreader/);
    await page.screenshot({ path: path.join(artifacts, 'desktop-day.png'), fullPage: true });
    await page.getByRole('button', { name: '切换夜间主题' }).click();
    await page.waitForFunction(() => document.querySelector('.optimizer-theme').dataset.theme === 'night');
    await page.waitForFunction(() => document.querySelector('.optimizer-theme').dataset.themeMotion !== 'running');
    const night = await metrics(); assert.notEqual(day.background, night.background);
    await page.screenshot({ path: path.join(artifacts, 'desktop-night.png'), fullPage: true });
    await page.getByRole('button', { name: '切换日间主题' }).click();

    // Presets require confirmation; Escape must return focus to their trigger.
    const balanced = page.getByRole('button', { name: '平衡预设：性能与稳定兼顾' });
    await balanced.click();
    await page.locator('dialog[open]').waitFor();
    await page.waitForFunction(() => document.querySelector('dialog')?.dataset.motionState === 'open');
    await page.keyboard.press('Tab');
    assert.equal(await page.evaluate(() => document.querySelector('dialog').contains(document.activeElement)), true);
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal(await balanced.evaluate(node => node === document.activeElement), true);
    await balanced.click();
    await page.locator('dialog').getByRole('button', { name: '应用预设', exact: true }).click();
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal(await balanced.getAttribute('aria-pressed'), 'true');

    // Risky switches update targets only after confirmation; cancelling preserves the value.
    const riskySwitch = page.getByRole('switch', { name: '设置Windows 自动更新目标状态' });
    assert.equal(await riskySwitch.isChecked(), true);
    await riskySwitch.click();
    await page.getByRole('dialog').waitFor();
    await page.screenshot({ path: path.join(artifacts, 'risk-dialog.png') });
    await page.getByRole('dialog').getByRole('button', { name: '取消', exact: true }).click();
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal(await riskySwitch.isChecked(), true);
    await riskySwitch.click();
    await page.getByRole('dialog').getByRole('button', { name: '确认调整', exact: true }).click();
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal(await riskySwitch.isChecked(), false);

    // A native select preserves numeric targets and the existing risk confirmation.
    const numeric = page.getByRole('combobox', { name: '设置质量更新延迟目标值' });
    assert.equal(await numeric.count(), 1);
    await numeric.selectOption('number:7');
    const risk = page.locator('dialog[open]');
    if (await risk.count()) { await page.keyboard.press('Escape'); await risk.waitFor({ state: 'detached' }); }

    const exportButton = page.getByRole('button', { name: '导出 JSON', exact: true });
    await exportButton.click();
    await page.getByRole('dialog', { name: '导出配置' }).waitFor();
    const downloadReady = page.waitForEvent('download');
    await page.getByRole('button', { name: '下载 JSON', exact: true }).click();
    assert.match((await downloadReady).suggestedFilename(), /win11-optimizer-.*\.json/);
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal(await exportButton.evaluate(node => node === document.activeElement), true);

    await page.getByRole('button', { name: '导入配置', exact: true }).click();
    await page.locator('input[type=file]').setInputFiles({ name: 'invalid.json', mimeType: 'application/json', buffer: Buffer.from('{broken') });
    await page.getByRole('dialog').getByRole('alert').waitFor();
    await page.locator('input[type=file]').setInputFiles({ name: 'preset.json', mimeType: 'application/json', buffer: fs.readFileSync(path.join(repo, 'config/presets/balanced.json')) });
    await page.locator('dialog[open]').waitFor({ state: 'detached' });

    for (const name of ['恢复设置', '撤销全部优化']) {
      await page.getByRole('button', { name, exact: true }).click();
      await page.locator('dialog[open]').waitFor();
      await page.keyboard.press('Escape');
      await page.locator('dialog[open]').waitFor({ state: 'detached' });
    }
    await page.getByRole('button', { name: '运行日志' }).click();
    await page.getByRole('log').waitFor();
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });

    // Every write is intercepted. Exercise the busy close gate without touching Windows.
    await page.getByRole('button', { name: '执行优化', exact: true }).click();
    await page.getByRole('button', { name: '开始优化', exact: true }).click();
    // The close button is already hidden while saving the snapshot, before the mock has started.
    await page.getByRole('dialog').getByText('[OK] Mocked UI operation only', { exact: true }).waitFor();
    await page.waitForFunction(() => document.querySelector('dialog[open]') && !document.querySelector('dialog[open] button[aria-label="关闭"]'));
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('dialog[open]').count(), 1);
    await page.mouse.click(2, 2);
    assert.equal(await page.locator('dialog[open]').count(), 1);
    running = false;
    await page.getByRole('dialog').getByRole('button', { name: '关闭', exact: true }).first().waitFor({ state: 'visible' });
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });

    await page.emulateMedia({ reducedMotion: 'reduce' });
    await page.setViewportSize({ width: 390, height: 844 });
    await exportButton.click();
    await page.waitForFunction(() => document.querySelector('dialog')?.dataset.motionState === 'open');
    assert.equal(await page.locator('dialog').evaluate(node => node.getBoundingClientRect().right <= innerWidth && node.getBoundingClientRect().left >= 0), true);
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal((await metrics()).overflow, false);
    await page.screenshot({ path: path.join(artifacts, 'mobile-day.png'), fullPage: true });

    // All 14 navigation entries remain reachable and update the selected category.
    const navigation = page.getByRole('navigation', { name: '系统优化' }).getByRole('button');
    assert.equal(await navigation.count(), 14);
    for (let index = 0; index < 14; index++) {
      const item = navigation.nth(index);
      await item.click();
      assert.equal(await item.getAttribute('aria-current'), 'page');
      assert.equal((await metrics()).overflow, false);
    }
    // Read-only capabilities and malformed stored configuration must still gate writes.
    mutationsEnabled = false;
    await page.reload();
    await page.getByRole('heading', { name: '系统资源总览', exact: true }).waitFor();
    assert.equal(await page.getByRole('button', { name: '执行优化', exact: true }).isDisabled(), true);
    assert.equal(await page.getByRole('button', { name: '恢复设置', exact: true }).isDisabled(), true);
    await page.evaluate(() => localStorage.setItem('win11-optimizer-config', '{original-broken-record'));
    await page.reload();
    await page.getByRole('button', { name: '放弃原配置', exact: true }).waitFor();
    assert.equal(await page.evaluate(() => localStorage.getItem('win11-optimizer-config')), '{original-broken-record');
    await page.getByRole('button', { name: '放弃原配置', exact: true }).click();
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    assert.equal(await page.evaluate(() => localStorage.getItem('win11-optimizer-config')), '{original-broken-record');
    // Repeated Current clicks must refresh, including recovery from the first failed read.
    const storedKey = await page.evaluate(() => Object.keys(localStorage).find(key => localStorage.getItem(key) === '{original-broken-record'));
    const original = fs.readFileSync(path.join(repo, 'config/presets/extreme.json'), 'utf8');
    await page.evaluate(([key, value]) => localStorage.setItem(key, value), [storedKey, original]);
    await page.reload();
    await page.getByRole('button', { name: '导出原配置', exact: true }).click();
    assert.equal(await page.getByRole('dialog').locator('pre').textContent(), original);
    await page.keyboard.press('Escape');
    await page.locator('dialog').waitFor({ state: 'detached' });
    assert.equal(await page.evaluate(key => localStorage.getItem(key), storedKey), original);
    await page.getByRole('button', { name: '放弃原配置', exact: true }).click();
    await page.getByRole('button', { name: '清除原配置', exact: true }).click();
    await page.locator('dialog').waitFor({ state: 'detached' });
    assert.equal(await page.evaluate(key => localStorage.getItem(key), storedKey), null);
    await page.evaluate(() => localStorage.removeItem('win11-optimizer-config'));
    mutationsEnabled = true;
    await page.setViewportSize({ width: 1440, height: 1000 });
    await page.reload();
    await page.waitForFunction(() => document.querySelector('main')?.getAttribute('aria-busy') === 'false');
    const current = page.getByRole('button', { name: '当前预设：当前系统状态' });
    const beforeRefresh = statusRequests;
    await Promise.all([
      page.waitForResponse(response => new URL(response.url()).pathname === '/api/status/all', { timeout: 2000 }),
      current.click(),
    ]);
    await page.waitForFunction(() => document.querySelector('main')?.getAttribute('aria-busy') === 'false');
    assert.equal(statusRequests, beforeRefresh + 1, 'Current must refresh even when already selected');

    failStatus = true;
    mutationsEnabled = false;
    await page.setViewportSize({ width: 1024, height: 720 });
    await page.reload();
    await page.getByText('系统状态读取失败，请选择“当前”重试。').waitFor();
    const logIsVisible = await page.getByRole('button', { name: '运行日志' }).evaluate(node => {
      const rect = node.getBoundingClientRect();
      const hit = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
      return rect.top >= 0 && rect.bottom <= innerHeight && !!hit && node.contains(hit);
    });
    assert.equal(logIsVisible, true, 'Log entry must remain visible at 1024x720 with error banners');
    await page.getByRole('button', { name: '运行日志' }).click();
    await page.getByRole('log').waitFor();
    await page.keyboard.press('Escape');
    await page.locator('dialog[open]').waitFor({ state: 'detached' });
    failStatus = false;
    const beforeRetry = statusRequests;
    await Promise.all([
      page.waitForResponse(response => new URL(response.url()).pathname === '/api/status/all', { timeout: 2000 }),
      current.click(),
    ]);
    await page.getByText('系统状态读取失败，请选择“当前”重试。').waitFor({ state: 'detached' });
    assert.equal(statusRequests, beforeRetry + 1, 'Current must retry a failed initial read');
    assert.equal(await page.getByRole('button', { name: '执行优化', exact: true }).isDisabled(), true);
    assert.deepEqual(errors, []); assert.deepEqual(failedAssets, []);
    assert.deepEqual(writes, ['/api/snapshot', '/api/optimize']);
    const extra = [];
    mutationsEnabled = true;
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await page.setViewportSize({ width: 1280, height: 800 });
    await page.reload();
    await page.waitForFunction(() => document.querySelector('main')?.getAttribute('aria-busy') === 'false');
    await page.evaluate(() => {
      const theme = document.querySelector('.optimizer-theme');
      theme.style.setProperty('--ax-motion-duration-base', '.2s');
      theme.style.setProperty('--ax-motion-duration-slow', '.32s');
    });
    await page.getByRole('button', { name: '导入配置', exact: true }).click();
    await observeExit(page);
    await page.getByRole('dialog').getByRole('button', { name: '取消', exact: true }).click();
    const ordinaryExit = await assertExit(page, 'Production seconds token');
    extra.push('production seconds token yields visible exit duration');

    await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: 'Windows 更新', exact: true }).click();
    await page.getByRole('switch', { name: '设置Windows 自动更新目标状态' }).click();
    await observeExit(page);
    await page.getByRole('dialog').getByRole('button', { name: '取消', exact: true }).click();
    const riskExit = await assertExit(page, 'Risk confirmation');
    assert.equal(await page.getByRole('switch', { name: '设置Windows 自动更新目标状态' }).evaluate(e => e === document.activeElement), true);
    extra.push('risk confirmation retains payload through exit and returns focus');

    await page.getByRole('button', { name: '平衡预设：性能与稳定兼顾' }).click();
    await observeExit(page);
    await page.getByRole('dialog').getByRole('button', { name: '取消', exact: true }).click();
    await assertExit(page, 'Preset confirmation');
    extra.push('preset payload retained through exit');

    await page.getByRole('button', { name: '服务优化', exact: true }).click();
    await page.locator('main').evaluate(e => { e.scrollTop = 250; });
    assert.ok(await page.locator('main').evaluate(e => e.scrollTop > 100));
    await page.getByRole('button', { name: '隐私优化', exact: true }).click();
    assert.equal(await page.locator('main').evaluate(e => e.scrollTop), 0);
    extra.push('category navigation resets the content viewport');

    const previousTheme = await page.locator('.optimizer-theme').getAttribute('data-theme');
    await page.getByRole('button', { name: /切换.*主题/ }).click();
    const savedTheme = previousTheme === 'day' ? 'night' : 'day';
    assert.equal(await page.evaluate(() => localStorage.getItem('win11-optimizer-theme')), savedTheme);
    await page.reload();
    await page.waitForFunction(value => document.querySelector('.optimizer-theme')?.dataset.theme === value, savedTheme);
    extra.push('theme preference survives reload');
    await page.evaluate(() => {
      window.__setItem = Storage.prototype.setItem;
      Storage.prototype.setItem = () => { throw new DOMException('Blocked storage', 'QuotaExceededError'); };
    });
    await page.getByRole('button', { name: /切换.*主题/ }).click();
    await page.getByText('主题未保存，仅本次会话生效', { exact: true }).waitFor();
    assert.equal(await page.locator('.optimizer-theme').getAttribute('data-theme'), previousTheme);
    await page.evaluate(() => { Storage.prototype.setItem = window.__setItem; });
    extra.push('theme storage failure keeps UI usable and reports unsaved state');

    failStatus = true;
    mutationsEnabled = false;
    await page.setViewportSize({ width: 1024, height: 720 });
    await page.evaluate(() => localStorage.setItem('win11-optimizer-config', '{isolated-broken-record'));
    await page.reload();
    await page.getByText('系统状态读取失败，请选择“当前”重试。').waitFor();
    assert.ok(await page.locator('.optimizer-navigation').evaluate(e => e.clientHeight >= 80));
    for (const label of ['安全优化', 'Windows 更新']) {
      await page.getByRole('button', { name: label, exact: true }).click();
      await page.getByRole('heading', { name: label, exact: true }).waitFor();
    }
    const accessibleLog = await page.getByRole('button', { name: '运行日志' }).evaluate(node => {
      const r = node.getBoundingClientRect();
      return node.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2));
    });
    assert.equal(accessibleLog, true);
    await page.waitForFunction(() => !document.querySelector('.optimizer-collapse[data-motion-state="opening"], .optimizer-collapse[data-motion-state="closing"], .optimizer-switch-scene.is-leaving'));
    const settled = await page.locator('.optimizer-sidebar').evaluate(sidebar => {
      const log = sidebar.querySelector('.optimizer-log-button');
      const rect = log.getBoundingClientRect();
      const bounds = sidebar.getBoundingClientRect();
      return { visible: rect.top >= bounds.top - 1 && rect.bottom <= bounds.bottom + 1,
        clickable: log.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2)),
        navigation: sidebar.querySelector('.optimizer-navigation').clientHeight };
    });
    assert.ok(settled.visible && settled.clickable && settled.navigation >= 80, JSON.stringify(settled));
    assert.equal(await page.evaluate(() => localStorage.getItem('win11-optimizer-config')), '{isolated-broken-record');
    await page.screenshot({ path: path.join(artifacts, 'combined-errors-fixed.png'), fullPage: true });
    await page.setViewportSize({ width: 390, height: 844 });
    const noticeStack = page.locator('.optimizer-app-notice[data-slot="alert"]');
    const categoriesForSmallWindow = page.getByRole('navigation', { name: '系统优化' });
    assert.ok(await noticeStack.count() >= 3);
    assert.ok(await noticeStack.and(page.locator('[data-tone="danger"]')).count() >= 2);
    assert.ok(await noticeStack.and(page.locator('[data-tone="warning"]')).count() >= 1);
    assert.ok(await noticeStack.evaluateAll(nodes => nodes.every(node => {
      const bounds = node.getBoundingClientRect();
      return bounds.left >= 0 && bounds.right <= innerWidth
        && node.scrollWidth <= node.clientWidth + 1 && node.scrollHeight <= node.clientHeight + 1;
    })), 'Notices must wrap without clipping in the narrow window');
    assert.equal((await metrics()).overflow, false);
    await page.locator('.optimizer-switch-scene.is-leaving').waitFor({ state: 'detached' });
    await page.screenshot({ path: path.join(artifacts, 'notices-narrow-combined.png'), fullPage: true });
    const lastCategory = categoriesForSmallWindow.getByRole('button', { name: '安全优化', exact: true });
    await lastCategory.press('Enter');
    await page.getByRole('heading', { name: '安全优化', exact: true }).waitFor();
    const narrowLog = page.locator('.optimizer-sidebar').getByRole('button', { name: /^运行日志/ });
    await narrowLog.press('Enter');
    await page.getByRole('dialog', { name: '运行日志' }).waitFor();
    await page.keyboard.press('Escape');
    await page.getByRole('dialog', { name: '运行日志' }).waitFor({ state: 'detached' });
    assert.equal(await narrowLog.evaluate(node => node === document.activeElement), true);
    extra.push('all categories and log reachable with readable Arinox notices at 1024 and 390 px');
    assert.deepEqual(errors, []); assert.deepEqual(failedAssets, []);
    console.log(JSON.stringify({ additionalPassed: extra, ordinaryExit, riskExit }, null, 2));
    console.log(JSON.stringify({ passed: ['day/night tokens', '11px controls', 'offline fonts', 'preset confirmation', 'risk switch cancel/confirm', 'keyboard focus return', 'native select', 'JSON export/import', 'restore/undo/log dialogs', 'busy Escape/backdrop gates', '390px layout', 'all 14 categories', 'reduced motion', 'read-only gate', 'corrupt storage preserved', 'Current repeat refresh', 'Current failed-read retry', '1024x720 error-banner log access', 'no console or asset errors'], day, night, interceptedWrites: writes }, null, 2));
    }
    mutationsEnabled = true; failStatus = false; running = false;
    const extraContext = await browser.newContext({ viewport: { width: 1440, height: 900 } });
    const extraPage = await extraContext.newPage();
    extraPage.setDefaultTimeout(15000);
    extraPage.on('pageerror', error => errors.push(error.message));
    await extraPage.route('**/api/**', fixtureAPI);
    await extraPage.goto(`http://127.0.0.1:${server.address().port}`);
    await extraPage.waitForFunction(() => document.querySelector('main')?.getAttribute('aria-busy') === 'false');
    const feedbackPassed = await runFeedbackChecks({ page: extraPage, preset });
    const dialogPassed = await assertDialogOverlay(extraPage);
    const motionPassed = await runMotionChecks(extraPage);
    const stateChecks = await runInteractionStateChecks({ page: extraPage, status, preset, finishOperation: () => { running = false; } });
    assert.deepEqual(errors, []); assert.deepEqual(failedAssets, []);
    console.log(JSON.stringify({ feedbackPassed, dialogPassed, motionPassed, statePassed: stateChecks.passed }, null, 2));
    await extraContext.close();
    await context.close();
  } catch (error) {
    for (const [index, context] of browser.contexts().entries()) {
      await context.pages()[0]?.screenshot({ path: path.join(artifacts, `failure-${index}.png`), timeout: 3000 }).catch(() => {});
    }
    throw error;
  } finally { await browser.close(); server.close(); }
})().catch(error => { console.error(error); server.close(); process.exitCode = 1; });
