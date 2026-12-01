# Apple PIM Plugin

macOS PIM (Personal Information Management) tools for Calendar, Reminders, Contacts, and Mail.app. Works with Claude Code (via MCP) and OpenClaw (via native tool registration). Both adapters share a common `lib/` layer that delegates to native Swift CLIs using EventKit, Contacts framework, and JXA.

## Quick Commands

```bash
# Initial setup
./setup.sh

# Swift CLIs
cd swift
swift build -c release
swift test

# MCP server
cd mcp-server
npm install
npm test
npm run build

# Agent evals (from repo root)
npm run eval
```

## Architecture

Handler logic, schemas, and sanitization live in `lib/` (shared). The MCP server and OpenClaw plugin are thin adapters. All access control, filtering, and default resolution is handled by the Swift CLIs via the shared `PIMConfig` library:

```
Claude Code  <--MCP-->  mcp-server/server.js  ---+
                                                  +--> lib/ (handlers, schemas, sanitize)
OpenClaw  <--tools-->  openclaw/src/index.ts  ---+           |
                                                        Swift CLIs (EventKit / Contacts / JXA)
                                                             |
                                                        PIMConfig (~/.config/apple-pim/)
```

Each Swift CLI is a standalone binary that reads from macOS frameworks, validates access via PIMConfig, and writes JSON to stdout.

## Repo Layout

| Path | Purpose |
|------|---------|
| `lib/` | Shared handler logic, schemas, sanitize (used by both MCP and OpenClaw) |
| `lib/handlers/` | Domain handlers: calendar, reminder, contact, mail, apple-pim |
| `swift/Sources/PIMConfig` | Shared config library (filtering, profiles, validation) |
| `swift/Sources/CalendarCLI` | EventKit calendar CLI |
| `swift/Sources/ReminderCLI` | EventKit reminders CLI, plus read-only Reminders store metadata and verified private writes |
| `swift/Sources/ReminderKitShim` | ObjC bridge to private ReminderKit (dlopen), used only by reminder-cli's private writes (gated by `reminders.privateWrites`) |
| `swift/Sources/ContactsCLI` | Contacts framework CLI |
| `swift/Sources/MailCLI` | Mail.app JXA-based CLI |
| `mcp-server/server.js` | MCP adapter (imports lib/, thin pass-through) |
| `mcp-server/dist/server.js` | Bundled server artifact (rebuild after source changes) |
| `openclaw/` | OpenClaw plugin package (NPM: apple-pim-cli) |
| `openclaw/src/index.ts` | OpenClaw tool registration with per-call isolation |
| `evals/` | Agent eval suite (YAML scenarios, JSON fixtures, vitest tests) |
| `evals/helpers/` | Mock CLI runner, scenario loader, grading functions |
| `evals/fixtures/` | Canned CLI JSON responses for deterministic testing |
| `evals/scenarios/` | YAML eval case definitions (4 categories) |
| `evals/tests/` | Vitest test files (tool-call, response, multi-turn, safety) |
| `.github/workflows/tests.yml` | CI checks for Node, Swift, and agent eval jobs |

## Configuration (PIMConfig)

- Config lives at `~/.config/apple-pim/config.json` (base) with optional profiles at `~/.config/apple-pim/profiles/{name}.json`.
- All four CLIs share the `PIMConfig` library for allowlist/blocklist filtering, domain enable/disable, and defaults.
- Profile selection: `--profile` flag > `APPLE_PIM_PROFILE` env var > base config only.
- **Fail-closed profiles:** If a profile is explicitly requested (via `--profile` or `APPLE_PIM_PROFILE`) but the file doesn't exist, the CLI exits with an error instead of falling back to the base config.
- Profile overrides replace entire domain sections (not field-by-field merge).
- The MCP server does NOT do any config filtering — it passes `--profile` to CLIs when set.
- **OpenClaw plugin** (`openclaw/`): Registers tools that spawn CLIs directly (no MCP). Supports per-call `configDir`/`profile` parameters for multi-agent workspace isolation. See [`docs/multi-agent-setup.md`](docs/multi-agent-setup.md).
- **Direct CLI usage:** `APPLE_PIM_CONFIG_DIR` overrides the config root directory; `APPLE_PIM_PROFILE` selects a profile.
- **Date format:** `APPLE_PIM_DATE_FORMAT` selects calendar date output format. Presets: `utc` (default, `2026-03-20T14:00:00Z`), `local` (`2026-03-20T07:00:00-07:00`), `day-utc` (`Friday, 2026-03-20T14:00:00Z`), `day-local` (`Friday, 2026-03-20T07:00:00-07:00`). CalendarCLI only.

