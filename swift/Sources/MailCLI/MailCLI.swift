import ArgumentParser
import AppKit
import Foundation
import PIMConfig

@main
struct MailCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mail-cli",
        abstract: "Manage macOS Mail.app via JXA (JavaScript for Automation)",
        subcommands: [
            AuthStatus.self,
            ListAccounts.self,
            ListMailboxes.self,
            ListMessages.self,
            GetMessage.self,
            SearchMessages.self,
            UpdateMessage.self,
            MoveMessage.self,
            DeleteMessage.self,
            BatchUpdateMessages.self,
            BatchDeleteMessages.self,
            SendMessage.self,
            ReplyMessage.self,
            SaveAttachment.self,
            AuthCheck.self,
            ConfigCommand.self,
            SMTPSend.self,
            Secrets.self,
        ]
    )
}

// MARK: - Auth Status (no prompts)

struct AuthStatus: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth-status",
        abstract: "Check Mail.app automation authorization status without triggering prompts"
    )

    func run() throws {
        let status: String

        // Envelope Index (SQLite fast path) readability — independent of
        // Mail.app automation permission; reflects Full Disk Access.
        let envelopeIndex: [String: Any]
        if let engine = try? SQLiteEngine() {
            envelopeIndex = engine.authStatusInfo()
        } else {
            envelopeIndex = ["readable": false]
        }

        // Check if Mail.app is running first
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.apple.mail"
        }
        guard running else {
            let result: [String: Any] = [
                "authorization": "unavailable",
                "message": "Mail.app is not running",
                "envelopeIndex": envelopeIndex,
            ]
            let data = try JSONSerialization.data(withJSONObject: result)
            print(String(data: data, encoding: .utf8)!)
            return
        }

        // Use AEDeterminePermissionToAutomateTarget to check without prompting
        let mailDesc = NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail")
        let errCode = AEDeterminePermissionToAutomateTarget(
            mailDesc.aeDesc,
            typeWildCard,
            typeWildCard,
            false  // false = don't prompt
        )

        switch errCode {
        case noErr:
            status = "authorized"
        case OSStatus(-1744): // errAEEventWouldRequireUserConsent
            status = "notDetermined"
        case OSStatus(-1743): // errAEEventNotPermitted
            status = "denied"
        case OSStatus(-600): // procNotFound
            status = "unavailable"
        default:
            status = "error"
        }

        let result: [String: Any] = ["authorization": status, "envelopeIndex": envelopeIndex]
        let data = try JSONSerialization.data(withJSONObject: result)
        print(String(data: data, encoding: .utf8)!)
    }
}

// MARK: - Shared Utilities

enum CLIError: Error, LocalizedError {
    case appNotRunning(String)
    case jxaError(String)
    case notFound(String)
    case invalidInput(String)
    case timeout(String)
    case accessDenied(String)

    var errorDescription: String? {
        switch self {
        case .appNotRunning(let msg): return msg
        case .jxaError(let msg): return msg
        case .notFound(let msg): return msg
        case .invalidInput(let msg): return msg
        case .timeout(let msg): return msg
        case .accessDenied(let msg): return msg
        }
    }
}

// MARK: - PIMConfig Helpers

func checkMailEnabled(config: PIMConfiguration) throws {
    guard config.mail.enabled else {
        throw CLIError.accessDenied("Mail access is disabled by PIM configuration")
    }
}

/// In `--engine sqlite` mode a fast-path failure is fatal; in auto mode the
/// caller falls through to JXA.
///
/// Ambiguity is the exception: it describes the caller's *input*, not the engine, and the
/// JXA path resolves accounts by first match. Letting it fall through would answer an
/// ambiguous scope with whichever account happens to enumerate first — the silent
/// wrong-account read the ambiguity check exists to prevent — so it is fatal under every
/// engine, and stays a caller error rather than an access-denied.
func rethrowFatalFastPathError(_ engine: EngineChoice, _ error: Error) throws {
    if case EnvelopeIndexError.ambiguous(let message) = error {
        throw CLIError.invalidInput(message)
    }
    guard engine == .sqlite else { return }
    let detail = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    throw CLIError.accessDenied(
        "SQLite engine failed: \(detail) (retry with --engine auto or jxa, or grant Full Disk Access)")
}

func outputJSON(_ value: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
       let string = String(data: data, encoding: .utf8) {
        print(string)
    }
}

/// Escape a string for safe interpolation into JXA string literals (single or double quoted).
/// Escapes backslashes first, then quotes and control characters.
func escapeForJXA(_ s: String) -> String {
    return s
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "'", with: "\\'")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
        .replacingOccurrences(of: "\t", with: "\\t")
}

/// Parse an ISO 8601 date string (YYYY-MM-DD or full datetime) into a JXA-safe Date constructor argument.
/// Returns the validated ISO string suitable for `new Date('...')` in JXA, or nil if invalid.
func parseISO8601ForJXA(_ input: String) -> String? {
    let trimmed = input.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return nil }

    let isoFull = ISO8601DateFormatter()
    isoFull.formatOptions = [.withInternetDateTime]
    if let date = isoFull.date(from: trimmed) {
        return isoFull.string(from: date)
    }

    isoFull.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = isoFull.date(from: trimmed) {
        let out = ISO8601DateFormatter()
        out.formatOptions = [.withInternetDateTime]
        return out.string(from: date)
    }

    let dateOnly = DateFormatter()
    dateOnly.dateFormat = "yyyy-MM-dd"
    dateOnly.locale = Locale(identifier: "en_US_POSIX")
    dateOnly.timeZone = TimeZone.current
    if let date = dateOnly.date(from: trimmed) {
        let out = ISO8601DateFormatter()
        out.formatOptions = [.withInternetDateTime]
        return out.string(from: date)
    }

    return nil
}

/// Escape a string for safe interpolation into AppleScript string literals (double-quoted).
func escapeForAppleScript(_ s: String) -> String {
    return s
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
        .replacingOccurrences(of: "\t", with: "\\t")
}

