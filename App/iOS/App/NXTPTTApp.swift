import SwiftUI
import UIKit
import UserNotifications
import EPTTCore

@main
struct NXTPTTApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var capture = ScreenCaptureWatcher()

    var body: some Scene {
        WindowGroup {
            RootView()
                .statusBarHidden(true)
                .environmentObject(AppModel.shared)
                .onOpenURL { url in AppModel.shared.openFromOutside(url.absoluteString) }
                // Nothing on screen when it isn't ours alone (PrivacyCover.swift).
                .overlay {
                    if scenePhase != .active || capture.isCaptured { PrivacyCover().transition(.identity) }
                }
        }
        .onChange(of: scenePhase) { phase in
            AppModel.shared.engine.setForeground(phase == .active)
            if phase == .active { AppModel.shared.engine.resume() }
            if phase == .background { AppModel.shared.engine.goingToBackground() }
            // Burn after reading: what was read goes as soon as the app leaves the screen.
            if phase == .background { MessageStore.shared.burnRead(in: nil) }
            // Timers don't run while iOS has the app suspended: catch up now.
            if phase == .active { MessageStore.shared.expire() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        NXAppearance.apply()
        // Start before anything else: a PushToTalk wake may be what launched us. (Not gated on
        // isProtectedDataAvailable: that is false whenever the phone is locked, exactly when a
        // wake arrives. Our keys and state are readable after the first unlock; before it, the
        // engine sees they can't be read and stays dormant.)
        AppModel.shared.start()
        // Received audio in the shared container stays out of backups: marked again at every
        // launch, for installs from before it was. Off the main thread; nothing waits on it.
        DispatchQueue.global(qos: .utility).async { RelayInbox.keepOutOfBackups() }
        application.registerForRemoteNotifications()
        UNUserNotificationCenter.current().delegate = self
        // Notification permission is asked for by RootView, once the person has a name.
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppModel.shared.engine.setDeviceToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NSLog("NXTPTT: remote notification registration failed: \(error.localizedDescription)")
    }

    /// Wake acknowledgements arrive as silent pushes carrying a HELLO (PROTOCOL.md §8.2).
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        if CloudRelay.isRelayNotification(userInfo) {
            AppModel.shared.engine.noteRelayAlert()
            AppModel.shared.engine.fetchRelay(force: true)
        } else {
            AppModel.shared.engine.handlePushPacket(userInfo)
        }
        // Leave a few seconds for hole punching before iOS may suspend us again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { completionHandler(.newData) }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// In the foreground a relayed message just plays; no banner needed.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let userInfo = notification.request.content.userInfo
        // A text or picture (ours, or the extension's for a relay copy): pop up with its sound,
        // unless its conversation is on screen. The app opens the relay copy either way.
        if let channel = userInfo["eptt.messages"] as? String {
            if CloudRelay.isRelayNotification(userInfo) {
                AppModel.shared.engine.noteRelayAlert()
                if let record = CloudRelay.recordName(inNotification: userInfo) {
                    AppModel.shared.engine.claimRelayed(record: record)
                } else {
                    AppModel.shared.engine.fetchRelay(force: true)
                }
            }
            Task { @MainActor in
                completionHandler(MessageStore.shared.shouldPresent(channel: channel) ? [.banner, .sound, .list] : [])
            }
            return
        }
        if CloudRelay.isRelayNotification(userInfo) {
            AppModel.shared.engine.noteRelayAlert()
            // The extension may already have turned it into a sound; on screen, play it live instead.
            if let record = CloudRelay.recordName(inNotification: userInfo) {
                AppModel.shared.engine.claimRelayed(record: record)
            } else {
                AppModel.shared.engine.fetchRelay(force: true)
            }
            completionHandler([])
        } else if APNsRequest.packet(fromPayload: userInfo) != nil {
            // A call alert push while on screen: the app shows its own banner; keep the sound.
            AppModel.shared.engine.handlePushPacket(userInfo)
            completionHandler([.sound, .list])
        } else {
            completionHandler([.banner, .sound])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        if let channel = content.userInfo["eptt.messages"] as? String {
            Task { @MainActor in
                AppModel.shared.tab = .messages
                MessageStore.shared.openRequest = channel
            }
        } else if content.threadIdentifier == "messages" {
            Task { @MainActor in AppModel.shared.tab = .messages }
        }
        // Tapping a voice message plays it in full (a notification sound stops at 30 s).
        if let record = CloudRelay.recordName(inNotification: response.notification.request.content.userInfo) {
            AppModel.shared.engine.replayRelayed(record: record)
        } else {
            AppModel.shared.engine.fetchRelay(force: true)
        }
        completionHandler()
    }
}

/// The one-time notification permission prompt (relayed voice messages and call alerts).
enum NotificationPermission {
    static func requestIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }
}
