import AppKit
import Darwin
import ServiceManagement

struct UserLaunchAgent {
    let legacyBundledLabel: String
    let argument: String
    var keepAlive = false

    private var bundled: SMAppService { .agent(plistName: legacyBundledLabel + ".plist") }
    var label: String { legacyBundledLabel + ".user-agent" }
    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(label)" }
    private var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    private var installed: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    var status: SMAppService.Status {
        guard installed else { return bundled.status }
        let status = SMAppService.statusForLegacyPlist(at: plistURL)
        if status == .requiresApproval { return status }
        return isLoaded ? .enabled : status
    }

    func migrateIfEnabled() throws {
        guard !installed, bundled.status == .enabled else { return }
        try bundled.unregister()
        do {
            try register()
        } catch {
            try? bundled.register()
            throw error
        }
    }

    func register() throws {
        guard let executable = Bundle.main.executableURL else {
            throw ScheduleError.message("找不到定时重启的应用程序。")
        }
        if bundled.status == .enabled || bundled.status == .requiresApproval {
            try bundled.unregister()
        }
        if isLoaded { return }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable.path, argument],
            "LimitLoadToSessionType": "Aqua",
            "RunAtLoad": true,
            "KeepAlive": keepAlive,
            "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? "local.restart-scheduler"]
        ]
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        do {
            try run(["bootstrap", domain, plistURL.path])
        } catch {
            if SMAppService.statusForLegacyPlist(at: plistURL) == .requiresApproval { return }
            try? FileManager.default.removeItem(at: plistURL)
            throw error
        }
    }

    func unregister() throws {
        if installed {
            if isLoaded { try run(["bootout", target]) }
            try FileManager.default.removeItem(at: plistURL)
        }
        if bundled.status == .enabled || bundled.status == .requiresApproval {
            try bundled.unregister()
        }
    }

    private var isLoaded: Bool { (try? run(["print", target])) != nil }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ScheduleError.message(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

enum AppRestoreService {
    static let identifier = "local.restart-scheduler.restore"
    static let agent = UserLaunchAgent(legacyBundledLabel: identifier, argument: "--restore-agent", keepAlive: true)

    static func runningPID() -> pid_t? {
        let jobList = Process()
        let output = Pipe()
        jobList.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        jobList.arguments = ["list"]
        jobList.standardOutput = output
        guard (try? jobList.run()) != nil else { return nil }
        let listing = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        jobList.waitUntilExit()
        guard jobList.terminationStatus == 0 else { return nil }
        for line in listing.split(whereSeparator: \.isNewline) {
            let columns = line.split(whereSeparator: \.isWhitespace)
            if columns.count == 3, columns[2] == identifier || columns[2] == agent.label {
                if let pid = pid_t(columns[0]) { return pid }
            }
        }
        return nil
    }

    static var snapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RestartScheduler/app-snapshot.plist")
    }
}

struct RestorableApp: Codable, Equatable {
    let identifier: String
    let url: URL

    func launchURL(running: Set<String>) -> URL? {
        guard !running.contains(identifier), url.isFileURL,
              url.pathExtension.lowercased() == "app",
              Bundle(url: url)?.bundleIdentifier == identifier else { return nil }
        return url
    }
}

struct AppSnapshot: Codable, Equatable {
    let boot: Date
    let apps: [RestorableApp]
    var recordedAt: Date? = nil
    var history: [Entry]? = nil

    struct Entry: Codable, Equatable {
        let time: Date
        let apps: [RestorableApp]
    }

    func recording(_ runningApps: [RestorableApp], at now: Date) -> Self {
        var entries = history ?? []
        if let recordedAt { entries.append(Entry(time: recordedAt, apps: apps)) }
        let cutoff = now.addingTimeInterval(-30 * 60)
        let recent = entries.filter { $0.time >= cutoff }
        let baseline = entries.last { $0.time < cutoff }
        return Self(boot: boot, apps: runningApps, recordedAt: now,
                    history: (baseline.map { [$0] } ?? []) + recent)
    }

