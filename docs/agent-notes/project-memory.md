<!-- Moved from the AGENTS.md memory import (instruction audit 2026-12). Read on demand. -->

# Apple PIM: project memory

Architecture and implementation patterns carried over from the Claude project memory. Some of it repeats the top of AGENTS.md; the Mail, recurrence and Reminders-store details are here only.

## Architecture
- Swift CLIs (`calendar-cli`, `reminder-cli`, `contacts-cli`, `mail-cli`) live in `swift/Sources/`
- Shared handler logic, schemas, sanitize in `lib/` — used by both MCP server and OpenClaw plugin
- Handlers receive `runCLI` via dependency injection (second parameter)
- MCP adapter in `mcp-server/server.js` imports from `lib/`, thin pass-through
- OpenClaw plugin in `openclaw/src/index.ts` — registers 5 `apple_pim_*` tools with per-call env isolation
- `openclaw/lib` is a symlink to `../lib`; `prepack`/`postpack` scripts handle npm publishing
- Root `package.json` has shared deps (`mailparser`, `turndown`) for `lib/` resolution
- Agent at `agents/pim-assistant.md`, skill at `skills/apple-pim/SKILL.md`
- CalendarCLI and ReminderCLI share identical helper functions (ruleToDict, parseRecurrenceRule, etc) - changes to one must be mirrored in the other
- MailCLI reads (accounts/mailboxes/messages/get/search) default to a direct read-only SQLite engine over Mail's Envelope Index (`EnvelopeIndex.swift`/`SQLiteEngine.swift`, needs Full Disk Access, works with Mail closed) with silent JXA fallback; mutations/sends and `content` search use JXA/AppleScript via `osascript -l JavaScript` — no native Swift framework for Mail.app. The five mutation commands (update/move/delete/batch-update/batch-delete) also take `--engine`: under `auto` they read the same index to look a message up by row-id before the JXA write, and fall back to the JXA mailbox scan when they cannot

## Key Patterns
- `RecurrenceJSON.frequency` is `String?` (optional) — `nil` or `"none"` means remove recurrence
- `DeleteEvent` and `UpdateEvent` both support `--future-events` flag for EKSpan control
- `ruleToDict()` outputs `daysOfTheWeek` and `daysOfTheMonth` from recurrence rules
- MCP server passes `--future-events` CLI flag when `args.futureEvents` is true

## Mail CLI Patterns
- JXA batch `.slice()` on property arrays can fail with -1700 ("Can't convert types") on null dates — use per-message access with try/catch instead
- `findMessage()` uses priority mailbox search (INBOX, Sent, Archive, etc.) before full scan
- ID-based commands (`get`, `update`, `move`, `delete`) accept optional `--mailbox`/`--account` hints for fast lookup
- Message ID is RFC 2822 `messageId` (stable across moves), not Mail.app internal ID
- Mail.app must be running — checked via `NSWorkspace.shared.runningApplications`
- 30-second timeout on JXA execution

## Subtask/Parent Relationships, Sections, Tags, Flags
- **EventKit cannot do it.** `EKReminder`'s undocumented KVC `parentID` (`EKObjectID`) accepts `setValue` in memory but does not survive `eventStore.save()`; object IDs come back temporary; AppleScript `container` is read-only. Do not retry that route.
- **Reads:** `swift/Sources/ReminderCLI/ReminderStore.swift` reads the Reminders Core Data store read-only (`Container_v1/Stores/Data-*.sqlite`, Full Disk Access). EventKit `calendarItemIdentifier` == `ZREMCDREMINDER.ZCKIDENTIFIER`, and `calendarIdentifier` == `ZREMCDBASELIST.ZCKIDENTIFIER`. Entity numbers come from `Z_PRIMARYKEY` and the `ZREMINDERn` relationship column is probed per entity, never hardcoded (both drift between macOS versions). Sections come from the list's `ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA` JSON (newest `modifiedOn` wins, obsolete = no section).
- **Writes:** `swift/Sources/ReminderKitShim` (ObjC, ReminderKit via dlopen, no link-time dependency) + `PrivateWrites.swift`. Off by default: one per-Mac PIMConfig switch `reminders.privateWrites` (`reminder-cli config private-writes --on`), no per-call opt-in; allow-list checked, one save, read back and verified, never retried. Selector shapes follow remctl (MIT); only paths remctl tests live are used. Section removal, smart lists, templates, groceries, groups and cross-list moves are deliberately unsupported.
- Never write the Reminders SQLite store directly, and never exercise private writes against the user's real lists in tests: unit tests use fixture stores and fakes.

## Build
- `cd swift && swift build -c release` compiles all 4 CLIs
- Binaries at `swift/.build/release/{calendar-cli,reminder-cli,contacts-cli,mail-cli}`
