import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let cfg = UISceneConfiguration(name: "External Stage", sessionRole: connectingSceneSession.role)
            cfg.delegateClass = ExternalSceneDelegate.self
            return cfg
        }
        let cfg = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        cfg.delegateClass = MainSceneDelegate.self
        return cfg
    }
}

final class MainSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let win = UIWindow(windowScene: windowScene)
        win.rootViewController = UIHostingController(rootView: RootCoordinatorView(store: PresentationStore.shared))
        win.makeKeyAndVisible()
        self.window = win
    }
}

/// Automatically invoked by iPadOS whenever an HDMI projector or AirPlay extended display connects!
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let win = UIWindow(windowScene: windowScene)
        win.rootViewController = UIHostingController(rootView: ExternalStageView(store: PresentationStore.shared))
        win.isHidden = false
        self.window = win
        Task { @MainActor in
            PresentationStore.shared.hasExternalDisplay = true
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window = nil
        Task { @MainActor in
            PresentationStore.shared.hasExternalDisplay = false
        }
    }
}

struct RootCoordinatorView: View {
    @ObservedObject var store: PresentationStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let content = store.activeContent {
                PresenterView(store: store, content: content)
            } else {
                HomeView(store: store, bonjour: store.bonjour, p2pClient: store.p2pClient)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task { @MainActor in
                    await store.handleAppDidBecomeActive()
                }
            }
        }
    }
}
