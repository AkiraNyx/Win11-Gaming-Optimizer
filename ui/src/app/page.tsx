'use client';

import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { Loader2, Play, RefreshCw, X } from "lucide-react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { AnimatedCollapse, AnimatedSwitch } from "@/components/ui/animated-region";
import { Dialog, DialogContent, DialogFooter, DialogHeader, DialogTitle, DialogDescription } from "@/components/ui/dialog";
import { ClientOnly } from "@/components/client-only";
import { PerformanceDashboard } from "@/components/dashboard/performance-dashboard";
import { QuickOptimizationStatus } from "@/components/dashboard/quick-optimization-status";
import { Footer } from "@/components/layout/footer";
import { Header } from "@/components/layout/header";
import { Sidebar } from "@/components/layout/sidebar";
import { CategoryPanel } from "@/components/optimization/category-panel";
import { ChangeSummary } from "@/components/optimization/change-summary";
import { ExportDialog } from "@/components/optimization/export-dialog";
import { ImportDialog } from "@/components/optimization/import-dialog";
import { OptimizeDialog } from "@/components/optimization/optimize-dialog";
import { PresetSelector } from "@/components/optimization/preset-selector";
import { RestoreDialog } from "@/components/optimization/restore-dialog";
import { RuntimeLogDialog } from "@/components/optimization/runtime-log-dialog";
import { UninstallDialog } from "@/components/optimization/uninstall-dialog";
import { useHardwareDetect } from "@/hooks/use-hardware-detect";
import { useOptimizationConfig } from "@/hooks/use-optimization-config";
import { useSystemStatus } from "@/hooks/use-system-status";
import { apiFetch } from "@/lib/api";
import { categories } from "@/lib/categories";
import { countCategoryChanges, countChanges, exportToJSON, generatePresetConfig, reviewedChanges } from "@/lib/presets";
import type { ConfigPresetLevel, PresetLevel } from "@/types/optimization";
import type { QuickOptimizationRestoration, QuickOptimizationRestoreStatus, QuickOptimizationResult, QuickOptimizationState } from "@/types/performance";
import type { RestoreAvailabilityState, RuntimeCapabilities, RuntimeInitializationState } from "@/types/runtime";

const PRESET_LABELS: Record<Exclude<ConfigPresetLevel, "custom">, string> = {
  conservative: "保守",
  balanced: "平衡",
  extreme: "极致",
};

function canReceiveFocus(target: HTMLElement | null): target is HTMLElement {
  if (!target?.isConnected || target.getAttribute("aria-disabled") === "true" || target.closest("[inert],[hidden],[aria-hidden='true']") || !target.getClientRects().length) return false;
  return !(target instanceof HTMLButtonElement) || !target.disabled;
}