## Testing Notes

- Keep pure parsing/argument mapping logic extractable and unit tested.
- PIMConfig tests (`swift/Tests/PIMConfigTests/`) cover filtering logic, config round-trips, profile merging, and security validation.
- Prefer unit tests for logic seams (`swift/Tests/*`, `mcp-server/test/*`) over tests that require macOS permissions.
- Full EventKit/Contacts/Mail integration paths can require local TCC permissions and Mail.app running.
- **Agent evals** (`evals/`) test the tool layer from the agent's perspective: argument correctness, response interpretation, multi-turn workflows, and safety properties. All evals run against mock CLI fixtures (zero TCC, no real data). Run with `npm run eval` from repo root.
- To add new eval cases, edit the YAML files in `evals/scenarios/` and add fixture JSON in `evals/fixtures/` as needed. No test code changes required for new cases in existing categories.
- **Calendar reasoning evals** (`tests/calendar-reasoning.test.js`) are model-in-the-loop: they call `claude -p` with fixtures and grade responses with an LLM judge. They require `ANTHROPIC_API_KEY` in the environment. A full run of 8 scenarios costs ~$2.31 and takes ~8 minutes. These are non-deterministic and may flake on edge-case reasoning.

## CI And PR Workflow

- Required checks on `main`:
  - `MCP Server (Node)`
  - `Swift CLI`
  - `Version Consistency`
  - `OpenClaw Plugin` (promoted 2026-09-01 after its first real runs against openclaw@2026.8.1).
    Runs the `openclaw/` suite -- the mail-channel ingress admission tests. It FAILS, rather
    than skipping green, when its capability probe finds no published SDK shipping the
    channel-ingress contract: a required check that ran nothing is the failure mode #122 was
    filed about. Do not relax it to unblock a PR; fix the floor in `openclaw/package.json`.
- Merge with the global gate, not auto-merge: `local-review --check --base origin/main` must exit 0, then `gh pr merge --match-head-commit <reviewed-head-sha>`, where the SHA is the commit that passed the check.
- This repo ignores lockfiles; CI uses `npm install` (not `npm ci`) in `mcp-server`.
- Agent evals run on `ubuntu-latest` (no macOS needed since they use mock fixtures).
- The two macOS jobs (`MCP Server (Node)`, `Swift CLI`) run only on pull requests and only when their source paths changed (`dorny/paths-filter` gating in `tests.yml`); job-level skips still satisfy the required checks. macOS minutes bill at 10x Linux, so pushes to main run only the Linux jobs.

## Code Hygiene

- No hardcoded user paths (`/Users/[name]/`) - use `~/` or `${HOME}`
- No personal email addresses in tracked files (allowed: `@example.com`, `@anthropic.com`, `@noreply`)
- No API keys or secrets in code - use environment variables
- No phone numbers or PII in examples - use generic placeholders

## Versioning

All five version sources must agree, plus the matching GitHub release tag:

| Source | File | jq path |
|--------|------|---------|
| Claude Code plugin | `.claude-plugin/plugin.json` | `.version` |
| Claude Code marketplace | `.claude-plugin/marketplace.json` | `.plugins[0].version` |
| MCP server | `mcp-server/package.json` | `.version` |
| OpenClaw plugin | `openclaw/package.json` | `.version` |
| OpenClaw manifest | `openclaw/openclaw.plugin.json` | `.version` |
| GitHub release | tag (e.g., `v3.7.1`) | — |

**Canonical bump path** (rewrites all five files atomically and rebuilds the MCP bundle):

```bash
scripts/bump-version.sh 3.7.2
```

**Verify consistency** (CI runs the same check via the composite action `omarshahine/version-consistency-action@v1` as the `Version Consistency` required check):

```bash
scripts/check-versions.sh
```

After bumping: commit, tag `v<new>`, push. CI enforces agreement on every PR — a drifted manifest will fail the `Version Consistency` job.

## Publishing (OpenClaw Plugin)

The OpenClaw plugin is published as `apple-pim-cli` on both ClawHub and NPM.

### Automated (CI)

ClawHub and NPM publish from the version tag push. `release-signed-artifacts.yml` also runs on the tag: it signs and notarizes the CLIs and helper (several minutes), then creates a **draft** GitHub Release carrying them. Homebrew publishes on `release: published`, so publishing that draft is the explicit human step and the trigger for the tap bump. Never `gh release create` the tag yourself before the draft exists: the release goes public without the signed assets and the Homebrew job 404s on `apple-pim-clis-X.Y.Z-universal.zip` (happened on v3.19.1; fixed by rerunning the Homebrew workflow once the assets landed).

