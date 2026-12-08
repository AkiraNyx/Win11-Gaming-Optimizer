import { AlertTriangle, CheckCircle2, ChevronDown, Loader2, Zap } from "lucide-react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import type { QuickOptimizationStartupRestoration, QuickOptimizationState } from "@/types/performance";

const startupMessages: Record<QuickOptimizationStartupRestoration["outcome"], string> = {
  restored: "已恢复上次调度留下的临时调整。",
  "restore-failed": "上次调度的临时调整未能全部恢复。",
  deferred: "上次调度的临时调整仍在等待恢复。",
};

function statusMessage(state: QuickOptimizationState): string | null {
  if (state === null) return null;
  if (state === "pending") return "正在采样负载并检查全系统进程…";
  if (state === "operation-busy") return "已有系统操作或临时调度正在进行，请稍后重试。";
  if (state === "request-error") return "暂时无法完成一键优化。";

  if (state.restoration?.outcome === "restore-failed") return "一键优化的临时调整未能全部恢复，请查看运行日志。";
  if (state.restoration?.outcome === "unknown") return "无法确认一键优化的恢复结果。";
  if (state.restoration?.outcome === "restored") {
    return state.outcome === "failed"
      ? "一键优化未完成。已开始的临时调整均已恢复。"
      : "一键优化的临时调整均已恢复。";
  }

  switch (state.outcome) {
    case "applied":
      if (state.mode === "recoverable") {
        return `已临时调整 ${state.adjustments.length} 个后台进程，最多 ${state.durationSeconds} 秒。应用回到可见窗口或优化器正常关闭时会提前尝试恢复。异常结束后，下次启动会尝试恢复。`;
      }
      return `已临时调整 ${state.adjustments.length} 个后台进程。最多 ${state.durationSeconds} 秒，应用回到可见窗口时提前恢复。`;
    case "no-pressure":
      return "当前负载未达到调度条件，无需调整。";
    case "no-eligible-process":
      return "达到调度条件，当前没有符合条件的后台进程。";
    case "sample-unavailable":
      return "暂时无法获得有效的负载或应用活动数据，请稍后重试。";
    case "failed":
      if (state.operationId) return "一键优化未完成，正在等待确认临时调整已恢复。";
      if (state.reason === "pending-restoration") return "上次调度的恢复尚未完成，已暂停新的临时调整。";
      if (state.reason === "independent-worker-unavailable") {
        return "当前启动环境无法让恢复工作进程独立运行。";
      }
      return "一键优化未完成。";
  }
}

export function QuickOptimizationStatus({ state, startupRestoration, onShowLog }: {
  state: QuickOptimizationState;
  startupRestoration?: QuickOptimizationStartupRestoration;
  onShowLog: () => void;
}) {
  const result = typeof state === "object" ? state : null;
  const startup = state === null ? startupRestoration : undefined;
  const message = startup ? startupMessages[startup.outcome] : statusMessage(state);
  const priorRestoration = startup || (result?.reason === "pending-restoration" ? startupRestoration : undefined);
  const remaining = result?.restoration?.remaining ?? priorRestoration?.remaining ?? [];
  const failed = state === "request-error" || result?.outcome === "failed" || result?.restoration?.outcome === "restore-failed"
    || startup?.outcome === "restore-failed";
  const unknown = result?.restoration?.outcome === "unknown";
  const deferred = startup?.outcome === "deferred";
  const warning = unknown || deferred || state === "operation-busy" || result?.outcome === "sample-unavailable";
  const showLog = failed || unknown || deferred;
  const succeeded = result?.outcome === "applied" || startup?.outcome === "restored";
  const variant = failed ? "destructive" : warning ? "warning" : succeeded ? "success" : "default";
  const Icon = failed || warning ? AlertTriangle : succeeded ? CheckCircle2 : Zap;
  const hasMetrics = result && (result.coverage || Number.isFinite(result.cpuPercent) || Number.isFinite(result.availableMB));
  const adjustments = result?.adjustments ?? [];
  const hasDetails = hasMetrics || adjustments.length > 0 || remaining.length > 0;

  return (
    <Alert
      className={message ? "optimizer-app-notice" : "sr-only"}
      role="presentation"
      variant={variant}
      icon={message ? (state === "pending" ? <Loader2 className="animate-spin" /> : <Icon />) : null}
      actions={showLog && (
        <Button variant="outline" size="sm" onClick={onShowLog} aria-haspopup="dialog">
          查看运行日志
        </Button>
      )}
    >
      <div role="status" aria-atomic="true">{message}</div>
      {hasDetails && (
        <details className="optimizer-notice-disclosure">
          <summary><ChevronDown className="optimizer-disclosure-chevron size-3.5" aria-hidden="true" />查看调度详情</summary>
          <div className="optimizer-notice-details space-y-2">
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
                {typeof result.availableMB === "number" && Number.isFinite(result.availableMB) && (
                  <div className="flex gap-1">
                    <dt>可用内存</dt>
                    <dd>{Math.round(result.availableMB)} MB{result.memoryPressure ? "（达到调度条件）" : ""}</dd>
                  </div>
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
