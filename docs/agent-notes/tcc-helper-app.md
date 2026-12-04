<!-- Moved from the AGENTS.md memory import (instruction audit 2026-12). Read on demand. -->

# TCC helper app

Apple PIM Helper.app is the durable workaround for macOS TCC's responsible-process attribution when the Swift CLIs are spawned by an embedded shell that has no Calendar/Reminders/Contacts TCC entry (e.g. Clawpilot).

The plugin ships an in-repo helper at `helper/` (Info.plist + `pim-helper` zsh dispatcher). `scripts/build-helper-app.sh` assembles it into `~/Applications/Apple PIM Helper.app` (overridable via `APPLE_PIM_HELPER_APP`), ad-hoc signs it, and lsregisters it. `setup.sh --install` runs the installer.

The bundle is named `Apple PIM Helper.app`, not `PIMHelper.app`, because LaunchServices takes the name shown in a TCC prompt and in System Settings > Privacy & Security from the bundle's **filename** and ignores a `CFBundleDisplayName` that disagrees with it. A pre-rename install is migrated with `mv`, which leaves the code signature byte-identical (same CDHash) and the recorded designated requirement — identifier + Apple anchor + team OU, no path — still satisfied, so TCC grants survive the rename. The installer also refuses to replace a certificate-signed bundle with an ad-hoc one, which would drop the grants silently (`--allow-adhoc-downgrade` overrides).

`lib/cli-runner.js` auto-detects: on first call to each Calendar / Reminders / Contacts CLI it probes `auth-status` directly; unless authorization is `authorized` or `fullAccess`, and provided the helper exists, it caches `route=helper` for that CLI for the remainder of the process. Helper invocations go through `/usr/bin/open -W -a "Apple PIM Helper.app" --args <cli> <out> <err> <args...>` with `APPLE_PIM_BIN_DIR` exported so the dispatcher can find the CLI binary.

**Why:** macOS TCC attributes Calendar / Reminders / Contacts permissions to the *responsible process* — the LaunchServices-launched app, not the binary that calls EventKit / Contacts. When an embedded agent shell spawns the CLI as a child, the shell is the responsible process; EventKit can return `notDetermined`, `denied`, or read-insufficient `writeOnly` access. Wrapping the CLI in an ad-hoc-signed .app and invoking it via `open -W` makes the .app its own responsible process; the prompt fires against the helper's bundle id (`com.omarshahine.apple-pim.helper`) and the grant persists.

**How to apply:** Mail uses a separate routing rule: direct access requires both Automation authorization and a readable Envelope Index; otherwise it uses the helper when installed. If a new EventKit/Contacts CLI is added, list it in `HELPER_ELIGIBLE_CLIS` in `lib/cli-runner.js` and add the corresponding usage string to `helper/Info.plist`. Do not bind Info.plist into the CLI Mach-O via linker `-sectcreate` — empirically tested, doesn't fix the responsible-process attribution.

The dispatcher atomically writes `<out-file>.done` with the CLI exit code after its child returns. The runner uses that marker when `open -W` cannot wait and during timeout recovery. After the 30-second recovery bound, queued calls fail promptly as indeterminate and output stays intact; a later call can resume once the marker appears. Update the helper alongside the runner so this completion signal is available.
