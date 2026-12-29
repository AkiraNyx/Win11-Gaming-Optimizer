import assert from "node:assert/strict";
import test from "node:test";
import { categories } from "./src/lib/categories.ts";
import {
  countCategoryChanges,
  countChanges,
  convertConfig,
  createCurrentConfig,
  generatePresetConfig,
  getCommandExecution,
  getItemTarget,
  migrateLegacyV1Config,
  resolveSyncedActivePreset,
  reviewedChanges,
  setCommandExecution,
  setItemTarget,
} from "./src/lib/presets.ts";
import type { PresetConfig } from "./src/types/optimization.ts";
import type { SystemStatus } from "./src/types/system-status.ts";

function matchingStatus(config: PresetConfig): SystemStatus {
  return Object.fromEntries(categories.map((category) => [
    category.id,
    Object.fromEntries(category.items.map((item) => [item.id, {
      kind: item.control === "command" ? "command" : item.control === "diagnostic" ? "diagnostic" : "enum",
      currentValue: item.control === "command" || item.control === "diagnostic"
        ? null
        : getItemTarget(config, category.id, item.id) ?? null,
      available: true,
      applicable: true,
      stateConsistent: true,
      description: "test",
    }])),
  ]));
}

test("setters preserve identity when the requested value is unchanged", () => {
  const config = generatePresetConfig("balanced");
  const currentTarget = getItemTarget(config, "bootOptimization", "fastStartup");
  const currentCommand = getCommandExecution(config, "bootOptimization", "bootProcessorsFull");

  assert.notEqual(currentTarget, undefined);
  assert.notEqual(currentCommand, undefined);
  assert.equal(setItemTarget(config, "bootOptimization", "fastStartup", currentTarget!), config);
  assert.equal(setCommandExecution(config, "bootOptimization", "bootProcessorsFull", currentCommand!), config);
});

test("disabling the page file has a high-risk review and GPU repairs stay one-shot", () => {
  const base = generatePresetConfig("conservative");
  const status = matchingStatus(base);
  status.storageOptimization.optimizePagefile.currentValue = "systemManaged";
  const disabled = setItemTarget(base, "storageOptimization", "optimizePagefile", "disabled");
  assert.equal(countChanges(disabled, status).highRisk, 1);
  assert.match(reviewedChanges(disabled, status)[0].risk ?? "", /分页文件.*提交上限/);
  Object.assign(status.gpuOptimization.nvidiaOptimize, { currentValue: false, stateConsistent: false, repairable: true });
  const gpu = setCommandExecution(base, "gpuOptimization", "nvidiaOptimize", true);
  assert.equal(reviewedChanges(gpu, status).find(item => item.key === "gpuOptimization.nvidiaOptimize")?.repair, true);
  assert.equal(reviewedChanges(base, status).some(item => item.key === "gpuOptimization.nvidiaOptimize"), false);
});

test("review binds every requested network change to the observed adapter identities", () => {
  const base = generatePresetConfig("balanced");
  const status = matchingStatus(base);
  const dns = status.networkOptimization.optimizeDns;
  dns.currentValue = "automatic";
  dns.adapterGuids = ["11111111-2222-3333-4444-555555555555"];
  assert.deepEqual(reviewedChanges(base, status).find(item => item.key === "networkOptimization.optimizeDns")?.adapterGuids, dns.adapterGuids);
});

test("review excludes unavailable fallback DNS and lists coupled settings explicitly", () => {
  const preset = generatePresetConfig("balanced");
  const status = matchingStatus(preset);
  Object.assign(status.networkOptimization.optimizeDns, { applicable: false, currentValue: null });
  const current = createCurrentConfig(status, preset);
  assert.equal(current.success, true);
  assert.deepEqual(current.pendingCurrent, ["networkOptimization.optimizeDns"]);
  const config = setItemTarget(current.config, "uiOptimization", "disableTransparency", !status.uiOptimization.disableTransparency.currentValue);
  const review = reviewedChanges(config, status);
  assert.deepEqual(review.map(item => item.key), ["uiOptimization.disableTransparency"]);
  Object.assign(status.networkOptimization.optimizeDns, { applicable: true, currentValue: "automatic" });
  assert.equal(review.some(item => item.key === "networkOptimization.optimizeDns"), false);
  const scheme = status.powerManagement.ultimatePerformancePlan;
  scheme.currentValue = scheme.currentValue === "balanced" ? "ultimatePerformance" : "balanced";
  const dependencies = reviewedChanges(config, status).filter(item => item.dependency);
  assert.equal(dependencies.length, 6);
  assert.ok(dependencies.some(item => item.key === "cpuOptimization.disableCoreParking"));
});

