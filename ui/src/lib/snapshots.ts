import type { PresetConfig, PresetLevel, PreOptimizeSnapshot } from "@/types/optimization";
import type { HardwareInfo } from "@/types/hardware";
import { apiFetch } from "@/lib/api";
import { compactHardwareInfo } from "@/lib/presets";

export async function saveSnapshot(
  config: PresetConfig,
  preset: PresetLevel,
  hardware?: HardwareInfo,
): Promise<boolean> {
  try {
    const snapshot: PreOptimizeSnapshot = {
      timestamp: new Date().toISOString(),
      preset,
      hardware: compactHardwareInfo(hardware),
      config,
    };
    const response = await apiFetch("/api/snapshot", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(snapshot),
      signal: AbortSignal.timeout(10_000),
    });
    if (!response.ok) return false;
    const data = await response.json();
    return data.success === true;
  } catch {
    return false;
  }
}
