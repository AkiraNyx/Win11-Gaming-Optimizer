"use client";

import { useState } from "react";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle, DialogFooter } from "@/components/ui/dialog";
import { Undo2, Loader2, XCircle } from "lucide-react";
import { apiFetch } from "@/lib/api";
import { getMutationErrorMessage } from "@/lib/api-errors";
import { useWindowCloseBlock } from "@/hooks/use-window-close-block";
import type { RestoreAvailabilityState } from "@/types/runtime";

type ResultMessage = {
  kind: "pending" | "success" | "warning" | "error";
  text: string;
};

interface UninstallDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  availability: RestoreAvailabilityState;
  disabledReason?: string;
  onRefreshAvailability: () => Promise<RestoreAvailabilityState>;
  onComplete?: () => Promise<boolean>;
  onReturnFocus?: () => void;
}

export function UninstallDialog({ open, onOpenChange, availability, disabledReason, onRefreshAvailability, onComplete, onReturnFocus }: UninstallDialogProps) {
  const [loading, setLoading] = useState(false);
  const [message, setMessage] = useState<ResultMessage | null>(null);
  useWindowCloseBlock(open && loading);

  const handleOpenChange = (nextOpen: boolean) => {
    if (!nextOpen && loading) return;
    onOpenChange(nextOpen);
  };

  const handleUninstall = async () => {
    if (loading) return;
    setLoading(true);
    setMessage({ kind: "pending", text: "正在按记录倒序撤销全部优化…" });
    let refreshed = true;
    try {
      const res = await apiFetch("/api/uninstall", { method: "POST" });
      const d = await res.json() as { success?: boolean; code?: string };
      if (d.code === "INVALID_RESTORE_HISTORY") {
        await onRefreshAvailability();
        setMessage({ kind: "error", text: "恢复记录无法验证。请查看运行日志。" });
        return;
      }
      if (d.code === "NO_RESTORE_RECORD") {
        await onRefreshAvailability();
        setMessage({ kind: "warning", text: "尚无可撤销的优化记录。" });
        return;
      }
      if (typeof d.success === "boolean") {
        try {
          refreshed = (await onComplete?.()) !== false;
        } catch {
          refreshed = false;
        }
      }
      if (!res.ok || !d.success) throw new Error(getMutationErrorMessage(res, "撤销未完成，请查看服务日志。"));
      setMessage(refreshed
        ? { kind: "success", text: "所有尚未撤销的优化记录均已恢复，建议重启电脑。" }
        : { kind: "warning", text: "所有尚未撤销的优化记录均已恢复，但系统状态或恢复记录未能重新读取。" });
    } catch (error) {
      setMessage({
        kind: "error",
        text: `撤销失败：${error instanceof Error ? error.message : "无法连接服务"}${refreshed ? "" : " 未能重新读取系统状态或恢复记录。"}`,
      });
    } finally {
      setLoading(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={handleOpenChange}>
      <DialogContent
        onAfterClose={() => setMessage(null)}
        className="sm:max-w-md"
        showCloseButton={!loading}
        onCloseAutoFocus={(event) => { event.preventDefault(); onReturnFocus?.(); }}
        onEscapeKeyDown={(event) => { if (loading) event.preventDefault(); }}
        onInteractOutside={(event) => { if (loading) event.preventDefault(); }}
      >
        <DialogHeader>
          <DialogTitle className="flex items-center gap-2"><Undo2 className="size-5 text-destructive" /> 撤销全部优化</DialogTitle>
          <DialogDescription>按时间倒序恢复所有尚未撤销的优化记录，不会删除本工具。</DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <Alert variant="warning" role="presentation">
            系统设置将恢复为各次优化执行前记录的值，而不是 Windows 11 出厂默认值。
          </Alert>
          <Button variant="destructive" className="w-full justify-start gap-2" onClick={handleUninstall} disabled={loading || availability !== "available"} aria-describedby={disabledReason ? "uninstall-disabled-reason" : undefined}>
            {loading ? <Loader2 className="size-4 animate-spin" /> : <Undo2 className="size-4" />}{loading ? "正在撤销" : "撤销全部优化"}
          </Button>
          {disabledReason && !message ? (
            <Alert
              id="uninstall-disabled-reason"
              role="status"
              icon={availability === "loading" ? <Loader2 className="animate-spin" /> : undefined}
            >
              {disabledReason}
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
