import { afterEach, describe, expect, it } from "vitest";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { isOpenWaitFailure, launchHelper } from "../../lib/cli-runner.js";
import { waitForHelperCompletion } from "../../lib/helper-completion.js";

// `open -W` sometimes exits 1 with "Unable to block on applications (initial call to
// kevent() failed: No such process)" while the helper runs to completion. The runner used
// to reject on that exit code, which surfaced in apple_pim_system as a domain with
// permissionStatus "error" even though TCC had it authorized.

describe("isOpenWaitFailure", () => {
  it("accepts both observed wordings", () => {
    expect(
      isOpenWaitFailure(
        "Unable to block on applications (initial call to kevent() failed: No such process)\n",
      ),
    ).toBe(true);
    expect(isOpenWaitFailure("Unable to block on application (GetProcessPID() returned -600)")).toBe(
      true,
    );
  });

  it("rejects real launch failures and mixed output", () => {
    expect(isOpenWaitFailure("")).toBe(false);
    expect(isOpenWaitFailure("LSOpenURLsWithRole() failed with error -1712")).toBe(false);
    expect(
      isOpenWaitFailure(
        "Unable to block on applications (initial call to kevent() failed: No such process)\n" +
          "The application cannot be opened because its executable is missing.",
      ),
    ).toBe(false);
  });
});

const onMac = process.platform === "darwin" ? describe : describe.skip;

