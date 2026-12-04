import { join } from "path";
import {
  accessSync,
  constants,
  existsSync,
  lstatSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  rmSync,
} from "fs";
import { homedir, tmpdir } from "os";
import { spawnProcess } from "./safe-shell.js";
import { createHelperQueue } from "./helper-queue.js";

/**
 * Probe candidate binary directories and classify each one.
 *
 * Distinguishes the failure modes that `existsSync` alone conflates —
 * most importantly a DANGLING SYMLINK (the repo the link points into was
 * moved, renamed, or cleaned), which `existsSync` reports as "missing"
 * because it follows the link. That conflation once sent debugging down
 * the wrong path entirely: the resolver silently fell through to an
 * unbuilt plugin-cache directory and the error blamed *that* path.
 *
 * @param {string[]} extraLocations - Additional directories to check first.
 * @returns {Array<{dir: string, status: "ok"|"missing"|"dangling-symlink"|"not-executable", target: string|null}>}
 */
export function probeSwiftBinDirs(extraLocations = []) {
  const locations = [
    ...extraLocations,
    // ~/.local/bin (setup.sh --install target)
    join(homedir(), ".local", "bin"),
  ];

  return locations.map((dir) => {
    const cliPath = join(dir, "calendar-cli");
    let status = "missing";
    let target = null;
    try {
      const lst = lstatSync(cliPath); // does NOT follow symlinks
      if (lst.isSymbolicLink()) {
        try {
          target = readlinkSync(cliPath);
        } catch {}
        try {
          accessSync(cliPath, constants.X_OK); // follows the link
          status = "ok";
        } catch {
          status = "dangling-symlink";
        }
      } else {
        try {
          accessSync(cliPath, constants.X_OK);
          status = "ok";
        } catch {
          status = "not-executable";
        }
      }
    } catch {
      status = "missing";
    }
    return { dir, status, target };
  });
}

/**
 * Render a probe result as an actionable multi-line diagnosis.
 * @param {ReturnType<typeof probeSwiftBinDirs>} probe
 * @returns {string}
 */
export function describeBinDirProblem(probe) {
  const lines = ["Swift CLI binaries not found. Locations checked:"];
  for (const { dir, status, target } of probe) {
    if (status === "dangling-symlink") {
      lines.push(
        `  - ${dir}: BROKEN SYMLINK -> ${target} (target no longer exists — was the source repo moved, renamed, or cleaned?)`,
      );
    } else if (status === "not-executable") {
      lines.push(`  - ${dir}: present but not executable`);
    } else {
      lines.push(`  - ${dir}: ${status}`);
    }
  }
  lines.push(
    "Fix: run setup.sh --install from the apple-pim repo (copies binaries into ~/.local/bin),",
    "or run scripts/doctor.sh for a full diagnosis.",
  );
  return lines.join("\n");
}

/**
 * Locate Swift CLI binaries by checking multiple locations in order.
 * Skips dangling symlinks and non-executable entries instead of
 * accepting them. When nothing valid is found, still returns the first
 * candidate; the eventual call-time error re-probes and reports every
 * location checked (see assertCLIUsable), so no state is shared here.
 *
 * @param {string[]} extraLocations - Additional directories to check first.
 * @returns {string} Path to the directory containing CLI binaries.
 */
export function findSwiftBinDir(extraLocations = []) {
  const probe = probeSwiftBinDirs(extraLocations);
  const ok = probe.find((p) => p.status === "ok");
  return ok ? ok.dir : probe[0].dir;
}

/**
 * Helper to calculate relative date string from days offset.
 * @param {number} daysOffset - Number of days to offset from today.
 * @returns {string} Date in YYYY-MM-DD format.
 */
export function relativeDateString(daysOffset) {
  const date = new Date();
  date.setDate(date.getDate() + daysOffset);
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, "0");
  const day = String(date.getDate()).padStart(2, "0");
  return `${year}-${month}-${day}`;
}

/** Default timeout for CLI execution (30 seconds). */
const DEFAULT_TIMEOUT_MS = 30_000;

/**
 * Timeout for a helper call that may show a macOS permission dialog.
 * A human has to find and click the prompt; 30s is routinely too short
 * and a timed-out first grant leaves the helper wedged (see reaping).
 */
const PROMPT_TIMEOUT_MS = 120_000;

