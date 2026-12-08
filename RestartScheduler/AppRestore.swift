import AppKit
import Darwin
import ServiceManagement

enum AppRestoreService {
    static let identifier = "local.restart-scheduler.restore"
    static var agent: SMAppService { .agent(plistName: identifier + ".plist") }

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
            if columns.count == 3, columns[2] == identifier { return pid_t(columns[0]) }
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

    func appsToRestore(on newBoot: Date, rule: RestartRule?, interval: IntervalPlan? = nil,
                       calendar: Calendar = .current) -> [RestorableApp] {
        guard newBoot > boot else { return [] }
        if let interval {
            let limit = newBoot.addingTimeInterval(120)
            let day = calendar.startOfDay(for: limit)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: day) ?? day
            return [day, yesterday].contains { date in
                guard let occurrence = interval.occurrence(on: date, calendar: calendar) else { return false }
                return occurrence <= limit && newBoot.timeIntervalSince(occurrence) <= 900
            } ? apps : []
        }
        guard let rule,
              let occurrence = calendar.nextDate(
                after: newBoot.addingTimeInterval(2 * 60),
                matching: DateComponents(hour: rule.hour, minute: rule.minute, second: 0),
                matchingPolicy: .strict, repeatedTimePolicy: .last, direction: .backward
              ),
              newBoot.timeIntervalSince(occurrence) <= 15 * 60,
              rule.days.includes(weekday: calendar.component(.weekday, from: occurrence))
        else { return [] }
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
        let snapshot = AppSnapshot(boot: boot, apps: apps)
        guard snapshot != lastSnapshot else { return }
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
