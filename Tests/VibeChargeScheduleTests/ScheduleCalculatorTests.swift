import Foundation
import Testing
import VibeChargeCore
@testable import VibeChargeSchedule

@Suite("Recurrence")
struct RecurrenceTests {
    @Test func onceOccursExactlyAtStart() {
        let start = date(2026, 5, 4, 8, 0)
        let t = task(.once, start: start)
        #expect(ScheduleCalculator.nextOccurrence(of: t, after: start.addingTimeInterval(-3600), calendar: calendar()) == start)
        #expect(ScheduleCalculator.nextOccurrence(of: t, after: start, calendar: calendar()) == nil)
        #expect(ScheduleCalculator.occurrences(of: t, between: date(2026, 1, 1), and: date(2027, 1, 1), calendar: calendar()) == [start])
    }

    @Test func dailyKeepsTimeOfDayAndNeverPrecedesStart() {
        let t = task(.daily, start: date(2026, 5, 4, 8, 15))
        #expect(firstOccurrences(t, 3) == [[2026, 5, 4, 8, 15], [2026, 5, 5, 8, 15], [2026, 5, 6, 8, 15]])
        // Asking long before start still yields start first.
        #expect(ScheduleCalculator.nextOccurrence(of: t, after: date(2020, 1, 1), calendar: calendar()) == t.start)
        // Same day, after the time → next day.
        #expect(parts(ScheduleCalculator.nextOccurrence(of: t, after: date(2026, 6, 1, 9, 0), calendar: calendar())!) == [2026, 6, 2, 8, 15])
        // Same day, before the time → same day.
        #expect(parts(ScheduleCalculator.nextOccurrence(of: t, after: date(2026, 6, 1, 7, 0), calendar: calendar())!) == [2026, 6, 1, 8, 15])
    }

    @Test func occurrenceExactlyAtQueryDateIsNotNext() {
        let t = task(.daily, start: date(2026, 5, 4, 8, 0))
        let next = ScheduleCalculator.nextOccurrence(of: t, after: date(2026, 5, 5, 8, 0), calendar: calendar())
        #expect(parts(next!) == [2026, 5, 6, 8, 0])
    }

    @Test func weekdaysSkipWeekends() {
        // 2026-05-08 is a Friday.
        let start = date(2026, 5, 8, 7, 0)
        #expect(calendar().component(.weekday, from: start) == 6)
        let t = task(.weekdays, start: start)
        let occ = ScheduleCalculator.occurrences(of: t, between: start, and: date(2026, 5, 22, 23, 0), calendar: calendar())
        #expect(occ.count == 11) // Fri + 2 full weeks of Mon–Fri
        #expect(occ.allSatisfy { (2...6).contains(calendar().component(.weekday, from: $0)) })
        #expect(parts(occ[1]) == [2026, 5, 11, 7, 0]) // Monday after the start Friday
    }

    @Test func weeklyDefaultsToStartWeekday() {
        let start = date(2026, 5, 6, 20, 0) // Wednesday
        let t = task(.weekly, start: start)
        #expect(firstOccurrences(t, 3) == [[2026, 5, 6, 20, 0], [2026, 5, 13, 20, 0], [2026, 5, 20, 20, 0]])
    }