/// Run an AppleScript string via osascript (not JXA). Returns stdout as a string.
func runAppleScript(_ script: String) throws -> String {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", script]

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    proc.standardOutput = stdoutPipe
    proc.standardError = stderrPipe

    try proc.run()

    var stdoutData = Data()
    var stderrData = Data()
    let readGroup = DispatchGroup()

    readGroup.enter()
    DispatchQueue.global().async {
        stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }
    readGroup.enter()
    DispatchQueue.global().async {
        stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }

    let deadline = DispatchTime.now() + .seconds(30)
    let waitGroup = DispatchGroup()
    waitGroup.enter()
    DispatchQueue.global().async {
        proc.waitUntilExit()
        waitGroup.leave()
    }
    let result = waitGroup.wait(timeout: deadline)
    if result == .timedOut {
        proc.terminate()
        throw CLIError.timeout("Mail.app did not respond within 30 seconds")
    }

    readGroup.wait()

    let stderrStr = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    guard proc.terminationStatus == 0 else {
        if stderrStr.contains("not allowed to send keystrokes") || stderrStr.contains("not allowed assistive access") {
            throw CLIError.accessDenied("Grant access in System Settings > Privacy & Security > Automation")
        }
        throw CLIError.jxaError(stderrStr.isEmpty ? "AppleScript failed with exit code \(proc.terminationStatus)" : stderrStr)
    }

    return String(data: stdoutData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

/// Returns a JXA function that infers MIME type from a mail attachment.
/// Tries the native `att.mimeType()` first; falls back to file-extension lookup.
func inferMimeJXA() -> String {
    return """
    function inferMime(att) {
        try { var m = att.mimeType(); if (m) return m; } catch(e) {}
        var name = att.name() || '';
        var dot = name.lastIndexOf('.');
        if (dot < 0) return 'application/octet-stream';
        var ext = name.slice(dot + 1).toLowerCase();
        var map = {
            md:'text/markdown', txt:'text/plain', pdf:'application/pdf',
            jpg:'image/jpeg', jpeg:'image/jpeg', png:'image/png', gif:'image/gif',
            doc:'application/msword',
            docx:'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
            xls:'application/vnd.ms-excel',
            xlsx:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
            pptx:'application/vnd.openxmlformats-officedocument.presentationml.presentation',
            csv:'text/csv', html:'text/html', htm:'text/html',
            json:'application/json', xml:'application/xml', rtf:'application/rtf',
            zip:'application/zip', gz:'application/gzip'
        };
        return map[ext] || 'application/octet-stream';
    }
    """
}

/// Validate that a destination directory is within the user's home or system temp.
/// Directory/path components that must never be a write target, even inside the
/// home directory. Blocks credential stores and login-persistence locations so a
/// prompt-injected agent cannot drop an attachment into `~/Library/LaunchAgents`
/// or overwrite material under `~/.ssh`. Mirrors the read-side denylist in
/// lib/safe-attachments.js.
private let deniedDestComponents: Set<String> = [
    ".ssh", ".aws", ".gnupg", ".kube", ".docker",
    ".secrets", ".chezmoi", "Keychains",
    "LaunchAgents", "LaunchDaemons",
]

/// Canonicalize a path that may not exist yet by resolving symlinks on its
/// deepest existing ancestor, then re-appending the not-yet-created tail. This
/// lets `validateDestDir` run *before* the directory is created, so a rejected
/// target never leaves a stray directory behind.
func canonicalizeIntendedPath(_ url: URL) -> String {
    let fm = FileManager.default
    var existing = url.standardizedFileURL   // resolves ".." lexically
    var tail: [String] = []
    while !fm.fileExists(atPath: existing.path) {
        let parent = existing.deletingLastPathComponent()
        if parent.path == existing.path { break }  // reached root
        tail.insert(existing.lastPathComponent, at: 0)
        existing = parent
    }
    var resolved = existing.resolvingSymlinksInPath().standardizedFileURL
    for comp in tail { resolved.appendPathComponent(comp) }
    return resolved.standardizedFileURL.path
}

/// Prevents agents from writing attachments to arbitrary or sensitive filesystem
/// locations. Confines writes to the home directory or system temp, then rejects
/// sensitive subpaths (credential stores, login-persistence dirs) even within
/// home. Validate the *intended* path before creating it so a rejected target
/// never results in a stray directory.
func validateDestDir(_ url: URL) throws {
    let home = FileManager.default.homeDirectoryForCurrentUser
        .resolvingSymlinksInPath().standardizedFileURL.path
    let tmp = FileManager.default.temporaryDirectory
        .resolvingSymlinksInPath().standardizedFileURL.path
    let resolved = canonicalizeIntendedPath(url)

    let inHome = resolved == home || resolved.hasPrefix(home + "/")
    let inTmp = resolved == tmp || resolved.hasPrefix(tmp + "/")
    guard inHome || inTmp else {
        throw CLIError.invalidInput("destDir must be within your home directory or system temp directory, got: \(resolved)")
    }

    // Reject sensitive subpaths even when inside home.
    let components = resolved.split(separator: "/").map(String.init)
    for comp in components where deniedDestComponents.contains(comp) {
        throw CLIError.invalidInput("destDir may not target the protected location \"\(comp)\": \(resolved)")
    }
    // Block the plugin's own config/secrets directory.
    if resolved == "\(home)/.config/apple-pim" || resolved.hasPrefix("\(home)/.config/apple-pim/") {
        throw CLIError.invalidInput("destDir may not target the apple-pim config directory: \(resolved)")
    }
}

func mailIsRunning() -> Bool {
    NSWorkspace.shared.runningApplications.contains {
        $0.bundleIdentifier == "com.apple.mail"
    }
}

/// Ensures Mail.app is running, launching it if it is not.
///
/// This used to only check and throw, which made the name a lie and left every JXA-backed
/// command failing on a host where Mail.app does not stay open. Reads no longer reach here
/// (the SQLite/emlx path is tried first), so by the time this runs the caller genuinely
/// needs Mail.app and launching is useful rather than a surprise GUI launch.
///
/// Launched without activating, so it does not steal focus on a machine in use.
/// - Parameter launch: opt in to starting Mail.app when it is not running.
///
/// Defaults to false so this stays a pure check, which is what every read path relies on:
/// several commands catch the throw and fall back to SQLite, and a launching default turns
/// those fallbacks into dead code and every read into a GUI launch. Only operations that
/// cannot be served any other way (sending, replying) opt in.
func ensureMailRunning(launch: Bool = false) throws {
    if mailIsRunning() {
        return
    }
    guard launch else {
        throw CLIError.appNotRunning("Mail.app is not running. Please open Mail.app first.")
    }

    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") else {
        throw CLIError.appNotRunning("Mail.app is not installed or could not be located.")
    }

    let config = NSWorkspace.OpenConfiguration()
    config.activates = false

    let group = DispatchGroup()
    group.enter()
    var launched: NSRunningApplication?
    var launchError: Error?
    NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
        launched = app
        launchError = error
        group.leave()
    }
    guard group.wait(timeout: .now() + 30) == .success else {
        throw CLIError.appNotRunning("Mail.app launch timed out.")
    }

    if let launchError {
        throw CLIError.appNotRunning("Failed to launch Mail.app: \(launchError.localizedDescription)")
    }
    guard let app = launched else {
        throw CLIError.appNotRunning("Mail.app did not launch.")
    }

    // Readiness is polled by asking Mail a trivial question over Apple Events, because
    // that is the capability every caller here actually needs.
    //
    // The two obvious proxies both fail in a short-lived CLI: NSWorkspace.runningApplications
    // is a per-process snapshot refreshed by notifications, and isFinishedLaunching is
    // KVO-backed, so neither updates without a running app's event loop. Both reported
    // failure for launches that had in fact succeeded.
    _ = app
    let deadline = Date().addingTimeInterval(30)
    while Date() < deadline {
        if mailAnswersAppleEvents() {
            return
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    throw CLIError.appNotRunning("Mail.app launched but did not answer Apple Events within 30s.")
}

/// Cheapest possible round-trip that proves Mail is scriptable, not merely running.
func mailAnswersAppleEvents() -> Bool {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-l", "JavaScript", "-e", "Application('Mail').name()"]
    proc.standardOutput = Pipe()
    proc.standardError = Pipe()
    do {
        try proc.run()
    } catch {
        return false
    }

    // Bounded wait. An Apple Events call can stall indefinitely behind an automation
    // consent dialog, and waitUntilExit() would then block past the caller's deadline and
    // hang the whole command rather than timing out.
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        proc.waitUntilExit()
        group.leave()
    }
    if group.wait(timeout: .now() + 5) == .timedOut {
        proc.terminate()
        return false
    }
    return proc.terminationStatus == 0
}

func runJXA(_ script: String) throws -> Any {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-l", "JavaScript", "-e", script]

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    proc.standardOutput = stdoutPipe
    proc.standardError = stderrPipe

    try proc.run()

    // Read pipe data concurrently BEFORE waitUntilExit to prevent deadlock.
    // If output exceeds the ~64KB pipe buffer and we wait first, the child
    // blocks on write and never exits — classic pipe deadlock.
    var stdoutData = Data()
    var stderrData = Data()
    let readGroup = DispatchGroup()

    readGroup.enter()
    DispatchQueue.global().async {
        stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }
    readGroup.enter()
    DispatchQueue.global().async {
        stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }

    // 30-second timeout
    let deadline = DispatchTime.now() + .seconds(30)
    let waitGroup = DispatchGroup()
    waitGroup.enter()
    DispatchQueue.global().async {
        proc.waitUntilExit()
        waitGroup.leave()
    }
    let result = waitGroup.wait(timeout: deadline)
    if result == .timedOut {
        proc.terminate()
        throw CLIError.timeout("Mail.app did not respond within 30 seconds")
    }

    // Wait for pipe reads to finish (they will, since the process has exited)
    readGroup.wait()

    let stderrStr = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    guard proc.terminationStatus == 0 else {
        // The account-ambiguity refusal, raised by `resolveAccountsByHint` inside the script.
        //
        // Intercepted here rather than at each call site because every one of the ~12
        // generated scripts that resolves an account hint reaches the user through this one
        // function, and their result shapes do not agree: two return a Mail message object
        // with no error channel at all, `search` returns a bare array, and the rest return
        // `{error:}` mapped to `CLIError.notFound`. A thrown JS Error needs none of that.
        // Every `runJXA(...)` in this file is a plain `try` with no `try?` and no swallowing
        // catch, so this refusal reaches the caller from all of them.
        //
        // What a thrown Error does NOT do by itself is survive a catch on the JS side. This
        // comment used to claim it could not be dropped by a call site that forgot to look,
        // and that was wrong: `batch-update` and `batch-delete` wrap each entry's `findMsg()`
        // in a `try/catch`, which ate the refusal, exited 0, and rendered the marker to the
        // user once per message id. `assertAccountHintResolvable`, called at script top level
        // by the write finder, is the actual fix; the stdout check further down is the
        // backstop that keeps the marker off a user's screen if it ever happens again.
        //
        // `invalidInput` for the same reason `rethrowFatalFastPathError` uses it on the
        // SQLite side: ambiguity describes the caller's input, not the engine. Same exit
        // code, same `Error: ` prefix, so the two engines now refuse identically.
        if let ambiguity = AccountAmbiguity.messageFromJXAStderr(stderrStr) {
            throw CLIError.invalidInput(ambiguity)
        }
        if stderrStr.contains("not allowed to send keystrokes") || stderrStr.contains("not allowed assistive access") {
            throw CLIError.accessDenied("Grant access in System Settings > Privacy & Security > Automation")
        }
        throw CLIError.jxaError(stderrStr.isEmpty ? "JXA script failed with exit code \(proc.terminationStatus)" : stderrStr)
    }

    let stdoutStr = String(data: stdoutData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    // The refusal again, this time having been caught inside the script and folded into its
    // JSON result, which exits 0 and never reaches the stderr branch above.
    //
    // `assertAccountHintResolvable` is what stops a script getting here, and this is the
    // backstop for if one ever does. It is what makes "the marker is not user-facing" a
    // property of this function rather than a claim about every `catch` block in every
    // generated script -- which is exactly the claim that turned out to be false for
    // `batch-update` and `batch-delete`, where the marker was rendered once per message id.
    if let ambiguity = AccountAmbiguity.messageFromJXAOutput(stdoutStr) {
        throw CLIError.invalidInput(ambiguity)
    }

    guard !stdoutStr.isEmpty else {
        return [String: Any]()
    }

    guard let data = stdoutStr.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) else {
        throw CLIError.jxaError("Failed to parse JXA output as JSON: \(stdoutStr.prefix(200))")
    }

    return json
}

// Shared JXA helper for finding a message by ID.
// Accepts optional mailbox/account to narrow the search.
// Priority order: specified mailbox > INBOX/Sent/Archive/Drafts > all mailboxes.
func findMessageJXA(targetId: String, mailbox: String?, account: String?) -> String {
    let escapedId = escapeForJXA(targetId)
    let mailboxFilter = mailbox.map { "'\(escapeForJXA($0))'" } ?? "null"
    let accountFilter = account.map { "'\(escapeForJXA($0))'" } ?? "null"

    return """
    \(AccountAmbiguity.jxaHelperSource())

    function findMessage() {
        const Mail = Application("Mail");
        const targetId = '\(escapedId)';
        const mboxHint = \(mailboxFilter);
        const acctHint = \(accountFilter);

        function searchInMailbox(mbox) {
            try {
                const found = mbox.messages.whose({messageId: targetId})();
                if (found.length > 0) return found[0];
            } catch(e) {}
            return null;
        }

        // Search priority mailboxes first, then remaining mailboxes
        const priority = ['INBOX',
            'Sent Messages', 'Sent Mail', 'Sent Items',
            'Archive', 'All Mail', 'Drafts',
            'Deleted Messages', 'Deleted Items', 'Trash',
            'Junk', 'Junk Email', 'Junk E-mail', 'Bulk', 'Spam'];
        const accounts = resolveAccountsByHint(Mail, acctHint);
        const searched = new Set();

        // If mailbox hint given, try it first (optimization, not a hard filter)
        if (mboxHint) {
            for (let a = 0; a < accounts.length; a++) {
                const mbs = accounts[a].mailboxes.whose({name: mboxHint})();
                for (let m = 0; m < mbs.length; m++) {
                    searched.add(accounts[a].name() + '/' + mbs[m].name());
                    const r = searchInMailbox(mbs[m]);
                    if (r) return r;
                }
            }
        }

        for (let a = 0; a < accounts.length; a++) {
            for (let p = 0; p < priority.length; p++) {
                const mbs = accounts[a].mailboxes.whose({name: priority[p]})();
                for (let m = 0; m < mbs.length; m++) {
                    const key = accounts[a].name() + '/' + mbs[m].name();
                    if (searched.has(key)) continue;
                    searched.add(key);
                    const r = searchInMailbox(mbs[m]);
                    if (r) return r;
                }
            }
        }

        // Search remaining mailboxes (non-priority)
        for (let a = 0; a < accounts.length; a++) {
            const mbs = accounts[a].mailboxes();
            for (let m = 0; m < mbs.length; m++) {
                const key = accounts[a].name() + '/' + mbs[m].name();
                if (searched.has(key)) continue;
                const r = searchInMailbox(mbs[m]);
                if (r) return r;
            }
        }
        return null;
    }
    """
}

/// Build the AppleScript that locates the original message by its numeric Apple Mail
/// id within an account and sends a reply.
///
/// The message is located via a recursive search over the account's mailbox tree
/// rather than a `mailbox "<name>" of account "<acct>"` by-name specifier. The
/// by-name form only resolves DIRECT children of the account, so it fails with
/// -1728 (errAENoSuchObject) for nested mailboxes — notably Gmail/Workspace, where
/// "All Mail" is nested under the "[Gmail]" container. See issue #67.
///
/// The reply is composed `without opening window` so it stays in plain-text mode,
/// where the `content` property is writable. `with opening window` forces HTML mode
/// and drops the body silently. See issue #73.
///
/// `attachmentLines` is the pre-built `make new attachment …` snippet (may be empty).
func buildReplyAppleScript(bodyPath: String, accountName: String, appleMailId: Int, attachmentLines: String) -> String {
    let escapedAccount = escapeForAppleScript(accountName)
    let escapedBodyPath = escapeForAppleScript(bodyPath)
    let attachmentBlock = attachmentLines.isEmpty ? "" : """

        tell replyMsg\(attachmentLines)
        end tell
    """

    return """
    on findMsgById(theId, mboxList)
        tell application "Mail"
            repeat with mb in mboxList
                try
                    set matchList to (messages of mb whose id is theId)
                    if (count of matchList) > 0 then return (item 1 of matchList)
                end try
            end repeat
            repeat with mb in mboxList
                try
                    set subList to (mailboxes of mb)
                    if (count of subList) > 0 then
                        set found to my findMsgById(theId, subList)
                        if found is not missing value then return found
                    end if
                end try
            end repeat
        end tell
        return missing value
    end findMsgById

    set replyBody to read POSIX file "\(escapedBodyPath)" as «class utf8»
    tell application "Mail"
        set theAccount to (first account whose name is "\(escapedAccount)")
        set origMsg to my findMsgById(\(appleMailId), (mailboxes of theAccount))
        if origMsg is missing value then error "Could not locate the original message (id \(appleMailId)) in account \\"\(escapedAccount)\\" to reply to"
        -- `without opening window` is REQUIRED, not cosmetic: `with opening window`
        -- makes Mail compose the reply in rich-text/HTML mode, where the plain-text
        -- `content` property is read-only. Setting it then silently no-ops and the
        -- reply sends with an empty body. See issue #73. Do not change back.
        set replyMsg to reply origMsg without opening window
        set content of replyMsg to replyBody\(attachmentBlock)
        send replyMsg
    end tell
    """
}

/// The write path's `findMsg(targetId)`: Envelope-Index ROWID fast path first, then a `whose`
/// scan that sweeps in the same ORDER the legacy finders do — a port of their three arms, not
/// a copy of them. The counters, the `_perfMs` gate and the `{msg, lookup}` return are new;
/// `testBothShippedFindersSweepAccountOuterNotPriorityOuter` is what pins the shared order.
///
/// Returns `{msg, lookup}` rather than a bare message, so every call site can carry the
/// per-message lookup telemetry into its result. The emitted script assumes the caller has
/// already declared `const Mail = Application("Mail");`.
func generateUnifiedFindMsgJXA(rowidMapJS: String, backend: String,
                               mailbox: String?, account: String?,
                               debug: Bool = ProcessInfo.processInfo
                                   .environment["MAIL_CLI_DEBUG"] == "1") -> String {
    let mailboxFilter = mailbox.map { "'\(escapeForJXA($0))'" } ?? "null"
    let accountFilter = account.map { "'\(escapeForJXA($0))'" } ?? "null"
    let debugMode = debug

    return """
    \(AccountAmbiguity.jxaHelperSource())

    const rowidMap = \(rowidMapJS);
    const mboxHint = \(mailboxFilter);
    const acctHint = \(accountFilter);
    // Refuse an ambiguous --account here, at top level, before any command's per-entry
    // try/catch can swallow it. `batch-update` and `batch-delete` wrap findMsg() in one.
    assertAccountHintResolvable(Mail, acctHint);
    const MAILBOX_PRIORITY = \(mailboxPriorityJSON());
    const _locatorBackend = '\(backend)';
    const _debug = \(debugMode ? "true" : "false");
    var _stats = {byIdHits: 0, byIdMismatches: 0, jxaFallbacks: 0, notFound: 0};

    function normalizeMessageId(raw) {
        var s = (raw || '').replace(/^\\s+|\\s+$/g, '');
        if (s.charAt(0) === '<') s = s.slice(1);
        if (s.charAt(s.length - 1) === '>') s = s.slice(0, -1);
        return s;
    }

    // Built ONCE, whole, on first use: an early return would leave the accounts after the
    // match uncached, and a miss would re-enumerate every account on every later call —
    // N account round-trips per message, on the batch path this port exists to speed up.
    var _acctById = null;
    function getAccountById(uuid) {
        if (_acctById === null) {
            _acctById = {};
            var accts = [];
            try { accts = Mail.accounts(); } catch(e) {}
            for (var i = 0; i < accts.length; i++) {
                try { _acctById[accts[i].id()] = accts[i]; } catch(e) {}
            }
        }
        return _acctById[uuid] || null;
    }

    // Returns null rather than throwing, like every other Mail call on the byId arm: a
    // candidate the fast path cannot resolve must fall through to the `whose` scan below,
    // never fail a write the scan could still complete. This runs only when the account UUID
    // did not resolve — the candidate's UUID comes from Mail's own accounts database while
    // this arm matches against JXA's `account.id()`, and the account NAME is the fallback for
    // any Mail version where those two do not agree.
    // Deliberately NOT routed through resolveAccountsByHint. `name` is not a user hint: it
    // is the Envelope Index's own display name for a rowid candidate, read back out of
    // rowidMap. Refusing here would fail a write over an ambiguity in data this code
    // produced, and returning null on a miss is load-bearing -- the caller must fall through
    // to the `whose` scan, which can still complete the write. (Under --engine jxa rowidMap
    // is always empty, so this is unreachable in the mode the ambiguity gap was about.)
    function getAccountByName(name) {
        var matches = [];
        try { matches = Mail.accounts.whose({name: name})(); } catch(e) { return null; }
        return matches.length > 0 ? matches[0] : null;
    }

    // ANY mailbox of the account: `messages.byId` is keyed to the Envelope-Index ROWID and
    // resolves GLOBALLY, so the handle only has to belong to the right account — a rowid
    // addressed through a mailbox that does not hold the message still returns that message.
    // That is a PROPERTY-access rule and it is what this handle is for: LOCATING. The accept
    // block re-anchors before returning, because the act commands do not share it.
    // No mailbox NAME is compared, which is what makes the arm work on Gmail: Mail renames
    // those mailboxes ("All Mail", no "[Gmail]" container) while the Envelope Index stores the
    // server-side path, so any name compare skips every Gmail candidate — silently, and with
    // the correct answer.
    function anyMailboxOf(acct) {
        var mbs = [];
        try { mbs = acct.mailboxes(); } catch(e) { return null; }
        return mbs.length > 0 ? mbs[0] : null;
    }

    function searchIn(mbox, targetId) {
        try {
            var found = mbox.messages.whose({messageId: targetId})();
            if (found.length > 0) return found[0];
        } catch(e) {}
        return null;
    }

    function findMsg(targetId) {
        var normalized = normalizeMessageId(targetId);
        // Empty-id gate: '' also matches an unset messageId(), which Layer 1 could not then
        // discriminate, so the byId path is skipped rather than given a compare that can't tell.
        // Own-property check: a bare rowidMap[normalized] resolves an id that normalizes to an
        // Object.prototype member (e.g. 'hasOwnProperty') to the inherited function and throws.
        // Never a wrong copy, but a crafted id should not be able to fail a write.
        var _own = normalized && Object.prototype.hasOwnProperty.call(rowidMap, normalized);
        var candidates = _own ? rowidMap[normalized] : [];
        // `candidates` is "how many copies the fast path may try", NOT a duplicate count: a
        // contested id that Swift certified contributes its head alone, so 1 does not mean
        // "one copy exists". 0 still cannot tell "declined" from "SQLite matched nothing".
        var lookup = {method: 'none', candidates: candidates.length};
        var _t0 = _debug ? Date.now() : 0;

        for (var c = 0; c < candidates.length; c++) {
            var cand = candidates[c];
            var acct = null;
            if (cand.acctId) acct = getAccountById(cand.acctId);
            if (!acct && cand.acct) acct = getAccountByName(cand.acct);
            if (!acct) continue;

            var mb = anyMailboxOf(acct);
            if (!mb) continue;

            try {
                var msg = mb.messages.byId(cand.r);
                // Layer 1. A stale or reused ROWID can never be returned, only fallen through
                // — which is what makes the fast path safe on its own for the flag writes,
                // which carry no pre-op re-read, and what makes an arbitrary handle safe. A
                // rowid Mail cannot resolve at all yields a specifier that throws on this
                // first property read, which the catch below turns into the same fall-through.
                //
                // Then the re-anchor, first thing inside the accept: the handle that FOUND
                // the message cannot ACT on it. byId resolves the ROWID globally for PROPERTY
                // access — the compare above, the flag writes the callers do — but the delete
                // and move commands re-resolve the specifier's container chain and refuse
                // unless that mailbox holds the message, so the verified rowid is re-addressed
                // through the message's own. Left unguarded: a throw belongs to the catch
                // below, which drops the candidate to the scan and is counted there as a
                // fallback, not a hit that never acted — which is why it precedes the counter.
                if (normalizeMessageId(msg.messageId()) === normalized) {
                    msg = msg.mailbox().messages.byId(cand.r);
                    _stats.byIdHits++;
                    lookup.method = 'byId';
                    lookup.acctId = cand.acctId || '';
                    lookup.mb = cand.mb || '';
                    lookup.rowid = cand.r;
                    if (_debug) {
                        lookup._diag = {acctResolved: acct.name(), mbHandle: mb.name()};
                        lookup._perfMs = Date.now() - _t0;
                    }
                    return {msg: msg, lookup: lookup};
                }
                _stats.byIdMismatches++;
            } catch(e) {}
        }

        lookup.method = 'whose';
        var accounts = resolveAccountsByHint(Mail, acctHint);
        var searched = new Set();

        if (mboxHint) {
            for (var a = 0; a < accounts.length; a++) {
                var mbs = accounts[a].mailboxes.whose({name: mboxHint})();
                for (var m = 0; m < mbs.length; m++) {
                    searched.add(accounts[a].name() + '/' + mbs[m].name());
                    var r = searchIn(mbs[m], targetId);
                    if (r) { _stats.jxaFallbacks++; if (_debug) lookup._perfMs = Date.now() - _t0; return {msg: r, lookup: lookup}; }
                }
            }
        }

        // Account-OUTER, exactly as `findMessageJXA` sweeps: one
        // account's whole priority list is exhausted before the next account is considered.
        // The nesting decides WHICH PHYSICAL COPY a delete or move acts on when the same
        // Message-ID exists in two accounts, and neither drift guard can see the difference
        // (both copies carry the same Message-ID, so both compares pass).
        for (var a = 0; a < accounts.length; a++) {
            for (var p = 0; p < MAILBOX_PRIORITY.length; p++) {
                var mbs = accounts[a].mailboxes.whose({name: MAILBOX_PRIORITY[p]})();
                for (var m = 0; m < mbs.length; m++) {
                    var key = accounts[a].name() + '/' + mbs[m].name();
                    if (searched.has(key)) continue;
                    searched.add(key);
                    var r = searchIn(mbs[m], targetId);
                    if (r) { _stats.jxaFallbacks++; if (_debug) lookup._perfMs = Date.now() - _t0; return {msg: r, lookup: lookup}; }
                }
            }
        }

        for (var a = 0; a < accounts.length; a++) {
            var mbs = accounts[a].mailboxes();
            for (var m = 0; m < mbs.length; m++) {
                var key = accounts[a].name() + '/' + mbs[m].name();
                if (searched.has(key)) continue;
                var r = searchIn(mbs[m], targetId);
                if (r) { _stats.jxaFallbacks++; if (_debug) lookup._perfMs = Date.now() - _t0; return {msg: r, lookup: lookup}; }
            }
        }

        _stats.notFound++;
        return {msg: null, lookup: lookup};
    }

    // Per-message lookup detail is a DEBUG surface: it names an internal account UUID and an
    // Envelope-Index ROWID, and it repeats on every entry of a batch. The process summary
    // below is the opposite trade — four counters and a backend label, no identifiers, one
    // object per run — and is emitted unconditionally, because it is the only way a caller can
    // tell the fast path from the scan it falls back to.
    function attachLookup(obj, lookup) {
        if (_debug) obj._lookup = lookup;
        return obj;
    }

    // What the single-message commands attach instead. They run exactly one findMsg per
    // process, so the counters below ARE that lookup's own tally, and its `stats` key carries
    // the same four numbers the batch summary carries for a whole run. A batch ENTRY keeps
    // the bare lookup: attached mid-loop, these counters are a running total and not that
    // entry's. Delegating leaves `attachLookup` the only place the gated key is written, so
    // the debug gate stays in one spot and the un-gated surface is untouched.
    function attachLookupWithStats(obj, lookup) {
        if (_debug) lookup.stats = _stats;
        return attachLookup(obj, lookup);
    }

    function getLookupSummary() {
        return {backend: _locatorBackend, stats: _stats};
    }
    """
}

// MARK: - Commands

struct ListAccounts: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "accounts",
        abstract: "List all mail accounts"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Read engine: auto (SQLite with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    func run() async throws {
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        // Unlike the other read commands, `accounts` prefers JXA in auto mode:
        // Mail.app is the authority on the account inventory (including
        // `enabled` state and accounts with no local mailboxes). SQLite serves
        // it only when forced or when Mail.app is unavailable.
        if engine == .sqlite {
            do {
                outputJSON(try SQLiteEngine().accounts())
                return
            } catch {
                try rethrowFatalFastPathError(engine, error)
            }
        }

        do {
            try ensureMailRunning()
        } catch where engine == .auto {
            if let result = try? SQLiteEngine().accounts() {
                outputJSON(result)
                return
            }
            throw error
        }

        let script = """
        const Mail = Application("Mail");
        const accounts = Mail.accounts();
        const result = accounts.map(a => ({
            name: a.name(),
            id: a.id(),
            enabled: a.enabled(),
            userName: a.userName(),
            accountType: a.accountType()
        }));
        JSON.stringify(result);
        """

        let result = try runJXA(script)
        outputJSON([
            "success": true,
            "accounts": result
        ])
    }
}

struct ListMailboxes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mailboxes",
        abstract: "List mailboxes with unread counts"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Filter by account name")
    var account: String?

    @Option(name: .long, help: "Read engine: auto (SQLite with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    func run() async throws {
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        if engine != .jxa {
            do {
                outputJSON(try SQLiteEngine().mailboxes(account: account))
                return
            } catch {
                try rethrowFatalFastPathError(engine, error)
            }
        }

        try ensureMailRunning()

        let accountFilter = account.map { "'\(escapeForJXA($0))'" } ?? "null"

        let script = """
        const Mail = Application("Mail");
        \(AccountAmbiguity.jxaHelperSource())

        const accountFilter = \(accountFilter);
        const results = [];

        function collectMailboxes(mailboxes, accountName) {
            for (let i = 0; i < mailboxes.length; i++) {
                const mb = mailboxes[i];
                results.push({
                    name: mb.name(),
                    account: accountName,
                    unreadCount: mb.unreadCount(),
                    messageCount: mb.messages.length
                });
            }
        }

        if (accountFilter) {
            const accts = resolveAccountsByHint(Mail, accountFilter);
            if (accts.length === 0) {
                JSON.stringify({error: "Account not found: " + accountFilter});
            } else {
                collectMailboxes(accts[0].mailboxes(), accountFilter);
                JSON.stringify(results);
            }
        } else {
            const accounts = Mail.accounts();
            for (let a = 0; a < accounts.length; a++) {
                const acct = accounts[a];
                collectMailboxes(acct.mailboxes(), acct.name());
            }
            JSON.stringify(results);
        }
        """

        let raw = try runJXA(script)

        // Check for error from JXA
        if let dict = raw as? [String: Any], let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        outputJSON([
            "success": true,
            "mailboxes": raw
        ])
    }
}

