export interface QuickOptimizationResult {
  outcome: "applied" | "no-pressure" | "no-eligible-process" | "no-applicable-adjustment" | "sample-unavailable" | "failed";
  reason?: "pending-restoration";
  pendingRecovery?: { outcome: "restore-failed"; remaining: QuickOptimizationRestoreStatus["remaining"] };
  cpuPercent: number | null;
  availableMB: number | null;
  memoryPressure: boolean;
  cpuPressure: boolean;
  coverage?: { scanned: number; protected: number; eligible: number };
  adjustments: Array<{ name: string; pid: number; cpu: boolean; memory: boolean }>;
  durationSeconds: number;
  operationId?: string;
  restorationPending?: boolean;
}

export interface QuickOptimizationRestoreStatus {
  outcome: "restoring" | "restored" | "restore-failed";
  remaining: Array<{ name: string; pid: number }>;
}

export interface QuickOptimizationStartupRestoration {
  outcome: "restored" | "restore-failed" | "deferred";
  remaining: QuickOptimizationRestoreStatus["remaining"];
  operationId?: string;
}

export type QuickOptimizationRestoration = QuickOptimizationRestoreStatus | { outcome: "unknown"; remaining: [] };

export type QuickOptimizationState =
  | (QuickOptimizationResult & { restoration?: QuickOptimizationRestoration })
  | { outcome: "request-error"; operationId?: string }
  | "pending" | "operation-busy" | null;

export interface PerformanceSnapshot {
  timestamp: string;
  cpu: {
    usagePercent: number | null;
    logicalProcessors: number;
  };
  memory: {
    totalMB: number;
    availableMB: number;
    usedMB: number;
    usagePercent: number | null;
  };
  commit: {
    usedMB: number;
    limitMB: number;
    usagePercent: number | null;
  };
  paging: {
    pagefileUsagePercent: number | null;
    pagesPerSecond: number | null;
    nonpagedPoolMB: number | null;
  };
  gpu: {
    name: string;
    memoryTotalMB: number | null;
    memoryUsedMB: number | null;
    memoryFreeMB: number | null;
    usagePercent: number | null;
    temperatureC: number | null;
    powerW: number | null;
  } | null;
  topProcesses: Array<{
    name: string;
    id: number;
    workingSetMB: number;
    privateMB: number | null;
  }>;
}
