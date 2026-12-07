"use client";

import { Card } from "@arinox/react";
import { Activity, AlertTriangle, Cpu, Gauge, HardDrive, MemoryStick, RefreshCw, ServerCog, Zap } from "lucide-react";
import type { LucideIcon } from "lucide-react";
import { useState } from "react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { usePerformanceMonitor } from "@/hooks/use-performance-monitor";

const resourceActions = [
  {
    id: "wslShutdown",
    name: "WSL / Docker",
    detail: "关闭 WSL 虚拟机及其中运行的容器。",
    success: "WSL 已关闭。",
  },
  {
    id: "memReductStop",
    name: "Mem Reduct",
    detail: "退出 Mem Reduct，停止后台清理。",
    success: "Mem Reduct 已停止。",
  },
] as const;

type ResourceAction = typeof resourceActions[number];

interface PerformanceDashboardProps {
  mutationsDisabled: boolean;
  mutationDisabledReason: string;
  onQuickOptimize: () => void;
  quickOptimizeBusy: boolean;
  quickOptimizePending: boolean;
  onResourceAction: (action: ResourceAction["id"]) => Promise<boolean>;
}

const sampleTimeFormat = new Intl.DateTimeFormat("zh-CN", {
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
  hourCycle: "h23",
});

function formatMemory(value: number | null | undefined): string {
  if (value === null || value === undefined || !Number.isFinite(value)) return "—";
  if (value >= 1024) return `${(value / 1024).toFixed(1)} GB`;
  return `${Math.round(value)} MB`;
}

function formatPercent(value: number | null | undefined): string {
  return value === null || value === undefined || !Number.isFinite(value) ? "—" : `${value.toFixed(1)}%`;
}

function MetricCard({ icon: Icon, label, value, detail, warning }: {
  icon: LucideIcon;
  label: string;
  value: string;
  detail: string;
  warning?: string;
}) {
  return (
    <Card className="optimizer-metric-card" data-warning={warning ? true : undefined}>
      <dl>
        <dt>
          <Icon aria-hidden="true" />
          {label}
          {warning && <AlertTriangle className="optimizer-metric-warning" role="img" aria-label={warning} />}
        </dt>
        <dd>{value}</dd>
      </dl>
      <p>{detail}</p>
    </Card>
  );
}