struct ListMessages: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "messages",
        abstract: "List messages in a mailbox"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Mailbox name (default: INBOX)")
    var mailbox: String = "INBOX"

    @Option(name: .long, help: "Account name (searches all accounts if omitted)")
    var account: String?

    @Option(name: .long, help: "Maximum messages to return (default: 25)")
    var limit: Int = 25

    @Option(name: .long, help: "Filter: unread, flagged, or all (default: all)")
    var filter: String?

    @Option(name: .long, help: "Read engine: auto (SQLite with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    @Option(name: .long, help: "Only messages received at or after this ISO 8601 timestamp. Implies oldest-first.")
    var since: String?

    func run() async throws {
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        // `--since` exists for cursor-driven consumers. Newest-first answers "what just
        // arrived"; a consumer working through a backlog needs "what have I not processed
        // yet", and only oldest-first lets it page forward without a burst of new mail
        // hiding older unprocessed messages behind the row limit. So --since implies it.
        var sinceEpoch: Double?
        if let since {
            guard let epoch = epochFromISO8601(since) else {
                throw CLIError.invalidInput(
                    "Invalid date format for --since. Use ISO 8601: YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")
            }
            sinceEpoch = epoch
        }

        if engine != .jxa {
            do {
                outputJSON(try SQLiteEngine().messages(
                    mailbox: mailbox,
                    account: account,
                    limit: limit,
                    filter: filter,
                    sinceEpoch: sinceEpoch,
                    oldestFirst: sinceEpoch != nil))
                return
            } catch {
                try rethrowFatalFastPathError(engine, error)
            }
        }

        try ensureMailRunning()

        let accountFilter = account.map { "'\(escapeForJXA($0))'" } ?? "null"
        let mailboxName = escapeForJXA(mailbox)
        let filterVal = filter.map { "'\(escapeForJXA($0))'" } ?? "null"

        let script = """
        const Mail = Application("Mail");
        \(AccountAmbiguity.jxaHelperSource())

        const accountFilter = \(accountFilter);
        const mailboxName = '\(mailboxName)';
        const limit = \(limit);
        const filterType = \(filterVal);

        function findMailbox() {
            const accounts = resolveAccountsByHint(Mail, accountFilter);
            for (let a = 0; a < accounts.length; a++) {
                const mbs = accounts[a].mailboxes.whose({name: mailboxName})();
                if (mbs.length > 0) return mbs[0];
            }
            return null;
        }

        const mbox = findMailbox();
        if (!mbox) {
            JSON.stringify({error: "Mailbox not found: " + mailboxName});
        } else {
            const msgs = mbox.messages;
            const count = msgs.length;
            if (count === 0) {
                JSON.stringify({messages: [], mailbox: mailboxName, totalInMailbox: 0});
            } else {
                const results = [];
                // Scan cap: when filtering, scan up to 10x limit to find enough matches.
                // Without a filter, scan exactly limit messages.
                const scanCap = filterType ? Math.min(count, limit * 10) : Math.min(count, limit);

                // Per-message fetching with error handling (batch .slice can fail on null dates)
                for (let i = 0; i < scanCap && results.length < limit; i++) {
                    try {
                        const m = msgs[i];
                        const isRead = m.readStatus();
                        const isFlagged = m.flaggedStatus();
                        if (filterType === 'unread' && isRead) continue;
                        if (filterType === 'flagged' && !isFlagged) continue;
                        const dr = m.dateReceived();
                        var attCount = 0;
                        try { attCount = m.mailAttachments.length; } catch(e2) {}
                        results.push({
                            messageId: m.messageId(),
                            sender: m.sender(),
                            subject: m.subject(),
                            dateReceived: dr ? dr.toISOString() : null,
                            isRead: isRead,
                            isFlagged: isFlagged,
                            isJunk: m.junkMailStatus(),
                            attachmentCount: attCount
                        });
                    } catch(e) { /* skip messages that fail to read */ }
                }

                JSON.stringify({
                    messages: results,
                    mailbox: mailboxName,
                    totalInMailbox: count
                });
            }
        }
        """

        let raw = try runJXA(script)

        if let dict = raw as? [String: Any], let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        guard let dict = raw as? [String: Any] else {
            outputJSON(["success": true, "messages": [] as [Any], "count": 0])
            return
        }

        // JXA hands back only Mail's flattened "Name <addr>" string, so unlike the SQLite
        // path the structured pair has to be recovered here. Both engines report the
        // same fields either way.
        let messages = (dict["messages"] as? [Any] ?? [])
            .map { ($0 as? [String: Any]).map(withParsedAddresses) ?? $0 }
        outputJSON([
            "success": true,
            "mailbox": dict["mailbox"] ?? mailbox,
            "messages": messages,
            "count": messages.count,
            "totalInMailbox": dict["totalInMailbox"] ?? 0
        ])
    }
}