/**
 * A resident helper older than this is stale by definition: no legitimate
 * call outlives PROMPT_TIMEOUT_MS (the longest window we ever grant), so
 * the margin only covers scheduling slop. Deliberately independent of the
 * per-call timeout — a concurrent 30s call must never reap a helper that
 * is legitimately serving another call's TCC dialog.
 *
 * Keep in sync with STALE_HELPER_SECONDS in scripts/doctor.sh.
 */
const STALE_HELPER_SECONDS = Math.ceil(PROMPT_TIMEOUT_MS / 1000) + 10;

/**
 * CLIs whose access is gated by a per-responsible-process TCC service.
 *
 * calendar/reminder/contacts go through EventKit and Contacts, which attribute
 * to the responsible process. mail-cli is here for the same reason by a
 * different route: its reads open Mail's Envelope Index under ~/Library/Mail,
 * which is Full Disk Access, and its writes drive Mail.app over JXA, which is
 * Automation. A host without those grants (the gateway's node, say) gets
 * notDetermined and needs the helper's stable bundle identity.
 *
 * Membership alone does not force the helper: probeRoute() still tries direct
 * first and only falls back when TCC actually refuses this process tree.
 */
const HELPER_ELIGIBLE_CLIS = new Set([
  "calendar-cli",
  "reminder-cli",
  "contacts-cli",
  "mail-cli",
]);

/**
 * calendar-cli commands that may read the local Calendar store, which is Full
 * Disk Access. They alone may move to a helper that can read the store when
 * this host cannot: see canReadCalendarStore(). mail-cli routes the whole CLI
 * on Full Disk Access because its writes look messages up in the Envelope
 * Index too; calendar's writes never read the store.
 */
const CALENDAR_STORE_READS = new Set(["events", "get", "search"]);

/**
 * reminder-cli commands that read the Reminders database (sections, subtasks,
 * tags, flags and the rest of the metadata EventKit does not expose), which is
 * Full Disk Access like the Calendar store. The private ReminderKit writes are
 * here too: they read the database back to verify, and refuse to write without
 * it. Those writes are never retried direct after a helper failure, because a
 * write is not idempotent the way a read is.
 */
const REMINDER_PRIVATE_WRITES = new Set([
  "set-flag", "add-subtask", "move-subtask", "set-section", "set-tags",
]);
const REMINDER_STORE_COMMANDS = new Set([
  "lists", "items", "get", "search", ...REMINDER_PRIVATE_WRITES,
]);

/**
 * Filesystem name of the helper bundle.
 *
 * It is "Apple PIM Helper.app" rather than "PIMHelper.app" because that string
 * is the one macOS shows the user: LaunchServices takes the name in a TCC
 * prompt and in System Settings > Privacy & Security from the bundle's
 * FILENAME, and deliberately ignores a CFBundleDisplayName that disagrees with
 * it (otherwise an app could masquerade as another). The bundle has always
 * declared CFBundleName = "Apple PIM Helper"; only the directory name moves
 * the needle.
 *
 * The bundle IDENTIFIER is untouched, which is what TCC keys grants on, so
 * this rename costs no permissions — scripts/build-helper-app.sh migrates an
 * old install with `mv`, which leaves the signature byte-identical.
 */
const HELPER_APP_NAME = "Apple PIM Helper.app";

/** What installs from before the rename are called. Resolved as a fallback so a host
 * that has not re-run the installer keeps working. */
const LEGACY_HELPER_APP_NAME = "PIMHelper.app";

/**
 * Resolve the helper .app path (overridable for testing / non-default installs).
 *
 * Prefers the current name and falls back to the legacy one only when that is
 * what is actually on disk. When neither exists it returns the current-name
 * path, so the "not installed" message names the bundle we would install.
 */
function helperAppPath() {
  if (process.env.APPLE_PIM_HELPER_APP) return process.env.APPLE_PIM_HELPER_APP;
  const apps = join(homedir(), "Applications");
  const current = join(apps, HELPER_APP_NAME);
  if (existsSync(current)) return current;
  const legacy = join(apps, LEGACY_HELPER_APP_NAME);
  if (existsSync(legacy)) return legacy;
  return current;
}

/** Spawn a system binary and collect stdout; never rejects. */
function runQuick(cmd, args) {
  return new Promise((resolve) => {
    const proc = spawnProcess(cmd, args, {
      env: { PATH: "/usr/bin:/bin" },
    });
    let out = "";
    proc.stdout?.on("data", (d) => (out += d.toString()));
    proc.on("close", (code) => resolve({ code, out }));
    proc.on("error", () => resolve({ code: -1, out: "" }));
  });
}

