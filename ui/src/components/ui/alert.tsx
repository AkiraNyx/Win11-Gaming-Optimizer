import { Card } from "@arinox/react";
import { AlertCircle, AlertTriangle, CheckCircle2, Info } from "lucide-react";
import type { ComponentProps, ReactNode } from "react";
import { cn } from "@/lib/utils";

const variants = {
  default: { tone: "info", icon: Info },
  warning: { tone: "warning", icon: AlertTriangle },
  destructive: { tone: "danger", icon: AlertCircle },
  success: { tone: "success", icon: CheckCircle2 },
} as const;

export function Alert({
  variant = "default", icon, actions, role = "alert", children, className,
  "aria-live": ariaLive, "aria-atomic": ariaAtomic, ...props
}: ComponentProps<"article"> & {
  variant?: keyof typeof variants;
  icon?: ReactNode;
  actions?: ReactNode;
}) {
  const { tone, icon: DefaultIcon } = variants[variant];
  return (
    <Card {...props} data-slot="alert" data-tone={tone} className={cn("optimizer-alert", className)} role="presentation">
      {icon !== null && <span data-slot="alert-icon" className="optimizer-alert-icon" aria-hidden="true">{icon ?? <DefaultIcon />}</span>}
      <div className="optimizer-alert-content" role={role} aria-live={ariaLive} aria-atomic={ariaAtomic}>{children}</div>
      {actions && <div className="optimizer-alert-actions">{actions}</div>}
    </Card>
  );
}