struct GetMessage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Get a single message by message ID"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID")
    var id: String

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Flag(name: .long, help: "Include raw RFC 2822 source in the response")
    var includeSource: Bool = false

    @Option(name: .long, help: "Read engine: auto (SQLite with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    func run() async throws {
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        if engine != .jxa {
            do {
                outputJSON(try SQLiteEngine().get(
                    id: id, includeSource: includeSource,
                    mailboxHint: mailbox, accountHint: account))
                return
            } catch {
                try rethrowFatalFastPathError(engine, error)
            }
        }

        try ensureMailRunning()

        let findHelper = findMessageJXA(targetId: id, mailbox: mailbox, account: account)

        let script = """
        \(inferMimeJXA())

        \(findHelper)

        const msg = findMessage();
        if (!msg) {
            JSON.stringify({error: "Message not found: \(escapeForJXA(id))"});
        } else {
            const result = {
                messageId: msg.messageId(),
                subject: msg.subject(),
                sender: msg.sender(),
                dateReceived: msg.dateReceived() ? msg.dateReceived().toISOString() : null,
                dateSent: msg.dateSent() ? msg.dateSent().toISOString() : null,
                isRead: msg.readStatus(),
                isFlagged: msg.flaggedStatus(),
                isJunk: msg.junkMailStatus(),
                replyTo: msg.replyTo(),
                mailbox: msg.mailbox().name(),
                account: msg.mailbox().account().name(),
                content: msg.content()
            };

            if (\(includeSource ? "true" : "false")) {
                try {
                    result.source = msg.source();
                } catch(e) {}
            }

            // Get recipients
            try {
                const toRecips = msg.toRecipients();
                result.to = toRecips.map(r => ({name: r.name(), address: r.address()}));
            } catch(e) { result.to = []; }

            try {
                const ccRecips = msg.ccRecipients();
                result.cc = ccRecips.map(r => ({name: r.name(), address: r.address()}));
            } catch(e) { result.cc = []; }

            // Get headers if available
            try {
                result.allHeaders = msg.allHeaders();
            } catch(e) {}

            // Collect attachment metadata
            var attachments = [];
            try {
                var attCount = msg.mailAttachments.length;
                for (var i = 0; i < attCount; i++) {
                    try {
                        var att = msg.mailAttachments[i];
                        attachments.push({
                            index: i,
                            name: att.name(),
                            fileSize: att.fileSize(),
                            downloaded: att.downloaded(),
                            mimeType: inferMime(att)
                        });
                    } catch(e) {}
                }
            } catch(e) {}
            result.attachments = attachments;
            result.attachmentCount = attachments.length;

            JSON.stringify(result);
        }
        """

        let raw = try runJXA(script)

        if let dict = raw as? [String: Any], let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        outputJSON([
            "success": true,
            "message": (raw as? [String: Any]).map(withParsedAddresses) ?? raw
        ])
    }
}

struct SearchMessages: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search messages by subject, sender, or content"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Argument(help: "Search query")
    var query: String

    @Option(name: .long, help: "Search field: subject, sender, content, or all (default: all)")
    var field: String = "all"

    @Option(name: .long, help: "Mailbox name to search in (searches all if omitted)")
    var mailbox: String?

    @Option(name: .long, help: "Account name")
    var account: String?

    @Option(name: .long, help: "Maximum results (default: 25)")
    var limit: Int = 25

    @Option(name: .long, help: "Only messages received on or after this date (ISO 8601: YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ)")
    var since: String?

    @Option(name: .long, help: "Read engine: auto (SQLite with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    func run() async throws {
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        if engine != .jxa {
            do {
                outputJSON(try SQLiteEngine().search(
                    query: query, field: field, mailbox: mailbox, account: account,
                    limit: limit, since: since))
                return
            } catch {
                try rethrowFatalFastPathError(engine, error)
            }
        }

        try ensureMailRunning()

        let escapedQuery = escapeForJXA(query.lowercased())
        let accountFilter = account.map { "'\(escapeForJXA($0))'" } ?? "null"
        let mailboxFilter = mailbox.map { "'\(escapeForJXA($0))'" } ?? "null"
        let escapedField = escapeForJXA(field)

        let sinceParam: String
        if let since = since {
            guard let isoDate = parseISO8601ForJXA(since) else {
                throw CLIError.invalidInput("Invalid date format for --since. Use ISO 8601: YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")
            }
            sinceParam = "new Date('\(escapeForJXA(isoDate))')"
        } else {
            sinceParam = "null"
        }

        let script = """
        const Mail = Application("Mail");
        \(AccountAmbiguity.jxaHelperSource())

        const query = '\(escapedQuery)';
        const searchField = '\(escapedField)';
        const accountFilter = \(accountFilter);
        const mailboxFilter = \(mailboxFilter);
        const limit = \(limit);
        const sinceDate = \(sinceParam);
        const results = [];

        function searchMailbox(mbox, accountName) {
            if (results.length >= limit) return;

            // Build .whose() predicate for server-side filtering.
            // subject, sender, and 'all' (subject OR sender) use _contains.
            // content requires client-side matching (body not in .whose()).
            var predicate = {};
            if (sinceDate) {
                predicate.dateReceived = {">=": sinceDate};
            }
            if (searchField === 'subject') {
                predicate.subject = {_contains: query};
            } else if (searchField === 'sender') {
                predicate.sender = {_contains: query};
            } else if (searchField === 'all') {
                predicate._or = [{subject: {_contains: query}}, {sender: {_contains: query}}];
            }

            const useWhose = Object.keys(predicate).length > 0;
            const needsClientMatch = searchField === 'content';
            const msgs = useWhose ? mbox.messages.whose(predicate)() : mbox.messages;
            const count = msgs.length;
            const batchSize = needsClientMatch ? Math.min(count, 500) : Math.min(count, limit);

            for (let i = 0; i < batchSize && results.length < limit; i++) {
                try {
                    const m = msgs[i];

                    if (needsClientMatch) {
                        let match = false;
                        try { match = (m.content() || '').toLowerCase().includes(query); } catch(e2) {}
                        if (!match) continue;
                    }

                    const dr = m.dateReceived();
                    results.push({
                        messageId: m.messageId(),
                        sender: m.sender(),
                        subject: m.subject(),
                        dateReceived: dr ? dr.toISOString() : null,
                        isRead: m.readStatus(),
                        isFlagged: m.flaggedStatus(),
                        mailbox: mbox.name(),
                        account: accountName
                    });
                } catch(e) { /* skip messages that fail to read */ }
            }
        }

        const accounts = resolveAccountsByHint(Mail, accountFilter);

        for (let a = 0; a < accounts.length && results.length < limit; a++) {
            const acct = accounts[a];
            const mbs = mailboxFilter
                ? acct.mailboxes.whose({name: mailboxFilter})()
                : acct.mailboxes();
            for (let m = 0; m < mbs.length && results.length < limit; m++) {
                searchMailbox(mbs[m], acct.name());
            }
        }

        JSON.stringify(results);
        """

        let raw = try runJXA(script)
        let messages = (raw as? [Any] ?? [])
            .map { ($0 as? [String: Any]).map(withParsedAddresses) ?? $0 }

        outputJSON([
            "success": true,
            "query": query,
            "field": field,
            "messages": messages,
            "count": messages.count
        ])
    }
}

