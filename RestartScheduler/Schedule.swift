import Foundation

enum RepeatDays: String, CaseIterable, Identifiable {
    case daily = "MTWRFSU", weekdays = "MTWRF", weekend = "SU"
    case monday = "M", tuesday = "T", wednesday = "W", thursday = "R"
    case friday = "F", saturday = "S", sunday = "U"

    var id: Self { self }

    fileprivate static let week = Array("MTWRFSU")

    func includes(weekday: Int) -> Bool {
        (1...7).contains(weekday) && rawValue.contains(Self.week[(weekday + 5) % 7])
    }

    var previousDays: String {
        String(Self.week.indices.filter { rawValue.contains(Self.week[($0 + 1) % 7]) }
            .map { Self.week[$0] })
    }

    var title: String {
        switch self {
        case .daily: "每天"
        case .weekdays: "工作日"
        case .weekend: "周末"
        case .monday: "每周一"
        case .tuesday: "每周二"
        case .wednesday: "每周三"
        case .thursday: "每周四"
        case .friday: "每周五"
        case .saturday: "每周六"
        case .sunday: "每周日"
        }
    }

    fileprivate static func code(for label: String) -> String? {
        let labels = [
            "every day": "MTWRFSU", "weekdays only": "MTWRF", "weekends only": "SU",
            "monday": "M", "tuesday": "T", "wednesday": "W", "thursday": "R",
            "friday": "F", "saturday": "S", "sunday": "U"
        ]
        if let code = labels[label.lowercased()] { return code }
        let matches = week.filter { label.uppercased().contains($0) }
        guard !matches.isEmpty, matches.count == label.count else { return nil }
        return String(matches)
    }
}

struct RestartRule: Equatable {
    let days: RepeatDays
    let hour: Int
    let minute: Int

    var time: String { String(format: "%02d:%02d", hour, minute) }
    var title: String { "\(days.title) \(time)" }
    var arguments: [String] { ["restart", days.rawValue, time + ":00"] }

    func next(after now: Date, calendar: Calendar = .current) -> Date? {
        var candidate = now
        let clock = DateComponents(hour: hour, minute: minute, second: 0)
        for _ in 0..<8 {
            guard let date = calendar.nextDate(after: candidate, matching: clock,
                                               matchingPolicy: .nextTimePreservingSmallerComponents) else {
                return nil
            }
            if days.includes(weekday: calendar.component(.weekday, from: date)) { return date }
            candidate = date
        }
        return nil
    }

    var wake: PowerEvent {
        let minutes = hour * 60 + minute - 1
        return PowerEvent(type: "wake", days: minutes < 0 ? days.previousDays : days.rawValue,
                          minutes: (minutes + 1440) % 1440)
    }
}

struct PowerEvent: Codable, Equatable, Sendable {
    let type: String
    let days: String
    let minutes: Int

    var time: String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
    var arguments: [String] {
        [type == "wakepoweron" ? "wakeorpoweron" : type, days, time + ":00"]
    }
}

struct PowerSchedule: Equatable {
    let lines: [String]
    let powerOn: PowerEvent?
    let usesStoredWakeDays: Bool
    let scheduledRestarts: [ScheduledRestart]

    init(output: String, storedPowerOn: PowerEvent? = nil) {
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        scheduledRestarts = Self.readScheduledRestarts(from: lines)
        if let start = lines.firstIndex(of: "Repeating power events:") {
            self.lines = Array(lines.dropFirst(start + 1)
                .prefix { $0 != "Scheduled power events:" }.filter { !$0.isEmpty })
        } else {
            self.lines = []
        }
        let wakeLine = self.lines.first { line in
            ["wake", "poweron", "wakepoweron", "wakeorpoweron"].contains {
                line.hasPrefix($0 + " at ")
            }
        }
        usesStoredWakeDays = wakeLine?.lowercased().hasSuffix(" some days") == true
        powerOn = wakeLine.flatMap { Self.event(from: $0, fallback: storedPowerOn) }
    }

    struct ScheduledRestart: Equatable {
        let date: Date
        let owner: String
    }