test("DEP downgrades remain visible as high risk even when an import claims to be a built-in preset", () => {
  const base = generatePresetConfig("balanced");
  const status = matchingStatus(base);
  status.securityOptimization.optimizeDEP.currentValue = "AlwaysOn";
  for (const target of ["OptIn", "OptOut", "AlwaysOff", "systemDefault"]) {
    const candidate = setItemTarget(base, "securityOptimization", "optimizeDEP", target);
    const result = convertConfig(candidate, status);
    assert.equal(result.success, true);
    if (target === "AlwaysOff") assert.equal(result.config.preset, "custom");
    assert.equal(countChanges(result.config, status).highRisk, 1);
    const [first] = reviewedChanges(result.config, status);
    assert.equal(first.key, "securityOptimization.optimizeDEP");
    assert.match(first.risk ?? "", /DEP/);
  }
  assert.equal(convertConfig(base).success, true);
});

test("repair is opt-in and supported Boost values round trip without a pending change", () => {
  for (const boost of [5, 6]) {
    const config = setItemTarget(generatePresetConfig("balanced"), "powerManagement", "aggressiveBoost", boost);
    assert.equal(getItemTarget(config, "powerManagement", "aggressiveBoost"), boost);
    assert.equal(convertConfig(config).success, true);
    const status = matchingStatus(config);
    const nagle = status.networkOptimization.disableNagle;
    Object.assign(nagle, { repairable: true, stateConsistent: false, currentValue: null });
    assert.equal(countChanges(config, status).unavailable, 0);
    assert.deepEqual(reviewedChanges(config, status), []);
    nagle.repairSelected = true;
    assert.deepEqual(reviewedChanges(config, status).map(i => [i.key, i.repair]), [["networkOptimization.disableNagle", true]]);
    nagle.available = false;
    assert.equal(countChanges(config, status).unavailable, 1);
    assert.deepEqual(reviewedChanges(config, status), []);
  }
});

test("category counts and synced preset use the same changed-state rules", () => {
  const config = generatePresetConfig("balanced");
  const status = matchingStatus(config);
  const unchangedCounts = countCategoryChanges(config, status);

  assert.equal(Object.values(unchangedCounts).reduce((sum, count) => sum + count, 0), 0);
  assert.equal(resolveSyncedActivePreset(config, status), "current");

  const currentFastStartup = getItemTarget(config, "bootOptimization", "fastStartup");
  assert.equal(typeof currentFastStartup, "boolean");
  const changed = setItemTarget(config, "bootOptimization", "fastStartup", !currentFastStartup);
  const changedCounts = countCategoryChanges(changed, status);

  assert.equal(changedCounts.bootOptimization, 1);
  assert.equal(Object.values(changedCounts).reduce((sum, count) => sum + count, 0), countChanges(changed, status).changed);
  assert.equal(resolveSyncedActivePreset(changed, status), "custom");

  status.bootOptimization.fastStartup.available = false;
  assert.equal(resolveSyncedActivePreset(changed, status), "current");
});

test("legacy migration preserves inapplicable items and refuses unknown live states", () => {
  const config = generatePresetConfig("conservative");
  const status = matchingStatus(config);
  const legacy = {
    version: "1.0",
    preset: "custom",
    categories: Object.fromEntries(categories.map(category => [
      category.id,
      {
        enabled: false,
        items: Object.fromEntries(category.items.map(item => [
          item.id, category.id === "serviceOptimization" ? { enabled: false, action: "manual" } : false,
        ])),
      },
    ])),
  };

  const fax = status.serviceOptimization.fax;
  fax.applicable = false;
  fax.currentValue = null;
  const migrated = migrateLegacyV1Config(legacy, status);
  assert.equal(migrated.success, true);
  assert.equal(getItemTarget(migrated.config, "serviceOptimization", "fax"), getItemTarget(config, "serviceOptimization", "fax"));
  assert.equal(countChanges(migrated.config, status).unavailable, 0);

  fax.applicable = true;
  fax.available = false;
  const unknown = migrateLegacyV1Config(legacy, status);
  assert.equal(unknown.success, false);
  assert.match(unknown.errors.join(" "), /serviceOptimization\.items\.fax requires an available live system status/);
});
