"use client";

import { useState } from "react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle, DialogFooter } from "@/components/ui/dialog";
import { AlertTriangle, RotateCcw, Shield, Loader2, XCircle } from "lucide-react";
import { apiFetch } from "@/lib/api";
import { getMutationErrorMessage } from "@/lib/api-errors";
import { useWindowCloseBlock } from "@/hooks/use-window-close-block";
import type { RestoreAvailabilityState } from "@/types/runtime";

type ResultMessage = {
  kind: "pending" | "success" | "warning" | "error";
  text: string;
};

interface RestoreDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  availability: RestoreAvailabilityState;
  onRefreshAvailability: () => Promise<RestoreAvailabilityState>;
  onComplete?: () => Promise<boolean>;
  onReturnFocus?: () => void;
}

export function RestoreDialog({ open, onOpenChange, availability, onRefreshAvailability, onComplete, onReturnFocus }: RestoreDialogProps) {
  const [loadingMode, setLoadingMode] = useState<"latest" | "system" | null>(null);
  const [message, setMessage] = useState<ResultMessage | null>(null);
  const [confirmSystemRestore, setConfirmSystemRestore] = useState(false);
  const loading = loadingMode !== null;
  useWindowCloseBlock(open && loading);

  const handleOpenChange = (nextOpen: boolean) => {
    if (!nextOpen && loading) return;
    onOpenChange(nextOpen);
  };

  const handleRestore = async (mode: "latest" | "system") => {
    if (loading) return;
    setConfirmSystemRestore(false);
    setLoadingMode(mode);
    setMessage({
      kind: "pending",
      text: mode === "system" ? "正在启动 Windows 系统还原…" : "正在恢复最近一次优化前的设置…",
    });
    let refreshed = true;
    try {
      const res = await apiFetch("/api/restore", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(mode === "system" ? { useSystemRestore: true } : {}) });
      const d = await res.json() as { success?: boolean; code?: string };
      if (d.code === "INVALID_RESTORE_HISTORY") {
        await onRefreshAvailability();
        setMessage({ kind: "error", text: "恢复记录无法验证。请查看运行日志。" });
        return;
      }
      if (d.code === "NO_RESTORE_RECORD") {
        await onRefreshAvailability();
        setMessage({ kind: "warning", text: "尚无可恢复的优化记录。请先执行优化，再尝试恢复。" });
        return;
      }
      if (typeof d.success === "boolean") {
        try {
          refreshed = (await onComplete?.()) !== false;
        } catch {
          refreshed = false;
        }
      }
      if (!res.ok || !d.success) throw new Error(getMutationErrorMessage(res, "恢复未完成，请查看服务日志。"));
      const completedText = mode === "system"
        ? "Windows 系统还原已启动，请按系统提示重启电脑完成。"
        : "最近一次优化记录已恢复，建议重启电脑。";
      const refreshWarning = mode === "system"
        ? "Windows 系统还原已启动，但系统状态或恢复记录未能重新读取。请先按系统提示完成还原。"
        : "最近一次优化记录已恢复，但系统状态或恢复记录未能重新读取。";
      setMessage(refreshed
        ? { kind: "success", text: completedText }
        : { kind: "warning", text: refreshWarning });
    } catch (error) {
      setMessage({
        kind: "error",
        text: `恢复失败：${error instanceof Error ? error.message : "无法连接服务"}${refreshed ? "" : " 未能重新读取系统状态或恢复记录。"}`,
      });
    } finally {
      setLoadingMode(null);
    }
  };

  return (
    <Dialog open={open} onOpenChange={handleOpenChange}>
      <DialogContent
        className="sm:max-w-md"
        onAfterClose={() => { setMessage(null); setConfirmSystemRestore(false); }}
        showCloseButton={!loading}
        onCloseAutoFocus={(event) => { event.preventDefault(); onReturnFocus?.(); }}
        onEscapeKeyDown={(event) => { if (loading) event.preventDefault(); }}
        onInteractOutside={(event) => { if (loading) event.preventDefault(); }}
      >
          <DialogHeader>
            <DialogTitle className="flex items-center gap-2"><RotateCcw className="size-5" /> 恢复设置</DialogTitle>
          <DialogDescription>“恢复最近一次”仅回滚本工具该次记录；“Windows 系统还原”会回退范围更广的系统状态。两者都不会删除本工具，也不会恢复出厂设置。</DialogDescription>
        </DialogHeader>
        <div className="space-y-3" aria-busy={loading}>
          {confirmSystemRestore ? (
            <div className="space-y-3">
              <Alert variant="destructive" icon={<AlertTriangle />}>
                Windows 可能回退还原点之后安装的应用、驱动、系统更新和其他系统设置。此操作不限于本工具的优化记录，通常需要重启。
              </Alert>
              <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
                <Button variant="outline" onClick={() => setConfirmSystemRestore(false)}>返回</Button>
                <Button variant="destructive" onClick={() => { void handleRestore("system"); }}>确认启动系统还原</Button>
              </div>
            </div>
          ) : (
            <>
              <Button variant="outline" className="w-full justify-start gap-2" onClick={() => { void handleRestore("latest"); }} disabled={loading || availability !== "available"}>
                {loadingMode === "latest" || availability === "loading" ? <Loader2 className="size-4 animate-spin" /> : <RotateCcw className="size-4" />}恢复最近一次优化前设置
              </Button>
              <Button variant="outline" className="w-full justify-start gap-2" onClick={() => { setMessage(null); setConfirmSystemRestore(true); }} disabled={loading}>
                {loadingMode === "system" ? <Loader2 className="size-4 animate-spin" /> : <Shield className="size-4" />}使用本工具的系统还原点
              </Button>
            </>
          )}
          {availability === "loading" && !confirmSystemRestore ? (
            <Alert role="status" icon={<Loader2 className="animate-spin" />}>
              正在检查可恢复记录…
            </Alert>
          ) : null}
          {availability === "empty" && !confirmSystemRestore ? (
            <Alert role="status">
              尚无可恢复的优化记录。执行优化后，可在此恢复优化前的设置。
            </Alert>
          ) : null}
          {availability === "error" && !confirmSystemRestore ? (
            <Alert variant="warning">
              无法检查可恢复记录。请稍后重试。
            </Alert>
          ) : null}
          {message ? (
            <Alert
              variant={message.kind === "pending" ? "default" : message.kind === "error" ? "destructive" : message.kind}
              role={message.kind === "error" ? "alert" : "status"}
              icon={message.kind === "pending" ? <Loader2 className="animate-spin" /> : message.kind === "error" ? <XCircle /> : undefined}
            >
              {message.text}
            </Alert>
          ) : null}
        </div>
        <DialogFooter><Button variant="outline" onClick={() => handleOpenChange(false)} disabled={loading}>关闭</Button></DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
