import SwiftUI
import MWDATCore

@main
struct ClaudeVisionApp: App {
    init() {
        do {
            try Wearables.configure()
            print("[App] DAT SDK configured")
        } catch {
            print("[App] DAT SDK configuration failed: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    // Shortcuts hands control back here after "run my … shortcut".
                    if url.scheme == "claudevision", url.host == "shortcut-failed" {
                        let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "name" })?.value ?? "That shortcut"
                        NotificationCenter.default.post(name: .jarvisSay,
                            object: "\(name) didn't run. Check the name matches the shortcut exactly.")
                        return
                    }
                    if url.scheme == "claudevision", url.host == "shortcut-done" { return }
                    // Handle Meta AI callback after registration/permission
                    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                          components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
                    else {
                        return // Not a DAT SDK callback
                    }

                    print("[App] Received DAT SDK callback")
                    Task {
                        do {
                            _ = try await Wearables.shared.handleUrl(url)
                            print("[App] DAT SDK URL handled successfully")
                        } catch {
                            print("[App] DAT SDK URL error: \(error)")
                        }
                    }
                }
        }
    }
}

extension Notification.Name {
    /// Post a String to have Jarvis say it (and show it in the transcript).
    static let jarvisSay = Notification.Name("jarvisSay")
}