export function PerformanceDashboard({ mutationsDisabled, mutationDisabledReason, onQuickOptimize, quickOptimizeBusy, quickOptimizePending, onResourceAction }: PerformanceDashboardProps) {
  const { snapshot, loading, refreshing, error, refresh } = usePerformanceMonitor();
  const [activeAction, setActiveAction] = useState<ResourceAction["id"] | null>(null);
  const [actionMessage, setActionMessage] = useState<{ text: string; failed: boolean } | null>(null);

  const runResourceAction = async (action: ResourceAction) => {
    if (activeAction || mutationsDisabled || quickOptimizePending) return;
    setActiveAction(action.id);
    setActionMessage(null);
    try {
      if (await onResourceAction(action.id)) {
        setActionMessage({ text: action.success, failed: false });
        await refresh();
      } else {
        setActionMessage({ text: "资源调整未完成，请查看运行日志。", failed: true });
      }
    } catch {
      setActionMessage({ text: "资源调整失败，请查看运行日志。", failed: true });
    } finally {
      setActiveAction(null);
    }
  };

  const available = snapshot?.memory.availableMB;
  const commit = snapshot?.commit.usagePercent;
  const gpu = snapshot?.gpu;
  const processes = snapshot?.topProcesses ?? [];
  const sampleTime = snapshot && new Date(snapshot.timestamp);

  return (
    <section className="optimizer-dashboard" aria-labelledby="optimizer-dashboard-title">
      <div className="optimizer-dashboard-heading">
        <div>
          <h2 id="optimizer-dashboard-title">系统资源总览</h2>
          <p className="optimizer-sample-time">
            {sampleTime && Number.isFinite(sampleTime.getTime()) ? (
              <>最近采样 <time dateTime={snapshot?.timestamp}>{sampleTimeFormat.format(sampleTime)}</time></>
            ) : loading ? "正在等待首次采样…" : "暂无有效采样"}
          </p>
        </div>
        <div className="optimizer-dashboard-actions">
          <Button
            variant="ghost"
            onClick={() => { if (!refreshing) void refresh(); }}
            aria-busy={refreshing}
            aria-disabled={refreshing}
          >
            <RefreshCw className="size-3.5" aria-hidden="true" />刷新
          </Button>
          <Button variant="outline" onClick={onQuickOptimize} disabled={mutationsDisabled} aria-disabled={mutationsDisabled || quickOptimizeBusy} aria-busy={quickOptimizeBusy} title={mutationsDisabled ? mutationDisabledReason : undefined}>
            <Zap className="size-3.5" aria-hidden="true" />一键优化
          </Button>
        </div>
      </div>

      {error && (
        <Alert variant="warning" role="status">
          {error}。{snapshot ? "当前显示上次采样。" : "稍后会自动重试。"}
        </Alert>
      )}

      <div className="optimizer-dashboard-grid">
        <MetricCard icon={Cpu} label="CPU" value={formatPercent(snapshot?.cpu.usagePercent)} detail={snapshot ? `${snapshot.cpu.logicalProcessors} 个逻辑处理器` : "逻辑处理器数量待采样"} />
        <MetricCard icon={MemoryStick} label="可用内存" value={formatMemory(available)} detail={`总计 ${formatMemory(snapshot?.memory.totalMB)}`} warning={typeof available === "number" && available < 4096 ? "低于 4 GB" : undefined} />
        <MetricCard icon={Gauge} label="提交量" value={formatPercent(commit)} detail={`${formatMemory(snapshot?.commit.usedMB)} / ${formatMemory(snapshot?.commit.limitMB)}`} warning={typeof commit === "number" && commit >= 70 ? "达到 70%" : undefined} />
        <MetricCard icon={HardDrive} label="非分页池" value={formatMemory(snapshot?.paging.nonpagedPoolMB)} detail={`页面文件 ${formatPercent(snapshot?.paging.pagefileUsagePercent)} · ${snapshot?.paging.pagesPerSecond ?? "—"} 页/秒`} />
      </div>

      <div className="optimizer-dashboard-columns">
        <div className="optimizer-dashboard-side">
          <Card className="optimizer-dashboard-card" aria-labelledby="optimizer-gpu-title">
            <h3 id="optimizer-gpu-title"><Activity aria-hidden="true" />GPU 显存</h3>
            <p className="optimizer-dashboard-detail">{gpu?.name || "暂无显卡读数"}</p>
            {gpu && (
              <dl className="optimizer-gpu-grid">
                <div><dt>显存占用</dt><dd>{formatMemory(gpu.memoryUsedMB)} / {formatMemory(gpu.memoryTotalMB)}</dd></div>
                <div><dt>GPU 使用率</dt><dd>{formatPercent(gpu.usagePercent)}</dd></div>
                <div><dt>温度</dt><dd>{gpu.temperatureC === null ? "—" : `${gpu.temperatureC.toFixed(0)} °C`}</dd></div>
                <div><dt>功耗</dt><dd>{gpu.powerW === null ? "—" : `${gpu.powerW.toFixed(1)} W`}</dd></div>
              </dl>
            )}
          </Card>

          <Card className="optimizer-dashboard-card" aria-labelledby="optimizer-resource-title">
            <h3 id="optimizer-resource-title"><ServerCog aria-hidden="true" />资源调度</h3>
            <ul className="optimizer-resource-list">
              {resourceActions.map(action => (
                <li className="optimizer-resource-action" key={action.id}>
                  <div>
                    <h4>{action.name}</h4>
                    <p id={`optimizer-resource-${action.id}`}>{action.detail}</p>
                  </div>
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() => void runResourceAction(action)}
                    disabled={mutationsDisabled}
                    aria-disabled={mutationsDisabled || activeAction !== null || quickOptimizePending}
                    aria-busy={activeAction === action.id}
                    aria-label={`停止 ${action.name}`}
                    aria-describedby={`optimizer-resource-${action.id}`}
                  >
                    停止
                  </Button>
                </li>
              ))}
            </ul>
            {mutationsDisabled && <p className="optimizer-dashboard-detail">{mutationDisabledReason}</p>}
            <div className="optimizer-resource-status" role="status">
              {actionMessage && <Alert variant={actionMessage.failed ? "destructive" : "success"} role="presentation">{actionMessage.text}</Alert>}
            </div>
          </Card>
        </div>

        <Card className="optimizer-dashboard-card" aria-labelledby="optimizer-process-title">
          <h3 id="optimizer-process-title">高占用进程</h3>
          {processes.length > 0 ? (
            <table className="optimizer-process-table" aria-labelledby="optimizer-process-title">
              <thead>
                <tr><th scope="col">进程</th><th scope="col">工作集</th><th scope="col" title="进程提交的私有内存（Private Bytes）">私有内存</th></tr>
              </thead>
              <tbody>
                {processes.map(process => (
                  <tr key={process.id}>
                    <td title={process.name}>{process.name}</td>
                    <td>{formatMemory(process.workingSetMB)}</td>
                    <td>{formatMemory(process.privateMB)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : <p className="optimizer-dashboard-detail">{loading ? "等待进程数据…" : "暂无进程数据。"}</p>}
        </Card>
      </div>
    </section>
  );
}
