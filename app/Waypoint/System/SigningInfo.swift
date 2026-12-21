import Foundation
import UserNotifications

/// When this install stops launching. Free Apple ID signing lasts 7 days; after that
/// iOS refuses to open the app until it's rebuilt and reinstalled from a Mac.
enum SigningInfo {
    /// ExpirationDate from embedded.mobileprovision (a CMS-signed plist; the XML is
    /// readable in the middle). Nil for App Store / TestFlight builds or the simulator.
    static let expiry: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    static var daysLeft: Int? {
        guard let expiry else { return nil }
        return Calendar.current.dateComponents([.day], from: .now, to: expiry).day
    }

    static var summary: String? {
        guard let expiry, let days = daysLeft else { return nil }
        let when = expiry.formatted(date: .abbreviated, time: .shortened)
        return days < 0 ? "Signature expired \(when)" : "App signature expires \(when) (\(days) day\(days == 1 ? "" : "s") left)"
    }

    /// Shown on the map when it's close.
    static var warning: String? {
        guard let days = daysLeft, days <= 1 else { return nil }
        return "Waypoint's signature runs out \(days <= 0 ? "today" : "tomorrow"). Reinstall it from the Mac or it won't open."
    }

    /// Local reminders the day before and 2 hours before. Asks for notification
    /// permission the first time.
    @discardableResult
    static func scheduleReminders() async -> String {
        guard let expiry else { return "No signing date found" }
        let center = UNUserNotificationCenter.current()
        let granted: Bool
        do {
            granted = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            LogStore.shared.append("[signing] notification permission error: \(error.localizedDescription)")
            return "Couldn't ask for notifications"
        }
        guard granted else {
            LogStore.shared.append("[signing] notifications not allowed")
            return "Notifications are off: Settings → Waypoint → Notifications"
        }
        var scheduled = 0
        center.removePendingNotificationRequests(withIdentifiers: ["sign-1d", "sign-2h"])
        for (id, offset, body) in [
            ("sign-1d", -24.0 * 3600, "Waypoint stops opening tomorrow. Reinstall it from the Mac to renew it for another 7 days."),
            ("sign-2h", -2.0 * 3600, "Waypoint stops opening in 2 hours. Reinstall it from the Mac to renew it."),
        ] {
            let fire = expiry.addingTimeInterval(offset)
            guard fire > .now else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Waypoint signature"
            content.body = body
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            let req = UNNotificationRequest(identifier: id, content: content,
                                            trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false))
            if (try? await center.add(req)) != nil { scheduled += 1 }
        }
        LogStore.shared.append("[signing] \(scheduled) reminder(s) scheduled before \(expiry)")
        return scheduled > 0 ? "Reminder set ✓" : "Too close to expiry for a reminder"
    }
}