// End to end through launchHelper with a stand-in for /usr/bin/open. The fake parses the
// real `-W -a <app> --args <cli> <out> <err> ...` argv, starts a detached dispatcher whose
// argv carries <out> (as the real one does), and returns at once with the stderr and exit
// code chosen by FAKE_OPEN_RC / FAKE_OPEN_ERR. The dispatcher writes FAKE_PAYLOAD only after
// a delay, so every case below has `open` returning BEFORE the helper has finished. The
// dispatcher must not inherit the fake's stdio: launchd starts the real one, so it never
// holds open's pipes, and if it did, node's "close" would wait for it and hide the race.
onMac("launchHelper when open -W cannot wait", () => {
  const KEVENT =
    "Unable to block on applications (initial call to kevent() failed: No such process)";
  let dir;
  let fakeOpen;

  afterEach(() => {
    if (dir) rmSync(dir, { recursive: true, force: true });
    dir = undefined;
  });

  function setup() {
    dir = mkdtempSync(join(tmpdir(), "pim-fake-open-"));
    fakeOpen = join(dir, "open");
    mkdirSync(join(dir, "Contents"));
    copyFileSync(fileURLToPath(new URL("../../helper/Info.plist", import.meta.url)), join(dir, "Contents/Info.plist"));
    writeFileSync(join(dir, "contacts-cli"), '#!/bin/zsh\nsleep "${FAKE_DELAY:-0.4}"\nprint -rn -- "$FAKE_PAYLOAD"\nexit "${FAKE_CLI_RC:-0}"\n', { mode: 0o755 });
    writeFileSync(
      fakeOpen,
      [
        "#!/bin/zsh",
        "while [[ $1 != --args ]]; do shift; done; shift",
        'out="$2"; err="$3"',
        'if [[ -n ${FAKE_OUT_LOCATION:-} ]]; then print -r -- "$out" > "$FAKE_OUT_LOCATION"; fi',
        'if [[ "$FAKE_OPEN_ERR" != LSOpen* ]]; then',
        "/bin/zsh -c 'sleep \"${FAKE_LAUNCH_DELAY:-0}\"; /bin/zsh -f \"$FAKE_DISPATCHER\" \"$@\"' dispatcher \"$@\" </dev/null >/dev/null 2>&1 &!",
        'fi',
        'print -r -- "$FAKE_OPEN_ERR" >&2',
        'sleep "${FAKE_OPEN_HOLD:-0}"',
        'exit "$FAKE_OPEN_RC"',
        "",
      ].join("\n"),
    );
    chmodSync(fakeOpen, 0o755);
  }

  const run = (env) =>
    launchHelper("contacts-cli", ["auth-status"], { PATH: "/usr/bin:/bin", FAKE_DISPATCHER: fileURLToPath(new URL("../../helper/pim-helper", import.meta.url)), ...env }, 10_000, dir, {
      openBin: fakeOpen, helperApp: dir,
    });

  for (const version of [null, 0]) {
    it(`rejects a mutation before launching a legacy helper (version ${version})`, async () => {
      setup();
      writeFileSync(join(dir, "Contents/Info.plist"), `<?xml version="1.0"?><plist version="1.0"><dict>${version === null ? "" : `<key>ApplePIMCompletionProtocolVersion</key><integer>${version}</integer>`}</dict></plist>`);
      const launched = join(dir, "launched");
      let released = false;
      await expect(launchHelper("contacts-cli", ["update"], { FAKE_OUT_LOCATION: launched }, 1000, dir, {
        openBin: fakeOpen, helperApp: dir, onIdle: () => { released = true; },
      })).rejects.toThrow("./setup.sh --install");
      expect(existsSync(launched)).toBe(false);
      expect(released).toBe(true);
    });
  }

  it("allows a legacy helper to read without a completion marker", async () => {
    setup();
    writeFileSync(join(dir, "Contents/Info.plist"), '<?xml version="1.0"?><plist version="1.0"><dict/></plist>');
    writeFileSync(fakeOpen, `#!/bin/zsh\nwhile [[ $1 != --args ]]; do shift; done; shift\nprint -rn -- '{"authorization":"authorized"}' > "$2"\n`);
    await expect(run({})).resolves.toEqual({ authorization: "authorized" });
  });

  it("allows mutations with the shipped completion protocol", async () => {
    setup();
    await expect(launchHelper("contacts-cli", ["update"], {
      PATH: "/usr/bin:/bin", FAKE_DISPATCHER: fileURLToPath(new URL("../../helper/pim-helper", import.meta.url)),
      FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT, FAKE_PAYLOAD: '{"success":true}', FAKE_DELAY: "0.01",
    }, 1000, dir, { openBin: fakeOpen, helperApp: dir })).resolves.toEqual({ success: true });
  });

  it("resolves the helper's output when open exits 1 (the smoke-test failure)", async () => {
    setup();
    await expect(
      run({ FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT, FAKE_PAYLOAD: '{"authorization":"authorized"}' }),
    ).resolves.toEqual({ authorization: "authorized" });
  });

  it("waits for the output when open exits 0 before the helper finishes", async () => {
    setup();
    await expect(
      run({
        FAKE_OPEN_RC: "0",
        FAKE_OPEN_ERR: "Unable to block on application (GetProcessPID() returned 18446744073709551016)",
        FAKE_PAYLOAD: '{"authorization":"authorized"}',
      }),
    ).resolves.toEqual({ authorization: "authorized" });
  });

  it("rejects a CLI failure using its marker exit code and error payload", async () => {
    setup();
    await expect(
      run({
        FAKE_OPEN_RC: "1",
        FAKE_OPEN_ERR: KEVENT,
        FAKE_PAYLOAD: '{"success":false,"error":"SMTP auth failed"}',
        FAKE_CLI_RC: "1",
      }),
    ).rejects.toThrow("SMTP auth failed");
  });

  it("preserves indexed partial batch results when the CLI exited successfully", async () => {
    setup();
    const partial = { success: false, createdCount: 1, errors: [{ index: 1, error: "Invalid start date" }] };
    await expect(run({ FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT, FAKE_PAYLOAD: JSON.stringify(partial) })).resolves.toEqual(partial);
  });

  it("holds a timed-out helper until its dispatcher has stopped", async () => {
    setup();
    const start = Date.now();
    let release;
    let idle = false;
    const stopped = new Promise((resolve) => { release = () => { idle = true; resolve(); }; });
    await expect(launchHelper("contacts-cli", ["update"], {
      PATH: "/usr/bin:/bin", FAKE_DISPATCHER: fileURLToPath(new URL("../../helper/pim-helper", import.meta.url)), FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT,
      FAKE_PAYLOAD: "{}",
    }, 100, dir, { openBin: fakeOpen, helperApp: dir, onIdle: release })).rejects.toThrow("outcome is unknown");
    expect(idle).toBe(false);
    await stopped;
    expect(Date.now() - start).toBeGreaterThanOrEqual(400);
  });

  it("recovers when the dispatcher already exited during the timeout handoff", async () => {
    setup();
    let release;
    const idle = new Promise((resolve) => { release = resolve; });
    await expect(launchHelper("contacts-cli", ["update"], {
      PATH: "/usr/bin:/bin", FAKE_DISPATCHER: fileURLToPath(new URL("../../helper/pim-helper", import.meta.url)),
      FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT, FAKE_DELAY: "0", FAKE_OPEN_HOLD: "1", FAKE_PAYLOAD: "{}",
    }, 200, dir, { openBin: fakeOpen, helperApp: dir, onIdle: release, recoveryTimeoutMs: 1000 })).rejects.toThrow("indeterminate");
    expect(await idle).toBeUndefined();
  });

  it("retains late-writer output at the hard bound and resumes only after completion", async () => {
    setup();
    const location = join(dir, "output-location");
    let release;
    const idle = new Promise((resolve) => { release = resolve; });
    await expect(launchHelper("contacts-cli", ["update"], {
      PATH: "/usr/bin:/bin", FAKE_DISPATCHER: fileURLToPath(new URL("../../helper/pim-helper", import.meta.url)),
      FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT, FAKE_PAYLOAD: "{}",
      FAKE_LAUNCH_DELAY: "0.6", FAKE_DELAY: "0.2", FAKE_OUT_LOCATION: location,
    }, 200, dir, { openBin: fakeOpen, helperApp: dir, onIdle: release, recoveryTimeoutMs: 20 })).rejects.toThrow("indeterminate");
    const state = await idle;
    const out = readFileSync(location, "utf8").trim();
    expect(state.error.message).toContain("indeterminate");
    expect(state.ready()).toBe(false);
    expect(existsSync(dirname(out))).toBe(true);
    expect(await waitForHelperCompletion(`${out}.done`, 2000)).toBe(0);
    expect(state.ready()).toBe(true);
    expect(existsSync(dirname(out))).toBe(false);
  });

  it("uses the helper exit code even when output looks successful", async () => {
    setup();
    await expect(run({ FAKE_OPEN_RC: "1", FAKE_OPEN_ERR: KEVENT, FAKE_PAYLOAD: "{}", FAKE_CLI_RC: "7" })).rejects.toThrow("code 7");
  });

  it("still fails a real launch error", async () => {
    setup();
    await expect(
      run({
        FAKE_OPEN_RC: "1",
        FAKE_OPEN_ERR: "LSOpenURLsWithRole() failed with error -1712",
        FAKE_PAYLOAD: '{"authorization":"authorized"}',
      }),
    ).rejects.toThrow("-1712");
  });
});
