<!-- Moved from the AGENTS.md memory import (instruction audit 2026-12). Read on demand. -->

# Mail attachment policy is default-deny

Mail send/reply attachment paths are default-denied via lib/safe-attachments.js. Opt-in only. Don't loosen this without thinking through the exfiltration vector again.

`lib/handlers/mail.js` `send` and `reply` actions used to accept arbitrary
attachment paths with `~/` expansion (only checked existsSync). ClawHub
security review (v3.7.16/17) correctly flagged this as a Local File
Exfiltration channel — a prompt-injected agent could attach
`~/.ssh/id_rsa` to an outbound email.

**Why:** prompt injection is the threat model for any LLM-driven email
sender. The agent does not need free file-system reads via the mail
attachment path. The user attaching a file is the rare case; closing
the exfil channel by default is the right tradeoff.

**How to apply:**
- Don't replace the default-deny with a default-allow (e.g. "allow
  ~/Downloads out of the box"). The whole point is that the user must
  opt in by writing a config file — that single act establishes consent.
- Hard denylist (.ssh, .aws, id_rsa, *.pem, *secret*, etc.) always wins
  over `allowedRoots`, even if the user explicitly listed an allowed
  root that contains those. Don't add a "but the user said so" override.
- Always `realpathSync` both the candidate path and `allowedRoots`
  before comparing — symlinks and `..` traversal are how this gets
  bypassed. macOS `/var` ↔ `/private/var` symlink will silently break
  the comparison if you skip canonicalization.
- If you ever add a new mail action that touches local files (e.g. a
  hypothetical "attach screenshot" or "import from disk"), route it
  through `validateAttachments` from the same module rather than
  re-implementing the check.