    @Test func weeklyMultipleDays() {
        // Start Tuesday 2026-05-05, run Mon + Wed + Sat: first run is Wed 05-06 (never before start).
        let t = task(.weekly, start: date(2026, 5, 5, 6, 30), weekdays: [2, 4, 7])
        #expect(firstOccurrences(t, 5) == [
            [2026, 5, 6, 6, 30], [2026, 5, 9, 6, 30], [2026, 5, 11, 6, 30], [2026, 5, 13, 6, 30], [2026, 5, 16, 6, 30],
        ])
    }

    @Test func biweeklyEveryOtherWeekFromStartWeek() {
        let t = task(.biweekly, start: date(2026, 5, 4, 9, 0)) // Monday
        #expect(firstOccurrences(t, 4) == [[2026, 5, 4, 9, 0], [2026, 5, 18, 9, 0], [2026, 6, 1, 9, 0], [2026, 6, 15, 9, 0]])
    }

    @Test func biweeklyMultipleDaysParity() {
        // Start Wednesday 2026-05-06, Mon + Fri: Fri of the start week, then Mon + Fri of every second week.
        let t = task(.biweekly, start: date(2026, 5, 6, 9, 0), weekdays: [2, 6])
        #expect(firstOccurrences(t, 5) == [
            [2026, 5, 8, 9, 0], [2026, 5, 18, 9, 0], [2026, 5, 22, 9, 0], [2026, 6, 1, 9, 0], [2026, 6, 5, 9, 0],
        ])
    }

    @Test func biweeklyParityDependsOnFirstWeekday() {
        // Start Monday 2026-05-04, Sun + Mon.
        let t = task(.biweekly, start: date(2026, 5, 4, 9, 0), weekdays: [1, 2])
        // Weeks start Monday: Sunday 05-10 is still in the start week.
        #expect(firstOccurrences(t, 3, cal: calendar(firstWeekday: 2)) == [[2026, 5, 4, 9, 0], [2026, 5, 10, 9, 0], [2026, 5, 18, 9, 0]])
        // Weeks start Sunday: Sunday 05-10 begins week 1 (skipped); week 2 starts Sunday 05-17.
        #expect(firstOccurrences(t, 3, cal: calendar(firstWeekday: 1)) == [[2026, 5, 4, 9, 0], [2026, 5, 17, 9, 0], [2026, 5, 18, 9, 0]])
    }

    @Test func biweeklyAcrossYearBoundary() {
        let t = task(.biweekly, start: date(2026, 12, 28, 9, 0)) // Monday
        #expect(firstOccurrences(t, 3) == [[2026, 12, 28, 9, 0], [2027, 1, 11, 9, 0], [2027, 1, 25, 9, 0]])
    }

    @Test func biweeklyAcrossDSTInBerlin() {
        let cal = calendar(berlin)
        let t = task(.biweekly, start: date(2026, 3, 16, 9, 0, zone: berlin)) // Monday; DST starts 2026-03-29
        #expect(firstOccurrences(t, 3, cal: cal, zone: berlin) == [[2026, 3, 16, 9, 0], [2026, 3, 30, 9, 0], [2026, 4, 13, 9, 0]])
    }

    @Test func biweeklyQueryFarAfterStartKeepsParity() {
        let t = task(.biweekly, start: date(2026, 1, 5, 9, 0)) // Monday
        // 2026-01-05 + 52 weeks = 2027-01-04 (even week, fires); query from 2027-01-05.
        let next = ScheduleCalculator.nextOccurrence(of: t, after: date(2027, 1, 5), calendar: calendar())
        #expect(parts(next!) == [2027, 1, 18, 9, 0])
    }

    @Test func monthlyClampsToLastDayWithoutDrift() {
        let t = task(.monthly, start: date(2026, 1, 31, 10, 0))
        #expect(firstOccurrences(t, 5) == [
            [2026, 1, 31, 10, 0], [2026, 2, 28, 10, 0], [2026, 3, 31, 10, 0], [2026, 4, 30, 10, 0], [2026, 5, 31, 10, 0],
        ])
    }

    @Test func monthlyLeapFebruary() {
        let t = task(.monthly, start: date(2027, 12, 30, 10, 0))
        #expect(firstOccurrences(t, 4) == [[2027, 12, 30, 10, 0], [2028, 1, 30, 10, 0], [2028, 2, 29, 10, 0], [2028, 3, 30, 10, 0]])
    }

    @Test func monthlyQueriedMidMonth() {
        let t = task(.monthly, start: date(2026, 1, 15, 3, 0))
        let next = ScheduleCalculator.nextOccurrence(of: t, after: date(2026, 7, 15, 3, 0), calendar: calendar())
        #expect(parts(next!) == [2026, 8, 15, 3, 0])
    }

    @Test func yearlyFeb29FallsBackToFeb28() {
        let t = task(.yearly, start: date(2028, 2, 29, 12, 0))
        #expect(firstOccurrences(t, 5) == [
            [2028, 2, 29, 12, 0], [2029, 2, 28, 12, 0], [2030, 2, 28, 12, 0], [2031, 2, 28, 12, 0], [2032, 2, 29, 12, 0],
        ])
    }

    @Test func yearlyRegularDate() {
        let t = task(.yearly, start: date(2026, 7, 4, 18, 0))
        #expect(firstOccurrences(t, 3) == [[2026, 7, 4, 18, 0], [2027, 7, 4, 18, 0], [2028, 7, 4, 18, 0]])
    }

    @Test func occurrencesBetweenIsInclusiveAndLimited() {
        let t = task(.daily, start: date(2026, 5, 1, 8, 0))
        let all = ScheduleCalculator.occurrences(of: t, between: date(2026, 5, 2, 8, 0), and: date(2026, 5, 4, 8, 0), calendar: calendar())
        #expect(all.map { parts($0) } == [[2026, 5, 2, 8, 0], [2026, 5, 3, 8, 0], [2026, 5, 4, 8, 0]])
        #expect(ScheduleCalculator.occurrences(of: t, between: date(2026, 5, 1), and: date(2026, 12, 31), calendar: calendar(), limit: 2).count == 2)
        #expect(ScheduleCalculator.occurrences(of: t, between: date(2026, 5, 4), and: date(2026, 5, 1), calendar: calendar()).isEmpty)
    }

    @Test func fractionalStartSecondsAreIgnored() {
        let start = date(2026, 5, 4, 8, 0).addingTimeInterval(0.6)
        let t = task(.daily, start: start)
        let first = ScheduleCalculator.nextOccurrence(of: t, after: date(2026, 5, 1), calendar: calendar())!
        #expect(first == date(2026, 5, 4, 8, 0))
        #expect(ScheduleCalculator.nextOccurrence(of: t, after: first, calendar: calendar()) == date(2026, 5, 5, 8, 0))
    }

    @Test func invalidWeekdaysFallBackToStartWeekdayInsteadOfHanging() {
        let t = task(.weekly, start: date(2026, 5, 6, 8, 0), weekdays: [0, 9])
        #expect(firstOccurrences(t, 2) == [[2026, 5, 6, 8, 0], [2026, 5, 13, 8, 0]])
    }
}

