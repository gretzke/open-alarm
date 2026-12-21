import Foundation

enum BridgeDateCalculator {

    struct Result {
        var bridgeDates: [Date]        // 5 dates, ordered by fire time
        var restoreAnchorDate: Date
    }

    /// Compute 5 bridge alarm fire dates for an override on a repeating alarm.
    ///
    /// - Parameters:
    ///   - hour: The alarm's canonical hour
    ///   - minute: The alarm's canonical minute
    ///   - repeatDays: The alarm's repeat weekdays (must not be empty)
    ///   - overrideKind: `.skipNext` or `.modifyNext`
    ///   - modifiedTime: For `.modifyNext`, the new (hour, minute). Ignored for `.skipNext`.
    ///   - referenceDate: The current date (used to find "next" occurrences)
    ///   - calendar: Calendar for date math
    static func bridgeDates(
        hour: Int,
        minute: Int,
        repeatDays: [AlarmWeekday],
        overrideKind: OverrideKind,
        modifiedTime: (hour: Int, minute: Int)?,
        referenceDate: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Result {
        precondition(!repeatDays.isEmpty, "Override requires a repeating alarm")

        let windowSize = SchedulingConstants.bridgeWindowSize
        let neededOccurrences = overrideKind == .skipNext ? windowSize + 1 : windowSize
        let occurrences = nextOccurrences(
            count: neededOccurrences,
            hour: hour, minute: minute,
            repeatDays: repeatDays,
            after: referenceDate.addingTimeInterval(1),
            calendar: calendar
        )

        let firstOccurrence = occurrences[0]
        var bridgeDates: [Date]
        var restoreAnchorDate: Date

        switch overrideKind {
        case .skipNext:
            bridgeDates = Array(occurrences[1...windowSize])
            restoreAnchorDate = firstOccurrence

        case .modifyNext:
            guard let modifiedTime else {
                preconditionFailure("modifyNext requires modifiedTime")
            }
            let modifiedDate = modifiedBridgeDate(
                onOrAfter: firstOccurrence,
                modifiedTime: modifiedTime,
                referenceDate: referenceDate,
                calendar: calendar
            )

            bridgeDates = [modifiedDate] + Array(occurrences[1..<windowSize])
            restoreAnchorDate = max(firstOccurrence, modifiedDate)
        }

        return Result(bridgeDates: bridgeDates, restoreAnchorDate: restoreAnchorDate)
    }

    /// Rebuild an existing override without moving its modified occurrence to another day.
    static func rebuiltBridgeDates(
        hour: Int, minute: Int, repeatDays: [AlarmWeekday], override: OverrideState,
        nextTriggerOverrideDate: Date?, referenceDate: Date, calendar: Calendar = .autoupdatingCurrent
    ) -> [Date] {
        precondition(!repeatDays.isEmpty, "Override requires a repeating alarm")
        var dates: [Date] = []
        if override.kind == .modifyNext, let modified = nextTriggerOverrideDate, modified > referenceDate {
            dates.append(modified)
        }
        dates += nextOccurrences(
            count: SchedulingConstants.bridgeWindowSize - dates.count,
            hour: hour, minute: minute, repeatDays: repeatDays,
            after: max(referenceDate, override.restoreAnchorDate), calendar: calendar
        )
        return dates
    }

    private static func modifiedBridgeDate(
        onOrAfter firstOccurrence: Date,
        modifiedTime: (hour: Int, minute: Int),
        referenceDate: Date,
        calendar: Calendar
    ) -> Date {
        var modifiedComponents = calendar.dateComponents([.year, .month, .day], from: firstOccurrence)
        modifiedComponents.hour = modifiedTime.hour
        modifiedComponents.minute = modifiedTime.minute
        modifiedComponents.second = 0

        // `date(from:)` can fail for nonexistent wall-clock times (DST
        // spring-forward gap). Fall back to the first valid moment at/after
        // the requested time on that day instead of crashing.
        let sameDayDate: Date
        if let direct = calendar.date(from: modifiedComponents) {
            sameDayDate = direct
        } else {
            var matching = DateComponents()
            matching.hour = modifiedTime.hour
            matching.minute = modifiedTime.minute
            matching.second = 0
            let dayStart = calendar.startOfDay(for: firstOccurrence)
            sameDayDate = calendar.nextDate(
                after: dayStart,
                matching: matching,
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
            ) ?? firstOccurrence
        }

        guard sameDayDate <= referenceDate else {
            return sameDayDate
        }

        var matching = DateComponents()
        matching.hour = modifiedTime.hour
        matching.minute = modifiedTime.minute
        matching.second = 0
        return calendar.nextDate(
            after: referenceDate,
            matching: matching,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ) ?? sameDayDate
    }

    private static func nextOccurrences(
        count: Int,
        hour: Int,
        minute: Int,
        repeatDays: [AlarmWeekday],
        after referenceDate: Date,
        calendar: Calendar
    ) -> [Date] {
        var dates: [Date] = []

        // Matching weekday and time together can skip a spring-forward Sunday.
        // Resolve the time on each date so the gap does not shift later weeks.
        func occurrence(daysFrom date: Date, offset: Int) -> Date? {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)) else {
                return nil
            }
            return calendar.date(
                bySettingHour: hour, minute: minute, second: 0, of: day,
                matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward
            )
        }

        let startWeekday = calendar.component(.weekday, from: referenceDate)
        var nextPerDay: [(weekday: AlarmWeekday, date: Date)] = repeatDays.compactMap { weekday in
            let offset = (weekday.rawValue - startWeekday + 7) % 7
            guard let candidate = occurrence(daysFrom: referenceDate, offset: offset) else { return nil }
            if candidate > referenceDate { return (weekday, candidate) }
            guard let nextWeek = occurrence(daysFrom: candidate, offset: 7) else { return nil }
            return (weekday, nextWeek)
        }

        while dates.count < count {
            guard let minIndex = nextPerDay.indices.min(by: { nextPerDay[$0].date < nextPerDay[$1].date }) else {
                break
            }

            let earliest = nextPerDay[minIndex]
            dates.append(earliest.date)

            if let nextWeek = occurrence(daysFrom: earliest.date, offset: 7) {
                nextPerDay[minIndex] = (earliest.weekday, nextWeek)
            } else {
                nextPerDay.remove(at: minIndex)
            }
        }

        return dates
    }
}
