import AppKit
import ServiceManagement
import SwiftUI

@main
struct RestartSchedulerEntry {
    @MainActor
    static func main() {
        switch CommandLine.arguments.dropFirst().first {
        case "--restore-agent":
            AppRestoreAgent.run()
        case "--launch-at-login":
            LoginStartup.launch()
        default:
            let menuOnly = CommandLine.arguments.dropFirst().first == LoginStartup.menuOnlyArgument
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            let controller = RestartApplicationController(menuOnly: menuOnly)
            application.delegate = controller
            withExtendedLifetime(controller) { application.run() }
        }
    }
}

@MainActor
enum AppArtwork {
    static let image = Bundle.main.url(forResource: "AppIcon", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:))
}

enum LoginStartup {
    static let menuOnlyArgument = "--menu-bar-only"
    static let agent = UserLaunchAgent(legacyBundledLabel: "local.restart-scheduler.login",
                                       argument: "--launch-at-login")

    @MainActor
    static func launch() {
        if let identifier = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            let recoveryPID = AppRestoreService.runningPID()
            if running.contains(where: {
                $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                    && $0.processIdentifier != recoveryPID && !$0.isTerminated
            }) {
                exit(EXIT_SUCCESS)
            }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [menuOnlyArgument]
        configuration.activates = false
        configuration.addsToRecentItems = false
        // The recovery agent shares the bundle identifier but cannot display a menu bar item.
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if let error {
                NSLog("定时重启：登录时启动失败。%@", error.localizedDescription)
                exit(EXIT_FAILURE)
            }
            exit(EXIT_SUCCESS)
        }
        dispatchMain()
    }
}

