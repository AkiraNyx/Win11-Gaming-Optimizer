import { AlertTriangle, CheckCircle2, ChevronDown, Loader2, Zap } from "lucide-react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import type { QuickOptimizationState } from "@/types/performance";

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
      return `已临时调整 ${state.adjustments.length} 个后台进程。最多 ${state.durationSeconds} 秒，应用回到可见窗口时提前恢复。`;
    case "no-pressure":
      return "当前负载未达到调度条件，无需调整。";
    case "no-eligible-process":
      return "达到调度条件，当前没有符合条件的后台进程。";
    case "sample-unavailable":
      return "暂时无法获得有效的负载或应用活动数据，请稍后重试。";
    case "failed":
      if (state.operationId) return "一键优化未完成，正在等待确认临时调整已恢复。";
      if (state.reason === "independent-worker-unavailable") {
        return "当前启动环境无法让恢复工作进程独立运行。请关闭优化器，再从 Windows 文件资源管理器重新打开。";
      }
      return "一键优化未完成。";
  }
}

export function QuickOptimizationStatus({ state, onShowLog }: { state: QuickOptimizationState; onShowLog: () => void }) {
  const message = statusMessage(state);
  const result = typeof state === "object" ? state : null;
  const remaining = result?.restoration?.remaining ?? [];
  const failed = state === "request-error" || result?.outcome === "failed" || result?.restoration?.outcome === "restore-failed";
  const unknown = result?.restoration?.outcome === "unknown";
  const warning = unknown || state === "operation-busy" || result?.outcome === "sample-unavailable";
  const showLog = failed || unknown;
  const applied = result?.outcome === "applied";
  const variant = failed ? "destructive" : warning ? "warning" : applied ? "success" : "default";
  const Icon = failed || warning ? AlertTriangle : applied ? CheckCircle2 : Zap;
  const hasDetails = result && (result.coverage || result.adjustments.length > 0 || remaining.length > 0
    || Number.isFinite(result.cpuPercent) || Number.isFinite(result.availableMB));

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
            {remaining.length > 0 && (
              <div>
                <p>尚未确认恢复的进程</p>
                <ul className="space-y-1" aria-label="尚未确认恢复的进程">
                  {remaining.map(({ name, pid }) => <li key={pid} className="wrap-anywhere">{name}（PID {pid}）</li>)}
                </ul>
              </div>
            )}
            {result.adjustments.length > 0 && (
              <ul className="space-y-1" aria-label="已调整的进程">
                {result.adjustments.map(({ name, pid, cpu, memory }) => (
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
