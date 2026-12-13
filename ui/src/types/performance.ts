type MemoryPressureLevel = "normal" | "warning" | "high" | "unknown";

export interface QuickMemoryDiagnostics {
  physicalLevel: MemoryPressureLevel;
  physicalReason: "available" | "sample-incomplete" | "windows-low-and-sustained" | "sustained-low-supply" | "sustained-low" | "brief-low" | "windows-low" | "near-threshold-page-activity";
  totalBytes: number | null;
  availableBytes: number | null;
  previousAvailableBytes: number | null;
  availableRatio: number | null;
  thresholdBytes: number | null;
  sustainedThresholdBytes: number | null;
  recoveryThresholdBytes: number | null;
  lowMemory: boolean | null;
  pagesInputPerSecond: number | null;
  pagesOutputPerSecond: number | null;
  commitLevel: MemoryPressureLevel;
  commitChargeBytes: number | null;
  commitLimitBytes: number | null;
  commitHeadroomBytes: number | null;
  commitUsageRatio: number | null;
  eligibleProcessCount: number | null;
  fileCacheResidentBytes: number | null;
  standbyBytes: number | null;
  nonpagedBytes: number | null;
}

interface QuickMemoryReclaimSample {
  availableBytes: number | null;
  commitChargeBytes: number | null;
  fileCacheResidentBytes: number | null;
}

export interface QuickMemoryReclaim {
  trimAttempts: number;
  trimmed: Array<{ pid: number; name: string }>;
  fileCache: "not-needed" | "not-confirmed" | "flushed" | "failed";
  before: QuickMemoryReclaimSample;
  after: QuickMemoryReclaimSample | null;
  followUp: QuickMemoryReclaimSample | null;
}

export interface QuickOptimizationResult {
  outcome: "applied" | "reclaimed" | "no-pressure" | "no-eligible-process" | "no-applicable-adjustment" | "sample-unavailable" | "failed";
  reason?: "pending-restoration";
  pendingRecovery?: { outcome: "restore-failed"; remaining: QuickOptimizationRestoreStatus["remaining"] };
  cpuPercent: number | null;
  availableMB: number | null;
  memoryPressure: boolean;
  memoryDiagnostics?: QuickMemoryDiagnostics;
  memoryReclaim?: QuickMemoryReclaim;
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
  memoryRelieved?: true;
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
    pagedPoolMB: number | null;
    modifiedMB: number | null;
    nonpagedTrend?: { minutes: number; deltaMB?: number; rises?: number; warning?: boolean };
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