struct UpdateMessage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Update message flags (read/unread, flagged, junk)"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID")
    var id: String

    @Option(name: .long, help: "Set read status (true/false)")
    var read: String?

    @Option(name: .long, help: "Set flagged status (true/false)")
    var flagged: String?

    @Option(name: .long, help: "Set junk status (true/false)")
    var junk: String?

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "Message-lookup engine: auto (SQLite rowid fast path with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    /// No pre-op re-read here: a flag flip is reversible, so the post-`byId` messageId
    /// verify inside `findMsg` is the whole guard. See the destructive commands for Layer 2.
    static func buildScript(id: String, updateCode: String, findHelper: String) -> String {
        """
        const Mail = Application("Mail");
        \(findHelper)

        const _r = findMsg('\(escapeForJXA(id))');
        const msg = _r.msg;
        if (!msg) {
            JSON.stringify(attachLookupWithStats({error: "Message not found: \(escapeForJXA(id))"}, _r.lookup));
        } else {
            \(updateCode)
            JSON.stringify(attachLookupWithStats({
                messageId: msg.messageId(),
                subject: msg.subject(),
                isRead: msg.readStatus(),
                isFlagged: msg.flaggedStatus(),
                isJunk: msg.junkMailStatus()
            }, _r.lookup));
        }
        """
    }

    func run() async throws {
        try ensureMailRunning()
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        var updates = [String]()
        if let read = read {
            updates.append("msg.readStatus = \(read == "true" ? "true" : "false");")
        }
        if let flagged = flagged {
            updates.append("msg.flaggedStatus = \(flagged == "true" ? "true" : "false");")
        }
        if let junk = junk {
            updates.append("msg.junkMailStatus = \(junk == "true" ? "true" : "false");")
        }

        guard !updates.isEmpty else {
            throw CLIError.invalidInput("No updates specified. Use --read, --flagged, or --junk.")
        }

        let updateCode = updates.joined(separator: "\n            ")
        let findHelper = try unifiedWriteFinderJXA(
            for: [id], mailbox: mailbox, account: account, engine: engine)

        let raw = try runJXA(Self.buildScript(id: id, updateCode: updateCode, findHelper: findHelper))

        if let dict = raw as? [String: Any], let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        outputJSON([
            "success": true,
            "message": "Message updated successfully",
            "result": raw
        ])
    }
}

struct MoveMessage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "move",
        abstract: "Move message to a different mailbox"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID")
    var id: String

    @Option(name: .long, help: "Destination mailbox name")
    var toMailbox: String

    @Option(name: .long, help: "Destination account name (uses same account if omitted)")
    var toAccount: String?

    @Option(name: .long, help: "Source mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Source account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "Message-lookup engine: auto (SQLite rowid fast path with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    /// Layer 2: re-read the messageId immediately before the move and abort if it drifted.
    /// A move is not reversible from here, so the post-`byId` verify is not the only guard.
    static func buildScript(id: String, toMailbox: String, toAccount: String?,
                            findHelper: String) -> String {
        let escapedMailbox = escapeForJXA(toMailbox)
        let toAccountFilter = toAccount.map { "'\(escapeForJXA($0))'" } ?? "null"

        return """
        const Mail = Application("Mail");
        \(findHelper)

        const destMailboxName = '\(escapedMailbox)';
        const destAccountName = \(toAccountFilter);

        function findDestMailbox(sourceAccount) {
            const accounts = destAccountName
                ? resolveAccountsByHint(Mail, destAccountName)
                : [sourceAccount];
            for (let a = 0; a < accounts.length; a++) {
                const mbs = accounts[a].mailboxes.whose({name: destMailboxName})();
                if (mbs.length > 0) return mbs[0];
            }
            return null;
        }

        const _r = findMsg('\(escapeForJXA(id))');
        const msg = _r.msg;
        if (!msg) {
            JSON.stringify(attachLookupWithStats({error: "Message not found: \(escapeForJXA(id))"}, _r.lookup));
        } else {
            const sourceAccount = msg.mailbox().account();
            const destMbox = findDestMailbox(sourceAccount);
            if (!destMbox) {
                JSON.stringify(attachLookupWithStats({error: "Destination mailbox not found: " + destMailboxName}, _r.lookup));
            } else {
                var preOpId = normalizeMessageId(msg.messageId());
                if (preOpId !== normalizeMessageId('\(escapeForJXA(id))')) {
                    JSON.stringify(attachLookupWithStats({error: 'messageId drift detected before move (expected \(escapeForJXA(id)), got ' + preOpId + ')'}, _r.lookup));
                } else {
                    const fromMailbox = msg.mailbox().name();
                    Mail.move(msg, {to: destMbox});
                    JSON.stringify(attachLookupWithStats({
                        messageId: '\(escapeForJXA(id))',
                        from: fromMailbox,
                        to: destMailboxName,
                        moved: true
                    }, _r.lookup));
                }
            }
        }
        """
    }

    func run() async throws {
        try ensureMailRunning()
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        let findHelper = try unifiedWriteFinderJXA(
            for: [id], mailbox: mailbox, account: account, engine: engine)

        let raw = try runJXA(Self.buildScript(
            id: id, toMailbox: toMailbox, toAccount: toAccount, findHelper: findHelper))

        if let dict = raw as? [String: Any], let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        outputJSON([
            "success": true,
            "message": "Message moved successfully",
            "result": raw
        ])
    }
}

struct DeleteMessage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete message (move to Trash)"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID")
    var id: String

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "Message-lookup engine: auto (SQLite rowid fast path with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    /// Layer 2: re-read the messageId immediately before the delete and abort if it drifted.
    static func buildScript(id: String, findHelper: String) -> String {
        """
        const Mail = Application("Mail");
        \(findHelper)

        const _r = findMsg('\(escapeForJXA(id))');
        const msg = _r.msg;
        if (!msg) {
            JSON.stringify(attachLookupWithStats({error: "Message not found: \(escapeForJXA(id))"}, _r.lookup));
        } else {
            var preOpId = normalizeMessageId(msg.messageId());
            if (preOpId !== normalizeMessageId('\(escapeForJXA(id))')) {
                JSON.stringify(attachLookupWithStats({error: 'messageId drift detected before delete (expected \(escapeForJXA(id)), got ' + preOpId + ')'}, _r.lookup));
            } else {
                const subject = msg.subject();
                const mboxName = msg.mailbox().name();
                Mail.delete(msg);
                JSON.stringify(attachLookupWithStats({
                    messageId: '\(escapeForJXA(id))',
                    subject: subject,
                    fromMailbox: mboxName,
                    deleted: true
                }, _r.lookup));
            }
        }
        """
    }

    func run() async throws {
        try ensureMailRunning()
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        let findHelper = try unifiedWriteFinderJXA(
            for: [id], mailbox: mailbox, account: account, engine: engine)

        let raw = try runJXA(Self.buildScript(id: id, findHelper: findHelper))

        if let dict = raw as? [String: Any], let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        outputJSON([
            "success": true,
            "message": "Message deleted (moved to Trash)",
            "result": raw
        ])
    }
}

// MARK: - Batch Operations

struct BatchUpdateInput: Codable {
    let id: String
    let read: Bool?
    let flagged: Bool?
    let junk: Bool?
}

struct BatchUpdateMessages: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "batch-update",
        abstract: "Update flags on multiple messages in a single JXA call"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "JSON array of update objects: [{\"id\": \"...\", \"read\": true}, ...]")
    var json: String

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "Message-lookup engine: auto (SQLite rowid fast path with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    /// The measured hot path: one `findMsg` per message, previously a full mailbox scan
    /// each, which put a ten-message batch against the 30s osascript cap. No pre-op re-read
    /// (flag flips are reversible); the post-`byId` verify is the guard.
    static func buildScript(jsUpdates: String, findHelper: String) -> String {
        """
        const Mail = Application("Mail");
        const updates = [
            \(jsUpdates)
        ];
        \(findHelper)

        const results = [];
        const errors = [];

        for (const u of updates) {
            try {
                const _r = findMsg(u.id);
                const msg = _r.msg;
                if (!msg) {
                    errors.push(attachLookup({id: u.id, error: 'Message not found'}, _r.lookup));
                    continue;
                }
                if (u.read !== undefined) msg.readStatus = u.read;
                if (u.flagged !== undefined) msg.flaggedStatus = u.flagged;
                if (u.junk !== undefined) msg.junkMailStatus = u.junk;
                results.push(attachLookup({
                    id: u.id,
                    subject: msg.subject(),
                    isRead: msg.readStatus(),
                    isFlagged: msg.flaggedStatus(),
                    isJunk: msg.junkMailStatus()
                }, _r.lookup));
            } catch(e) {
                errors.push({id: u.id, error: e.message || String(e)});
            }
        }

        var output = {results: results, errors: errors};
        output._lookup = getLookupSummary();
        JSON.stringify(output);
        """
    }

    func run() async throws {
        try ensureMailRunning()
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        guard let data = json.data(using: .utf8),
              let updates = try? JSONDecoder().decode([BatchUpdateInput].self, from: data) else {
            throw CLIError.invalidInput("Invalid JSON format. Expected an array of update objects with 'id' and optional 'read', 'flagged', 'junk' fields.")
        }

        if updates.isEmpty {
            throw CLIError.invalidInput("Updates array cannot be empty")
        }

        // Build the updates array as a JS literal
        let jsUpdates = updates.map { update -> String in
            var fields = [String]()
            fields.append("id: '\(escapeForJXA(update.id))'")
            if let read = update.read { fields.append("read: \(read)") }
            if let flagged = update.flagged { fields.append("flagged: \(flagged)") }
            if let junk = update.junk { fields.append("junk: \(junk)") }
            return "{\(fields.joined(separator: ", "))}"
        }.joined(separator: ",\n            ")

        // Every id in one resolve: 10 prepared statements against a local SQLite file are
        // free next to a single Apple Events round-trip.
        let findHelper = try unifiedWriteFinderJXA(
            for: updates.map { $0.id }, mailbox: mailbox, account: account, engine: engine)

        let raw = try runJXA(Self.buildScript(jsUpdates: jsUpdates, findHelper: findHelper))

        guard let dict = raw as? [String: Any] else {
            throw CLIError.jxaError("Unexpected output from batch update")
        }

        let results = dict["results"] as? [Any] ?? []
        let errors = dict["errors"] as? [Any] ?? []

        var output: [String: Any] = [
            "success": errors.isEmpty,
            "message": "Batch update completed",
            "updated": results,
            "updatedCount": results.count,
            "errors": errors,
            "errorCount": errors.count,
        ]
        if let lookup = dict["_lookup"] { output["_lookup"] = lookup }
        outputJSON(output)
    }
}

struct BatchDeleteMessages: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "batch-delete",
        abstract: "Delete multiple messages in a single JXA call (moves to Trash)"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "JSON array of RFC 2822 message IDs to delete")
    var json: String

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "Message-lookup engine: auto (SQLite rowid fast path with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    /// Layer 2 per entry: a drifted id is pushed to `errors` and skipped so the rest of the
    /// batch still runs, rather than abandoning the whole call.
    static func buildScript(jsIds: String, findHelper: String) -> String {
        """
        const Mail = Application("Mail");
        const ids = [\(jsIds)];
        \(findHelper)

        const results = [];
        const errors = [];

        for (const targetId of ids) {
            try {
                const _r = findMsg(targetId);
                const msg = _r.msg;
                if (!msg) {
                    errors.push(attachLookup({id: targetId, error: 'Message not found'}, _r.lookup));
                    continue;
                }
                var preOpId = normalizeMessageId(msg.messageId());
                if (preOpId !== normalizeMessageId(targetId)) {
                    errors.push(attachLookup({id: targetId, error: 'messageId drift detected before delete (expected ' + targetId + ', got ' + preOpId + ')'}, _r.lookup));
                    continue;
                }
                const subject = msg.subject();
                const mboxName = msg.mailbox().name();
                Mail.delete(msg);
                results.push(attachLookup({id: targetId, subject: subject, fromMailbox: mboxName}, _r.lookup));
            } catch(e) {
                errors.push({id: targetId, error: e.message || String(e)});
            }
        }

        var output = {results: results, errors: errors};
        output._lookup = getLookupSummary();
        JSON.stringify(output);
        """
    }

    func run() async throws {
        try ensureMailRunning()
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        guard let data = json.data(using: .utf8),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            throw CLIError.invalidInput("Invalid JSON format. Expected an array of message ID strings.")
        }

        if ids.isEmpty {
            throw CLIError.invalidInput("IDs array cannot be empty")
        }

        let jsIds = ids.map { "'\(escapeForJXA($0))'" }.joined(separator: ", ")
        let findHelper = try unifiedWriteFinderJXA(
            for: ids, mailbox: mailbox, account: account, engine: engine)

        let raw = try runJXA(Self.buildScript(jsIds: jsIds, findHelper: findHelper))

        guard let dict = raw as? [String: Any] else {
            throw CLIError.jxaError("Unexpected output from batch delete")
        }

        let results = dict["results"] as? [Any] ?? []
        let errors = dict["errors"] as? [Any] ?? []

        var output: [String: Any] = [
            "success": errors.isEmpty,
            "message": "Batch delete completed",
            "deleted": results,
            "deletedCount": results.count,
            "errors": errors,
            "errorCount": errors.count,
        ]
        if let lookup = dict["_lookup"] { output["_lookup"] = lookup }
        outputJSON(output)
    }
}

// MARK: - Send / Reply / Auth Check