export default function Home() {
  const { status: liveStatus, loading: statusLoading, error: statusError, refresh: refreshStatus } = useSystemStatus();
  const [repairs, setRepairs] = useState<string[]>([]);
  const systemStatus = useMemo(() => {
    const status = { ...liveStatus };
    for (const key of repairs) {
      const [category, id] = key.split(".");
      const item = status[category]?.[id];
      if (item?.repairable && item.stateConsistent === false) {
        status[category] = { ...status[category], [id]: { ...item, repairSelected: true } };
      }
    }
    return status;
  }, [liveStatus, repairs]);
  const {
    config,
    activePreset,
    updateTarget,
    updateCommand,
    syncCategoryToCurrent,
    applyPreset,
    importConfig,
    resetExecutedCommands,
    discardStoredConfig,
    savedV2Json,
    changes,
    configError,
    categorySyncError,
    clearCategorySyncError,
    configurationLocked,
    configurationReady,
  } = useOptimizationConfig(systemStatus);
  const hardware = useHardwareDetect();
  const [activeCategory, setActiveCategory] = useState("dashboard");
  const [exportOpen, setExportOpen] = useState(false);
  const [exportSaved, setExportSaved] = useState(false);
  const [importOpen, setImportOpen] = useState(false);
  const [optimizeOpen, setOptimizeOpen] = useState(false);
  const [quickOptimization, setQuickOptimization] = useState<QuickOptimizationState>(null);
  const quickOptimizeInFlight = useRef(false);
  const quickResult = typeof quickOptimization === "object" ? quickOptimization : null;
  const activeQuickOperationId = quickResult && quickResult.outcome !== "request-error"
    && quickResult.restorationPending && !quickResult.restoration ? quickResult.operationId : undefined;
  const quickOptimizePending = quickOptimization === "pending" || (!!activeQuickOperationId && quickResult?.outcome === "failed");
  const quickOptimizeBusy = quickOptimizePending || !!activeQuickOperationId;
  const [restoreOpen, setRestoreOpen] = useState(false);
  const [runtimeLogOpen, setRuntimeLogOpen] = useState(false);
  const [runtimeLogOperationId, setRuntimeLogOperationId] = useState<string>();
  const [uninstallOpen, setUninstallOpen] = useState(false);
  const [discardConfigOpen, setDiscardConfigOpen] = useState(false);
  const [pendingPreset, setPendingPreset] = useState<Exclude<ConfigPresetLevel, "custom"> | null>(null);
  const [presetOpen, setPresetOpen] = useState(false);
  const mainRef = useRef<HTMLElement>(null);
  const [statusRequestSource, setStatusRequestSource] = useState<"current" | string | null>(null);
  const [runtimeCapabilities, setRuntimeCapabilities] = useState<RuntimeCapabilities | null>(null);
  const [runtimeError, setRuntimeError] = useState(false);
  const [runtimeLoading, setRuntimeLoading] = useState(true);
  const [restoreAvailability, setRestoreAvailability] = useState<RestoreAvailabilityState>("loading");
  const presetTriggerRef = useRef<HTMLElement | null>(null);
  const discardTriggerRef = useRef<HTMLElement | null>(null);
  const exportTriggerRef = useRef<HTMLElement | null>(null);
  const importTriggerRef = useRef<HTMLElement | null>(null);
  const optimizeTriggerRef = useRef<HTMLElement | null>(null);
  const restoreTriggerRef = useRef<HTMLElement | null>(null);
  const runtimeLogTriggerRef = useRef<HTMLElement | null>(null);
  const uninstallTriggerRef = useRef<HTMLElement | null>(null);
  const currentPresetRef = useRef<HTMLButtonElement | null>(null);
  useLayoutEffect(() => { if (mainRef.current) mainRef.current.scrollTop = 0; }, [activeCategory]);
  const statusRequestInFlightRef = useRef(false);
  const runtimeRequestIdRef = useRef(0);
  const runtimePollIdRef = useRef(0);
  const restoreRequestIdRef = useRef(0);
  const pendingFocusRef = useRef<HTMLElement | null>(null);
  const refreshRuntimeCapabilities = useCallback(async (retry = false): Promise<RuntimeInitializationState | "request-error"> => {
    const requestId = ++runtimeRequestIdRef.current;
    setRuntimeLoading(true);
    setRuntimeError(false);
    try {
      const response = retry
        ? await apiFetch("/api/runtime/retry", { method: "POST" })
        : await apiFetch("/api/runtime");
      if (!response.ok) throw new Error("Runtime API unavailable");
      const capabilities = await response.json() as RuntimeCapabilities;
      if (!(["initializing", "ready", "error"] as const).includes(capabilities.state)) throw new Error("Invalid runtime response");
      if (requestId !== runtimeRequestIdRef.current) return "request-error";
      setRuntimeCapabilities(capabilities);
      setRuntimeLoading(capabilities.state === "initializing");
      setRuntimeError(capabilities.state === "error");
      return capabilities.state;
    } catch {
      if (requestId !== runtimeRequestIdRef.current) return "request-error";
      setRuntimeCapabilities(null);
      setRuntimeError(true);
      setRuntimeLoading(false);
      return "request-error";
    }
  }, []);
  const pollRuntimeCapabilities = useCallback(async (retry = false) => {
    const pollId = ++runtimePollIdRef.current;
    let state = await refreshRuntimeCapabilities(retry);
    while (state === "initializing" && pollId === runtimePollIdRef.current) {
      await new Promise((resolve) => setTimeout(resolve, 400));
      if (pollId !== runtimePollIdRef.current) break;
      state = await refreshRuntimeCapabilities();
    }
  }, [refreshRuntimeCapabilities]);
  const refreshRestoreAvailability = useCallback(async (): Promise<RestoreAvailabilityState> => {
    const requestId = ++restoreRequestIdRef.current;
    setRestoreAvailability("loading");
    try {
      const response = await apiFetch("/api/restore/availability", { signal: AbortSignal.timeout(15_000) });
      if (!response.ok) throw new Error("Restore availability API unavailable");
      const data = await response.json() as { available?: boolean; invalidCount?: number };
      if (typeof data.available !== "boolean") throw new Error("Invalid restore availability response");
      const nextState = data.available ? "available" : (data.invalidCount ?? 0) > 0 ? "error" : "empty";
      if (requestId === restoreRequestIdRef.current) setRestoreAvailability(nextState);
      return nextState;
    } catch {
      if (requestId === restoreRequestIdRef.current) setRestoreAvailability("error");
      return "error";
    }
  }, []);
  const interactionBusy = statusLoading || statusRequestSource !== null;
  const mutationsDisabled = runtimeLoading || runtimeError || runtimeCapabilities?.mutationsEnabled !== true;
  const mutationDisabledMessage = runtimeLoading
    ? "正在初始化受保护运行环境，系统修改暂不可用。"
    : runtimeError
    ? "无法确认服务运行权限，系统修改操作已停用。"
    : runtimeCapabilities && !runtimeCapabilities.supportedWindows11
      ? "当前系统不是受支持的 Windows 11 客户端版本（非 Windows Server），系统修改操作已停用。"
      : runtimeCapabilities?.error || "当前服务没有安全执行系统修改所需的管理员权限或受保护运行目录。";
  const restoreDisabledReason = interactionBusy
    ? "正在读取系统状态，请稍候。"
    : mutationsDisabled
      ? mutationDisabledMessage
      : restoreAvailability === "loading"
        ? "正在检查可撤销的优化记录。"
        : restoreAvailability === "empty"
          ? "尚无可撤销的优化记录。"
          : restoreAvailability === "error"
            ? "无法检查可撤销的优化记录，请稍后重试。"
            : undefined;

  useEffect(() => {
    void pollRuntimeCapabilities();
    return () => {
      runtimeRequestIdRef.current += 1;
      runtimePollIdRef.current += 1;
      restoreRequestIdRef.current += 1;
    };
  }, [pollRuntimeCapabilities]);

  useEffect(() => {
    if (runtimeCapabilities?.state === "ready") void refreshRestoreAvailability();
  }, [refreshRestoreAvailability, runtimeCapabilities?.state]);

  const jsonContent = useMemo(() => exportToJSON(config, hardware), [config, hardware]);
  const categoryChangeCounts = useMemo(() => countCategoryChanges(config, systemStatus), [config, systemStatus]);
  const executionReview = useMemo(() => reviewedChanges(config, systemStatus), [config, systemStatus]);
  const currentCategory = categories.find((c) => c.id === activeCategory);

  const refreshForAction = async (source: "current" | string) => {
    if (statusRequestInFlightRef.current || statusLoading) return null;
    pendingFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : currentPresetRef.current;
    statusRequestInFlightRef.current = true;
    setStatusRequestSource(source);
    try {
      return await refreshStatus();
    } finally {
      statusRequestInFlightRef.current = false;
      setStatusRequestSource(null);
    }
  };

  const requestPreset = async (preset: PresetLevel) => {
    if (preset === "custom") return;
    if (preset === "current") {
      const freshStatus = await refreshForAction("current");
      if (freshStatus) {
        setRepairs([]);
        applyPreset("current", freshStatus);
      }
      return;
    }
    presetTriggerRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    setPendingPreset(preset);
    setPresetOpen(true);
  };

  const rememberTrigger = (triggerRef: { current: HTMLElement | null }) => {
    triggerRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
  };

  const returnFocus = (triggerRef: { current: HTMLElement | null }) => {
    const target = triggerRef.current?.isConnected ? triggerRef.current : currentPresetRef.current;
    if (interactionBusy) {
      pendingFocusRef.current = target;
      return;
    }
    const focusTarget = canReceiveFocus(target) ? target : currentPresetRef.current;
    if (canReceiveFocus(focusTarget)) focusTarget.focus();
  };

  const openImport = () => {
    rememberTrigger(importTriggerRef);
    setImportOpen(true);
  };

  const openRuntimeLog = (operationId?: string) => {
    rememberTrigger(runtimeLogTriggerRef);
    setRuntimeLogOperationId(operationId);
    setRuntimeLogOpen(true);
  };

  const pendingPresetSummary = pendingPreset
    ? countChanges(generatePresetConfig(pendingPreset), systemStatus)
    : null;
  const handleStatusRefreshComplete = useCallback(async () => {
    const [status, availability] = await Promise.all([refreshStatus(), refreshRestoreAvailability()]);
    return status !== null && availability !== "error";
  }, [refreshRestoreAvailability, refreshStatus]);
  const handleOptimizationComplete = useCallback((succeeded: boolean) => {
    if (succeeded) {
      setRepairs([]);
      resetExecutedCommands();
    }
    return handleStatusRefreshComplete();
  }, [handleStatusRefreshComplete, resetExecutedCommands]);
  useLayoutEffect(() => {
    if (interactionBusy || runtimeLoading || !pendingFocusRef.current) return;
    const target = pendingFocusRef.current;
    pendingFocusRef.current = null;
    const focusTarget = canReceiveFocus(target) ? target : currentPresetRef.current;
    if (canReceiveFocus(focusTarget)) focusTarget.focus();
  }, [interactionBusy, runtimeLoading]);
  const handleCategorySync = async (categoryId: string) => {
    const freshStatus = await refreshForAction(categoryId);
    if (freshStatus && syncCategoryToCurrent(categoryId, freshStatus)) {
      setRepairs(previous => previous.filter(key => !key.startsWith(categoryId + ".")));
    }
  };

  useEffect(() => {
    if (!activeQuickOperationId) return;
    const controller = new AbortController();
    const deadline = Date.now() + 75_000;
    let nextPoll: ReturnType<typeof setTimeout> | undefined;
    let failures = 0;
    const finish = (restoration: QuickOptimizationRestoration) => {
      if (controller.signal.aborted) return;
      setQuickOptimization(previous => (
        typeof previous === "object" && previous && previous.outcome !== "request-error" && previous.operationId === activeQuickOperationId
          ? { ...previous, restoration }
          : previous
      ));
    };
    const poll = async () => {
      try {
        const response = await apiFetch(`/api/quick-optimize/${encodeURIComponent(activeQuickOperationId)}`, {
          cache: "no-store",
          signal: AbortSignal.any([controller.signal, AbortSignal.timeout(5_000)]),
        });
        if (response.status === 404) {
          finish({ outcome: "unknown", remaining: [] });
          return;
        }
        if (!response.ok) throw new Error("Quick optimization restoration status unavailable");
        const status = await response.json() as QuickOptimizationRestoreStatus;
        if (!["restoring", "restored", "restore-failed"].includes(status?.outcome)
          || !Array.isArray(status.remaining)
          || (status.outcome === "restored" && status.remaining.length !== 0)
          || (status.memoryRelieved !== undefined && (status.memoryRelieved !== true || status.outcome === "restoring"))
          || !status.remaining.every(entry => entry && typeof entry.name === "string" && Number.isSafeInteger(entry.pid) && entry.pid > 0)) {
          throw new Error("Invalid quick optimization restoration status");
        }
        if (status.outcome !== "restoring") {
          finish(status);
          return;
        }
        failures = 0;
      } catch {
        if (controller.signal.aborted) return;
        failures++;
      }
      if (controller.signal.aborted) return;
      if (failures >= 5 || Date.now() >= deadline) {
        finish({ outcome: "unknown", remaining: [] });
        return;
      }
      nextPoll = setTimeout(() => void poll(), 1_000);
    };
    void poll();
    return () => {
      controller.abort();
      clearTimeout(nextPoll);
    };
  }, [activeQuickOperationId]);

  const handleQuickOptimize = async () => {
    if (mutationsDisabled || quickOptimizeBusy || quickOptimizeInFlight.current) return;
    quickOptimizeInFlight.current = true;
    setQuickOptimization("pending");
    try {
      const response = await apiFetch("/api/quick-optimize", { method: "POST" });
      if (response.status === 409) {
        setQuickOptimization("operation-busy");
        return;
      }
      if (!response.ok) {
        const error = await response.json().catch(() => null) as { operationId?: unknown } | null;
        const operationId = typeof error?.operationId === "string" ? error.operationId : undefined;
        setQuickOptimization({ outcome: "request-error", operationId });
        return;
      }
      const result: QuickOptimizationResult = await response.json();
      if (!Array.isArray(result?.adjustments)
        || !["applied", "reclaimed", "no-pressure", "no-eligible-process", "no-applicable-adjustment", "sample-unavailable", "failed"].includes(result.outcome)) {
        throw new Error("Invalid quick optimization response");
      }
      setQuickOptimization((result.outcome === "applied" || result.restorationPending) && !(result.restorationPending && result.operationId)
        ? { ...result, restoration: { outcome: "unknown", remaining: [] } }
        : result);
    } catch {
      setQuickOptimization({ outcome: "request-error" });
    } finally {
      quickOptimizeInFlight.current = false;
    }
  };

  const handleResourceAction = useCallback(async (action: "wslShutdown" | "memReductStop"): Promise<boolean> => {
    try {
      const response = await apiFetch("/api/resource-action", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action, operationId: crypto.randomUUID() }),
      });
      if (!response.ok) return false;
      await refreshStatus();
      return true;
    } catch {
      return false;
    }
  }, [refreshStatus]);

  return (
    <ClientOnly>
      <div className="optimizer-app">
        <Header
          onExport={() => { rememberTrigger(exportTriggerRef); setExportSaved(false); setExportOpen(true); }}
          onImport={openImport}
          onReset={() => { void requestPreset("balanced"); }}
          onRestore={() => {
            rememberTrigger(restoreTriggerRef);
            void refreshRestoreAvailability();
            setRestoreOpen(true);
          }}
          onUninstall={() => { rememberTrigger(uninstallTriggerRef); setUninstallOpen(true); }}
          onQuickOptimize={() => void handleQuickOptimize()}
          quickOptimizeBusy={quickOptimizeBusy}
          configActionsDisabled={!configurationReady}
          disabled={interactionBusy || !configurationReady}
          disabledReason="正在读取系统状态，请稍候。"
          mutationDisabled={mutationsDisabled}
          mutationDisabledReason={mutationDisabledMessage}
          uninstallDisabled={restoreAvailability !== "available"}
          uninstallDisabledReason={restoreDisabledReason}
        />
        <div className="optimizer-toolbar">
          <PresetSelector
            activePreset={activePreset}
            onSelect={(preset) => { void requestPreset(preset); }}
            loading={statusLoading && (statusRequestSource === "current" || statusRequestSource === null)}
            currentDisabled={interactionBusy}
            disabled={configurationLocked || interactionBusy}
            currentButtonRef={currentPresetRef}
          />
          <div className="flex flex-wrap items-center justify-between gap-3 lg:justify-end">
            <ChangeSummary changed={changes.changed} enabled={changes.enabled} disabled={changes.disabled} highRisk={changes.highRisk} unavailable={changes.unavailable} blocked={changes.blocked} />
            <div>
              <Button
                onClick={() => { rememberTrigger(optimizeTriggerRef); setOptimizeOpen(true); }}
                disabled={mutationsDisabled || interactionBusy || !configurationReady || changes.changed === 0 || changes.unavailable > 0 || changes.blocked > 0}
                title={mutationsDisabled ? "当前服务无法执行系统修改" : !configurationReady ? "请先读取当前系统状态" : changes.blocked > 0 ? "部分目标当前不可执行，请先调整" : changes.unavailable > 0 ? "请先重新读取未知状态" : undefined}
              >
                <Play className="size-4" />执行优化
              </Button>
            </div>
          </div>
        </div>
        <QuickOptimizationStatus state={quickOptimization} startupRestoration={runtimeCapabilities?.quickRestoration} onShowLog={openRuntimeLog} />
        <AnimatedCollapse open={interactionBusy}>
        {interactionBusy ? (
          <Alert className="optimizer-app-notice" role="status" aria-live="polite" icon={<Loader2 className="animate-spin" />}>
            正在读取系统状态，请稍候…
          </Alert>
        ) : null}
        </AnimatedCollapse>
        <AnimatedCollapse open={!!configError || !!savedV2Json}>
        {configError || savedV2Json ? (
          <Alert className="optimizer-app-notice" variant={configError ? "destructive" : "default"} role={configurationLocked ? "alert" : "status"}
            actions={configurationLocked || savedV2Json ? (
              <>
                {savedV2Json ? (
                  <Button variant="outline" size="sm" onClick={() => {
                    rememberTrigger(exportTriggerRef); setExportSaved(true); setExportOpen(true);
                  }}>导出原配置</Button>
                ) : <Button variant="outline" size="sm" onClick={openImport} disabled={interactionBusy}>导入有效配置</Button>}
                <Button variant="destructive" size="sm" disabled={interactionBusy} onClick={() => {
                  discardTriggerRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
                  setDiscardConfigOpen(true);
                }}>放弃原配置</Button>
              </>
            ) : null}>
            {configError ?? "检测到旧版本保存的配置，已保留原始内容。当前仍使用本次会话的设置。"}
          </Alert>
        ) : null}
        </AnimatedCollapse>
        <AnimatedCollapse open={!!categorySyncError}>
        {categorySyncError ? (
          <Alert className="optimizer-app-notice" variant="destructive" actions={
            <Button
              type="button"
              variant="ghost"
              size="icon-xs"
              onClick={() => { clearCategorySyncError(categorySyncError.categoryId); returnFocus(currentPresetRef); }}
              aria-label="关闭分类同步错误"
            >
              <X className="size-3.5" />
            </Button>
          }>
            {categorySyncError.message}
          </Alert>
        ) : null}
        </AnimatedCollapse>
        <AnimatedCollapse open={!!statusError}>
        {statusError ? (
          <Alert className="optimizer-app-notice" variant="destructive">
            系统状态读取失败，请选择“当前”重试。
          </Alert>
        ) : null}
        </AnimatedCollapse>
        <AnimatedCollapse open={!!(runtimeError || (runtimeCapabilities && !runtimeCapabilities.mutationsEnabled))}>
        {(runtimeError || (runtimeCapabilities && !runtimeCapabilities.mutationsEnabled)) ? (
          <Alert className="optimizer-app-notice" variant="warning" role={runtimeError ? "alert" : "status"}
            actions={runtimeError ? (
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={() => {
                  pendingFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : currentPresetRef.current;
                  void pollRuntimeCapabilities(runtimeCapabilities?.state === "error");
                }}
                disabled={runtimeLoading}
              >
                <RefreshCw className={runtimeLoading ? "size-3.5 animate-spin" : "size-3.5"} />
                {runtimeLoading ? "正在重试" : "重新检查"}
              </Button>
            ) : null}>
            {mutationDisabledMessage}
          </Alert>
        ) : null}
        </AnimatedCollapse>
        <AnimatedCollapse open={(!statusLoading || !!statusError) && changes.unavailable > 0}>
        {(!statusLoading || !!statusError) && changes.unavailable > 0 ? (
          <Alert className="optimizer-app-notice" variant="warning" role="status">
            部分项目状态未知，已保留原目标并暂停执行（{changes.unavailable} 项）。重新读取成功前，此提示会持续显示。
          </Alert>
        ) : null}
        </AnimatedCollapse>
        <div className="optimizer-workspace">
          <Sidebar
            activeCategory={activeCategory}
            onSelect={setActiveCategory}
            onShowLog={() => openRuntimeLog()}
            changeCounts={categoryChangeCounts}
            hardware={hardware}
            logOpen={runtimeLogOpen}
            disabled={interactionBusy}
          />
          <main ref={mainRef} className="optimizer-main thin-scroll" aria-busy={interactionBusy}>
              <AnimatedSwitch identity={activeCategory} order={categories.findIndex(category => category.id === activeCategory)}>
              <div className="optimizer-category">
                {activeCategory === "dashboard" ? (
                  <PerformanceDashboard
                    mutationsDisabled={mutationsDisabled}
                    mutationDisabledReason={mutationDisabledMessage}
                    onQuickOptimize={() => void handleQuickOptimize()}
                    quickOptimizeBusy={quickOptimizeBusy}
                    quickOptimizePending={quickOptimizePending}
                    onResourceAction={handleResourceAction}
                  />
                ) : currentCategory ? (
                  <CategoryPanel
                    category={currentCategory}
                    config={config}
                    onTargetChange={updateTarget}
                    onCommandChange={updateCommand}
                    onToggleRepair={key => setRepairs(previous => previous.includes(key)
                      ? previous.filter(value => value !== key) : [...previous, key])}
                    onSyncCurrent={(categoryId) => { void handleCategorySync(categoryId); }}
                    systemStatus={systemStatus}
                    disabled={!configurationReady || interactionBusy}
                    syncing={statusLoading && statusRequestSource === currentCategory.id}
                  />
                ) : null}
              </div>
              </AnimatedSwitch>
          </main>
        </div>
        <Footer runtime={runtimeCapabilities} loading={runtimeLoading} />
        <ExportDialog open={exportOpen} onOpenChange={setExportOpen} jsonContent={exportSaved && savedV2Json ? savedV2Json : jsonContent} onReturnFocus={() => returnFocus(exportTriggerRef)} />
        <ImportDialog open={importOpen} onOpenChange={setImportOpen} onImport={(json, confirm) => {
          const result = importConfig(json, confirm);
          if (result.status === "applied") setRepairs([]);
          return result;
        }} onReturnFocus={() => returnFocus(importTriggerRef)} />
        <OptimizeDialog open={optimizeOpen} onOpenChange={setOptimizeOpen} config={config} preset={activePreset} hardware={hardware} review={executionReview} onComplete={handleOptimizationComplete} onReturnFocus={() => returnFocus(optimizeTriggerRef)} />
        <RestoreDialog open={restoreOpen} onOpenChange={setRestoreOpen} availability={restoreAvailability} onRefreshAvailability={refreshRestoreAvailability} onComplete={handleStatusRefreshComplete} onReturnFocus={() => returnFocus(restoreTriggerRef)} />
        <RuntimeLogDialog open={runtimeLogOpen} operationId={runtimeLogOperationId} onOpenChange={setRuntimeLogOpen} onReturnFocus={() => returnFocus(runtimeLogTriggerRef)} />
        <UninstallDialog open={uninstallOpen} onOpenChange={setUninstallOpen} availability={restoreAvailability} disabledReason={restoreDisabledReason} onRefreshAvailability={refreshRestoreAvailability} onComplete={handleStatusRefreshComplete} onReturnFocus={() => returnFocus(uninstallTriggerRef)} />
        <Dialog open={presetOpen} onOpenChange={setPresetOpen}>
          <DialogContent
            className="sm:max-w-md"
            onAfterClose={() => setPendingPreset(null)}
            onCloseAutoFocus={(event) => {
              event.preventDefault();
              presetTriggerRef.current?.focus();
            }}
          >
            <DialogHeader>
              <DialogTitle>{pendingPreset ? `应用“${PRESET_LABELS[pendingPreset]}”预设？` : "应用预设？"}</DialogTitle>
              <DialogDescription>将按当前已读取的系统状态计算真实差异，不会立即修改系统。</DialogDescription>
            </DialogHeader>
            {pendingPresetSummary ? (
              <dl className="grid grid-cols-2 gap-3 border-y border-border py-4 text-sm">
                <div><dt className="text-muted-foreground">待调整</dt><dd className="mt-1 font-mono text-lg font-semibold">{pendingPresetSummary.changed}</dd></div>
                <div><dt className="text-muted-foreground">高风险</dt><dd className="mt-1 font-mono text-lg font-semibold text-destructive">{pendingPresetSummary.highRisk}</dd></div>
                <div><dt className="text-muted-foreground">状态未知</dt><dd className="mt-1 font-mono text-lg font-semibold">{pendingPresetSummary.unavailable}</dd></div>
                <div><dt className="text-muted-foreground">调整受限</dt><dd className="mt-1 font-mono text-lg font-semibold">{pendingPresetSummary.blocked}</dd></div>
              </dl>
            ) : null}
            <DialogFooter>
              <Button variant="outline" onClick={() => setPresetOpen(false)}>取消</Button>
              <Button onClick={() => {
                if (pendingPreset) {
                  setRepairs([]);
                  applyPreset(pendingPreset);
                }
                setPresetOpen(false);
              }}>应用预设</Button>
            </DialogFooter>
          </DialogContent>
        </Dialog>
        <Dialog open={discardConfigOpen} onOpenChange={setDiscardConfigOpen}>
          <DialogContent
            className="sm:max-w-md"
            onCloseAutoFocus={(event) => {
              event.preventDefault();
              const returnTarget = discardTriggerRef.current?.isConnected
                ? discardTriggerRef.current
                : currentPresetRef.current;
              returnTarget?.focus();
            }}
          >
            <DialogHeader>
              <DialogTitle>放弃原配置？</DialogTitle>
              <DialogDescription>{savedV2Json ? "只清除旧版本保存的本地配置，本次会话中的设置会保留。" : "已保留的本地配置将被清除。系统状态读取成功后，软件会重新建立“当前”配置。"}</DialogDescription>
            </DialogHeader>
            <DialogFooter>
              <Button variant="outline" onClick={() => setDiscardConfigOpen(false)}>取消</Button>
              <Button variant="destructive" onClick={() => {
                discardStoredConfig();
                setDiscardConfigOpen(false);
              }}>{savedV2Json ? "清除原配置" : "清除并重新读取"}</Button>
            </DialogFooter>
          </DialogContent>
        </Dialog>
      </div>
    </ClientOnly>
  );
}
