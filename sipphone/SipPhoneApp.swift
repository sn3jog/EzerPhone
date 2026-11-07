import SwiftUI

@main
struct SipPhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings = SipSettings.shared
    @StateObject private var linphone = LinphoneManager.shared
    @StateObject private var coordinator = AppCoordinator.shared
    @StateObject private var theme = AppTheme.shared

    init() {
        // On iOS 15 a List can't hide its own background, so clear it for every table.
        if #unavailable(iOS 16.0) {
            UITableView.appearance().backgroundColor = .clear
            UITableViewCell.appearance().backgroundColor = .clear
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // The drawn look is parchment and ink only (a dark appearance would turn every
                // system surface against it); the classic looks choose their own scheme.
                .preferredColorScheme(theme.choice.colorScheme)
                .tint(Ink.accent)
                .environmentObject(settings)
                .environmentObject(linphone)
                .environmentObject(coordinator)
                .onAppear { coordinator.start() }
                .onOpenURL { ProvisioningService.shared.handle(url: $0) }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    coordinator.appWillEnterForeground()
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Ensure the CallKit provider exists from process launch, so it can
        // report calls even if the app was launched in the background.
        _ = CallKitManager.shared
        // The coordinator wires incoming INVITEs to CallKit, and a push has to be able to
        // launch the app with no UI, so neither can wait for the first view to appear.
        _ = AppCoordinator.shared
        PushService.shared.start()
        return true
    }
}
