import { it, expect } from "vitest";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { readHelperCompletion, waitForHelperCompletion } from "../../lib/helper-completion.js";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

it.skipIf(process.platform !== "darwin")("helper writes the actual exit code only after its delayed CLI returns", async () => {
  const dir = mkdtempSync(join(tmpdir(), "pim-done-test-"));
  try {
    writeFileSync(join(dir, "contacts-cli"), '#!/bin/zsh\nprint -n partial\nsleep 0.1\nexit 7\n', { mode: 0o755 });
    const out = join(dir, "out");
    const child = spawn("/bin/zsh", ["-f", fileURLToPath(new URL("../../helper/pim-helper", import.meta.url)), "contacts-cli", out, join(dir, "err")], {
      env: { ...process.env, APPLE_PIM_BIN_DIR: dir }, stdio: "ignore",
    });
    const exited = new Promise((resolve) => child.on("exit", resolve));
    expect(await exited).toBe(7);
    expect(await waitForHelperCompletion(`${out}.done`, 20)).toBe(7);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

it("retains completion across a timeout handoff after the dispatcher exits", async () => {
  const dir = mkdtempSync(join(tmpdir(), "pim-done-test-"));
  try {
    writeFileSync(join(dir, "out.done"), "7\n");
    expect(await waitForHelperCompletion(join(dir, "out.done"), 20)).toBe(7);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

it("waits for a delayed writer, ignoring output and invalid completion data", async () => {
  const dir = mkdtempSync(join(tmpdir(), "pim-done-test-"));
  try {
    const marker = join(dir, "out.done");
    writeFileSync(join(dir, "out"), "partial");
    writeFileSync(marker, "not complete");
    expect(readHelperCompletion(marker)).toBeNull();
    const timer = setTimeout(() => writeFileSync(marker, "0\n"), 30);
    try { expect(await waitForHelperCompletion(marker, 500, () => false, 5)).toBe(0); }
    finally { clearTimeout(timer); }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

it("returns indeterminate at a fixed hard bound without a marker", async () => {
  const dir = mkdtempSync(join(tmpdir(), "pim-done-test-"));
  try {
    expect(await waitForHelperCompletion(join(dir, "out.done"), 10, () => false, 1)).toBeNull();
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