struct SendMessage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send",
        abstract: "Send an email through Mail.app"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Recipient email address (repeatable)")
    var to: [String]

    @Option(name: .long, help: "Email subject")
    var subject: String

    @Option(name: .long, help: "Plain text body")
    var body: String

    @Option(name: .long, help: "CC email address (repeatable)")
    var cc: [String] = []

    @Option(name: .long, help: "BCC email address (repeatable)")
    var bcc: [String] = []

    @Option(name: .long, help: "Sender email address (selects account)")
    var from: String?

    @Option(name: .long, help: "File path to attach (repeatable)")
    var attachment: [String] = []

    func run() async throws {
        try ensureMailRunning(launch: true)
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        guard !to.isEmpty else {
            throw CLIError.invalidInput("At least one --to recipient is required")
        }

        // Validate attachment files exist before building the script
        var attachmentLines = ""
        for filePath in attachment {
            let expandedPath = (filePath as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expandedPath) else {
                throw CLIError.invalidInput("Attachment file not found: \(expandedPath)")
            }
            attachmentLines += "\n        make new attachment with properties {file name:\"\(escapeForAppleScript(expandedPath))\"} at after the last paragraph"
        }

        // Write body to temp file to avoid AppleScript escaping issues
        let bodyFile = FileManager.default.temporaryDirectory.appendingPathComponent("mail-send-\(UUID().uuidString).txt")
        try body.write(to: bodyFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        // Build recipient lines
        var recipientLines = ""
        for addr in to {
            recipientLines += "\n        make new to recipient at end of to recipients with properties {address:\"\(escapeForAppleScript(addr))\"}"
        }
        for addr in cc {
            recipientLines += "\n        make new cc recipient at end of cc recipients with properties {address:\"\(escapeForAppleScript(addr))\"}"
        }
        for addr in bcc {
            recipientLines += "\n        make new bcc recipient at end of bcc recipients with properties {address:\"\(escapeForAppleScript(addr))\"}"
        }

        let escapedSubject = escapeForAppleScript(subject)
        let senderProp = from.map { ", sender:\"\(escapeForAppleScript($0))\"" } ?? ""

        let attachmentBlock = attachmentLines.isEmpty ? "" : """

            tell newMessage\(attachmentLines)
            end tell
        """

        let script = """
        set bodyText to read POSIX file "\(bodyFile.path)" as «class utf8»
        tell application "Mail"
            set newMessage to make new outgoing message with properties {subject:"\(escapedSubject)", visible:false\(senderProp)}
            tell newMessage\(recipientLines)
            end tell
            set content of newMessage to bodyText\(attachmentBlock)
            send newMessage
        end tell
        """

        _ = try runAppleScript(script)

        var result: [String: Any] = [
            "success": true,
            "message": "Email sent successfully",
            "to": to,
            "subject": subject
        ]
        if !attachment.isEmpty {
            result["attachments"] = attachment.map { ($0 as NSString).expandingTildeInPath }
        }
        outputJSON(result)
    }
}

struct ReplyMessage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reply",
        abstract: "Reply to a message in Mail.app"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID of the message to reply to")
    var id: String

    @Option(name: .long, help: "Reply body text")
    var body: String

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "File path to attach (repeatable)")
    var attachment: [String] = []

    func run() async throws {
        try ensureMailRunning(launch: true)
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        // Validate attachment files exist before building the script
        var attachmentLines = ""
        for filePath in attachment {
            let expandedPath = (filePath as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expandedPath) else {
                throw CLIError.invalidInput("Attachment file not found: \(expandedPath)")
            }
            attachmentLines += "\n        make new attachment with properties {file name:\"\(escapeForAppleScript(expandedPath))\"} at after the last paragraph"
        }

        // Step 1: Use JXA to find the message by RFC 2822 messageId and get its numeric Apple Mail ID
        let findHelper = findMessageJXA(targetId: id, mailbox: mailbox, account: account)
        let lookupScript = """
        \(findHelper)

        const msg = findMessage();
        if (!msg) {
            JSON.stringify({error: "Message not found: \(escapeForJXA(id))"});
        } else {
            JSON.stringify({
                appleMailId: msg.id(),
                account: msg.mailbox().account().name(),
                mailbox: msg.mailbox().name(),
                subject: msg.subject()
            });
        }
        """

        let lookupResult = try runJXA(lookupScript)

        guard let dict = lookupResult as? [String: Any] else {
            throw CLIError.jxaError("Unexpected result from message lookup")
        }

        if let error = dict["error"] as? String {
            throw CLIError.notFound(error)
        }

        guard let appleMailId = dict["appleMailId"] as? Int,
              let accountName = dict["account"] as? String,
              let mailboxName = dict["mailbox"] as? String else {
            throw CLIError.jxaError("Could not extract message details for reply")
        }
        _ = mailboxName  // retained for diagnostics; no longer used to address the message

        // Step 2: Write body to temp file
        let bodyFile = FileManager.default.temporaryDirectory.appendingPathComponent("mail-reply-\(UUID().uuidString).txt")
        try body.write(to: bodyFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        // Step 3: Use AppleScript to reply using the numeric ID. The reply script
        // locates the message via a recursive mailbox-tree search rather than a
        // brittle `mailbox "<name>" of account` by-name specifier (which fails on
        // nested Gmail mailboxes with -1728). See buildReplyAppleScript / issue #67.
        let replyScript = buildReplyAppleScript(
            bodyPath: bodyFile.path,
            accountName: accountName,
            appleMailId: appleMailId,
            attachmentLines: attachmentLines
        )

        _ = try runAppleScript(replyScript)

        var result: [String: Any] = [
            "success": true,
            "message": "Reply sent successfully",
            "inReplyTo": id,
            "originalSubject": dict["subject"] ?? ""
        ]
        if !attachment.isEmpty {
            result["attachments"] = attachment.map { ($0 as NSString).expandingTildeInPath }
        }
        outputJSON(result)
    }
}

// MARK: - Save Attachment

struct SaveAttachment: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "save-attachment",
        abstract: "Save one or all attachments from a message to a local directory"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID")
    var id: String

    @Option(name: .long, help: "Zero-based attachment index (saves all if omitted)")
    var index: Int?

    @Option(name: .long, help: "Directory to save into (default: system temp)")
    var destDir: String?

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    func run() async throws {
        try ensureMailRunning()
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        // Phase 1: Get attachment metadata via JXA
        let findHelper = findMessageJXA(targetId: id, mailbox: mailbox, account: account)

        let metadataScript = """
        \(inferMimeJXA())

        \(findHelper)

        const msg = findMessage();
        if (!msg) {
            JSON.stringify({error: "Message not found: \(escapeForJXA(id))"});
        } else {
            var attachments = [];
            try {
                var attCount = msg.mailAttachments.length;
                for (var i = 0; i < attCount; i++) {
                    try {
                        var att = msg.mailAttachments[i];
                        attachments.push({
                            index: i,
                            name: att.name(),
                            fileSize: att.fileSize(),
                            downloaded: att.downloaded(),
                            mimeType: inferMime(att)
                        });
                    } catch(e) {}
                }
            } catch(e) {}
            JSON.stringify({attachments: attachments});
        }
        """

        let metadataRaw = try runJXA(metadataScript)

        guard let metadataDict = metadataRaw as? [String: Any] else {
            throw CLIError.jxaError("Unexpected output from attachment metadata lookup")
        }

        if let error = metadataDict["error"] as? String {
            throw CLIError.notFound(error)
        }

        let attachments = metadataDict["attachments"] as? [[String: Any]] ?? []

        guard !attachments.isEmpty else {
            throw CLIError.invalidInput("Message has no attachments")
        }

        // Determine which attachments to save
        let targetAttachments: [[String: Any]]
        if let idx = index {
            guard idx >= 0 && idx < attachments.count else {
                throw CLIError.invalidInput("Attachment index \(idx) out of range (message has \(attachments.count) attachment\(attachments.count == 1 ? "" : "s"))")
            }
            targetAttachments = [attachments[idx]]
        } else {
            targetAttachments = attachments
        }

        // Check all target attachments are downloaded
        for att in targetAttachments {
            let downloaded = att["downloaded"] as? Bool ?? false
            if !downloaded {
                let name = att["name"] as? String ?? "unknown"
                throw CLIError.invalidInput("Attachment \"\(name)\" has not been downloaded from the server yet")
            }
        }

        // Phase 2: Create destination directory and compute safe filenames
        let destDirURL: URL
        if let destDirPath = destDir {
            destDirURL = URL(fileURLWithPath: NSString(string: destDirPath).expandingTildeInPath)
        } else {
            destDirURL = FileManager.default.temporaryDirectory.appendingPathComponent("apple-pim-attachments")
        }

        // Security: restrict writes to home directory or system temp, and reject
        // sensitive subpaths — validated *before* creating the directory so a
        // rejected target never leaves a stray directory behind.
        try validateDestDir(destDirURL)

        try FileManager.default.createDirectory(at: destDirURL, withIntermediateDirectories: true)

        // Build save targets with deduplicated filenames.
        // allocatedPaths tracks planned writes so batch saves with duplicate
        // names get unique suffixes without malformed double-numbering.
        var saveTargets = [(index: Int, destPath: String, name: String, fileSize: Int, mimeType: String)]()
        var allocatedPaths = Set<String>()

        for att in targetAttachments {
            let attIndex = att["index"] as? Int ?? 0
            let rawName = att["name"] as? String ?? ""
            let fileSize = att["fileSize"] as? Int ?? 0
            let mimeType = att["mimeType"] as? String ?? "application/octet-stream"

            let safeName = sanitizeFilename(rawName, fallback: "attachment_\(attIndex)")
            let destPath = deduplicatePath(destDirURL.appendingPathComponent(safeName).path, avoiding: allocatedPaths)
            allocatedPaths.insert(destPath)
            saveTargets.append((index: attIndex, destPath: destPath, name: safeName, fileSize: fileSize, mimeType: mimeType))
        }

        // Phase 3: Save attachments via JXA
        let findHelper2 = findMessageJXA(targetId: id, mailbox: mailbox, account: account)

        var saveStatements = ""
        for (i, target) in saveTargets.enumerated() {
            let escapedPath = escapeForJXA(target.destPath)
            saveStatements += """
            try {
                var att\(i) = msg.mailAttachments[\(target.index)];
                Mail.save(att\(i), {in: Path('\(escapedPath)')});
                saved.push({index: \(target.index), path: '\(escapedPath)', success: true});
            } catch(e) {
                errors.push({index: \(target.index), error: e.message || String(e)});
            }

            """
        }

        let saveScript = """
        \(findHelper2)

        const Mail = Application("Mail");
        const msg = findMessage();
        if (!msg) {
            JSON.stringify({error: "Message not found on second lookup"});
        } else {
            var saved = [];
            var errors = [];
            \(saveStatements)
            JSON.stringify({saved: saved, errors: errors});
        }
        """

        let saveRaw = try runJXA(saveScript)

        guard let saveDict = saveRaw as? [String: Any] else {
            throw CLIError.jxaError("Unexpected output from attachment save")
        }

        if let error = saveDict["error"] as? String {
            throw CLIError.jxaError(error)
        }

        let savedResults = saveDict["saved"] as? [[String: Any]] ?? []
        let saveErrors = saveDict["errors"] as? [[String: Any]] ?? []

        // Build final response with full metadata and post-save size verification
        var savedOutput = [[String: Any]]()
        for result in savedResults {
            guard let resultIndex = result["index"] as? Int,
                  let path = result["path"] as? String else { continue }
            if let target = saveTargets.first(where: { $0.index == resultIndex }) {
                var entry: [String: Any] = [
                    "index": resultIndex,
                    "name": target.name,
                    "path": path,
                    "fileSize": target.fileSize,
                    "mimeType": target.mimeType
                ]
                // Verify saved file size matches expected (catches deferred/stub downloads)
                let actualSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
                if actualSize == 0 && target.fileSize > 0 {
                    entry["warning"] = "Saved file is empty (attachment may not have been fully downloaded)"
                }
                savedOutput.append(entry)
            }
        }

        if !saveErrors.isEmpty {
            outputJSON([
                "success": false,
                "saved": savedOutput,
                "errors": saveErrors
            ])
        } else {
            outputJSON([
                "success": true,
                "saved": savedOutput
            ])
        }
    }

    private func sanitizeFilename(_ name: String, fallback: String) -> String {
        var sanitized = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespaces)

        while sanitized.hasPrefix(".") {
            sanitized = String(sanitized.dropFirst())
        }

        if sanitized.isEmpty {
            return fallback
        }

        return sanitized
    }

    /// Find a unique path by appending _1, _2, etc. before the extension.
    /// Checks both disk and the `avoiding` set so batch saves with duplicate
    /// names get clean suffixes (report_1.pdf, report_2.pdf) not garbled ones.
    private func deduplicatePath(_ path: String, avoiding: Set<String> = []) -> String {
        func isTaken(_ p: String) -> Bool {
            avoiding.contains(p) || FileManager.default.fileExists(atPath: p)
        }

        guard isTaken(path) else { return path }

        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent().path
        let ext = url.pathExtension
        let stem: String
        if ext.isEmpty {
            stem = url.lastPathComponent
        } else {
            stem = String(url.lastPathComponent.dropLast(ext.count + 1))
        }

        for i in 1...99 {
            let candidate: String
            if ext.isEmpty {
                candidate = "\(directory)/\(stem)_\(i)"
            } else {
                candidate = "\(directory)/\(stem)_\(i).\(ext)"
            }
            if !isTaken(candidate) {
                return candidate
            }
        }

        let ts = Int(Date().timeIntervalSince1970)
        if ext.isEmpty {
            return "\(directory)/\(stem)_\(ts)"
        } else {
            return "\(directory)/\(stem)_\(ts).\(ext)"
        }
    }
}

