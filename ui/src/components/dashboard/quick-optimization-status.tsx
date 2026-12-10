import { AlertTriangle, CheckCircle2, ChevronDown, Loader2, Zap } from "lucide-react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import type { QuickMemoryDiagnostics, QuickMemoryReclaim, QuickOptimizationRestoration, QuickOptimizationStartupRestoration, QuickOptimizationState } from "@/types/performance";

const startupMessages: Record<QuickOptimizationStartupRestoration["outcome"], string> = {
  restored: "已恢复上次调度留下的临时调整。",
  "restore-failed": "上次调度的临时调整未能全部恢复。",
  deferred: "上次调度的临时调整仍在等待恢复。",
};

const physicalMemoryMessages: Record<QuickMemoryDiagnostics["physicalReason"], string> = {
  available: "本次采样的可用物理内存充足。",
  "sample-incomplete": "物理内存采样不完整，无法判定压力。",
  "windows-low-and-sustained": "可用物理内存连续低于阈值，且 Windows 报告低内存。",
  "sustained-low-supply": "两次采样都达到持续低可用内存的调度条件。",
  "sustained-low": "可用物理内存持续偏低，暂未确认达到调度条件。",
  "brief-low": "可用物理内存短时偏低，本次未达到调度条件。",
  "windows-low": "Windows 报告低内存，连续物理内存样本未达到调度条件。",
  "near-threshold-page-activity": "可用物理内存接近阈值，并观察到页面读写活动。",
};

function describePhysicalMemory(memory: QuickMemoryDiagnostics, applied: boolean, reclaimed: boolean, restoration?: QuickOptimizationRestoration) {
  if (restoration?.outcome !== "unknown" && restoration?.memoryRelieved) return "内存压力已缓解，已恢复线程内存优先级。";
  const observation = physicalMemoryMessages[memory.physicalReason];
  if (memory.physicalLevel !== "high") return observation;
  if (applied) return `${observation}本次已临时降低线程内存优先级。`;
  if (reclaimed) return observation;
  if (memory.eligibleProcessCount === 0) return `${observation}未找到安全的内存调度目标。`;
  if (memory.eligibleProcessCount === null) return `${observation}尚未确认安全的内存调度目标。`;
  return `${observation}找到候选进程，本次没有应用内存调整。`;
}

function formatMemoryBytes(bytes: number | null) {
  if (bytes === null) return "未知";
  const mib = bytes / 1024 ** 2;
  return Math.abs(mib) >= 1024 ? `${(mib / 1024).toFixed(2)} GiB` : `${mib.toFixed(1)} MiB`;
}

function formatMemoryRatio(ratio: number | null) {
  return ratio === null ? "未知" : `${(ratio * 100).toFixed(1)}%`;
}

function formatPageRate(rate: number | null) {
  return rate === null ? "未知" : `${rate} 页/秒`;
}

const fileCacheMessages: Record<QuickMemoryReclaim["fileCache"], string> = {
  "not-needed": "压力已缓解",
  "not-confirmed": "未确认达到刷新条件",
  flushed: "已刷新",
  failed: "刷新失败",
};

function MemoryReclaimDetails({ reclaim }: { reclaim: QuickMemoryReclaim }) {
  const samples = [reclaim.before, reclaim.after, reclaim.followUp];
  const series = (key: keyof QuickMemoryReclaim["before"]) => samples.map(sample => formatMemoryBytes(sample?.[key] ?? null)).join(" → ");
  const after = reclaim.after?.availableBytes;
  const followUp = reclaim.followUp?.availableBytes;
  const rebound = after == null || followUp == null ? null : Math.max(after - followUp, 0);

  return (
    <div className="space-y-1">
      <dl className="flex flex-wrap gap-x-4 gap-y-1 text-muted-foreground">
        <div className="flex gap-1"><dt>工作集修剪</dt><dd>{reclaim.trimmed.length} 个完成 · {reclaim.trimAttempts} 个尝试</dd></div>
        <div className="flex gap-1"><dt>系统文件缓存</dt><dd>{fileCacheMessages[reclaim.fileCache]}</dd></div>
      </dl>
      {reclaim.after && (
        <>
          <p>系统采样（回收前 → 回收后 → 短时复测）</p>
          <dl className="flex flex-wrap gap-x-4 gap-y-1 text-muted-foreground">
            <div className="flex gap-1"><dt>可用物理内存</dt><dd>{series("availableBytes")}</dd></div>
            <div className="flex gap-1"><dt>系统提交量</dt><dd>{series("commitChargeBytes")}</dd></div>
            <div className="flex gap-1"><dt>文件缓存驻留量</dt><dd>{series("fileCacheResidentBytes")}</dd></div>
            <div className="flex gap-1"><dt>复测可用内存回落</dt><dd>{formatMemoryBytes(rebound)}</dd></div>
          </dl>
        </>
      )}
      {reclaim.trimmed.length > 0 && (
        <ul className="space-y-1" aria-label="已修剪工作集的进程">
          {reclaim.trimmed.map(({ name, pid }) => <li key={pid} className="wrap-anywhere">{name}（PID {pid}）</li>)}
        </ul>
      )}
    </div>
  );
}