    func nextRestart(after now: Date, intervalActive: Bool) -> Date? {
        let future = scheduledRestarts.filter { $0.date > now }
        var dates: [Date] = []
        if intervalActive,
           let next = future.filter({ $0.owner == IntervalSchedule.label + ".restart" }).map(\.date).min() {
            dates.append(next)
        }
        if restart, let next = future.filter({ $0.owner == "Repeating" }).map(\.date).min()
            ?? restartRule?.next(after: now) {
            dates.append(next)
        }
        return dates.min()
    }

    private static func readScheduledRestarts(from lines: [String]) -> [ScheduledRestart] {
        guard let start = lines.firstIndex(of: "Scheduled power events:") else { return [] }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.isLenient = false
        return lines.dropFirst(start + 1).compactMap { line in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 7, columns[1] == "restart", columns[2] == "at", columns[5] == "by",
                  let year = columns[3].split(separator: "/").last else { return nil }
            formatter.dateFormat = year.count == 4 ? "MM/dd/yyyy HH:mm:ss" : "MM/dd/yy HH:mm:ss"
            guard let date = formatter.date(from: "\(columns[3]) \(columns[4])") else { return nil }
            let owner = columns[6].trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            return ScheduledRestart(date: date, owner: owner)
        }
    }

    var restart: Bool { lines.contains { $0.hasPrefix("restart at ") } }

    var restartRule: RestartRule? {
        guard let line = lines.first(where: { $0.hasPrefix("restart at ") }),
              let event = Self.event(from: line),
              let days = RepeatDays(rawValue: event.days) else { return nil }
        return RestartRule(days: days, hour: event.minutes / 60, minute: event.minutes % 60)
    }

    var conflict: String? {
        let wakeTypes = ["wake", "poweron", "wakepoweron", "wakeorpoweron"]
        for line in lines where !line.hasPrefix("restart at ") {
            guard let type = line.split(separator: " ").first.map(String.init),
                  wakeTypes.contains(type) else {
                return "系统已有其他重复电源计划。请先在终端用 pmset -g sched 查看。"
            }
            guard powerOn != nil else {
                return "系统已有一条日期组合无法识别的唤醒计划。请在终端管理这两条计划。"
            }
        }
        return nil
    }

    func arguments(for rule: RestartRule?, wake: PowerEvent? = nil,
                   replacingWake ownedWake: PowerEvent? = nil) throws -> [String] {
        if let conflict { throw ScheduleError.message(conflict) }
        let externalWake = powerOn == ownedWake ? nil : powerOn
        if externalWake != nil && wake != nil {
            throw ScheduleError.message("系统已有重复唤醒或开机计划，无法同时设置提前唤醒。")
        }
        let events = ((wake ?? externalWake)?.arguments ?? []) + (rule?.arguments ?? [])
        return ["repeat"] + (events.isEmpty ? ["cancel"] : events)
    }

    private static func event(from line: String, fallback: PowerEvent? = nil) -> PowerEvent? {
        let pattern = #"^(\w+)\s+at\s+(\d{1,2}):(\d{2})\s*(AM|PM)?\s+(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            return nil
        }
        func field(_ index: Int) -> String {
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }

        guard var hour = Int(field(2)), let minute = Int(field(3)), (0..<60).contains(minute) else {
            return nil
        }
        switch field(4).uppercased() {
        case "AM", "PM":
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (field(4).uppercased() == "PM" ? 12 : 0)
        default:
            guard (0..<24).contains(hour) else { return nil }
        }
        let type = field(1) == "wakeorpoweron" ? "wakepoweron" : field(1)
        let minutes = hour * 60 + minute
        if let days = RepeatDays.code(for: field(5)) {
            return PowerEvent(type: type, days: days, minutes: minutes)
        }
        guard field(5).lowercased() == "some days",
              let fallback, fallback.type == type, fallback.minutes == minutes else { return nil }
        return fallback
    }
}

enum ScheduleError: LocalizedError {
    case cancelled
    case message(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: "已取消管理员授权。"
        case .message(let message): message
        }
    }
}

enum SystemSchedule {
    private static let autoWakePath = "/Library/Preferences/SystemConfiguration/com.apple.AutoWake.plist"