// MARK: - Auth Check

/// Trusted sender entry from trusted-senders.json
struct TrustedSender: Decodable {
    let name: String
    let emails: [String]
    let expectedDkimDomains: [String]?
    /// SPF breaks on relaying while DKIM survives it, so a sender whose mail is relayed can
    /// waive SPF. There is deliberately no matching `requireDkim`: DKIM against
    /// `expectedDkimDomains` is the only evidence that binds a mailbox to a signer, so
    /// waiving it would leave nothing per-sender behind a `verified` verdict. Existing
    /// configs carrying `requireDkim` still decode; the key is ignored.
    let requireSpf: Bool?
}

struct TrustedSendersFile: Decodable {
    let version: Int?
    let trustedSenders: [TrustedSender]
    /// authserv-id values our own trust boundary stamps, keyed by Mail.app account name.
    /// `"*"` applies to every account. Mail.app aggregates accounts whose boundaries differ
    /// (iCloud, Gmail-over-IMAP, Exchange), so this cannot be a single global list.
    /// Empty or absent means no Authentication-Results header can be trusted: a sender can
    /// write that header themselves, so an unpinned authserv-id is a spoofing oracle.
    let trustedAuthservIds: [String: [String]]?
}

/// Parsed DKIM result from Authentication-Results header
private struct DKIMResult {
    let result: String  // "pass", "fail", "none", etc.
    let signingDomain: String
    let selector: String?
}

/// Parsed SPF result
private struct SPFResult {
    let result: String
    let mailFrom: String?
}

/// Parsed Authentication-Results header
private struct AuthResult {
    let authservId: String
    let dkim: [DKIMResult]
    let spf: SPFResult?
}

/// What loading the trusted-senders policy file produced.
enum TrustedSendersPolicy {
    case loaded(TrustedSendersFile)
    /// No file at all: nobody is enrolled, and evaluation continues on that basis.
    case absent(String)
    /// Present but unusable: a misconfiguration that must fail loudly.
    case unreadable(String)
}

/// Load the trusted-senders policy, separating "no policy" from "broken policy".
///
/// An absent file is the all-senders-unenrolled case, which authentication is designed to
/// answer anyway: enrollment says whether a mailbox may speak for a known person, the
/// transport headers say whether the domain proved itself, and the second needs no
/// enrollment data. Treating absence as fatal turned the out-of-the-box path of a new
/// install into a silent no-op that reported `unknown` — indistinguishable from having
/// looked and been unsure.
///
/// A file that exists but will not load is the opposite: the operator wrote a policy and it
/// is not being applied. Continuing there would evaluate against an empty policy and report
/// the result as though none had been configured, so it fails loudly instead.
func loadTrustedSendersPolicy(
    at path: String,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
) -> TrustedSendersPolicy {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return .loaded(try JSONDecoder().decode(TrustedSendersFile.self, from: data))
    } catch {
        guard !fileExists(path) else {
            let detail = error.localizedDescription
                .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            return .unreadable(
                "Cannot read trusted-senders.json at \(path): \(detail). "
                + "Fix or remove the file; refusing to evaluate against a policy "
                + "that failed to load.")
        }
        return .absent(
            "No trusted-senders.json at \(path); no sender is enrolled, so none can reach "
            + "'verified'. Authentication is still evaluated where the message carries "
            + "results from a trusted authserv-id.")
    }
}

/// Payload for a path that never computed the DKIM/SPF checks. `evaluated` is the field
/// callers need: an empty `checks` with `verdict: "unknown"` cannot otherwise distinguish
/// "the headers were read and were genuinely inconclusive" from "nothing ran", and anything
/// treating the second as the first silently gets no check at all.
func unevaluatedAuthPayload(
    verdict: String, sender: String, matchedContact: String, warnings: [String]
) -> [String: Any] {
    [
        "verdict": verdict,
        "sender": sender,
        "matchedContact": matchedContact,
        "checks": [String: Any](),
        "evaluated": false,
        "warnings": warnings,
    ]
}

