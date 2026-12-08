import CryptoKit
import Foundation

struct IntervalPlan: Equatable, Sendable {
    let anchor: String
    let days: Int
    let time: String
    let wake: Bool

    var title: String { "每隔 \(days) 天 \(time)" }
    var valid: Bool {
        (1...365).contains(days)
            && anchor.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
            && time.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil
    }

    static func new(days: Int, time: String, wake: Bool, now: Date = .now) -> Self {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.startOfDay(for: now)
        let formatter = dayFormatter(calendar)
        let today = Self(anchor: formatter.string(from: date), days: days, time: time, wake: wake)
        let earliest = now.addingTimeInterval(120)
        if let first = today.occurrence(on: date), first > earliest { return today }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: date) ?? date
        return Self(anchor: formatter.string(from: tomorrow), days: days, time: time, wake: wake)
    }

    func occurrence(on date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> Date? {
        guard valid, let firstDay = Self.dayFormatter(calendar).date(from: anchor) else { return nil }
        let day = calendar.startOfDay(for: date)
        guard let difference = calendar.dateComponents([.day], from: firstDay, to: day).day,
              difference >= 0, difference % days == 0 else { return nil }
        let parts = time.split(separator: ":").compactMap { Int($0) }
        return calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: day,
                             matchingPolicy: .nextTimePreservingSmallerComponents)
    }

    private static func dayFormatter(_ calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    var environment: [String: String] {
        ["RS_DATE": anchor, "RS_DAYS": String(days), "RS_TIME": time, "RS_WAKE": wake ? "1" : "0"]
    }
}

struct IntervalSchedule: Equatable, Sendable {
    static let label = "local.restart-scheduler.interval"
    static let path = "/Library/LaunchDaemons/\(label).plist"

    let plan: IntervalPlan
    let usesCurrentWorker: Bool
    private let fingerprint: String

