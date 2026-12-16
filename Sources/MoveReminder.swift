import Foundation
import UserNotifications

/// "Time to move" notification after an hour without steps, while the band is being worn.
extension BLEManager: UNUserNotificationCenterDelegate {
    static let inactivityLimit: TimeInterval = 60 * 60
    /// No reminders from 23:00 to 07:00.
    static let quietHours = (start: 23, end: 7)

    func setupMoveReminders() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                self?.addLog("Move reminders: notifications \(granted ? "allowed" : "NOT allowed — enable in System Settings → Notifications")")
            }
        }
        reminderTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkInactivity()
        }
    }

    func checkInactivity(now: Date = Date()) {
        guard remindersEnabled, qcReady, let worn = lastHeartbeat, now.timeIntervalSince(worn) < 300 else { return }
        let hour = Calendar.current.component(.hour, from: now)
        if hour >= Self.quietHours.start || hour < Self.quietHours.end { return }
        // Idle since the last step, or since the band connected if no step has been seen yet.
        let idleSince = max(lastStepAt ?? .distantPast, readySince ?? now)
        let sinceLastNudge = now.timeIntervalSince(max(idleSince, lastReminderAt ?? .distantPast))
        guard sinceLastNudge >= Self.inactivityLimit else { return }
        lastReminderAt = now
        let minutes = Int(now.timeIntervalSince(idleSince) / 60)
        let idle = minutes >= 120 ? "\(minutes / 60) hours" : "\(minutes) minutes"
        notify(title: "Time to move", body: "No steps in the last \(idle). Get up and walk for a few minutes.")
        addLog("Move reminder sent (idle \(minutes) min)")
    }

    func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // Show the banner even while the app is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
