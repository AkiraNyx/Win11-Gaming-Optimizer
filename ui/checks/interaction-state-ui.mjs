import assert from 'node:assert/strict';

const currentName = '当前预设：当前系统状态';
const json = data => ({ contentType: 'application/json', body: JSON.stringify(data) });
const deferred = () => {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
};

// The supplied page already blocks real APIs. Every override is removed on exit.
export async function runInteractionStateChecks({ page, status, preset, finishOperation }) {
  assert.ok(preset.categories, 'The caller must supply the isolated preset fixture');
  const passed = [], routes = [];
  const route = async (pattern, handler) => { routes.push([pattern, handler]); await page.route(pattern, handler); };
  const unroute = async (pattern, handler) => { await page.unroute(pattern, handler); routes.splice(routes.findIndex(entry => entry[1] === handler), 1); };
  const current = () => page.getByRole('button', { name: currentName, exact: true });
  const ready = () => page.waitForFunction(() => document.querySelector('main')?.getAttribute('aria-busy') === 'false');
  const focusedInside = () => page.waitForFunction(() => !!document.activeElement?.closest('dialog'));
  const closeDialog = async () => { await page.keyboard.press('Escape'); await page.locator('dialog').waitFor({ state: 'detached' }); };
  const closedLock = blocked => page.waitForFunction(value => window.__interactionCloseBlocked === value, blocked);
  const released = [];
  try {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await ready();
    await page.getByText('正在读取系统状态，请稍候…', { exact: true }).waitFor({ state: 'detached' });
    await page.evaluate(() => {
      const bridge = window.win11Optimizer;
      if (!bridge) throw new Error('Use the isolated window-counter bridge, not a real Electron window');
      const original = bridge.setCloseBlocked;
      window.__interactionOriginalCloseBlock = original;
      window.__interactionLockCalls = [];
      window.__interactionCloseBlocked = false;
      bridge.setCloseBlocked = blocked => {
        window.__interactionLockCalls.push(blocked);
        window.__interactionCloseBlocked = blocked;
        return original?.(blocked) ?? true;
      };
    });

    const statusGate = deferred(), statusCalled = deferred(); released.push(statusGate.resolve);
    const waitStatus = async request => { statusCalled.resolve(); await statusGate.promise; await request.fulfill(json(status)); };
    await route('**/api/status/all', waitStatus);
    await page.evaluate(() => {
      window.__interactionLoadingFrames = [];
      window.__interactionLoadingDone = false;
      const start = performance.now();
      function sample() {
        const banner = [...document.querySelectorAll('[role="status"]')].find(node => node.textContent.includes('正在读取系统状态，请稍候'));
        const root = banner?.closest('.optimizer-collapse');
        window.__interactionLoadingFrames.push({ t: performance.now() - start, height: root?.getBoundingClientRect().height ?? 0, full: root?.firstElementChild?.getBoundingClientRect().height ?? 0 });
        if (performance.now() - start < 500) requestAnimationFrame(sample);
        else window.__interactionLoadingDone = true;
      }
      requestAnimationFrame(sample);
    });
    await current().focus(); await page.keyboard.press('Space'); await statusCalled.promise;
    assert.equal(await current().isDisabled(), true);
    await page.waitForFunction(() => window.__interactionLoadingDone);
    const loadingFrames = await page.evaluate(() => window.__interactionLoadingFrames);
    assert.ok(loadingFrames.some(frame => frame.height > .5 && frame.height < frame.full - .5), 'The status banner must interpolate its height');
    statusGate.resolve(); await ready();
    await page.waitForFunction(() => document.activeElement?.getAttribute('aria-label') === '当前预设：当前系统状态');
    assert.equal(await current().isDisabled(), false);
    await unroute('**/api/status/all', waitStatus);
    passed.push('Current Space request disables controls, animates banner and restores focus');

    await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: /^Windows 更新/ }).click();
    await page.waitForFunction(() => document.querySelector('[data-scene-active="true"]')?.dataset.motionState === 'open');
    const unknown = Object.fromEntries(Object.entries(status).map(([category, items]) => [category,
      Object.fromEntries(Object.entries(items).map(([id, item]) => [id, { ...item, available: false, currentValue: null }])),
    ]));
    const unknownStatus = request => request.fulfill(json(unknown));
    await route('**/api/status/all', unknownStatus);
    await page.getByRole('button', { name: '同步为当前状态', exact: true }).click();
    await page.getByRole('button', { name: '关闭分类同步错误' }).waitFor();
    await ready();
    await page.getByRole('button', { name: '关闭分类同步错误' }).click();
    await page.waitForFunction(() => document.activeElement?.getAttribute('aria-label') === '当前预设：当前系统状态');
    await unroute('**/api/status/all', unknownStatus);
    await current().click(); await ready();
    passed.push('unknown category synchronization error dismisses and returns focus to Current');

    const mixed = structuredClone(status);
    Object.assign(mixed.windowsUpdate.deferQualityUpdates, { stateConsistent: false, repairable: true });
    const mixedStatus = request => request.fulfill(json(mixed));
    await route('**/api/status/all', mixedStatus);
    await current().click(); await ready();
    const execute = page.getByRole('button', { name: '执行优化', exact: true });
    const list = page.getByRole('list', { name: '本次执行清单' });
    await page.getByText('状态不一致，已跳过', { exact: true }).waitFor();
    assert.equal(await execute.isDisabled(), true);
    await page.getByRole('button', { name: '按目标修复', exact: true }).click();
    await execute.click();
    await list.getByText(/质量更新延迟.*修复不一致/).waitFor();
    assert.equal(await list.getByRole('listitem').count(), 1);
    await closeDialog();
    await page.getByRole('button', { name: '取消修复', exact: true }).click();
    await unroute('**/api/status/all', mixedStatus);
    await current().click(); await ready();
    const imported = structuredClone(preset);
    imported.categories.securityOptimization.items.optimizeDEP.target = 'AlwaysOff';
    await page.getByRole('button', { name: '导入配置', exact: true }).click();
    await page.locator('input[type=file]').setInputFiles({ name: 'custom.json', mimeType: 'application/json', buffer: Buffer.from(JSON.stringify(imported)) });
    await page.locator('dialog').waitFor({ state: 'detached' });
    await page.getByText('已自定义', { exact: true }).waitFor();
    await execute.click();
    await list.getByRole('listitem').first().getByText(/高风险.*DEP/).waitFor();
    await closeDialog();
    await current().click(); await ready();
    await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: /^存储优化/ }).click();
    const pagefile = page.getByRole('combobox', { name: '设置页面文件管理目标值', exact: true });
    await pagefile.selectOption('string:disabled');
    await page.getByRole('dialog').getByText(/关闭分页文件会删除.*提交上限/).waitFor();
    await closeDialog();
    assert.equal(await pagefile.inputValue(), 'string:systemManaged');
    await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: /^Windows 更新/ }).click();
    passed.push('disabling page files requires a high-risk confirmation and cancel retains the target');
    const offline = structuredClone(status);
    Object.assign(offline.networkOptimization.optimizeDns, { available: false, applicable: false, currentValue: null });
    const offlineStatus = request => request.fulfill(json(offline));
    await route('**/api/status/all', offlineStatus);
    await page.getByRole('button', { name: /^平衡预设/ }).click();
    await page.getByRole('button', { name: '应用预设', exact: true }).click();
    await page.locator('dialog').waitFor({ state: 'detached' });
    await current().click(); await ready();
    await unroute('**/api/status/all', offlineStatus);
    await page.getByRole('button', { name: '同步为当前状态', exact: true }).click();
    await ready();
    assert.equal(await execute.isDisabled(), true, 'Reconnecting while syncing another category must not select fallback DNS');
    passed.push('explicit mixed-state repair, imported DEP risk and offline DNS recovery');

    const p2p = page.getByRole('switch', { name: '设置P2P 更新分发目标状态', exact: true });
    await p2p.click();
    if (await page.locator('dialog').count()) {
      await page.getByRole('dialog').getByRole('button', { name: '确认调整', exact: true }).click();
      await page.locator('dialog').waitFor({ state: 'detached' });
    }
    const snapshotFailure = request => request.fulfill({ status: 500, ...json({ error: 'Isolated snapshot failure' }) });
    await route('**/api/snapshot', snapshotFailure);
    await page.getByRole('button', { name: '执行优化', exact: true }).click();
    await page.getByRole('button', { name: '开始优化', exact: true }).click();
    await page.getByRole('button', { name: '不保存快照，继续优化', exact: true }).waitFor();
    assert.equal(await list.getByRole('listitem').count(), 1);
    await focusedInside(); await closedLock(false);
    const snapshotLocks = await page.evaluate(() => window.__interactionLockCalls);
    assert.ok(snapshotLocks.includes(true) && snapshotLocks.at(-1) === false, 'Snapshot failure must release the startup close lock');
    await unroute('**/api/snapshot', snapshotFailure);
    const sent = page.waitForRequest(request => new URL(request.url()).pathname === '/api/optimize');
    await page.getByRole('button', { name: '不保存快照，继续优化', exact: true }).click();
    assert.deepEqual((await sent).postDataJSON().reviewedItems, [
      { key: 'windowsUpdate.disableP2P', current: status.windowsUpdate.disableP2P.currentValue, repair: false },
    ]);
    await page.getByRole('dialog').getByText('[OK] Mocked UI operation only', { exact: true }).waitFor();
    await page.getByRole('progressbar', { name: '优化进度' }).waitFor();
    await closedLock(true); await focusedInside();
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('dialog').evaluate(node => node.open && !node.inert), true);
    await finishOperation();
    await page.getByRole('button', { name: '重启电脑', exact: true }).waitFor();
    await closedLock(false); await focusedInside();
    await closeDialog(); await ready();
    passed.push('snapshot failure and Optimize running/done preserve focus, Escape gate and close-lock lifecycle');

    // Exercise the production timeout path without waiting five seconds per poll.
    const stalledPath = /\/api\/status\?operationId=/;
    const stalled = [];
    const hang = request => { stalled.push(request); };
    await route(stalledPath, hang);
    await page.evaluate(() => {
      window.__savedTimeout = AbortSignal.timeout;
      AbortSignal.timeout = ms => window.__savedTimeout.call(AbortSignal, ms === 5000 ? 75 : ms);
    });
    try {
      await execute.click();
      await page.getByRole('button', { name: '开始优化', exact: true }).click();
      await closedLock(true);
      await page.getByText('无法确认本次优化的最终状态', { exact: true }).waitFor({ timeout: 25000 });
      await closedLock(false);
      assert.ok(stalled.length >= 10, 'A hung status poll must not hold the close guard forever');
      await closeDialog();
    } finally {
      await page.evaluate(() => { AbortSignal.timeout = window.__savedTimeout; delete window.__savedTimeout; });
      await finishOperation();
      await unroute(stalledPath, hang);
      await Promise.allSettled(stalled.map(request => request.abort()));
    }
    passed.push('status request timeout releases the close guard and reports an unknown outcome');

    for (const operation of [
      { path: 'restore', open: '恢复设置', action: '恢复最近一次优化前设置', done: '最近一次优化记录已恢复，建议重启电脑。' },
      { path: 'uninstall', open: '撤销全部优化', action: '撤销全部优化', done: '所有尚未撤销的优化记录均已恢复，建议重启电脑。' },
    ]) {
      const gate = deferred(), called = deferred(); released.push(gate.resolve);
      const handler = async request => { called.resolve(); await gate.promise; await request.fulfill(json({ success: true })); };
      await route(`**/api/${operation.path}`, handler);
      await page.getByRole('button', { name: operation.open, exact: true }).click();
      await page.getByRole('dialog').getByRole('button', { name: operation.action, exact: true }).click();
      await called.promise; await closedLock(true); await focusedInside();
      await page.keyboard.press('Escape');
      assert.equal(await page.locator('dialog').evaluate(node => node.open && !node.inert), true);
      gate.resolve();
      await page.getByText(operation.done, { exact: true }).waitFor();
      await closedLock(false); await focusedInside();
      await closeDialog(); await ready();
      await unroute(`**/api/${operation.path}`, handler);
      passed.push(`${operation.path} deferred request blocks Escape/window close and releases after refresh`);

      const partiallyRestored = request => request.fulfill({ status: 500, ...json({ success: false }) });
      await route(`**/api/${operation.path}`, partiallyRestored);
      await page.getByRole('button', { name: operation.open, exact: true }).click();
      const action = page.getByRole('dialog').getByRole('button', { name: operation.action, exact: true });
      await action.click({ trial: true });
      const refreshed = Promise.all(['/api/status/all', '/api/restore/availability'].map(path =>
        page.waitForResponse(response => new URL(response.url()).pathname === path)));
      await action.click();
      await refreshed;
      await page.getByRole('dialog').getByText(/^(恢复|撤销)失败/).waitFor();
      await closedLock(false); await closeDialog(); await ready();
      await unroute(`**/api/${operation.path}`, partiallyRestored);
    }
    passed.push('partial restoration and undo refresh both system settings and journal availability');

    await page.getByRole('navigation', { name: '系统优化' }).getByRole('button', { name: /^启动优化/ }).click();
    const commandRow = page.locator('.optimizer-item').filter({ hasText: '启动处理器限制' });
    await commandRow.getByRole('button', { name: '执行一次', exact: true }).click();
    await page.getByRole('dialog').getByRole('button', { name: '设为待执行', exact: true }).click();
    await page.getByRole('dialog').waitFor({ state: 'detached' });
    await commandRow.getByRole('button', { name: '取消待执行', exact: true }).waitFor();
    let terminalSuccess = false, terminalId;
    const optimized = request => {
      terminalId = request.request().postDataJSON().operationId;
      return request.fulfill(json({ operationId: terminalId }));
    };
    const terminalPath = /\/api\/status\?operationId=/;
    const terminalStatus = request => request.fulfill(json({
      operationId: terminalId, operation: 'optimize', running: false, progress: 95,
      phase: terminalSuccess ? 'done' : 'error', message: 'Terminal optimizer fixture',
      log: [], result: { exitCode: terminalSuccess ? 0 : 1 },
    }));
    await route('**/api/optimize', optimized);
    await route(terminalPath, terminalStatus);
    for (terminalSuccess of [false, true]) {
      await page.getByRole('button', { name: '执行优化', exact: true }).click();
      const refreshed = Promise.all(['/api/status/all', '/api/restore/availability'].map(path =>
        page.waitForResponse(response => new URL(response.url()).pathname === path)));
      await page.getByRole('button', { name: '开始优化', exact: true }).click();
      await refreshed;
      await closedLock(false);
      await closeDialog();
      await commandRow.getByRole('button', { name: terminalSuccess ? '执行一次' : '取消待执行', exact: true }).waitFor();
    }
    await unroute('**/api/optimize', optimized);
    await unroute(terminalPath, terminalStatus);
    passed.push('partial optimization refreshes both views and clears one-shot choices only on success');

    const runtime = await page.evaluate(async () => (await fetch('/api/runtime')).json());
    for (const serviceReportedError of [false, true]) {
      const retryGate = deferred(); released.push(retryGate.resolve);
      const runtimePath = '**/api/runtime';
      const retryPath = '**/api/runtime/retry';
      let getRequests = 0, postRequests = 0;
      const getRuntime = async request => {
        assert.equal(request.request().method(), 'GET');
        if (getRequests++ === 0) {
          await request.fulfill(serviceReportedError
            ? json({ ...runtime, state: 'error', mutationsEnabled: false })
            : { status: 500, ...json({ error: 'Isolated runtime failure' }) });
          return;
        }
        if (!serviceReportedError) await retryGate.promise;
        await request.fulfill(json(runtime));
      };
      const postRuntime = async request => {
        assert.equal(request.request().method(), 'POST');
        assert.equal(request.request().postData(), null);
        postRequests++;
        await retryGate.promise;
        await request.fulfill(json({ ...runtime, state: 'initializing', mutationsEnabled: false }));
      };
      await route(runtimePath, getRuntime);
      await route(retryPath, postRuntime);
      await page.reload();
      const retry = page.getByRole('button', { name: '重新检查', exact: true });
      await retry.waitFor();
      assert.equal(postRequests, 0);
      const retryRequest = page.waitForRequest(request => new URL(request.url()).pathname === (serviceReportedError ? '/api/runtime/retry' : '/api/runtime'));
      await retry.press('Space');
      assert.equal((await retryRequest).method(), serviceReportedError ? 'POST' : 'GET');
      await page.getByRole('button', { name: /^(重新检查|正在重试)$/ }).waitFor({ state: 'detached' });
      retryGate.resolve(); await ready();
      await page.waitForFunction(() => document.activeElement?.getAttribute('aria-label') === '当前预设：当前系统状态');
      assert.equal(postRequests, serviceReportedError ? 1 : 0);
      assert.equal(getRequests, 2);
      await unroute(runtimePath, getRuntime);
      await unroute(retryPath, postRuntime);
    }
    passed.push('runtime retries GET after network failures and POST only after an explicit service error retry');
    return { passed, loadingFrames };
  } finally {
    for (const release of released) release();
    for (const [pattern, handler] of routes.reverse()) await page.unroute(pattern, handler);
    await page.evaluate(() => {
      if (window.__interactionOriginalCloseBlock && window.win11Optimizer) window.win11Optimizer.setCloseBlocked = window.__interactionOriginalCloseBlock;
      delete window.__interactionOriginalCloseBlock;
    }).catch(() => {});
  }
}