function statusMessage(state: QuickOptimizationState): string | null {
  if (state === null) return null;
  if (state === "pending") return "正在采样负载并检查全系统进程…";
  if (state === "operation-busy") return "已有系统操作或临时调度正在进行，请稍后重试。";
  if (state.outcome === "request-error") return "暂时无法完成一键优化。";

  if (state.restoration?.outcome === "restore-failed") return "一键优化的临时调整未能全部恢复，请查看运行日志。";
  if (state.restoration?.outcome === "unknown") return "无法确认一键优化的恢复结果。";
  if (state.restoration?.outcome === "restored") {
    return state.outcome === "failed"
      ? "一键优化未完成。已开始的临时调整均已恢复。"
      : "一键优化的临时调整均已恢复。";
  }

  switch (state.outcome) {
    case "applied":
      return `已临时调整 ${state.adjustments.length} 个后台进程，最多 ${state.durationSeconds} 秒。应用恢复活动或优化器正常关闭时会提前尝试恢复。异常结束后，下次在同一用户会话启动时会尝试恢复。`;
    case "reclaimed":
      return "已执行主动内存回收。";
    case "no-pressure":
      return "当前负载未达到调度条件，无需调整。";
    case "no-eligible-process":
      return "达到调度条件，当前没有符合条件的后台进程。";
    case "no-applicable-adjustment":
      return "已找到符合条件的后台进程，本次没有可应用的调整。";
    case "sample-unavailable":
      return "暂时无法获得有效的负载或应用活动数据，请稍后重试。";
    case "failed":
      if (state.reason === "pending-restoration") return "上次调度的恢复尚未完成，已暂停新的临时调整。";
      if (state.restorationPending) return "一键优化未完成，正在等待确认临时调整已恢复。";
      return "一键优化未完成。";
  }
}