@Suite("Time zones and DST")
struct DSTTests {
    @Test func springForwardGapMovesForwardOneHourAndStillOccursOnce() {
        // New York: 2026-03-08 02:00 → 03:00. 02:30 does not exist that day.
        let cal = calendar(newYork)
        let t = task(.daily, start: date(2026, 3, 6, 2, 30))
        let occ = ScheduleCalculator.occurrences(of: t, between: date(2026, 3, 6), and: date(2026, 3, 10, 23, 0), calendar: cal)
        #expect(occ.map { parts($0) } == [
            [2026, 3, 6, 2, 30], [2026, 3, 7, 2, 30], [2026, 3, 8, 3, 30], [2026, 3, 9, 2, 30], [2026, 3, 10, 2, 30],
        ])
        // 03:30 EDT == 07:30 UTC.
        #expect(occ[2] == Date(timeIntervalSince1970: 1_772_955_000))
    }

    @Test func fallBackRepeatedHourUsesFirstInstanceOnce() {
        // New York: 2026-11-01 02:00 EDT → 01:00 EST; 01:30 happens twice.
        let cal = calendar(newYork)
        let t = task(.daily, start: date(2026, 10, 30, 1, 30))
        let occ = ScheduleCalculator.occurrences(of: t, between: date(2026, 10, 31), and: date(2026, 11, 2, 23, 0), calendar: cal)
        #expect(occ.count == 3)
        #expect(parts(occ[1]) == [2026, 11, 1, 1, 30])
        // First instance is EDT (UTC-4): 05:30 UTC.
        #expect(occ[1] == Date(timeIntervalSince1970: 1_793_511_000))
    }

    @Test func wallClockTimeIsKeptAcrossTransitions() {
        let cal = calendar(newYork)
        let t = task(.daily, start: date(2026, 3, 7, 9, 0))
        let occ = ScheduleCalculator.occurrences(of: t, between: date(2026, 3, 7), and: date(2026, 3, 9, 23, 0), calendar: cal)
        #expect(occ.map { parts($0) } == [[2026, 3, 7, 9, 0], [2026, 3, 8, 9, 0], [2026, 3, 9, 9, 0]])
        #expect(occ[1].timeIntervalSince(occ[0]) == 23 * 3600)
        #expect(occ[2].timeIntervalSince(occ[1]) == 24 * 3600)
    }

    @Test func berlinSpringForwardGap() {
        // Berlin: 2026-03-29 02:00 → 03:00.
        let cal = calendar(berlin)
        let t = task(.weekly, start: date(2026, 3, 22, 2, 30, zone: berlin))
        #expect(firstOccurrences(t, 3, cal: cal, zone: berlin) == [[2026, 3, 22, 2, 30], [2026, 3, 29, 3, 30], [2026, 4, 5, 2, 30]])
    }

    @Test func taskTimeZoneOverridesCalendarZone() {
        // Task is pinned to Berlin; the engine's calendar is New York.
        let t = task(.daily, start: date(2026, 6, 1, 7, 0, zone: berlin), zone: berlin)
        let next = ScheduleCalculator.nextOccurrence(of: t, after: date(2026, 6, 1, 8, 0, zone: berlin), calendar: calendar(newYork))!
        #expect(parts(next, zone: berlin) == [2026, 6, 2, 7, 0])
        // Without the pin the same instant is 01:00 in New York and keeps that wall time there.
        var unpinned = t; unpinned.timeZoneID = nil
        let n2 = ScheduleCalculator.nextOccurrence(of: unpinned, after: date(2026, 6, 1, 8, 0, zone: berlin), calendar: calendar(newYork))!
        #expect(parts(n2, zone: newYork) == [2026, 6, 2, 1, 0])
    }

    @Test func dailyAcrossBerlinFallBack() {
        // Berlin: 2026-10-25 03:00 CEST → 02:00 CET; 02:30 occurs twice, the first (CEST) is used.
        let cal = calendar(berlin)
        let t = task(.daily, start: date(2026, 10, 24, 2, 30, zone: berlin))
        let occ = ScheduleCalculator.occurrences(of: t, between: date(2026, 10, 24, zone: berlin), and: date(2026, 10, 26, 23, 0, zone: berlin), calendar: cal)
        #expect(occ.map { parts($0, zone: berlin) } == [[2026, 10, 24, 2, 30], [2026, 10, 25, 2, 30], [2026, 10, 26, 2, 30]])
        #expect(occ[1] == Date(timeIntervalSince1970: 1_792_888_200)) // 00:30 UTC (CEST, UTC+2)
    }
}
