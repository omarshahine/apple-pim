import { it, expect } from "vitest";
import { createHelperQueue } from "../../lib/helper-queue.js";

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
