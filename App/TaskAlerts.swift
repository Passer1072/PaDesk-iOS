import SwiftUI
import UserNotifications

/// No chat text, project names or user identifiers on the lock screen.
final class TaskAlerts: NSObject, UNUserNotificationCenterDelegate {
    private static let delegate = TaskAlerts()
    @MainActor static func install() { UNUserNotificationCenter.current().delegate = delegate }

    @MainActor static func scope(_ desk: Desk) -> String {
        let host = desk.api.controlOrigin?.storageID ?? ""
        return "suite." + Crypto.digest(Data("\(host)|\(desk.user.id)|\(desk.me.id)".utf8))
    }

    @MainActor static func post(_ delta: TaskNoticeDelta, scope: String) {
        let prefs = UserDefaults.standard
        let decision = delta.decision && (prefs.object(forKey:scope+".ask") as? Bool ?? true)
        let result = delta.result && (prefs.object(forKey:scope+".result") as? Bool ?? true)
        guard decision || result else { return }
        let content = UNMutableNotificationContent()
        content.title = "PaDot"
        content.body = decision ? (result ? "有操作等你决定，也有任务返回了结果。" : "有操作等你决定。") : "有任务返回了结果。"
        let request = UNNotificationRequest(identifier:scope + (decision ? ".ask" : ".result"),content:content,trigger:nil)
        UNUserNotificationCenter.current().add(request,withCompletionHandler:nil)
    }

    static func clear(scope:String) {
        let identifiers = [scope+".ask",scope+".result"]
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers:identifiers)
        center.removeDeliveredNotifications(withIdentifiers:identifiers)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner,.list])
    }
}

struct TaskAlertOptions: View {
    @AppStorage private var ask: Bool
    @AppStorage private var result: Bool
    init(scope: String) {
        _ask = AppStorage(wrappedValue:true,scope+".ask")
        _result = AppStorage(wrappedValue:true,scope+".result")
    }
    var body: some View {
        Toggle("需要决定时提醒",isOn:$ask)
        Toggle("任务结束时提醒",isOn:$result)
    }
}