struct AuthCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth-check",
        abstract: "Verify email sender authentication (DKIM + SPF)"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "RFC 2822 message ID")
    var id: String

    @Option(name: .long, help: "Path to trusted-senders.json (default: ~/.config/apple-pim/trusted-senders.json)")
    var trustedSenders: String?

    @Option(name: .long, help: "Mailbox name hint (speeds up lookup)")
    var mailbox: String?

    @Option(name: .long, help: "Account name hint (speeds up lookup)")
    var account: String?

    @Option(name: .long, help: "Read engine: auto (SQLite with JXA fallback), sqlite, or jxa")
    var engine: EngineChoice = .auto

    func run() async throws {
        let config = pimOptions.loadConfig()
        try checkMailEnabled(config: config)

        // Load trusted senders. An *absent* file is the all-senders-unenrolled case, which
        // `evaluate` already handles deliberately: enrollment answers "may this mailbox
        // speak for a known person", authentication answers "did the transport prove the
        // domain", and the second is answerable from headers alone. Bailing out here
        // instead turned the default path of a fresh install into a silent no-op.
        //
        // A file that exists but will not load is the opposite case: a real
        // misconfiguration, where continuing would ignore the policy the operator wrote
        // and report the result as if no policy existed. That fails loudly.
        let trustedPath = trustedSenders ?? NSString("~/.config/apple-pim/trusted-senders.json").expandingTildeInPath
        let trustedFile: TrustedSendersFile
        var loadWarnings: [String] = []
        switch loadTrustedSendersPolicy(at: trustedPath) {
        case .loaded(let file):
            trustedFile = file
        case .absent(let warning):
            trustedFile = TrustedSendersFile(
                version: nil, trustedSenders: [], trustedAuthservIds: nil)
            loadWarnings.append(warning)
        case .unreadable(let message):
            throw CLIError.invalidInput(message)
        }

        // Prefer the SQLite/emlx path: it reads headers off disk, so a channel that
        // authenticates every inbound message does not depend on Mail.app staying up.
        var msgDict: [String: Any]? = nil
        if engine != .jxa {
            do {
                let sqliteResult = try SQLiteEngine().get(
                    id: id, includeSource: false, mailboxHint: mailbox, accountHint: account)
                if let message = sqliteResult["message"] as? [String: Any] {
                    msgDict = message
                } else {
                    msgDict = sqliteResult
                }
            } catch {
                try rethrowFatalFastPathError(engine, error)
            }
        }

        if msgDict == nil {
            msgDict = try await fetchMessageViaJXA()
        }

        guard let msgDict else {
            throw CLIError.jxaError("Unexpected result from message lookup")
        }

        outputJSON(evaluateAuthPayload(
            msgDict: msgDict, trustedFile: trustedFile, loadWarnings: loadWarnings))
    }

    /// JXA fallback for header access when the SQLite/emlx path cannot serve the message.
    private func fetchMessageViaJXA() async throws -> [String: Any] {
        try ensureMailRunning()
        let findHelper = findMessageJXA(targetId: id, mailbox: mailbox, account: account)
        let script = """
        \(findHelper)

        const msg = findMessage();
        if (!msg) {
            JSON.stringify({error: "Message not found: \(escapeForJXA(id))"});
        } else {
            const result = {
                sender: msg.sender(),
                subject: msg.subject()
            };
            try {
                result.allHeaders = msg.allHeaders();
            } catch(e) {}
            // Account decides which authserv-id is authoritative for this message.
            try {
                result.account = msg.mailbox().account().name();
            } catch(e) {}
            JSON.stringify(result);
        }
        """

        let raw = try runJXA(script)

        guard let msgDict = raw as? [String: Any] else {
            throw CLIError.jxaError("Unexpected result from message lookup")
        }

        if let error = msgDict["error"] as? String {
            throw CLIError.notFound(error)
        }
        return msgDict
    }

    /// Evaluate message headers without accessing the mail store or writing output.
    func evaluateAuthPayload(
        msgDict: [String: Any], trustedFile: TrustedSendersFile, loadWarnings: [String] = []
    ) -> [String: Any] {
        // Extract sender email. Prefer the structured address when the engine supplied one:
        // the SQLite path reads it straight out of the Envelope Index, so no attacker-chosen
        // display name has been folded into it. Re-parsing the flattened string is the
        // fallback, not the default.
        let structuredSender = (msgDict["senderAddress"] as? String)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let senderEmail = structuredSender.isEmpty
            ? extractEmailAddress(from: msgDict["sender"] as? String ?? "")
            : structuredSender.lowercased()

        guard !senderEmail.isEmpty else {
            return unevaluatedAuthPayload(
                verdict: "unknown", sender: "", matchedContact: "",
                warnings: loadWarnings + ["Could not extract sender email from message"])
        }

        // Look up trusted sender
        let senderConfig = trustedFile.trustedSenders.first { sender in
            sender.emails.contains { $0.lowercased() == senderEmail }
        }

        // Deliberately NOT short-circuiting on an unenrolled sender. Enrollment answers
        // "may this mailbox speak for a known person", authentication answers "did the
        // transport prove the domain". They are different questions, and returning early
        // here made the second unanswerable for strangers, which in turn made any graduated
        // policy (read an authenticated stranger, do not reply to them) impossible to build.
        // Unenrolled senders still get their headers evaluated; they just cannot reach
        // `verified`, because no expectedDkimDomains binds the address to a signer.

        // Get allHeaders
        let headerText = normalizeHeaders(msgDict["allHeaders"])

        guard !headerText.isEmpty else {
            return unevaluatedAuthPayload(
                verdict: "unknown", sender: senderEmail,
                matchedContact: senderConfig?.name ?? "",
                warnings: loadWarnings
                    + ["allHeaders field is empty — JXA may not have returned headers"])
        }

        // Parse Authentication-Results
        let allAuthResults = parseAuthenticationResults(headerText)

        guard !allAuthResults.isEmpty else {
            return unevaluatedAuthPayload(
                verdict: "unknown", sender: senderEmail,
                matchedContact: senderConfig?.name ?? "",
                warnings: loadWarnings + ["No Authentication-Results headers found"])
        }

        // Keep only results stamped by our own boundary. Authentication-Results lives inside
        // the message, so a sender can forge one; RFC 8601 only makes the boundary strip
        // instances carrying its *own* authserv-id, so a forged id survives untouched.
        let accountName = msgDict["account"] as? String
        let trustedIds = trustedAuthservIds(file: trustedFile, account: accountName)
        let observedIds = allAuthResults.map { normalizeAuthservId($0.authservId) }.filter { !$0.isEmpty }

        guard !trustedIds.isEmpty else {
            return unevaluatedAuthPayload(
                verdict: "unknown", sender: senderEmail,
                matchedContact: senderConfig?.name ?? "",
                warnings: loadWarnings + [
                    // The engines identify accounts differently: JXA yields the display name,
                    // SQLite yields the account UUID. Echo the exact key so config is a copy step.
                    "No trustedAuthservIds configured\(accountName.map { " for account key '\($0)'" } ?? "") — "
                        + "refusing to trust Authentication-Results headers, which senders can forge. "
                        + "Observed authserv-ids on this message: \(Set(observedIds).sorted().joined(separator: ", ")). "
                        + "Add the ones your own boundary stamps to trustedAuthservIds in trusted-senders.json.",
                ])
        }

        let authResults = allAuthResults.filter { authservIdMatches($0.authservId, trusted: trustedIds) }

        guard !authResults.isEmpty else {
            return unevaluatedAuthPayload(
                verdict: "suspicious", sender: senderEmail,
                matchedContact: senderConfig?.name ?? "",
                warnings: loadWarnings + [
                    "No Authentication-Results header from a trusted authserv-id "
                        + "(trusted: \(trustedIds.joined(separator: ", ")); "
                        + "observed: \(Set(observedIds).sorted().joined(separator: ", ")))",
                ])
        }

        // Evaluate
        // An unenrolled sender has no configured expectations, so no signature can match
        // and the address claim cannot be made. Its headers are still evaluated so the
        // domain-level result is available to callers.
        let enrolled = senderConfig != nil
        let expectedDkim = senderConfig?.expectedDkimDomains ?? []
        let requireSpf = senderConfig?.requireSpf ?? true
        var warnings = loadWarnings

        // Aggregate DKIM results from all AR headers
        let allDkim = authResults.flatMap { $0.dkim }
        // Aggregate SPF — pick first non-nil
        let aggregatedSpf = authResults.compactMap { $0.spf }.first

        let dkimPasses = allDkim.filter { $0.result == "pass" }
        let reportedDkimPass = dkimPasses.first { !$0.signingDomain.isEmpty } ?? dkimPasses.first
        // header.i is the signing agent identity (AUID), not the signing domain (SDID).
        // RFC 6376 §§3.5, 6.1.1 allow the AUID domain to be a subdomain of the SDID.
        let signerNotReported = reportedDkimPass?.signingDomain.isEmpty == true
        let matchingDkim = dkimPasses.first { checkDkimDomain($0.signingDomain, expected: expectedDkim) }
        let allSigningDomains = allDkim.map { $0.signingDomain }

        // Build DKIM check report
        var dkimCheck: [String: Any]
        if let best = matchingDkim {
            dkimCheck = ["result": "pass", "signingDomain": best.signingDomain, "expected": expectedDkim, "match": true, "allSigningDomains": allSigningDomains]
        } else if let firstPass = reportedDkimPass {
            dkimCheck = ["result": "pass", "signingDomain": firstPass.signingDomain, "expected": expectedDkim, "match": false, "allSigningDomains": allSigningDomains]
            if signerNotReported {
                warnings.append(
                    "DKIM passed, but Authentication-Results did not report the signing domain (header.d). "
                        + "A reported header.i is not a substitute; the signer could not be verified."
                )
            } else if enrolled {
                warnings.append("DKIM passed but no signing domain in \(allSigningDomains) matches expected \(expectedDkim)")
            }
        } else if let first = allDkim.first {
            dkimCheck = ["result": first.result, "signingDomain": first.signingDomain, "expected": expectedDkim, "match": false, "allSigningDomains": allSigningDomains]
        } else {
            dkimCheck = ["result": "none", "signingDomain": "", "expected": expectedDkim, "match": false, "allSigningDomains": [String]()]
        }

        // Build SPF check report. An SPF pass authenticates the envelope sender, not the
        // From header, so it only says something about this message's claimed identity when
        // smtp.mailfrom aligns with the From domain. Unaligned passes are reported but do
        // not count as a pass.
        let senderDomain = senderEmail.split(separator: "@").last.map(String.init)?.lowercased() ?? ""
        var spfCheck: [String: Any] = ["result": "none", "match": false, "aligned": false]
        if let spf = aggregatedSpf {
            let mailFromDomain = spf.mailFrom?.split(separator: "@").last.map(String.init)?.lowercased() ?? ""
            let aligned = domainAligns(mailFromDomain, senderDomain)
            spfCheck["result"] = spf.result
            spfCheck["mailFrom"] = spf.mailFrom ?? ""
            spfCheck["aligned"] = aligned
            spfCheck["match"] = spf.result == "pass" && aligned
            if spf.result == "pass" && !aligned {
                warnings.append(
                    "SPF passed for '\(mailFromDomain.isEmpty ? "unknown" : mailFromDomain)' "
                        + "but that does not align with From domain '\(senderDomain)', so it does not "
                        + "authenticate this sender."
                        + (enrolled
                            ? " Relayed mail usually authenticates via DKIM instead; set requireSpf=false for this sender if DKIM carries it."
                            : "")
                )
            }
        }

        // Determine verdict. `spfPass` requires alignment, not just a pass result.
        let dkimPass = (dkimCheck["result"] as? String) == "pass"
        let dkimDomainOk = (dkimCheck["match"] as? Bool) ?? false
        let spfPass = (spfCheck["match"] as? Bool) ?? false

        // Enrolling a sender without naming their signers is a config error, not a policy:
        // no signature can match, so the address silently never reaches `verified`. Say so,
        // and quote the domains that did sign, so fixing it is a copy step.
        if enrolled && expectedDkim.isEmpty {
            warnings.append(
                "Sender \(senderEmail) is enrolled but has no expectedDkimDomains, so it can "
                    + "never reach 'verified'. Observed signing domains on this message: "
                    + "\(allSigningDomains.filter { !$0.isEmpty }.sorted().joined(separator: ", "))"
            )
        }

        // Every path to `verified` runs through a DKIM signature matching this sender's
        // expectedDkimDomains. An aligned SPF pass authenticates the envelope *domain* and
        // names no mailbox, so SPF alone can never carry an address claim: on a shared
        // domain every user of it passes aligned SPF, which would make each of them
        // `verified` as any other. Only the operator naming a signer for a specific address
        // makes the leap from domain to mailbox.
        var verdict: String
        if dkimPass && dkimDomainOk && spfPass {
            verdict = "verified"
        } else if dkimPass && dkimDomainOk && !requireSpf {
            verdict = "verified"
            if !spfPass { warnings.append("SPF result is '\(spfCheck["result"] ?? "none")' but not required for this sender") }
        } else {
            verdict = "suspicious"
            // These only mean something when the operator configured an expectation to violate.
            if enrolled && !dkimPass {
                warnings.append("DKIM required but result is '\(dkimCheck["result"] ?? "none")'")
            }
            if enrolled && dkimPass && !dkimDomainOk && !signerNotReported {
                warnings.append("DKIM passed but signing domain mismatch — possible spoofing")
            }
            if enrolled && requireSpf && !spfPass {
                warnings.append("SPF required but result is '\(spfCheck["result"] ?? "none")'")
            }
        }

        // Enrollment is the last word on the verdict, but not on the checks. An unenrolled
        // sender can never be `verified`, because nothing binds that address to a signer,
        // yet the DKIM/SPF results above still describe what the transport proved about the
        // domain. Callers use that to treat an authenticated stranger differently from an
        // unauthenticated one.
        if !enrolled {
            verdict = "untrusted"
            warnings.append("Sender \(senderEmail) not in trusted-senders.json")
        }

        return [
            "verdict": verdict,
            "sender": senderEmail,
            "matchedContact": senderConfig?.name ?? "",
            "checks": [
                "dkim": dkimCheck,
                "spf": spfCheck
            ],
            "evaluated": true,
            "warnings": warnings
        ]
    }

    // MARK: - Private Helpers

    /// Extract email address from a "Name <email>" or bare email string.
    private func extractEmailAddress(from raw: String) -> String {
        parseAddress(raw).address.lowercased()
    }

    /// Normalize allHeaders from JXA (could be dict or string) into a single string.
    private func normalizeHeaders(_ raw: Any?) -> String {
        if let str = raw as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return str
        }
        if let dict = raw as? [String: Any] {
            var lines = [String]()
            for (key, value) in dict {
                if let arr = value as? [String] {
                    for v in arr {
                        lines.append("\(key): \(v)")
                    }
                } else {
                    lines.append("\(key): \(value)")
                }
            }
            return lines.joined(separator: "\n")
        }
        return ""
    }

    /// Parse Authentication-Results headers from header text.
    private func parseAuthenticationResults(_ headerText: String) -> [AuthResult] {
        var results = [AuthResult]()

        // Unfold continuation lines
        let unfolded = headerText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n[ \t]+", with: " ", options: .regularExpression)

        for line in unfolded.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("authentication-results:") else { continue }

            let value = String(trimmed.dropFirst("authentication-results:".count)).trimmingCharacters(in: .whitespaces)
            let parts = value.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }

            let authservId = parts.first ?? ""
            var dkimResults = [DKIMResult]()
            var spfResult: SPFResult? = nil

            for part in parts.dropFirst() {
                let trimPart = part.trimmingCharacters(in: .whitespaces)
                guard !trimPart.isEmpty else { continue }

                // Parse dkim=
                if let dkimMatch = trimPart.range(of: #"dkim\s*=\s*(\w+)"#, options: [.regularExpression, .caseInsensitive]) {
                    let resultStr = extractRegexGroup(trimPart, pattern: #"dkim\s*=\s*(\w+)"#)?.lowercased() ?? "none"
                    let domain = extractRegexGroup(trimPart, pattern: #"header\.d\s*=\s*([\w.\-]+)"#)?.lowercased() ?? ""
                    let selector = extractRegexGroup(trimPart, pattern: #"header\.s\s*=\s*([\w.\-]+)"#)
                    dkimResults.append(DKIMResult(result: resultStr, signingDomain: domain, selector: selector))
                    _ = dkimMatch // suppress unused warning
                }

                // Parse spf=
                if let spfMatch = trimPart.range(of: #"spf\s*=\s*(\w+)"#, options: [.regularExpression, .caseInsensitive]) {
                    let resultStr = extractRegexGroup(trimPart, pattern: #"spf\s*=\s*(\w+)"#)?.lowercased() ?? "none"
                    // Capture to the next delimiter rather than an allowlist of characters:
                    // local-parts legitimately contain `+`, `=`, and other atext, and this value
                    // now gates SPF alignment, so truncating it silently weakens a real verdict.
                    let mailFrom = extractRegexGroup(trimPart, pattern: #"smtp\.mailfrom\s*=\s*([^\s;()]+)"#)
                        .map(sanitizeMailFrom)
                    spfResult = SPFResult(result: resultStr, mailFrom: mailFrom)
                    _ = spfMatch
                }
            }

            results.append(AuthResult(authservId: authservId, dkim: dkimResults, spf: spfResult))
        }

        return results
    }

    /// Extract first capture group from a regex pattern.
    private func extractRegexGroup(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    /// authserv-id values trusted for this account: the `"*"` entry plus any account-specific
    /// entry. Empty result means fail closed.
    private func trustedAuthservIds(file: TrustedSendersFile, account: String?) -> [String] {
        guard let map = file.trustedAuthservIds else { return [] }
        var ids = map["*"] ?? []
        if let account, let scoped = map[account] {
            ids.append(contentsOf: scoped)
        }
        return Array(Set(ids.map { $0.lowercased() })).sorted()
    }

    /// Normalize a captured smtp.mailfrom value: strip angle brackets, quotes, and trailing
    /// punctuation. The null sender used by bounces (`<>`) normalizes to empty, which never aligns.
    private func sanitizeMailFrom(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"' ,"))
            .lowercased()
    }

    /// Strip the optional RFC 8601 version token, so "mx.example.com 1" matches "mx.example.com".
    private func normalizeAuthservId(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespaces)
            .split(separator: " ")
            .first
            .map(String.init)?
            .lowercased() ?? ""
    }

    private func authservIdMatches(_ raw: String, trusted: [String]) -> Bool {
        let id = normalizeAuthservId(raw)
        guard !id.isEmpty else { return false }
        return trusted.contains(id)
    }

    /// Relaxed-alignment approximation: exact match, or one domain is a subdomain of the other.
    /// Without a public-suffix list this cannot compute true organizational domains, so it is
    /// deliberately narrower than DMARC relaxed alignment rather than wider.
    private func domainAligns(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    /// Check if a signing domain matches any expected domain (exact or subdomain).
    private func checkDkimDomain(_ signing: String, expected: [String]) -> Bool {
        guard !signing.isEmpty else { return false }
        for domain in expected {
            let d = domain.lowercased()
            guard !d.isEmpty else { continue }
            if signing == d || signing.hasSuffix("." + d) {
                return true
            }
        }
        return false
    }
}

// MARK: - Config Command

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Manage PIM configuration",
        subcommands: [ConfigShow.self]
    )
}

struct ConfigShow: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Display the resolved configuration (base + profile)"
    )

    @OptionGroup var pimOptions: PIMOptions

    func run() throws {
        let config = pimOptions.loadConfig()
        let ctx = pimOptions.outputContext
        let activeProfile = pimOptions.profile ?? ProcessInfo.processInfo.environment["APPLE_PIM_PROFILE"]

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)

        pimOutput(
            [
                "success": true,
                "configPath": ConfigLoader.defaultConfigPath.path,
                "profilesDir": ConfigLoader.profilesDir.path,
                "activeProfile": activeProfile as Any,
                "config": (try? JSONSerialization.jsonObject(with: data)) ?? [:]
            ],
            text: ConfigFormatter.formatConfigShow(
                config: config,
                configPath: ConfigLoader.defaultConfigPath.path,
                profilesDir: ConfigLoader.profilesDir.path,
                activeProfile: activeProfile
            ),
            context: ctx
        )
    }
}
