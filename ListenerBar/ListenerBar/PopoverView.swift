import SwiftUI

struct PopoverView: View {
    @EnvironmentObject var store: ItemStore
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if store.items.isEmpty {
                emptyState
            } else {
                itemList
            }
            Divider()
            footer
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(store)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle()
                    .fill(store.daemonRunning ? Color.green : Color.secondary)
                    .frame(width: 8, height: 8)
                Text(store.daemonRunning ? "Listening" : "Daemon not running")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                Spacer()

                if store.daemonRunning {
                    Button {
                        store.stopDaemon()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button {
                        store.startDaemon()
                    } label: {
                        Label("Start", systemImage: "play.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: calendarIconName)
                    .font(.system(size: 9))
                    .foregroundColor(calendarIconColor)
                Text(store.calendarServiceStatus.label)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.leading, 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var calendarIconName: String {
        switch store.calendarServiceStatus {
        case .running: return "calendar.badge.checkmark"
        case .noPermission: return "calendar.badge.exclamationmark"
        case .unreachable: return "calendar"
        case .unknown: return "calendar"
        }
    }

    private var calendarIconColor: Color {
        switch store.calendarServiceStatus {
        case .running: return .green
        case .noPermission: return .orange
        case .unreachable, .unknown: return .secondary
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "ear")
                .font(.system(size: 32))
                .foregroundColor(.secondary.opacity(0.4))
            Text(store.daemonRunning ? "Waiting for action items..." : "Press Start to begin listening")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            if let status = store.launchStatus {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
                    .padding(.horizontal)
                    .multilineTextAlignment(.center)
            }
            if let err = store.lastError {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundColor(.red)
                    .padding(.horizontal)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var itemList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let status = store.launchStatus {
                    Text(status)
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    Divider()
                }
                ForEach(store.items) { item in
                    ItemRow(item: item)
                    Divider()
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                NSWorkspace.shared.open(URL(string: "x-apple-reminderkit://")!)
            } label: {
                Label("Reminders", systemImage: "checklist")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)

            Button {
                store.openLogFile()
            } label: {
                Label("Log", systemImage: "doc.text")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)

            Spacer()

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Settings")

            Button {
                store.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Refresh")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("Quit")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

struct ItemRow: View {
    let item: Item
    @State private var expanded = false

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: item.routedToReminders ? "checkmark.circle.fill" : "circle.dotted")
                    .foregroundColor(item.routedToReminders ? .accentColor : .secondary)
                    .font(.system(size: 13))
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.task)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(expanded ? nil : 2)
                        .multilineTextAlignment(.leading)

                    if let mtg = item.meetingTitle, !mtg.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                                .font(.system(size: 9))
                            Text(mtg)
                                .font(.system(size: 10))
                                .lineLimit(1)
                        }
                        .foregroundColor(.accentColor.opacity(0.8))
                    }

                    HStack(spacing: 6) {
                        Text(Self.relativeFormatter.localizedString(for: item.capturedAt, relativeTo: Date()))
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                        if let due = item.dueHint, !due.isEmpty {
                            Text("·")
                                .foregroundColor(.secondary)
                            Text(due)
                                .font(.system(size: 10))
                                .foregroundColor(.orange)
                        }
                        Spacer()
                        ConfidenceDot(confidence: item.confidence)
                    }
                }
            }

            if expanded {
                if let org = item.meetingOrganizer, !org.isEmpty {
                    Text("Organizer: \(org)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .padding(.leading, 21)
                        .padding(.top, 2)
                }
                if let ctx = item.context, !ctx.isEmpty {
                    Text(ctx)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(.leading, 21)
                        .padding(.top, 2)
                }
                if let tx = item.transcript, !tx.isEmpty {
                    Text("\u{201C}\(tx)\u{201D}")
                        .font(.system(size: 10, weight: .light))
                        .italic()
                        .foregroundColor(.secondary.opacity(0.7))
                        .padding(.leading, 21)
                        .padding(.top, 1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
    }
}

struct ConfidenceDot: View {
    let confidence: Double
    var body: some View {
        let color: Color = {
            switch confidence {
            case 0.8...: return .green
            case 0.5..<0.8: return .yellow
            default: return .orange
            }
        }()
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(String(format: "%.0f%%", confidence * 100))
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: ItemStore
    @Environment(\.dismiss) private var dismiss

    @State private var projectDir: String = ""
    @State private var pythonPath: String = ""
    @State private var scriptPath: String = ""
    @State private var configPath: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Daemon Paths")
                .font(.headline)

            Text("Paths can be absolute, or relative to the project directory.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            Form {
                LabeledContent("Project dir") {
                    HStack {
                        TextField("", text: $projectDir)
                            .textFieldStyle(.roundedBorder)
                        Button("Choose...") { pickDirectory() }
                    }
                }
                LabeledContent("Python") {
                    TextField("", text: $pythonPath)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("Script") {
                    TextField("", text: $scriptPath)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("Config") {
                    TextField("", text: $configPath)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Spacer()

            HStack {
                Button("Reset to defaults") {
                    let d = DaemonConfig.defaults
                    projectDir = d.projectDir
                    pythonPath = d.pythonPath
                    scriptPath = d.scriptPath
                    configPath = d.configPath
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let cfg = DaemonConfig(
                        projectDir: projectDir,
                        pythonPath: pythonPath,
                        scriptPath: scriptPath,
                        configPath: configPath
                    )
                    store.saveDaemonConfig(cfg)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480, height: 320)
        .onAppear {
            projectDir = store.daemonConfig.projectDir
            pythonPath = store.daemonConfig.pythonPath
            scriptPath = store.daemonConfig.scriptPath
            configPath = store.daemonConfig.configPath
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: (projectDir as NSString).expandingTildeInPath)
        if panel.runModal() == .OK, let url = panel.url {
            projectDir = url.path
        }
    }
}
