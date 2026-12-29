"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { apiFetch } from "@/lib/api";
import type { PerformanceSnapshot } from "@/types/performance";

const POLL_INTERVAL_MS = 1_000;

interface UsePerformanceMonitorResult {
  snapshot: PerformanceSnapshot | null;
  loading: boolean;
  refreshing: boolean;
  error: string | null;
  refresh: () => Promise<PerformanceSnapshot | null>;
}

export function usePerformanceMonitor(): UsePerformanceMonitorResult {
  const [snapshot, setSnapshot] = useState<PerformanceSnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const activeRequest = useRef<{ controller: AbortController; manual: boolean } | null>(null);

  const readSample = useCallback(async (manual: boolean): Promise<PerformanceSnapshot | null> => {
    const current = activeRequest.current;
    if (current?.manual || (current && !manual)) return null;
    current?.controller.abort();
    const controller = new AbortController();
    activeRequest.current = { controller, manual };
    if (manual) setRefreshing(true);
    try {
      const response = await apiFetch(manual ? "/api/performance/refresh" : "/api/performance", {
        method: manual ? "POST" : "GET",
        cache: "no-store",
        signal: controller.signal,
      });
      if (!response.ok) throw new Error("暂时无法读取性能数据");
      const nextSnapshot = await response.json() as PerformanceSnapshot;
      if (activeRequest.current?.controller !== controller) return null;
      setSnapshot(previous => !manual && previous?.timestamp === nextSnapshot.timestamp ? previous : nextSnapshot);
      setError(null);
      return nextSnapshot;
    } catch {
      if (controller.signal.aborted || activeRequest.current?.controller !== controller) return null;
      setError(manual ? "手动刷新未完成" : "暂时无法读取性能数据");
      return null;
    } finally {
      if (activeRequest.current?.controller === controller) {
        activeRequest.current = null;
        setLoading(false);
        if (manual) setRefreshing(false);
      }
    }
  }, []);
  const refresh = useCallback(() => readSample(true), [readSample]);

  useEffect(() => {
    void readSample(false);
    const interval = setInterval(() => void readSample(false), POLL_INTERVAL_MS);
    return () => {
      clearInterval(interval);
      activeRequest.current?.controller.abort();
      activeRequest.current = null;
    };
  }, [readSample]);

  return { snapshot, loading, refreshing, error, refresh };
}