/** Parse `ps -o etime=` output ([[dd-]hh:]mm:ss) into seconds. */
function parseEtimeSeconds(etime) {
  const trimmed = etime.trim();
  if (!trimmed) return null;
  let days = 0;
  let rest = trimmed;
  const dashIdx = rest.indexOf("-");
  if (dashIdx !== -1) {
    days = parseInt(rest.slice(0, dashIdx), 10) || 0;
    rest = rest.slice(dashIdx + 1);
  }
  const parts = rest.split(":").map((p) => parseInt(p, 10) || 0);
  while (parts.length < 3) parts.unshift(0);
  const [hh, mm, ss] = parts;
  return days * 86400 + hh * 3600 + mm * 60 + ss;
}

/**
 * `pgrep -f` pattern matching the resident dispatcher process, as an extended regex.
 *
 * The literal it replaces, "PIMHelper.app/Contents/MacOS/pim-helper", stopped matching
 * anything when the bundle gained a Mach-O launcher. CFBundleExecutable is now a compiled
 * stub that execv()s /bin/zsh on a path it builds by appending "/../Resources/pim-helper.sh"
 * to its own directory WITHOUT normalizing it (helper/launcher.c), so the resident process
 * command line reads:
 *
 *     /bin/zsh "~/Applications/Apple PIM Helper.app/Contents/MacOS/../Resources/pim-helper.sh" ...
 *
 * "Contents/MacOS/" is present and "Contents/MacOS/pim-helper" is not, so the old literal
 * matched nothing, findHelperProcesses() always returned empty, and reapStaleHelpers() was
 * silently a no-op against exactly the -1712 wedge it exists to clear.
 *
 * This is the pattern scripts/doctor.sh already uses. It matches every layout a resident
 * dispatcher can have: both bundle names (the current "Apple PIM Helper.app" and the
 * legacy "PIMHelper.app", which stays installed until the user re-runs the installer) and
 * both script locations (the launcher's ".../Contents/MacOS/../Resources/pim-helper.sh" and
 * the pre-launcher bundles still in the wild, whose script sat at "Contents/MacOS/pim-helper").
 *
 * It must NOT match the `open -W -a "~/Applications/Apple PIM Helper.app" --args ...` parent
 * this runner spawns. It doesn't: that argv names the bundle but never descends into it, so
 * it carries no "Contents/". This matters more than the widening does -- killing the parent
 * would abort a live call rather than clear a wedged one.
 */
export const HELPER_PROC_MARKER = "(Apple PIM Helper|PIMHelper)\\.app/Contents/.*pim-helper";

/**
 * Find resident pim-helper dispatcher processes for the installed helper.
 * @returns {Promise<Array<{pid: number, ageSeconds: number|null}>>}
 */
export async function findHelperProcesses() {
  const { out } = await runQuick("/usr/bin/pgrep", ["-f", HELPER_PROC_MARKER]);
  const pids = out
    .split("\n")
    .map((l) => parseInt(l.trim(), 10))
    .filter((n) => Number.isFinite(n) && n > 0);

  const procs = [];
  for (const pid of pids) {
    const { out: etime } = await runQuick("/bin/ps", ["-o", "etime=", "-p", String(pid)]);
    procs.push({ pid, ageSeconds: parseEtimeSeconds(etime) });
  }
  return procs;
}

/**
 * Reap wedged helper instances before launching a new one.
 *
 * The helper app is single-instance: if a previous invocation hung (the
 * classic case is a first-run TCC dialog nobody answered), every later
 * `open -W` collides with the resident instance and fails with the
 * opaque Launch Services error -1712. A helper older than any legitimate
 * call (STALE_HELPER_SECONDS) can no longer be serving anyone — kill it
 * so the system self-heals instead of requiring pgrep/kill archaeology.
 */
async function reapStaleHelpers() {
  const staleAfterSeconds = STALE_HELPER_SECONDS;
  const procs = await findHelperProcesses();
  let reaped = 0;
  for (const { pid, ageSeconds } of procs) {
    if (ageSeconds !== null && ageSeconds > staleAfterSeconds) {
      try {
        process.kill(pid, "SIGTERM");
        reaped += 1;
      } catch {}
    }
  }
  if (reaped > 0) {
    // Give SIGTERM a moment; escalate to SIGKILL for anything that ignored it.
    await new Promise((r) => setTimeout(r, 500));
    for (const { pid, ageSeconds } of await findHelperProcesses()) {
      if (ageSeconds !== null && ageSeconds > staleAfterSeconds) {
        try {
          process.kill(pid, "SIGKILL");
        } catch {}
      }
    }
  }
  return reaped;
}

