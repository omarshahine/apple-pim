import { it, expect } from "vitest";
import { createHelperQueue } from "../../lib/helper-queue.js";
import { execFileSync } from "node:child_process";

it("bounds queued callers, skips expired writes and resumes after the active helper stops", async () => {
  let releaseActive, calls = 0;
  const run = createHelperQueue((_cli, _args, _env, _timeout, _bin, { onIdle }) => {
    calls++;
    if (calls === 1) {
      releaseActive = onIdle;
      return Promise.reject(new Error("active outcome is unknown"));
    }
    onIdle();
    return Promise.resolve({ success: true });
  });
  await expect(run("sample-cli", ["write"], {}, 20, "synthetic")).rejects.toThrow("unknown");
  await expect(run("sample-cli", ["write"], {}, 20, "synthetic")).rejects.toThrow("this command was not started");
  expect(calls).toBe(1);
  releaseActive();
  await expect(run("sample-cli", ["write"], {}, 1000, "synthetic")).resolves.toEqual({ success: true });
  expect(calls).toBe(2);
});

it("releases expired request payloads while the active helper stays blocked", () => {
  const moduleURL = new URL("../../lib/helper-queue.js", import.meta.url).href;
  execFileSync(process.execPath, ["--expose-gc", "--input-type=module", "-e", `
    import { createHelperQueue } from ${JSON.stringify(moduleURL)};
    const run = createHelperQueue((...args) => {
      globalThis.releaseActive = args.at(-1).onIdle;
      return Promise.reject(new Error("blocked"));
    });
    globalThis.keepQueue = run;
    await run("sample", [], {}, 20, "synthetic").catch(() => {});
    let weak;
    (() => {
      const payload = { body: "synthetic payload" };
      weak = new WeakRef(payload);
      run("sample", [payload], {}, 5, "synthetic").catch(() => {});
    })();
    await new Promise(r => setTimeout(r, 30));
    for (let i = 0; i < 5; i++) {
      global.gc();
      await new Promise(r => setTimeout(r, 5));
    }
    if (weak.deref() !== undefined) throw new Error("expired payload retained");
  `], { stdio: "pipe" });
});
