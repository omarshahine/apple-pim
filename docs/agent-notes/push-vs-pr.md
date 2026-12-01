<!-- Moved from the AGENTS.md memory import (instruction audit 2026-12). Read on demand. -->

# "push" does not automatically mean "open a PR"

When Omar says "push" after a commit/PR options prompt, clarify with AskUserQuestion rather than defaulting to the full PR workflow.

When Omar says "push" (especially as a one-word reply), he usually means `git push`, not "open a PR." Don't auto-invoke `/git-pr` or `/commit-push-pr` unless he explicitly names the PR or uses a phrase like "open a PR" or "ship it."

**Why:** On 2026-04-19 I offered three options (`/git-pr`, `/commit`, leave uncommitted) and he replied "push." I chose `/git-pr`, which committed, pushed, opened a branch, created PR #17, and scheduled Greptile polling. His correction: "I did not ask you to make a PR."

**How to apply:** When a reply could reasonably mean "git push" OR "open a PR," use AskUserQuestion to disambiguate between: (a) commit + push to current branch, (b) commit + push to main, (c) open a PR.