    static func read() throws -> PowerSchedule {
        let output = try run("/usr/bin/pmset", ["-g", "sched"])
        let schedule = PowerSchedule(output: output)
        guard schedule.usesStoredWakeDays,
              let data = try? Data(contentsOf: URL(fileURLWithPath: autoWakePath)),
              let plist = try? PropertyListDecoder().decode(AutoWakePreferences.self, from: data),
              let entry = plist.RepeatingPowerOn else { return schedule }
        return PowerSchedule(output: output, storedPowerOn: entry.event)
    }

    static func write(_ rule: RestartRule?, wake: PowerEvent? = nil, replacing current: PowerSchedule,
                      ownedWake: PowerEvent? = nil) throws -> PowerSchedule {
        let command = try shellCommand(for: rule, wake: wake, replacing: current, ownedWake: ownedWake)
        try authorize(command)

        let updated = try read()
        let expectedWake = wake ?? (current.powerOn == ownedWake ? nil : current.powerOn)
        guard updated.restartRule == rule, updated.restart == (rule != nil),
              updated.powerOn == expectedWake else {
            throw ScheduleError.message("系统返回的计划与所选设置不同，请检查当前状态。")
        }
        return updated
    }

    static func authorize(_ command: String) throws {
        let script = """
            use scripting additions

            on run argv
                try
                    do shell script (item 1 of argv) with administrator privileges
                on error detail number code
                    if code is -128 then return "cancelled"
                    if code is 73 then return "changed"
                    error detail number code
                end try
                return "ok"
            end run
            """
        switch try run("/usr/bin/osascript", ["-e", script, "--", command])
            .trimmingCharacters(in: .whitespacesAndNewlines) {
        case "cancelled": throw ScheduleError.cancelled
        case "changed": throw ScheduleError.message("授权期间系统计划已变化。已重新读取，请再试一次。")
        case "ok": break
        default: throw ScheduleError.message("系统未确认计划修改。")
        }

    }

    static func shellCommand(for rule: RestartRule?, wake: PowerEvent? = nil,
                             replacing current: PowerSchedule, ownedWake: PowerEvent? = nil) throws -> String {
        let arguments = try current.arguments(for: rule, wake: wake, replacingWake: ownedWake)
            .map(quote).joined(separator: " ")
        let expected = quote(current.lines.joined(separator: "\n"))
        // Compare only the repeating section. One-shot events can come and go independently.
        let section = #"/^Repeating power events:$/ { found = 1; next } /^Scheduled power events:$/ { exit } found && NF { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); print }"#
        var verifyWakeDays = ""
        if current.usesStoredWakeDays, let wake = current.powerOn {
            let days = RepeatDays.week.enumerated().reduce(0) { mask, day in
                wake.days.contains(day.element) ? mask | (1 << day.offset) : mask
            }
            verifyWakeDays = """
                days=$(/usr/bin/plutil -extract RepeatingPowerOn.weekdays raw \(quote(autoWakePath))) || exit 73
                if [ "$days" != \(quote(String(days))) ]; then exit 73; fi
                """
        }
        return """
            output=$(/usr/bin/env LC_ALL=C /usr/bin/pmset -g sched) || exit $?
            repeating=$(/usr/bin/printf '%s\n' "$output" | /usr/bin/awk \(quote(section))) || exit $?
            if [ "$repeating" != \(expected) ]; then exit 73; fi
            \(verifyWakeDays)
            /usr/bin/pmset \(arguments)
            """
    }

    private struct AutoWakePreferences: Decodable {
        let RepeatingPowerOn: Entry?

        struct Entry: Decodable {
            let eventtype: String
            let time: Int
            let weekdays: Int

            var event: PowerEvent? {
                guard (1...127).contains(weekdays), (0..<1440).contains(time) else { return nil }
                let days = String(RepeatDays.week.enumerated()
                    .filter { weekdays & (1 << $0.offset) != 0 }.map(\.element))
                return PowerEvent(type: eventtype, days: days, minutes: time)
            }
        }
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ScheduleError.message(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}
