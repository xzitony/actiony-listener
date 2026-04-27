import Foundation
import AppKit
import SQLite3
import Combine

struct Item: Identifiable, Equatable {
    let id: String
    let task: String
    let context: String?
    let dueHint: String?
    let confidence: Double
    let transcript: String?
    let capturedAt: Date
    let routedToReminders: Bool
    let meetingTitle: String?
    let meetingOrganizer: String?
}

struct DaemonConfig: Codable {
    var projectDir: String
    var pythonPath: String   // relative to projectDir if not absolute
    var scriptPath: String   // relative to projectDir if not absolute
    var configPath: String   // relative to projectDir if not absolute

    static let defaults = DaemonConfig(
        projectDir: "\(NSHomeDirectory())/Projects/listener",
        pythonPath: ".venv/bin/python",
        scriptPath: "src/listener.py",
        configPath: "config.toml"
    )
}

enum CalendarServiceStatus: Equatable {
    case unknown
    case unreachable               // service isn't running
    case noPermission              // service is running but Calendar TCC not granted
    case running(activeCalendars: Int)

    var label: String {
        switch self {
        case .unknown: return "Calendar: checking..."
        case .unreachable: return "Calendar service: not running"
        case .noPermission: return "Calendar service: needs permission"
        case .running(let n): return n == 1 ? "Calendar: 1 active" : "Calendar: \(n) active"
        }
    }
}

@MainActor
final class ItemStore: ObservableObject {
    @Published var items: [Item] = []
    @Published var daemonRunning: Bool = false
    @Published var calendarServiceStatus: CalendarServiceStatus = .unknown
    @Published var calendarServiceCount: Int = 0
    @Published var lastError: String?
    @Published var daemonConfig: DaemonConfig = .defaults
    @Published var launchStatus: String?

    private var db: OpaquePointer?
    private var pollTimer: Timer?
    private var calendarHealthTimer: Timer?
    private var lastModified: Date = .distantPast