export function QuickOptimizationStatus({ state, startupRestoration, onShowLog }: {
  state: QuickOptimizationState;
  startupRestoration?: QuickOptimizationStartupRestoration;
  onShowLog: (operationId?: string) => void;
}) {
  const operation = typeof state === "object" ? state : null;
  const result = operation?.outcome !== "request-error" ? operation : null;
  const startup = state === null ? startupRestoration : undefined;
  const message = startup ? startupMessages[startup.outcome] : statusMessage(state);
  const remaining = result?.restoration?.remaining ?? result?.pendingRecovery?.remaining ?? startup?.remaining ?? [];
  const failed = operation?.outcome === "request-error" || result?.outcome === "failed" || result?.restoration?.outcome === "restore-failed"
    || startup?.outcome === "restore-failed";
  const unknown = result?.restoration?.outcome === "unknown";
  const deferred = startup?.outcome === "deferred";
  const memory = result?.memoryDiagnostics;
  const reclaim = result?.memoryReclaim;
  const reclaimSucceeded = Boolean(reclaim && (reclaim.trimmed.length > 0 || reclaim.fileCache === "flushed"));
  const cacheFailed = reclaim?.fileCache === "failed";
  const adjustments = result?.adjustments ?? [];
  const memoryApplied = adjustments.some((adjustment) => adjustment.memory);
  const commitMessage = memory?.commitLevel === "high" ? (
    memory.commitHeadroomBytes !== null && memory.commitHeadroomBytes <= 0 ? "系统提交额度已达到上限。" : "系统提交额度存在耗尽风险。"
  ) : memory?.commitLevel === "warning" ? "系统提交额度偏紧，存在内存分配风险。" : null;
  const warning = unknown || deferred || state === "operation-busy" || result?.outcome === "sample-unavailable"
    || memory?.physicalLevel === "warning" || (memory?.physicalLevel === "high" && !memoryApplied && !reclaimSucceeded) || !!commitMessage || cacheFailed;
  const showLog = failed || unknown || deferred || cacheFailed;
  const succeeded = result?.outcome === "applied" || result?.outcome === "reclaimed" || startup?.outcome === "restored";
  const variant = failed ? "destructive" : warning ? "warning" : succeeded ? "success" : "default";
  const Icon = failed || warning ? AlertTriangle : succeeded ? CheckCircle2 : Zap;
  const hasMetrics = result && (memory || result.coverage || Number.isFinite(result.cpuPercent) || Number.isFinite(result.availableMB));
  const hasDetails = hasMetrics || reclaim || adjustments.length > 0 || remaining.length > 0;
  const memoryMetrics = memory ? [
    ["可用物理内存", `${formatMemoryBytes(memory.availableBytes)} / ${formatMemoryBytes(memory.totalBytes)}（${formatMemoryRatio(memory.availableRatio)}）`],
    ["前次可用物理内存", formatMemoryBytes(memory.previousAvailableBytes)],
    ["有低内存通知时的阈值", formatMemoryBytes(memory.thresholdBytes)],
    ["持续低可用内存阈值", formatMemoryBytes(memory.sustainedThresholdBytes)],
    ["恢复参考阈值", formatMemoryBytes(memory.recoveryThresholdBytes)],
    ["Windows 低内存通知", memory.lowMemory === null ? "未知" : memory.lowMemory ? "已触发" : "未触发"],
    ["页面读入", formatPageRate(memory.pagesInputPerSecond)],
    ["页面写出", formatPageRate(memory.pagesOutputPerSecond)],
    ["提交额度", `${formatMemoryBytes(memory.commitChargeBytes)} / ${formatMemoryBytes(memory.commitLimitBytes)}（${formatMemoryRatio(memory.commitUsageRatio)}）`],
    ["剩余提交额度", formatMemoryBytes(memory.commitHeadroomBytes)],
    ["文件缓存驻留量", formatMemoryBytes(memory.fileCacheResidentBytes)],
    ["待机页（计入可用内存）", formatMemoryBytes(memory.standbyBytes)],
    ["非分页池", formatMemoryBytes(memory.nonpagedBytes)],
  ] : [];

  return (
    <Alert
      className={message ? "optimizer-app-notice" : "sr-only"}
      role="presentation"
      variant={variant}
      icon={message ? (state === "pending" ? <Loader2 className="animate-spin" /> : <Icon />) : null}
      actions={showLog && (
        <Button variant="outline" size="sm" onClick={() => onShowLog(operation?.operationId ?? startup?.operationId)} aria-haspopup="dialog">
          查看运行日志
        </Button>
      )}
    >
      <div role="status" aria-atomic="true">
        <div>{message}</div>
        {memory && <p className="mt-1 text-muted-foreground">{describePhysicalMemory(memory, memoryApplied, reclaimSucceeded, result?.restoration)}</p>}
        {commitMessage && <p className="mt-1 text-muted-foreground">{commitMessage}</p>}
      </div>
      {hasDetails && (
        <details className="optimizer-notice-disclosure">
          <summary><ChevronDown className="optimizer-disclosure-chevron size-3.5" aria-hidden="true" />查看调度详情</summary>
          <div className="optimizer-notice-details space-y-2">
            {reclaim && <MemoryReclaimDetails reclaim={reclaim} />}
            {hasMetrics && (
              <dl className="flex flex-wrap gap-x-4 gap-y-1 text-muted-foreground">
                {result.coverage && (
                  <>
                    <div className="flex gap-1"><dt>扫描进程</dt><dd>{result.coverage.scanned}</dd></div>
                    <div className="flex gap-1"><dt>保护或无法确认</dt><dd>{result.coverage.protected}</dd></div>
                    <div className="flex gap-1"><dt>符合调度条件</dt><dd>{result.coverage.eligible}</dd></div>
                  </>
                )}
                {typeof result.cpuPercent === "number" && Number.isFinite(result.cpuPercent) && (
                  <div className="flex gap-1">
                    <dt>CPU 使用率</dt>
                    <dd>{result.cpuPercent.toFixed(1)}%{result.cpuPressure ? "（达到调度条件）" : ""}</dd>
                  </div>
                )}
                {!memory && typeof result.availableMB === "number" && Number.isFinite(result.availableMB) && (
                  <div className="flex gap-1">
                    <dt>可用内存</dt>
                    <dd>{Math.round(result.availableMB)} MB{result.memoryPressure ? "（达到调度条件）" : ""}</dd>
                  </div>
                )}
                {memoryMetrics.map(([label, value]) => (
                  <div key={label} className="flex gap-1"><dt>{label}</dt><dd>{value}</dd></div>
                ))}
                {memory?.eligibleProcessCount != null && (
                  <div className="flex gap-1"><dt>内存调度候选进程</dt><dd>{memory.eligibleProcessCount}</dd></div>
                )}
              </dl>
            )}
            {remaining.length > 0 && (
              <div>
                <p>尚未确认恢复的进程</p>
                <ul className="space-y-1" aria-label="尚未确认恢复的进程">
                  {remaining.map(({ name, pid }) => <li key={pid} className="wrap-anywhere">{name}（PID {pid}）</li>)}
                </ul>
              </div>
            )}
            {adjustments.length > 0 && (
              <ul className="space-y-1" aria-label="已调整的进程">
                {adjustments.map(({ name, pid, cpu, memory }) => (
                  <li key={pid} className="wrap-anywhere">
                    <span>{name}（PID {pid}）</span>
                    <span className="text-muted-foreground"> · {[cpu && "CPU 节能调度", memory && "降低线程内存优先级"].filter(Boolean).join("、")}</span>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </details>
      )}
    </Alert>
  );
}