```bash
# 1. Follow the publishing checklist below
# 2. Commit and push
# 3. Tag and push the tag
git tag -a v3.1.0 -m "Description of changes"
git push origin v3.1.0
```

The workflow extracts the version from the tag name and the changelog from the tag annotation. Authenticates with the `CLAWHUB_TOKEN` repository secret.

**Note**: The CI workflow runs `npm run prepack` in `openclaw/` to resolve the `lib/` symlink into a real directory copy before publishing. This mirrors what the manual script does.

### Manual (fallback)

```bash
./publish-clawhub.sh --changelog "description of changes"
```

The script handles prepack/postpack automatically (copies `lib/` from symlink to real directory, publishes, then restores the symlink). Requires `clawhub` CLI installed and authenticated.

### NPM (fallback)

```bash
cd openclaw
npm publish
# Requires NPM login (npm login) and browser 2FA confirmation
```

- `prepack` script copies `lib/` from symlink into a real directory; `postpack` restores the symlink
- `publishConfig.access: "public"` ensures public access by default

### Publishing checklist

1. Run `scripts/bump-version.sh X.Y.Z` to update all five version sources and rebuild `mcp-server/dist/server.js`
2. Run `scripts/check-versions.sh` and the relevant tests and builds
3. Commit the release bump, create an annotated `vX.Y.Z` tag, then push the commit and tag
4. Wait for `Release Signed Artifacts` to finish and create the draft release, then write the notes and publish it: `gh release edit vX.Y.Z --notes-file notes.md --draft=false`
5. Verify the NPM, ClawHub, and Homebrew workflows and confirm the new version in each registry

### Verify / Install

```bash
clawhub package inspect apple-pim-cli
openclaw plugins install apple-pim-cli
```

## Gotchas

- `mcp-server/dist/server.js` is generated; rebuild it after editing `lib/` or `mcp-server/` source files.
- OpenClaw loads TypeScript directly — no build step needed after editing `openclaw/` or `lib/`.
- Mail features depend on Mail.app being open and Automation permissions being granted.
- `lib/` has shared deps (`mailparser`, `turndown`) installed at the repo root `package.json`. Run `npm install` at root after cloning.
- **Plugin cache must include `.claude-plugin/`**: When installed via a marketplace, the `.claude-plugin/plugin.json` (which defines `mcpServers`) must be present in the cache. If missing, the MCP server won't start and tools won't register. Verify: `ls ~/.claude/plugins/cache/*/apple-pim/*/.claude-plugin/plugin.json`
- **Subagent hallucination risk**: If the MCP server is not running, subagents told they have `mcp__plugin_apple-pim_apple-pim__*` tools will silently hallucinate results instead of erroring. The `pim-assistant` agent has a mandatory preflight check. Callers should prefer direct MCP tool calls or the Swift CLI over subagents.
## Claude Code GitHub Actions

This repo uses Claude Code GitHub Actions for PR automation:

- **`claude.yml`** - Responds to `@claude` mentions in PR/issue comments

Auto code review is handled by **Greptile**, not Claude Code. Greptile reviews once per PR; reply to or fix every comment.

## Clawpatch Code Review

Clawpatch: run `clawpatch --help`. Keep `.clawpatch/` ignored; curated features live in `tools/clawpatch/features/`.

## Agent Notes

Project notes, moved out of this file. Read the one that matches your task:

- [docs/agent-notes/project-memory.md](docs/agent-notes/project-memory.md): read when changing Calendar/Reminder recurrence, Mail CLI engines or JXA, or Reminders subtasks, sections, tags, flags and private writes (EventKit `parentID` is a dead end; never test private writes on real lists).
- [docs/agent-notes/mail-attachment-policy.md](docs/agent-notes/mail-attachment-policy.md): read before touching mail attachments or any mail action that reads local files. Default-deny stays; the hard denylist always wins.
- [docs/agent-notes/tcc-helper-app.md](docs/agent-notes/tcc-helper-app.md): read when working on TCC permissions, `helper/`, or routing in `lib/cli-runner.js`, or when adding an EventKit/Contacts CLI.
- [docs/agent-notes/push-vs-pr.md](docs/agent-notes/push-vs-pr.md): when Omar says "push", he means `git push`, not "open a PR". If it could mean either, ask.