    private let dbPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".listener/items.db").path
    }()

    private let configFilePath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".listener/ui-config.json").path
    }()

    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoFormatterNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init() {
        loadDaemonConfig()
        startPolling()
        startCalendarHealthCheck()
    }

    nonisolated deinit {
        // Timer and sqlite handle are released when the object is deallocated;
        // avoid touching @MainActor state from deinit.
    }

    func startPolling() {
        // Poll every 2s. Cheap; the DB is tiny.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func startCalendarHealthCheck() {
        // Check every 10s. Calendar service is unlikely to flap; this is just a "is it up" signal.
        calendarHealthTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshCalendarHealth() }
        }
        refreshCalendarHealth()
    }

    func refreshCalendarHealth() {
        let url = URL(string: "http://127.0.0.1:8765/health")!
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self = self else { return }
                if error != nil {
                    self.calendarServiceStatus = .unreachable
                    self.calendarServiceCount = 0
                    return
                }
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.calendarServiceStatus = .unreachable
                    self.calendarServiceCount = 0
                    return
                }
                let granted = (json["permission_granted"] as? Bool) ?? false
                let count = (json["calendars_count"] as? Int) ?? 0
                if !granted {
                    self.calendarServiceStatus = .noPermission
                    self.calendarServiceCount = 0
                } else {
                    self.calendarServiceStatus = .running(activeCalendars: count)
                    self.calendarServiceCount = count
                }
            }
        }.resume()
    }

    func refresh() {
        // Check daemon liveness via DB mtime + a process check
        daemonRunning = isDaemonAlive()

        guard FileManager.default.fileExists(atPath: dbPath) else {
            items = []
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: dbPath)
        let modified = (attrs?[.modificationDate] as? Date) ?? .distantPast
        // Skip if file hasn't changed since last poll
        if modified == lastModified, !items.isEmpty {
            return
        }
        lastModified = modified

        loadItems()
    }

    private func isDaemonAlive() -> Bool {
        // pgrep for listener.py; cheap heuristic
        let task = Process()
        task.launchPath = "/usr/bin/pgrep"
        task.arguments = ["-f", "listener.py"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func loadItems() {
        if db == nil {
            if sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
                lastError = "Could not open database at \(dbPath)"
                return
            }
        }
        guard let db = db else { return }

        let sql = """
        SELECT id, task, context, due_hint, confidence, transcript, captured_at,
               routed_to_reminders, meeting_title, meeting_organizer
        FROM items
        ORDER BY captured_at DESC
        LIMIT 200;
        """

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            lastError = "Prepare failed: \(String(cString: sqlite3_errmsg(db)))"
            return
        }

        var newItems: [Item] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let task = String(cString: sqlite3_column_text(stmt, 1))
            let context = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let dueHint = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let confidence = sqlite3_column_double(stmt, 4)
            let transcript = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
            let capturedAtStr = String(cString: sqlite3_column_text(stmt, 6))
            let routed = sqlite3_column_int(stmt, 7) == 1
            let meetingTitle = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let meetingOrganizer = sqlite3_column_text(stmt, 9).map { String(cString: $0) }

            let date = isoFormatter.date(from: capturedAtStr)
                ?? isoFormatterNoFrac.date(from: capturedAtStr)
                ?? Date()

            newItems.append(Item(
                id: id,
                task: task,
                context: context,
                dueHint: dueHint,
                confidence: confidence,
                transcript: transcript,
                capturedAt: date,
                routedToReminders: routed,
                meetingTitle: meetingTitle,
                meetingOrganizer: meetingOrganizer
            ))
        }

        items = newItems
        lastError = nil
    }

    // MARK: - Daemon control

    func startDaemon() {
        let cfg = daemonConfig
        let projectURL = URL(fileURLWithPath: (cfg.projectDir as NSString).expandingTildeInPath)

        let pythonURL = absoluteURL(cfg.pythonPath, base: projectURL)
        let scriptURL = absoluteURL(cfg.scriptPath, base: projectURL)
        let configURL = absoluteURL(cfg.configPath, base: projectURL)

        // Verify paths exist before attempting launch
        guard FileManager.default.fileExists(atPath: pythonURL.path) else {
            launchStatus = "Python not found: \(pythonURL.path)"
            return
        }
        guard FileManager.default.fileExists(atPath: scriptURL.path) else {
            launchStatus = "Script not found: \(scriptURL.path)"
            return
        }

        // Ensure log dir exists
        let home = FileManager.default.homeDirectoryForCurrentUser
        let logDir = home.appendingPathComponent(".listener")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("listener.log")

        // Use /bin/sh so we can redirect output and detach. nohup keeps it alive
        // after the parent (this UI) terminates.
        // Python's logging module writes to stderr by default, so merge stderr into
        // the main log file (2>&1). Keep err file as fallback for shell errors.
        let cmd = """
        cd "\(projectURL.path)" && \
        nohup "\(pythonURL.path)" -u "\(scriptURL.path)" --config "\(configURL.path)" \
        > "\(logFile.path)" 2>&1 < /dev/null &
        """

        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", cmd]
        do {
            try task.run()
            launchStatus = "Starting daemon..."
            // Give the daemon a moment to come up, then refresh
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.refresh()
                self?.launchStatus = nil
            }
        } catch {
            launchStatus = "Launch failed: \(error.localizedDescription)"
        }
    }

    func stopDaemon() {
        // pkill -f matches the full command line, so this targets just the listener
        let task = Process()
        task.launchPath = "/usr/bin/pkill"
        task.arguments = ["-f", "listener.py"]
        do {
            try task.run()
            task.waitUntilExit()
            launchStatus = "Stopping daemon..."
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.refresh()
                self?.launchStatus = nil
            }
        } catch {
            launchStatus = "Stop failed: \(error.localizedDescription)"
        }
    }

    func openLogFile() {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".listener/listener.log")

        // If the log doesn't exist, reveal the .listener directory instead so the user can see why
        guard FileManager.default.fileExists(atPath: logURL.path) else {
            let dirURL = logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([dirURL])
            return
        }

        // Prefer Console.app — it handles log files cleanly with live tailing
        let consoleURL = URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        if FileManager.default.fileExists(atPath: consoleURL.path) {
            NSWorkspace.shared.open(
                [logURL],
                withApplicationAt: consoleURL,
                configuration: NSWorkspace.OpenConfiguration()
            )
            return
        }

        // Fall back to default handler, then Finder reveal if that fails
        if !NSWorkspace.shared.open(logURL) {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        }
    }

    // MARK: - Config persistence

    func saveDaemonConfig(_ cfg: DaemonConfig) {
        daemonConfig = cfg
        let url = URL(fileURLWithPath: configFilePath)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(cfg) {
            try? data.write(to: url)
        }
    }

    private func loadDaemonConfig() {
        let url = URL(fileURLWithPath: configFilePath)
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(DaemonConfig.self, from: data) else {
            return
        }
        daemonConfig = cfg
    }

    private func absoluteURL(_ path: String, base: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded)
        }
        return base.appendingPathComponent(expanded)
    }
}
