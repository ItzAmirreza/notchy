import Foundation

/// Receives Claude Code hook events (Stop / SubagentStop) via small JSON files
/// written by an installed hook script, and tracks which claude processes still
/// have background tasks (subagents, workflows) running. SessionStore uses this
/// to avoid showing "task completed" while agents are still working.
nonisolated final class ClaudeHookMonitor: @unchecked Sendable {
    static let shared = ClaudeHookMonitor()

    private struct Activity {
        var busy: Bool
        var updatedAt: Date
    }

    /// Busy state per claude process id, guarded by `lock`
    private var activityByPid: [Int32: Activity] = [:]
    private let lock = NSLock()

    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private let queue = DispatchQueue(label: "com.notchy.hook-monitor")

    /// Busy state from an event older than this is ignored (safety valve for
    /// stale state if a final Stop event never arrives)
    private static let busyExpiry: TimeInterval = 2 * 60 * 60
    /// Events already sitting on disk at launch are ignored if older than this
    private static let staleEventAge: TimeInterval = 120

    private var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchy", isDirectory: true)
    }
    private var eventsDir: URL { supportDir.appendingPathComponent("hook-events", isDirectory: true) }
    private var scriptURL: URL { supportDir.appendingPathComponent("notchy-claude-hook.sh") }
    private var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
    }

    // MARK: - Public API

    func start() {
        queue.async { [self] in
            installHookScript()
            mergeHooksIntoClaudeSettings()
            drainEvents()
            watchEventsDirectory()
        }
    }

    /// True if this claude process reported background tasks still running
    func isBusy(pid: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let activity = activityByPid[pid] else { return false }
        guard Date().timeIntervalSince(activity.updatedAt) < Self.busyExpiry else { return false }
        return activity.busy
    }

    /// Forget state for a claude process that is gone
    func clear(pid: Int32) {
        lock.lock()
        activityByPid.removeValue(forKey: pid)
        lock.unlock()
    }

    // MARK: - Hook installation

    private func installHookScript() {
        let script = """
        #!/bin/sh
        # Installed by Notchy. Forwards Claude Code hook events to the Notchy app.
        PAYLOAD=$(cat)
        pid=$$
        claude_pid=0
        i=0
        while [ $i -lt 15 ]; do
          pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
          [ -z "$pid" ] && break
          [ "$pid" -le 1 ] && break
          name=$(ps -o comm= -p "$pid" 2>/dev/null)
          case "$name" in
            claude|*/claude) claude_pid=$pid; break ;;
          esac
          i=$((i+1))
        done
        DIR="$HOME/Library/Application Support/Notchy/hook-events"
        mkdir -p "$DIR"
        TMP="$DIR/.tmp.$$"
        printf '{"claudePid":%s,"receivedAt":%s,"payload":%s}' "$claude_pid" "$(date +%s)" "$PAYLOAD" > "$TMP"
        mv "$TMP" "$DIR/event-$(date +%s)-$$.json"
        exit 0
        """
        do {
            try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            NSLog("Notchy: failed to install hook script: \(error)")
        }
    }

    /// Adds Notchy's Stop/SubagentStop hooks to ~/.claude/settings.json,
    /// preserving any hooks the user already has. Never overwrites a file
    /// that fails to parse.
    private func mergeHooksIntoClaudeSettings() {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL) {
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                NSLog("Notchy: ~/.claude/settings.json is not valid JSON, not touching it")
                return
            }
            root = parsed
        }

        let command = "\"\(scriptURL.path)\""
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        var changed = false

        for event in ["Stop", "SubagentStop"] {
            var groups = hooks[event] as? [[String: Any]] ?? []
            let installed = groups.contains { group in
                let entries = group["hooks"] as? [[String: Any]] ?? []
                return entries.contains { ($0["command"] as? String)?.contains("notchy-claude-hook") == true }
            }
            if !installed {
                groups.append(["hooks": [["type": "command", "command": command, "timeout": 10]]])
                hooks[event] = groups
                changed = true
            }
        }
        guard changed else { return }

        root["hooks"] = hooks
        do {
            let data = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try data.write(to: settingsURL, options: .atomic)
            NSLog("Notchy: installed Claude Code hooks into \(settingsURL.path)")
        } catch {
            NSLog("Notchy: failed to update Claude settings: \(error)")
        }
    }

    // MARK: - Event watching

    private func watchEventsDirectory() {
        dirFD = open(eventsDir.path, O_EVTONLY)
        guard dirFD >= 0 else {
            NSLog("Notchy: cannot watch hook-events directory")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD, eventMask: .write, queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.drainEvents()
        }
        source.setCancelHandler { [weak self] in
            if let fd = self?.dirFD, fd >= 0 { close(fd) }
        }
        source.resume()
        dirSource = source
    }

    private func drainEvents() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: eventsDir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            defer { try? fm.removeItem(at: file) }
            guard let data = try? Data(contentsOf: file),
                  let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let claudePid = (event["claudePid"] as? NSNumber)?.int32Value,
                  claudePid > 0,
                  let receivedAt = (event["receivedAt"] as? NSNumber)?.doubleValue,
                  let payload = event["payload"] as? [String: Any] else { continue }

            let eventDate = Date(timeIntervalSince1970: receivedAt)
            guard Date().timeIntervalSince(eventDate) < Self.staleEventAge else { continue }

            let tasks = payload["background_tasks"] as? [[String: Any]] ?? []
            let runningStates: Set<String> = ["running", "pending", "queued", "in_progress"]
            let busy = tasks.contains { task in
                guard let status = (task["status"] as? String)?.lowercased() else { return false }
                return runningStates.contains(status)
            }

            lock.lock()
            // Events can arrive out of order; only apply newer ones
            if let existing = activityByPid[claudePid], existing.updatedAt > eventDate {
                lock.unlock()
                continue
            }
            activityByPid[claudePid] = Activity(busy: busy, updatedAt: eventDate)
            lock.unlock()
        }
    }
}