/**
 * True when `open -W`'s stderr is nothing but the "could not wait" family.
 *
 * Both wordings have been seen on launches whose helper wrote a complete,
 * valid out-file: "Unable to block on applications (initial call to kevent()
 * failed: No such process)" and "Unable to block on application
 * (GetProcessPID() returned <n>)". Anything else (-1712, a missing
 * executable, an unknown bundle) is a real launch failure. Mirrors the
 * allowlist in scripts/doctor.sh.
 */
export function isOpenWaitFailure(openStderr) {
  const lines = openStderr
    .split("\n")
    .map((l) => l.trim())
    .filter(Boolean);
  return lines.length > 0 && lines.every((l) => l.includes("Unable to block on application"));
}

/** How long a dispatcher that `open` failed to wait on may take to appear. */
const DISPATCHER_APPEAR_GRACE_MS = 5000;
const DISPATCHER_POLL_MS = 250;

function escapeRegex(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function fileHasContent(path) {
  try {
    return readFileSync(path).length > 0;
  } catch {
    return false;
  }
}

/**
 * Wait for the dispatcher serving this call to exit.
 *
 * The dispatcher's argv carries this call's unique scratch path and it stays
 * resident until the CLI exits (zsh does not exec the final command), so
 * `pgrep -f <scratch>` is an exact per-call completion signal. The out-file
 * alone is not: it is a live redirection and can be partially written.
 *
 * Returns once the dispatcher has been seen and is gone, or once it is gone
 * and output exists, or after DISPATCHER_APPEAR_GRACE_MS with neither (the
 * launch never happened). Recovery mode requires an observed dispatcher exit:
 * neither the appearance grace nor partial output proves a submitted launch
 * was cancelled. Its caller has already received an indeterminate outcome.
 */
export async function awaitDispatcherExit(
  scratch,
  outFile,
  errFile,
  isCancelled = () => false,
  {
    pgrep = (pattern) => runQuick("/usr/bin/pgrep", ["-f", pattern]),
    pollMs = DISPATCHER_POLL_MS, appearGraceMs = DISPATCHER_APPEAR_GRACE_MS,
    recoverStale = false,
    launcherPid,
    getChildren = (pid) => runQuick("/usr/bin/pgrep", ["-P", String(pid)]),
    isAlive = (pid) => { try { process.kill(pid, 0); return true; } catch (error) { return error.code !== "ESRCH"; } },
    reap = reapStaleHelpers,
  } = {},
) {
  const pattern = escapeRegex(scratch);
  const start = Date.now();
  let seen = false;
  const descendants = new Set();
  const pids = (out) => out.split(/\s+/).map(Number).filter((pid) => Number.isInteger(pid) && pid > 0);
  while (!isCancelled()) {
    const { code, out } = await pgrep(pattern);
    if (code !== undefined && code !== 0 && code !== 1) {
      // An unavailable process inventory cannot prove that a writer stopped.
      await new Promise((r) => setTimeout(r, pollMs));
      continue;
    }
    // A terminated `open` can remain visible briefly; it is not the dispatcher.
    const dispatcherPids = pids(out).filter((pid) => pid !== launcherPid);
    if (recoverStale) {
      // Record the CLI descendants BEFORE recovery can stop their dispatcher.
      // An orphaned writer must keep this slot occupied until it exits too.
      const pending = [...dispatcherPids, ...descendants];
      const visited = new Set();
      let inventoryValid = true;
      while (pending.length) {
        const pid = pending.pop();
        if (visited.has(pid)) continue;
        visited.add(pid);
        const children = await getChildren(pid);
        if (children.code !== 0 && children.code !== 1) { inventoryValid = false; break; }
        for (const child of pids(children.out)) { descendants.add(child); pending.push(child); }
      }
      if (!inventoryValid) {
        await new Promise((r) => setTimeout(r, pollMs));
        continue;
      }
      await reap();
    }
    for (const pid of descendants) if (!isAlive(pid)) descendants.delete(pid);
    const resident = dispatcherPids.length > 0 || descendants.size > 0;
    if (resident) {
      seen = true;
    } else if (seen || (!recoverStale && (fileHasContent(outFile) || fileHasContent(errFile)))) {
      return;
    } else if (!recoverStale && Date.now() - start >= appearGraceMs) {
      return;
    }
    await new Promise((r) => setTimeout(r, pollMs));
  }
}

/**
 * Serialize helper invocations within this process. The helper app is
 * single-instance, so two concurrent `open -W` calls would collide (the
 * second surfaces as -1712). Chaining them costs little — helper calls
 * are short — and removes the whole failure mode in-process.
 */
const runViaHelper = createHelperQueue(launchHelper);

/**
 * Whether the helper can read a CLI's local store (the Calendar store, the
 * Reminders database), keyed by CLI and binDir and kept for the life of this
 * process: see createCLIRunner(). Holds the probe's promise so concurrent first
 * reads share one launch. A probe that rejects is dropped, so the next store
 * read probes again.
 */
const helperReadsStore = new Map();

/**
 * Run a CLI through the helper app via Launch Services.
 *
 * `open -W -a "Apple PIM Helper.app" --args <cli> <out> <err> <args...>` causes
 * launchd to start the .app as its own responsible process for TCC. The
 * helper dispatcher script then forks the named CLI with its stdout and
 * stderr redirected to the caller-provided files, which we read back here.
 *
 * Why files: `open -W` does not stream the launched app's stdout back to
 * the caller. The helper writes them to temp files; we mkdtemp a scratch
 * directory per call so multiple concurrent runs cannot collide.
 */
export async function launchHelper(cli, args, env, timeoutMs, binDir, { openBin = "/usr/bin/open", onIdle = () => {} } = {}) {
  let scratch;
  try {
    await reapStaleHelpers();
    scratch = mkdtempSync(join(tmpdir(), "pim-helper-"));
  } catch (error) {
    onIdle();
    throw error;
  }

  return new Promise((resolve, reject) => {
    const outFile = join(scratch, "out");
    const errFile = join(scratch, "err");

    const cleanup = () => {
      try {
        rmSync(scratch, { recursive: true, force: true });
      } catch {}
      onIdle();
    };

    // open -W blocks until the helper exits; --args forwards everything
    // after to the helper's argv. The helper itself enforces the
    // <cli> <out> <err> <args...> contract.
    const openArgs = [
      "-W",
      "-a",
      helperAppPath(),
      "--args",
      cli,
      outFile,
      errFile,
      ...args,
    ];

    // The helper inherits this env so it can locate the CLI binaries.
    // Critical: APPLE_PIM_BIN_DIR must point at the install dir, since the
    // helper's own working directory is unrelated to the repo.
    const helperEnv = { ...env, APPLE_PIM_BIN_DIR: binDir };

    let proc;
    try {
      proc = spawnProcess(openBin, openArgs, { env: helperEnv });
    } catch (error) {
      cleanup();
      reject(error);
      return;
    }

    let openStderr = "";
    let killed = false;

    const timer = setTimeout(async () => {
      killed = true;
      proc.kill("SIGTERM");
      reject(
        new Error(
          `Helper timed out after ${timeoutMs}ms. ` +
            `The operation outcome is unknown (indeterminate); inspect the target before another write.`,
        ),
      );
      // Killing `open` does not stop the dispatcher or its CLI. Do not release
      // the serialized helper slot (or remove its output files) until it exits.
      await awaitDispatcherExit(scratch, outFile, errFile, () => false, { recoverStale: true, launcherPid: proc.pid });
      cleanup();
    }, timeoutMs);

    proc.stderr.on("data", (data) => {
      openStderr += data.toString();
    });

    proc.on("close", async (code) => {
      if (killed) return;

      // `open -W` can fail to wait at all: it prints "Unable to block on
      // application(s) ..." and returns, sometimes before the helper has
      // finished, while the helper itself runs to completion. Its exit code
      // is then meaningless in both directions (observed: 1 with a complete
      // out-file, 0 with the helper still running), so wait for this call's
      // own dispatcher to exit and judge the result by the out/err files.
      const openCouldNotWait = isOpenWaitFailure(openStderr);
      if (openCouldNotWait) {
        await awaitDispatcherExit(scratch, outFile, errFile, () => killed);
        if (killed) return;
      }
      clearTimeout(timer);

      // `open -W` is supposed to forward the launched app's exit code, but
      // there are reports of it returning 0 even when the app exited
      // non-zero on older macOS. Treat empty stdout WITH non-empty stderr
      // as failure regardless of `code`, so a misconfigured helper (e.g.
      // CLI binary missing from APPLE_PIM_BIN_DIR) surfaces an error
      // instead of silently resolving to `{ success: true, output: "" }`.
      let stdout = "";
      let stderr = "";
      try {
        stdout = readFileSync(outFile, "utf8");
      } catch {}
      try {
        stderr = readFileSync(errFile, "utf8");
      } catch {}
      cleanup();

      const isFailure = openCouldNotWait
        ? stdout === ""
        : code !== 0 || (stdout === "" && stderr !== "");
      if (isFailure) {
        let msg = stderr || openStderr || `Helper exited with code ${code}`;
        // Launch Services -1712 (errAETimeout) almost always means a
        // previous helper instance is wedged and the single-instance app
        // refused a second launch. Translate the opaque code.
        if (msg.includes("-1712")) {
          msg =
            "Apple PIM Helper did not respond (Launch Services error -1712). " +
            "A previous helper instance is likely stuck — usually on an " +
            "unanswered permission dialog. It has been scheduled for " +
            "cleanup; retry this call. If it persists, run scripts/doctor.sh.";
        }
        reject(new Error(msg));
        return;
      }
      let parsed;
      try {
        parsed = JSON.parse(stdout);
      } catch {
        resolve({ success: true, output: stdout });
        return;
      }
      // Without a trustworthy exit code, a CLI that reported its own failure
      // as JSON and exited non-zero (e.g. mail-cli SMTP errors) would
      // otherwise resolve. Its payload is the only failure signal left.
      if (openCouldNotWait && parsed && parsed.success === false) {
        reject(new Error(parsed.error || stderr || "Helper CLI reported failure"));
        return;
      }
      resolve(parsed);
    });

    proc.on("error", (err) => {
      clearTimeout(timer);
      if (killed) return;
      cleanup();
      reject(new Error(`Failed to launch helper: ${err.message}`));
    });
  });
}

/**
 * Route decision for mail-cli's `auth-status` payload.
 *
 * Split out from probeRoute() so the state table can be tested directly; the
 * states come from swift/Sources/MailCLI/MailCLI.swift.
 *
 * mail-cli straddles two independent TCC boundaries and reports them in two
 * different fields: `authorization` covers Mail.app Automation only (writes),
 * while Full Disk Access appears as envelopeIndex.readable (reads). Only a
 * host holding BOTH can safely skip the helper.
 *
 * "unavailable" is the trap. mail-cli returns it whenever Mail.app is not
 * running, decided before any TCC check happens, so it says nothing about
 * permissions. Reading it as a green light would cache the direct route on a
 * host with no Mail grants at all, and the first real send would launch
 * Mail.app into an Automation denial attributed to the caller — the exact
 * failure the helper exists to prevent.
 */
export function mailRouteFromAuthStatus(status) {
  const auth = status?.authorization;
  const readable = status?.envelopeIndex?.readable === true;
  if (auth === "authorized" && readable) {
    return { route: "direct", mayPrompt: false };
  }
  return { route: "helper", mayPrompt: auth === "notDetermined" };
}

/**
 * Whether a calendar-cli `auth-status` payload shows both Calendar access and a
 * readable Calendar store, i.e. it can serve availability reads in full.
 *
 * Split out from createCLIRunner() so the state table can be tested directly;
 * the states come from swift/Sources/CalendarCLI/CalendarCLI.swift.
 *
 * `authorization` is EventKit access. `calendarStore.readable` is whether that
 * process can read the local Calendar store, which supplies the availability
 * of subscribed calendars' events (EventKit reports `notSupported` for them)
 * and reflects Full Disk Access, as envelopeIndex.readable does for mail. A
 * calendar-cli too old to report the store counts as unreadable, as a mail-cli
 * without envelopeIndex does.
 */
export function canReadCalendarStore(status) {
  const auth = status?.authorization;
  return (auth === "authorized" || auth === "fullAccess") &&
    status?.calendarStore?.readable === true;
}

/**
 * Whether a reminder-cli `auth-status` payload shows both Reminders access and a
 * readable Reminders database (swift/Sources/ReminderCLI/ReminderCLI.swift
 * AuthStatus). Like canReadCalendarStore(), a reminder-cli too old to report
 * `remindersStore` counts as unreadable.
 */
export function canReadRemindersStore(status) {
  const auth = status?.authorization;
  return (auth === "authorized" || auth === "fullAccess") &&
    status?.remindersStore?.readable === true;
}

/** Store-aware routing per CLI: which commands need the store, and how to tell. */
const STORE_ROUTING = {
  "calendar-cli": { commands: CALENDAR_STORE_READS, writes: new Set(), canRead: canReadCalendarStore },
  "reminder-cli": { commands: REMINDER_STORE_COMMANDS, writes: REMINDER_PRIVATE_WRITES, canRead: canReadRemindersStore },
};

/**
 * Factory: creates a runCLI function bound to a specific binary directory.
 *
 * The returned runCLI auto-detects whether to route through the helper app:
 * on first call to each Calendar / Reminders / Contacts CLI it runs
 * `auth-status` directly. Unless the result is `authorized` or `fullAccess`
 * (mail-cli has its own rule), and provided the helper is installed, all
 * subsequent calls to that CLI are routed through
 * `open -W -a "Apple PIM Helper.app"`. The decision is cached per runner
 * instance so the probe runs at most once per CLI.
 *
 * calendar-cli's availability reads (CALENDAR_STORE_READS) also need the local
 * Calendar store, and reminder-cli's metadata reads and private writes
 * (REMINDER_STORE_COMMANDS) need the Reminders database. When such a CLI goes
 * direct but this host cannot read its store, the first such command runs
 * `auth-status` through the helper, and those commands go through the helper
 * only if it can read the store; a helper read that fails is retried direct (a
 * write is not). The helper's answer is cached per process (per
 * binDir), so a Full Disk Access grant made to the helper later is seen after
 * the MCP server or gateway restarts; a probe that fails is not cached. The
 * host's own probe is per runner, as above.
 *
 * When the probe saw `notDetermined` or `writeOnly`, the FIRST helper call for that CLI
 * gets an extended timeout: it will raise the macOS permission dialog,
 * and a human needs time to click it.
 *
 * @param {string} binDir - Directory containing the Swift CLI binaries.
 * @param {Object} envOverrides - Extra env vars to pass to every spawn call.
 * @param {{
 *   timeoutMs?: number,
 *   runDirectImpl?: typeof runDirect,
 *   runViaHelperImpl?: typeof runViaHelper,
 *   helperExists?: () => boolean,
 * }} options - Options and injectable process seams.
 * @returns {{ runCLI: (cli: string, args: string[]) => Promise<object> }}
 */
export function createCLIRunner(
  binDir,
  envOverrides = {},
  {
    timeoutMs = DEFAULT_TIMEOUT_MS,
    runDirectImpl = runDirect,
    runViaHelperImpl = runViaHelper,
    helperExists = () => existsSync(helperAppPath()),
  } = {},
) {
  // Per-CLI routing decision. Stores a Promise<{route, mayPrompt,
  // storeReadable?}> rather than the resolved value so concurrent first calls
  // for the same CLI share a single probe instead of each launching a
  // redundant `auth-status` subprocess.
  const route = new Map();

  function childEnv() {
    const env = {};
    if (process.env.PATH) env.PATH = process.env.PATH;
    if (process.env.HOME) env.HOME = process.env.HOME;
    if (process.env.USER) env.USER = process.env.USER;
    if (process.env.LANG) env.LANG = process.env.LANG;
    if (process.env.TMPDIR) env.TMPDIR = process.env.TMPDIR;
    Object.assign(env, envOverrides);
    return env;
  }

  /** Throw a rich, probe-aware error when the CLI binary is unusable. */
  function assertCLIUsable(cli) {
    const cliPath = join(binDir, cli);
    try {
      accessSync(cliPath, constants.X_OK);
      return cliPath;
    } catch {}

    // Distinguish a dangling symlink from a genuinely absent binary so the
    // error names the actual problem (and the actual link target).
    let detail = `not found at ${cliPath}`;
    try {
      const lst = lstatSync(cliPath);
      if (lst.isSymbolicLink()) {
        let target = "?";
        try {
          target = readlinkSync(cliPath);
        } catch {}
        detail =
          `${cliPath} is a broken symlink -> ${target} ` +
          `(target missing — source repo moved, renamed, or cleaned?)`;
      } else {
        detail = `${cliPath} exists but is not executable`;
      }
    } catch {}

    // Re-probe fresh at error time (this runner's binDir first) so the
    // diagnosis reflects reality now — no shared state between runner
    // instances, no stale results from an earlier resolution attempt.
    const probeNote = `\n${describeBinDirProblem(probeSwiftBinDirs([binDir]))}`;
    throw new Error(`${cli}: ${detail}${probeNote}`);
  }

  async function probeRoute(cli) {
    if (!HELPER_ELIGIBLE_CLIS.has(cli)) return { route: "direct", mayPrompt: false };
    if (!helperExists()) return { route: "direct", mayPrompt: false };
    // Probe directly. If TCC does not grant full read access to this process
    // tree, the helper is our only path to reads.
    const cliPath = join(binDir, cli);
    try {
      const result = await runDirectImpl(cliPath, ["auth-status"], childEnv(), timeoutMs);
      const auth = result?.authorization;

      // See mailRouteFromAuthStatus() for why mail needs its own rule.
      if (cli === "mail-cli") {
        return mailRouteFromAuthStatus(result);
      }

      if (auth === "notDetermined" || auth === "writeOnly") {
        // The helper may need its own first grant or a Full Access upgrade.
        return { route: "helper", mayPrompt: true };
      }
      if (auth !== "authorized" && auth !== "fullAccess") {
        return { route: "helper", mayPrompt: false };
      }
      // Kept for runCLI()'s store reads, so the store needs no second probe.
      if (STORE_ROUTING[cli]) {
        return { route: "direct", mayPrompt: false, storeReadable: STORE_ROUTING[cli].canRead(result) };
      }
      return { route: "direct", mayPrompt: false };
    } catch {
      // If even auth-status fails directly, the helper is the safer bet.
      return { route: "helper", mayPrompt: false };
    }
  }

  function helperCanReadStore(cli) {
    const key = `${cli}\0${binDir}`;
    let probe = helperReadsStore.get(key);
    if (!probe) {
      probe = (async () => STORE_ROUTING[cli].canRead(
        await runViaHelperImpl(cli, ["auth-status"], childEnv(), timeoutMs, binDir),
      ))();
      helperReadsStore.set(key, probe);
      // Only a definite answer stays cached.
      probe.catch(() => {
        if (helperReadsStore.get(key) === probe) helperReadsStore.delete(key);
      });
    }
    return probe;
  }

  async function runCLI(cli, args) {
    assertCLIUsable(cli);

    if (!route.has(cli)) {
      route.set(cli, probeRoute(cli));
    }
    const base = await route.get(cli);
    let decision = base;
    // Only a direct route that probed an unreadable store looks further; a helper
    // route already covers the reads and keeps its one prompt window.
    const storeRouting = STORE_ROUTING[cli];
    if (storeRouting && base.storeReadable === false && storeRouting.commands.has(args[0])) {
      if (await helperCanReadStore(cli).catch(() => false)) {
        decision = { route: "helper", mayPrompt: false };
      }
    }

    if (decision.route === "helper") {
      // Extended window exactly once: the call that raises the TCC dialog.
      const callTimeout = decision.mayPrompt
        ? Math.max(timeoutMs, PROMPT_TIMEOUT_MS)
        : timeoutMs;
      decision.mayPrompt = false;
      const viaHelper = runViaHelperImpl(cli, args, childEnv(), callTimeout, binDir);
      // Only the store-read override falls back direct, and never for a write.
      if (decision === base) return viaHelper;
      if (storeRouting.writes.has(args[0])) return viaHelper;
      // Reads are idempotent and still work direct, with EventKit's availability.
      // The decision stays cached for the process lifetime: no demotion.
      return viaHelper.catch(() => runDirectImpl(join(binDir, cli), args, childEnv(), timeoutMs));
    }
    return runDirectImpl(join(binDir, cli), args, childEnv(), timeoutMs);
  }

  return { runCLI };
}

/**
 * Run a CLI directly as a child of the current process. Stdout is parsed as
 * JSON on success; stderr is the rejection message on failure. This is the
 * fast path used by everything that does not need the TCC bridge.
 */
function runDirect(cliPath, args, env, timeoutMs) {
  return new Promise((resolve, reject) => {
    const proc = spawnProcess(cliPath, args, { env });

    let stdout = "";
    let stderr = "";
    let killed = false;

    const timer = setTimeout(() => {
      killed = true;
      proc.kill("SIGTERM");
      reject(new Error(`CLI timed out after ${timeoutMs}ms`));
    }, timeoutMs);

    proc.stdout.on("data", (data) => {
      stdout += data.toString();
    });
    proc.stderr.on("data", (data) => {
      stderr += data.toString();
    });

    proc.on("close", (code) => {
      clearTimeout(timer);
      if (killed) return;
      if (code === 0) {
        try {
          resolve(JSON.parse(stdout));
        } catch {
          resolve({ success: true, output: stdout });
        }
      } else {
        reject(new Error(stderr || `CLI exited with code ${code}`));
      }
    });

    proc.on("error", (err) => {
      clearTimeout(timer);
      if (killed) return;
      reject(new Error(`Failed to run CLI: ${err.message}`));
    });
  });
}