@MainActor
final class RestartApplicationController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menuOnly: Bool
    private let model = ScheduleModel()
    private var statusItem: NSStatusItem?
    private var scheduleWindow: NSWindow?
    private let nextRestartItem = NSMenuItem()
    private let scheduleActionItem = NSMenuItem()
    private let intervalUpdateItem = NSMenuItem()
    private let scheduleMessageItem = NSMenuItem()

    init(menuOnly: Bool) {
        self.menuOnly = menuOnly
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.disableRelaunchOnLogin()
        installMainMenu()
        DispatchQueue.main.async { [self] in
            installStatusItem()
            model.migrateBackgroundServices()
            if !menuOnly { showSchedule() }
            if menuOnly { Task { await model.refresh() } }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSchedule()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu()
        applicationMenu.addItem(withTitle: "退出定时重启", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationItem.submenu = applicationMenu
        mainMenu.addItem(applicationItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key) in [
            ("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")
        ] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.mainMenu = mainMenu
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let symbol = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "定时重启菜单")
        symbol?.isTemplate = true
        item.button?.image = symbol
        item.button?.toolTip = "定时重启"
        item.button?.setAccessibilityLabel("定时重启菜单")

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        nextRestartItem.isEnabled = false
        scheduleMessageItem.isEnabled = false
        scheduleActionItem.target = self
        scheduleActionItem.action = #selector(toggleSchedule)
        menu.addItem(nextRestartItem)
        menu.addItem(scheduleActionItem)
        intervalUpdateItem.title = "更新旧版间隔计划…"
        intervalUpdateItem.target = self
        intervalUpdateItem.action = #selector(updateIntervalSchedule)
        menu.addItem(intervalUpdateItem)
        menu.addItem(scheduleMessageItem)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "打开定时重启…", action: #selector(showSchedule), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出定时重启", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        item.isVisible = true
        statusItem = item
        updateScheduleMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateScheduleMenu()
        Task {
            await model.refresh()
            updateScheduleMenu()
        }
    }

    private func updateScheduleMenu() {
        let message = model.message ?? model.system?.conflict
        if model.system == nil {
            nextRestartItem.title = message == nil ? "正在读取重启计划…" : "下次重启时间不可用"
        } else if let next = model.nextRestart() {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "M月d日 EEEE HH:mm"
            if !Calendar.current.isDate(next, equalTo: .now, toGranularity: .year) {
                formatter.dateFormat = "yyyy年M月d日 EEEE HH:mm"
            }
            nextRestartItem.title = "下次重启 · \(formatter.string(from: next))"
        } else {
            nextRestartItem.title = model.enabled ? "暂无可显示的重启时间" : "自动重启未开启"
        }
        scheduleActionItem.title = model.enabled ? "关闭自动重启" : "开启自动重启"
        scheduleActionItem.isEnabled = model.canChangeSchedule
        intervalUpdateItem.isHidden = model.interval?.usesCurrentWorker != false
        intervalUpdateItem.isEnabled = !model.busy
        scheduleMessageItem.title = message.map { String($0.prefix(65)) } ?? ""
        scheduleMessageItem.isHidden = message == nil
    }

    @objc private func toggleSchedule() {
        Task {
            guard model.canChangeSchedule else { return }
            await model.setEnabled(!model.enabled)
            updateScheduleMenu()
        }
    }

    @objc private func updateIntervalSchedule() {
        Task {
            await model.updateIntervalSchedule()
            updateScheduleMenu()
        }
    }

    @objc private func showSchedule() {
        if scheduleWindow == nil {
            let content = NSHostingController(rootView: ScheduleView(model: model))
            let window = NSWindow(contentViewController: content)
            window.title = "定时重启"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            scheduleWindow = window
        }
        NSApp.activate()
        scheduleWindow?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class ScheduleModel: ObservableObject {
    @Published private(set) var system: PowerSchedule?
    @Published private(set) var interval: IntervalSchedule?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var restoreStatus = AppRestoreService.agent.status
    @Published private(set) var restoreMessage: String?
    @Published private(set) var loginStatus = LoginStartup.agent.status
    @Published private(set) var loginMessage: String?
    @Published var days: RepeatDays {
        didSet { UserDefaults.standard.set(days.rawValue, forKey: "selectedDays") }
    }
    @Published var intervalMode: Bool {
        didSet { UserDefaults.standard.set(intervalMode, forKey: "intervalMode") }
    }
    @Published var intervalDays: Int {
        didSet { UserDefaults.standard.set(intervalDays, forKey: "intervalDays") }
    }
    @Published var time: Date {
        didSet {
            UserDefaults.standard.set(
                Int(time.timeIntervalSinceReferenceDate) / 60, forKey: "selectedMinute"
            )
        }
    }
    @Published var wakeFirst: Bool {
        didSet { UserDefaults.standard.set(wakeFirst, forKey: "wakeFirst") }
    }
    @Published private(set) var ownedWake: PowerEvent?
    private var wakeRecords: [PowerEvent]

    private static var clock: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    init() {
        let defaults = UserDefaults.standard
        intervalMode = defaults.bool(forKey: "intervalMode")
        intervalDays = max(1, min(365, defaults.object(forKey: "intervalDays") as? Int ?? 3))
        wakeFirst = defaults.bool(forKey: "wakeFirst")
        wakeRecords = defaults.data(forKey: "wakeRecords")
            .flatMap { try? PropertyListDecoder().decode([PowerEvent].self, from: $0) } ?? []
        days = defaults.string(forKey: "selectedDays").flatMap(RepeatDays.init(rawValue:)) ?? .daily
        let minute = defaults.object(forKey: "selectedMinute") as? Int ?? 180
        time = (0..<1440).contains(minute)
            ? Self.date(hour: minute / 60, minute: minute % 60)
            : Self.date(hour: 3, minute: 0)
    }

    private static func date(hour: Int, minute: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: Double((hour * 60 + minute) * 60))
    }

    var selectedRule: RestartRule {
        let components = Self.clock.dateComponents([.hour, .minute], from: time)
        return RestartRule(days: days, hour: components.hour ?? 3, minute: components.minute ?? 0)
    }

    var enabled: Bool { interval != nil || system?.restart == true || ownedWake != nil }
    var canChangeSchedule: Bool {
        !busy && system != nil && system?.conflict == nil
    }

    func nextRestart(after now: Date = .now) -> Date? {
        system?.nextRestart(after: now, intervalActive: interval != nil)
    }

    var externalWake: Bool { system?.powerOn != nil && ownedWake == nil }
    var selectedWake: PowerEvent? { wakeFirst && !externalWake && !intervalMode ? selectedRule.wake : nil }
    var wakeOption: Bool { wakeFirst && (intervalMode || !externalWake) }
    var desiredInterval: IntervalPlan {
        if let old = interval?.plan, old.days == intervalDays, old.time == selectedRule.time {
            return IntervalPlan(anchor: old.anchor, days: old.days, time: old.time, wake: wakeOption)
        }
        return IntervalPlan.new(days: intervalDays, time: selectedRule.time, wake: wakeOption)
    }
    var hasChanges: Bool {
        if intervalMode {
            return interval?.plan != desiredInterval || system?.restart == true || ownedWake != nil
        }
        return interval != nil || system?.restartRule != selectedRule || ownedWake != selectedWake
    }

    private func rememberWakeRecords(_ records: [PowerEvent]) {
        wakeRecords = records
        UserDefaults.standard.set(try? PropertyListEncoder().encode(records), forKey: "wakeRecords")
    }

    private func planChanged(to state: PowerSchedule, interval stateInterval: IntervalSchedule?) -> Bool {
        system?.lines != state.lines || system?.powerOn != state.powerOn || interval != stateInterval
    }

    private func synchronize(_ state: PowerSchedule, interval stateInterval: IntervalSchedule?,
                             updateSelection: Bool) {
        system = state
        interval = stateInterval
        ownedWake = state.powerOn.flatMap { wakeRecords.contains($0) ? $0 : nil }
        if state.powerOn != nil || !state.usesStoredWakeDays {
            rememberWakeRecords(ownedWake.map { [$0] } ?? [])
        }
        if updateSelection, let plan = stateInterval?.plan {
            let parts = plan.time.split(separator: ":").compactMap { Int($0) }
            intervalMode = true
            intervalDays = plan.days
            time = Self.date(hour: parts[0], minute: parts[1])
            wakeFirst = plan.wake
        } else if updateSelection, let rule = state.restartRule {
            intervalMode = false
            days = rule.days
            time = Self.date(hour: rule.hour, minute: rule.minute)
            wakeFirst = ownedWake != nil
        }
    }

    func refresh() async {
        restoreStatus = AppRestoreService.agent.status
        loginStatus = LoginStartup.agent.status
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let (state, intervalState) = try await Task.detached {
                try (SystemSchedule.read(), IntervalSchedule.read())
            }.value
            let changed = planChanged(to: state, interval: intervalState)
            synchronize(state, interval: intervalState, updateSelection: changed)
            if changed { message = nil }
        } catch {
            system = nil
            interval = nil
            ownedWake = nil
            message = "读取系统计划失败。\(error.localizedDescription)"
        }
    }

    var restoreRequested: Bool {
        restoreStatus == .enabled || restoreStatus == .requiresApproval
    }

    func migrateBackgroundServices() {
        do { try AppRestoreService.agent.migrateIfEnabled() }
        catch { restoreMessage = "无法修复旧版应用恢复服务。\(error.localizedDescription)" }
        do { try LoginStartup.agent.migrateIfEnabled() }
        catch { loginMessage = "无法修复旧版登录启动服务。\(error.localizedDescription)" }
        restoreStatus = AppRestoreService.agent.status
        loginStatus = LoginStartup.agent.status
    }

    var loginRequested: Bool {
        loginStatus == .enabled || loginStatus == .requiresApproval
    }

    func setLoginStartup(_ enabled: Bool) {
        let service = LoginStartup.agent
        loginMessage = nil
        defer { loginStatus = service.status }
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            if enabled, service.status == .requiresApproval { return }
            loginMessage = "无法更新登录启动设置。\(error.localizedDescription)"
        }
    }

    func setRestore(_ enable: Bool) {
        let service = AppRestoreService.agent
        restoreMessage = nil
        defer { restoreStatus = service.status }
        do {
            if enable {
                guard !restoreRequested else { return }
                try clearAppSnapshot()
                try service.register()
            } else {
                try service.unregister()
                try clearAppSnapshot()
            }
        } catch {
            if enable, service.status == .requiresApproval { return }
            restoreMessage = "无法更新应用恢复设置。\(error.localizedDescription)"
        }
    }

    private func clearAppSnapshot() throws {
        do { try FileManager.default.removeItem(at: AppRestoreService.snapshotURL) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    func updateIntervalSchedule() async {
        guard !busy, let current = interval, !current.usesCurrentWorker else { return }
        busy = true
        message = nil
        do {
            _ = try await Task.detached {
                try IntervalSchedule.write(current.plan, replacing: current)
            }.value
        } catch {
            message = error.localizedDescription
        }
        let updateMessage = message
        busy = false
        await refresh()
        if message == nil { message = updateMessage }
    }

    func setEnabled(_ enabled: Bool) async {
        guard canChangeSchedule, let snapshot = system else { return }
        let intervalSnapshot = interval
        let plan = enabled && intervalMode ? desiredInterval : nil
        let rule = enabled && !intervalMode ? selectedRule : nil
        let wake = enabled ? selectedWake : nil
        let previousWake = ownedWake
        busy = true
        message = nil
        // Keep both candidates until the system confirms which schedule is active.
        if let wake, !wakeRecords.contains(wake) {
            rememberWakeRecords(wakeRecords + [wake])
        }
        defer { busy = false }
        do {
            let (state, stateInterval) = try await Task.detached {
                var newInterval = intervalSnapshot
                if let plan, intervalSnapshot?.plan != plan {
                    newInterval = try IntervalSchedule.write(plan, replacing: intervalSnapshot)
                }
                let current: PowerSchedule
                do {
                    if rule != nil || snapshot.restart || previousWake != nil {
                        current = try SystemSchedule.write(rule, wake: wake, replacing: snapshot, ownedWake: previousWake)
                    } else {
                        current = try SystemSchedule.read()
                    }
                } catch {
                    if let newInterval, newInterval != intervalSnapshot {
                        _ = try? IntervalSchedule.write(intervalSnapshot?.plan, replacing: newInterval)
                    }
                    throw error
                }
                if plan == nil, let intervalSnapshot {
                    do {
                        newInterval = try IntervalSchedule.write(nil, replacing: intervalSnapshot)
                    } catch {
                        if rule != nil, !snapshot.restart {
                            _ = try? SystemSchedule.write(nil, replacing: current, ownedWake: wake)
                        }
                        throw error
                    }
                }
                return (current, newInterval)
            }.value
            synchronize(state, interval: stateInterval, updateSelection: true)
        } catch {
            let actual = try? await Task.detached { try (SystemSchedule.read(), IntervalSchedule.read()) }.value
            if let (state, stateInterval) = actual {
                synchronize(state, interval: stateInterval,
                            updateSelection: planChanged(to: state, interval: stateInterval))
            } else {
                system = nil
                interval = nil
                ownedWake = nil
            }
            message = error.localizedDescription
        }
    }
}

struct ScheduleView: View {
    @ObservedObject var model: ScheduleModel

    private var editable: Bool { model.canChangeSchedule }

    private var statusTitle: String {
        if model.enabled { return "已启用" }
        if model.system != nil { return "未启用" }
        return model.busy ? "正在读取" : "状态未知"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 13) {
                Image(nsImage: AppArtwork.image ?? NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 58, height: 58)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("定时重启").font(.title2.bold())
                    Text("设置 Mac 的重复重启计划")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("自动重启").font(.headline)
                        if let interval = model.interval {
                            Text("当前计划 · \(interval.plan.title)").foregroundStyle(.secondary)
                        } else if let rule = model.system?.restartRule {
                            Text("当前计划 · \(rule.title)").foregroundStyle(.secondary)
                        } else if model.system?.restart == false && model.ownedWake != nil {
                            Text("仅剩提前唤醒计划").foregroundStyle(.secondary)
                        } else if model.enabled {
                            Text("系统已有重复重启计划").foregroundStyle(.secondary)
                        } else {
                            Text(statusTitle).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if model.busy {
                        ProgressView().controlSize(.small)
                    }
                    Toggle("自动重启", isOn: Binding(
                        get: { model.enabled },
                        set: { enabled in Task { await model.setEnabled(enabled) } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!editable)
                }
                .padding(14)

                Divider().padding(.horizontal, 14)

                HStack {
                    Text("重复")
                    Spacer()
                    Picker("重复", selection: Binding(
                        get: { model.intervalMode ? "interval" : model.days.rawValue },
                        set: { value in
                            model.intervalMode = value == "interval"
                            if let days = RepeatDays(rawValue: value) { model.days = days }
                        }
                    )) {
                        ForEach(RepeatDays.allCases) { Text($0.title).tag($0.rawValue) }
                        Text("每隔几天").tag("interval")
                    }
                    .labelsHidden()
                    .frame(width: 129)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .disabled(!editable)

                if model.intervalMode {
                    Divider().padding(.horizontal, 14)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("间隔")
                            Text("起始日期 · \(model.desiredInterval.anchor)")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        TextField("间隔天数", value: Binding(
                            get: { model.intervalDays },
                            set: { model.intervalDays = max(1, min(365, $0)) }
                        ), format: .number)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 54)
                        Text("天")
                        Stepper("调整间隔天数", value: $model.intervalDays, in: 1...365)
                            .labelsHidden()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .disabled(!editable)
                }

                Divider().padding(.horizontal, 14)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("睡眠时提前唤醒")
                        Text(model.externalWake && !model.intervalMode ? "系统已有重复唤醒或开机计划" :
                            "重启前 1 分钟唤醒；MacBook 合盖时可能跳过")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("睡眠时提前唤醒", isOn: Binding(
                        get: { model.wakeOption },
                        set: { model.wakeFirst = $0 }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!editable || (model.externalWake && !model.intervalMode))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider().padding(.horizontal, 14)

                HStack {
                    Text("重启时间")
                    Spacer()
                    DatePicker("重启时间", selection: $model.time, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                        .environment(\.timeZone, .gmt)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .disabled(!editable)

                Divider().padding(.horizontal, 14)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("重启后恢复应用")
                        Text("在计划重启时间附近开机并登录后，恢复之前打开的应用")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("重启后恢复应用", isOn: Binding(
                        get: { model.restoreRequested },
                        set: { model.setRestore($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider().padding(.horizontal, 14)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("登录时自动启动")
                        Text("登录后直接在菜单栏运行")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("登录时自动启动", isOn: Binding(
                        get: { model.loginRequested },
                        set: { model.setLoginStartup($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if model.restoreStatus == .requiresApproval || model.loginStatus == .requiresApproval {
                    HStack {
                        Text("需要在系统设置中允许后台运行")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("打开设置") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }
            }
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            if let message = model.message ?? model.system?.conflict {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if model.system == nil {
                    Button("重新读取") { Task { await model.refresh() } }
                        .disabled(model.busy)
                }
            }

            if let message = model.restoreMessage {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let message = model.loginMessage {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            HStack(alignment: .top, spacing: 12) {
                Text("退出应用后计划仍然有效。重启时需要保持登录，未保存的文稿可能阻止重启。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.enabled {
                    Button("应用更改") { Task { await model.setEnabled(true) } }
                        .disabled(!editable || !model.hasChanges)
                }
            }
        }
        .padding(22)
        .frame(width: 420)
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
    }
}
