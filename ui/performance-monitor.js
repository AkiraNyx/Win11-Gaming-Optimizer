"use strict";

const MAX_SAMPLE_BYTES = 128 * 1024;

function createPoolTrend() {
  const minutes = [];
  let start, last, sum, count;
  return (time, value) => {
    if (!Number.isFinite(time) || !Number.isFinite(value) || value < 0) {
      last = undefined;
      return null;
    }
    if (last === undefined || time < last || time - last > 15_000) {
      minutes.length = 0;
      start = time;
      sum = count = 0;
    }
    if (time === last) return null;
    last = time;
    if (time - start >= 60_000) {
      minutes.push(sum / count);
      if (minutes.length > 10) minutes.shift();
      start += 60_000;
      sum = count = 0;
    }
    sum += value;
    count++;
    if (minutes.length < 10) return { minutes: minutes.length };
    const deltaMB = minutes[9] - minutes[0];
    const rises = minutes.filter((average, i) => i > 0 && average > minutes[i - 1]).length;
    const threshold = Math.max(128, minutes[0] * 0.1);
    const warning = rises >= 8 && deltaMB >= threshold && value - minutes[0] >= threshold;
    return { minutes: 10, deltaMB: Math.round(deltaMB), rises, warning };
  };
}

function createPerformanceMonitor(spawnWorker, stopWorker, { intervalMs = 1_000, timeoutMs = 10_000 } = {}) {
  let worker = null;
  let active = null;
  let manual = null;
  let timer = null;
  let latest = null;
  let failure = null;
  let closed = false;
  let stopping = null;
  let failedStop = null;
  let closePromise = null;
  const poolTrend = createPoolTrend();

  function stop(child) {
    let exited = false;
    child.once("close", () => {
      exited = true;
      if (failedStop !== child) return;
      failedStop = null;
      startTimer();
    });
    stopping = (async () => {
      let cause;
      try { await stopWorker(child); } catch (error) { cause = error; }
      if (exited || child.exitCode != null || child.signalCode != null) return;
      failedStop = child;
      failure = new Error("Previous performance monitor did not stop", { cause });
      stopTimer();
    })().finally(() => { stopping = null; });
    return stopping;
  }

  function finish(error, result) {
    if (error) failure = error;
    else {
      latest = result;
      failure = null;
    }
    const request = active;
    active = null;
    if (!request) return;
    clearTimeout(request.timeout);
    if (error) request.reject(error);
    else request.resolve(result);
  }

  function connect() {
    const child = spawnWorker();
    worker = child;
    let buffer = Buffer.alloc(0);
    let diagnostic = Buffer.alloc(0);
    const fail = (error, terminate = true) => {
      if (worker !== child) return;
      worker = null;
      finish(error);
      if (terminate) void stop(child);
    };

    child.stderr.on("data", (chunk) => {
      const sizeLeft = 4096 - diagnostic.length;
      if (sizeLeft > 0) diagnostic = Buffer.concat([diagnostic, chunk.subarray(0, sizeLeft)]);
    });
    child.on("error", (error) => fail(error));
    child.on("close", () => fail(new Error(diagnostic.toString("utf8").trim() || "Performance monitor exited"), false));
    child.stdin.on("error", (error) => fail(error));
    child.stdout.on("error", (error) => fail(error));
    child.stdout.on("data", (chunk) => {
      if (worker !== child) return;
      if (buffer.length + chunk.length > MAX_SAMPLE_BYTES) {
        fail(new Error("Performance monitor response exceeded its size limit"));
        return;
      }
      buffer = Buffer.concat([buffer, chunk]);
      const newline = buffer.indexOf(0x0a);
      if (newline === -1) return;
      try {
        if (!active || newline !== buffer.length - 1) throw new Error("Unexpected performance monitor response");
        const result = JSON.parse(buffer.subarray(0, newline).toString("utf8"));
        if (typeof result?.timestamp !== "string" || !result.cpu || !result.memory || !result.commit || !result.paging
          || !Array.isArray(result.topProcesses)) throw new Error("Invalid performance monitor response");
        buffer = Buffer.alloc(0);
        const trend = poolTrend(Date.parse(result.timestamp), result.paging.nonpagedPoolMB);
        if (trend) result.paging.nonpagedTrend = trend;
        finish(null, result);
      } catch (error) {
        fail(error);
      }
    });
    return child;
  }

  function sample(fresh) {
    if (closed) return Promise.reject(new Error("Performance monitor is closed"));
    if (failedStop) return Promise.reject(failure);
    if (active) return active.promise;
    if (stopping) return stopping.then(() => sample(fresh));
    let child;
    try {
      child = worker || connect();
    } catch (error) {
      failure = error;
      return Promise.reject(error);
    }
    const request = {};
    request.promise = new Promise((resolve, reject) => {
      Object.assign(request, { resolve, reject });
    });
    active = request;
    request.timeout = setTimeout(() => {
      if (active !== request) return;
      worker = null;
      finish(new Error("Performance monitor timed out"));
      void stop(child);
    }, timeoutMs);
    child.stdin.write(fresh ? "sample-now\n" : "sample\n");
    return request.promise;
  }

  function startTimer() {
    if (closed || failedStop || manual || timer) return;
    timer = setInterval(() => {
      if (!stopping) void sample(false).catch(() => {});
    }, intervalMs);
    timer.unref();
  }

  function stopTimer() {
    clearInterval(timer);
    timer = null;
  }

  return {
    async read() {
      if (closed) throw new Error("Performance monitor is closed");
      startTimer();
      if (failure) throw failure;
      return latest ?? await (manual || sample(false));
    },
    refresh() {
      if (manual) return manual;
      stopTimer();
      manual = (async () => {
        // A running automatic sample can finish, but cannot satisfy a manual request.
        if (active) await active.promise.catch(() => {});
        return sample(true);
      })().finally(() => {
        manual = null;
        startTimer();
      });
      return manual;
    },
    close() {
      if (closePromise) return closePromise;
      closed = true;
      stopTimer();
      const child = worker;
      worker = null;
      finish(new Error("Performance monitor is closed"));
      if (!child || child.exitCode !== null) {
        closePromise = Promise.resolve(stopping).then(() => failedStop ? stopWorker(failedStop) : undefined);
        return closePromise;
      }
      closePromise = new Promise((resolve, reject) => {
        const deadline = setTimeout(() => void stop(child).then(() => failedStop ? reject(failure) : resolve()), 2_000);
        child.once("close", () => {
          clearTimeout(deadline);
          resolve();
        });
        child.stdin.end();
      });
      return closePromise;
    },
  };
}

module.exports = { createPerformanceMonitor, createPoolTrend };