    static func read() throws -> Self? {
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: path)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["Label"] as? String == label,
              let env = plist["EnvironmentVariables"] as? [String: String],
              let anchor = env["RS_DATE"], let days = env["RS_DAYS"].flatMap(Int.init),
              let time = env["RS_TIME"], let wake = env["RS_WAKE"], wake == "0" || wake == "1"
        else { throw ScheduleError.message("无法识别已安装的间隔计划。") }
        let plan = IntervalPlan(anchor: anchor, days: days, time: time, wake: wake == "1")
        guard plan.valid else { throw ScheduleError.message("间隔计划数据无效。") }
        return Self(plan: plan,
                    usesCurrentWorker: plist["ProgramArguments"] as? [String] == ["/bin/sh", "-c", worker],
                    fingerprint: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    static func write(_ plan: IntervalPlan?, replacing current: Self?) throws -> Self? {
        try SystemSchedule.authorize(command(for: plan, replacing: current))
        let actual = try read()
        guard actual?.plan == plan, plan == nil || actual?.usesCurrentWorker == true else {
            throw ScheduleError.message("系统未确认间隔计划修改。")
        }
        return actual
    }

    static func command(for plan: IntervalPlan?, replacing current: Self?) throws -> String {
        let quote = SystemSchedule.quote
        var prepare = ""
        if let plan {
            guard plan.valid else { throw ScheduleError.message("间隔计划数据无效。") }
            let plist: [String: Any] = [
                "Label": label, "ProgramArguments": ["/bin/sh", "-c", worker],
                "EnvironmentVariables": plan.environment, "RunAtLoad": true, "StartInterval": 300,
                "StandardErrorPath": "/var/log/\(label).log"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let env = plan.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\(quote($0.value))" }
                .joined(separator: " ")
            prepare = """
                /usr/bin/printf '%s' \(quote(data.base64EncodedString())) | /usr/bin/base64 -D > "$staged" || exit 1
                /bin/chmod 644 "$staged" || exit 1
                /usr/bin/env \(env) /bin/sh -c \(quote(worker)) || exit 1
                /bin/mv -f "$staged" "$config" || exit 1
                /bin/launchctl bootstrap system "$config" || exit 1
                """
        } else {
            prepare = #"/bin/rm -f "$config" || exit 1"#
        }

        return """
            config=\(quote(path))
            service=\(quote("system/" + label))
            if [ -e "$config" ]; then
                checksum=$(/usr/bin/shasum -a 256 "$config") || exit 1
                [ "${checksum%% *}" = \(quote(current?.fingerprint ?? "")) ] || exit 73
            else
                [ -z \(quote(current?.fingerprint ?? "")) ] || exit 73
            fi
            staged=$(/usr/bin/mktemp "${config}.stage.XXXXXX") || exit 1
            backup=$(/usr/bin/mktemp "${config}.backup.XXXXXX") || { /bin/rm -f "$staged"; exit 1; }
            if [ -e "$config" ]; then
                /bin/cp -p "$config" "$backup" || { /bin/rm -f "$staged" "$backup"; exit 1; }
            fi
            restore() {
                status=$?
                if [ "$status" -ne 0 ]; then
                    /bin/launchctl bootout "$service" 2>/dev/null || :
                    /bin/sh -c \(quote(worker)) interval clear || :
                    if [ -s "$backup" ]; then
                        /bin/mv -f "$backup" "$config"
                        /bin/launchctl bootstrap system "$config" || :
                    else
                        /bin/rm -f "$config"
                    fi
                fi
                /bin/rm -f "$staged" "$backup"
                exit "$status"
            }
            if /bin/launchctl print "$service" >/dev/null 2>&1; then
                /bin/launchctl bootout "$service" || { /bin/rm -f "$staged" "$backup"; exit 1; }
            fi
            trap restore EXIT
            /bin/sh -c \(quote(worker)) interval clear || exit 1
            \(prepare)
            """
    }

    // The installed job contains only this script and fixed, validated configuration values.
    // Its one-shot events have dedicated owner labels for selective cancellation.
    static let worker = #"""
        export LC_ALL=C
        restart_owner=local.restart-scheduler.interval.restart
        wake_owner=local.restart-scheduler.interval.wake

        read_events() {
            output=$(/usr/bin/pmset -g sched) || return 1
            /usr/bin/printf '%s\n' "$output" | /usr/bin/awk -v restart="$restart_owner" -v wake="$wake_owner" '
                $3 == "at" && $6 == "by" {
                    owner=$7; gsub(/\047/, "", owner)
                    if (($2 == "restart" && owner == restart) || ($2 == "wake" && owner == wake)) {
                        if (split($4, date, "/") == 3)
                            printf "%s %02d/%02d/%02d %s %s\n", $2, date[1], date[2], date[3] % 100, $5, owner
                    }
                }'
        }

        cancel_event() {
            /usr/bin/pmset schedule cancel "$1" "$2 $3" "$4" 2>/dev/null && return 0
            # Some macOS versions remove every duplicate with the first cancellation.
            remaining=$(read_events) || return 1
            ! /usr/bin/printf '%s\n' "$remaining" | /usr/bin/grep -Fxq "$1 $2 $3 $4"
        }

        events=$(read_events) || exit 1

        if [ "${1-}" = clear ]; then
            [ -z "$events" ] && exit 0
            failed=0
            while read -r kind day time owner; do
                cancel_event "$kind" "$day" "$time" "$owner" || failed=1
            done <<EVENTS
        $events
        EVENTS
            exit "$failed"
        fi

        # Use UTC only for counting civil days. Convert each chosen day and local time
        # to an epoch independently so a daylight-saving change doesn't shift the clock time.
        now=$(/bin/date +%s) || exit 1
        today=$(/bin/date +%F) || exit 1
        base=$(/bin/date -ju -f '%Y-%m-%d %H:%M:%S' "$RS_DATE 00:00:00" +%s) || exit 1
        current=$(/bin/date -ju -f '%Y-%m-%d %H:%M:%S' "$today 00:00:00" +%s) || exit 1
        count=$(( (current - base) / 86400 ))
        index=0
        [ "$count" -le 0 ] || index=$(( count / RS_DAYS ))

        ensure_event() {
            when=$(/bin/date -r "$2" '+%m/%d/%y %H:%M:%S') || return 1
            desired="$desired
        $1 $when $3"
            if ! /usr/bin/printf '%s\n' "$events" | /usr/bin/grep -Fxq "$1 $when $3"; then
                /usr/bin/pmset schedule "$1" "$when" "$3"
            fi
        }

        desired=
        wanted=0
        while [ "$wanted" -lt 2 ]; do
            day=$(/bin/date -ur "$((base + index * RS_DAYS * 86400))" +%F) || exit 1
            epoch=$(/bin/date -j -f '%Y-%m-%d %H:%M:%S' "$day $RS_TIME:00" +%s) || exit 1
            index=$((index + 1))
            [ "$epoch" -gt "$((now + 90))" ] || continue
            if [ "$RS_WAKE" = 1 ]; then
                ensure_event wake "$((epoch - 60))" "$wake_owner" || exit 1
            fi
            ensure_event restart "$epoch" "$restart_owner" || exit 1
            wanted=$((wanted + 1))
        done

        # Keep imminent events and replace future dates that moved with a time-zone change.
        if [ -n "$events" ]; then
            failed=0
            while read -r kind day time owner; do
                /usr/bin/printf '%s\n' "$desired" | /usr/bin/grep -Fxq "$kind $day $time $owner" && continue
                epoch=$(/bin/date -j -f '%m/%d/%y %H:%M:%S' "$day $time" +%s) || { failed=1; continue; }
                [ "$epoch" -gt "$((now + 90))" ] || continue
                cancel_event "$kind" "$day" "$time" "$owner" || failed=1
            done <<EVENTS
        $events
        EVENTS
            exit "$failed"
        fi
        """#
}