    func appsToRestore(on newBoot: Date, rule: RestartRule?, interval: IntervalPlan? = nil,
                       calendar: Calendar = .current) -> [RestorableApp] {
        guard newBoot > boot else { return [] }
        let occurrence: Date?
        if let interval {
            let limit = newBoot.addingTimeInterval(120)
            let day = calendar.startOfDay(for: limit)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: day) ?? day
            occurrence = [day, yesterday].compactMap { date -> Date? in
                guard let occurrence = interval.occurrence(on: date, calendar: calendar) else { return nil }
                return occurrence <= limit && newBoot.timeIntervalSince(occurrence) <= 900 ? occurrence : nil
            }.max()
        } else if let rule {
            occurrence = calendar.nextDate(
                after: newBoot.addingTimeInterval(2 * 60),
                matching: DateComponents(hour: rule.hour, minute: rule.minute, second: 0),
                matchingPolicy: .strict, repeatedTimePolicy: .last, direction: .backward
            ).flatMap { date in
                rule.days.includes(weekday: calendar.component(.weekday, from: date)) ? date : nil
            }
        } else {
            occurrence = nil
        }
        guard let occurrence, newBoot.timeIntervalSince(occurrence) <= 15 * 60 else { return [] }
        // macOS may close apps throughout a scheduled restart's countdown.
        // Use the list from when the countdown began instead of the last list before power-off.
        if let recordedAt, recordedAt > occurrence,
           let beforeCountdown = history?.last(where: { $0.time <= occurrence }) {
            return beforeCountdown.apps
        }
        return apps
    }
}

@MainActor
final class AppRestoreAgent: NSObject {
    private let workspace = NSWorkspace.shared
    private let file: URL
    private let boot: Date
    private var lastSnapshot: AppSnapshot?
    private var shuttingDown = false

    init(file: URL, boot: Date) {
        self.file = file
        self.boot = boot
    }

    static func run() {
        guard let boot = bootTime() else { exit(1) }
        let agent = AppRestoreAgent(file: AppRestoreService.snapshotURL, boot: boot)
        NSApplication.shared.setActivationPolicy(.prohibited)
        agent.start()
        withExtendedLifetime(agent) { NSApplication.shared.run() }
    }

    private static func bootTime() -> Date? {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: Double(value.tv_sec))
    }

    private func start() {
        workspace.notificationCenter.addObserver(self, selector: #selector(stopRecording),
            name: NSWorkspace.willPowerOffNotification, object: nil)
        let previous = (try? Data(contentsOf: file)).flatMap {
            try? PropertyListDecoder().decode(AppSnapshot.self, from: $0)
        }
        let rule = (try? SystemSchedule.read())?.restartRule
        let interval = (try? IntervalSchedule.read())?.plan
        let restore = previous?.appsToRestore(on: boot, rule: rule, interval: interval) ?? []

        // Save this boot before requesting any launches so a helper restart cannot replay them.
        if previous?.boot == boot { lastSnapshot = previous }
        record()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.record() }
        }
        if lastSnapshot != nil, !restore.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                await reopen(restore)
            }
        }
    }

    @objc private func stopRecording() {
        shuttingDown = true
    }

    private func record() {
        guard !shuttingDown else { return }
        var seen = Set<String>()
        let apps = workspace.runningApplications.compactMap { app -> RestorableApp? in
            guard app.activationPolicy == .regular, !app.isTerminated,
                  let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                  id != "com.apple.finder", id != "com.apple.loginwindow",
                  let url = app.bundleURL, url.pathExtension.lowercased() == "app",
                  seen.insert(id).inserted else { return nil }
            return RestorableApp(identifier: id, url: url)
        }
        .sorted { $0.identifier < $1.identifier }
        guard lastSnapshot?.apps != apps else { return }
        let now = Date.now
        let snapshot = lastSnapshot?.recording(apps, at: now)
            ?? AppSnapshot(boot: boot, apps: apps, recordedAt: now)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try PropertyListEncoder().encode(snapshot).write(to: file, options: .atomic)
            lastSnapshot = snapshot
        } catch {
            NSLog("定时重启：无法保存应用快照。%@", error.localizedDescription)
        }
    }

    private func reopen(_ apps: [RestorableApp]) async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        for app in apps {
            guard !shuttingDown, !Task.isCancelled else { return }
            let running = Set(workspace.runningApplications.compactMap(\.bundleIdentifier))
            if let url = app.launchURL(running: running) {
                do { _ = try await workspace.openApplication(at: url, configuration: configuration) }
                catch { NSLog("定时重启：无法恢复 %@。%@", app.identifier, error.localizedDescription) }
            }
        }
    }
}
