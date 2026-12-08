import AppKit
import ServiceManagement
import SwiftUI

@main
struct RestartSchedulerEntry {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--restore-agent" {
            AppRestoreAgent.run()
        } else {
            RestartSchedulerApp.main()
        }
    }
}

struct RestartSchedulerApp: App {
    @NSApplicationDelegateAdaptor(RestartStatusItem.self) private var statusItem

    var body: some Scene {
        Window("定时重启", id: "schedule") {
            ScheduleView(statusItem: statusItem)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

@MainActor
final class RestartStatusItem: NSObject, NSApplicationDelegate {
    private var openSchedule: (() -> Void)?
    private var item: NSStatusItem?

    func install(openSchedule: @escaping () -> Void) {
        self.openSchedule = openSchedule
        guard item == nil else { return }
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "RestartScheduler"
        let symbol = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "定时重启菜单")
        symbol?.isTemplate = true
        statusItem.button?.image = symbol
        statusItem.button?.toolTip = "定时重启"
        statusItem.button?.setAccessibilityLabel("定时重启菜单")

        let menu = NSMenu()
        let open = NSMenuItem(title: "打开定时重启…", action: #selector(showSchedule), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出定时重启", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApplication.shared
        menu.addItem(quit)
        statusItem.menu = menu
        statusItem.isVisible = true
        item = statusItem
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc private func showSchedule() {
        openSchedule?()
        NSApplication.shared.activate()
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
    @Published var days: RepeatDays {
        didSet { UserDefaults.standard.set(days.rawValue, forKey: "selectedDays") }
    }
    @Published var intervalMode = false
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
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let (state, intervalState) = try await Task.detached {
                try (SystemSchedule.read(), IntervalSchedule.read())
            }.value
            let changed = system != state || interval != intervalState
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

    func setEnabled(_ enabled: Bool) async {
        guard !busy, let snapshot = system else { return }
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
                            updateSelection: snapshot != state || intervalSnapshot != stateInterval)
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
    let statusItem: RestartStatusItem
    @StateObject private var model = ScheduleModel()
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

    private var editable: Bool {
        !model.busy && model.system != nil && model.system?.conflict == nil
    }

    private var statusTitle: String {
        if model.enabled { return "已启用" }
        if model.system != nil { return "未启用" }
        return model.busy ? "正在读取" : "状态未知"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 13) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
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

                if model.restoreStatus == .requiresApproval {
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
        .onAppear { statusItem.install { [openWindow] in openWindow(id: "schedule") } }
        .task { await model.refresh() }
        .onChange(of: scenePhase) {
            if scenePhase == .active { Task { await model.refresh() } }
        }
    }
}
