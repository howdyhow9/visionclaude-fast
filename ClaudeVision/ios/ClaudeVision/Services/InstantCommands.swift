import Foundation
import UIKit
import AVFoundation
import MediaPlayer
import UserNotifications

/// Simple device commands handled without Claude, so they answer in well under a second.
/// Everything means the iPhone unless the user names the Mac ("Mac", "MacBook", "laptop", "computer");
/// those commands call the channel server's /instant endpoint.
enum InstantCommands {

    enum Command: Equatable {
        case battery
        case flashlight(on: Bool)
        case brightness(Brightness)
        case volume(Level)
        case music(Music)
        case timer(minutes: Int, seconds: Int)
        case openOnPhone(app: String)
        case shortcut(name: String, onMac: Bool, confirmed: Bool)
        case confirmPending
        case cancelPending
        case mac(action: String, app: String? = nil)

        enum Brightness: Equatable { case up, down, max, min }
        enum Level: Equatable { case up, down, mute }
        enum Music: Equatable { case play, pause, next, previous }
    }

    // MARK: - Matching

    static func match(_ text: String) -> Command? {
        let q = normalize(text)
        if q.isEmpty { return nil }

        // A yes/no answering "Shall I run …?" from a moment ago.
        if Pending.current != nil {
            if q.range(of: #"^(yes|yeah|yep|sure|ok|okay|do it|go ahead|run it|confirm|yes please|yes run it)$"#, options: .regularExpression) != nil { return .confirmPending }
            if q.range(of: #"^(no|nope|cancel|don't|do not|stop|never mind|nevermind)$"#, options: .regularExpression) != nil { return .cancelPending }
        }
        if let sc = shortcutCommand(text) { return sc }

        // Mac commands first ("on my Mac" / "Mac …"), so "Mac volume up" isn't taken by the phone.
        if let mac = macCommand(q) { return mac }

        if q.range(of: #"^(what's |what is |how's |how is )?(my |the )?(phone )?battery( level| life)?( at)?$"#, options: .regularExpression) != nil
            || q == "how much battery do i have" {
            return .battery
        }
        if q.range(of: #"^(turn |switch )?(on )?(the )?(flashlight|torch)( on)?$"#, options: .regularExpression) != nil {
            return .flashlight(on: true)
        }
        if q.range(of: #"^(turn |switch )?(off )?(the )?(flashlight|torch)( off)?$"#, options: .regularExpression) != nil,
           q.contains("off") {
            return .flashlight(on: false)
        }
        if q.range(of: #"^(turn |make )?(the )?(screen |phone )?brightness (up|higher)$|^brighter$|^(make it |make the screen )brighter$"#, options: .regularExpression) != nil {
            return .brightness(.up)
        }
        if q.range(of: #"^(turn |make )?(the )?(screen |phone )?brightness (down|lower)$|^dimmer$|^(make it |make the screen )dimmer$"#, options: .regularExpression) != nil {
            return .brightness(.down)
        }
        if q.range(of: #"^(full|max|maximum) brightness$|^brightness (full|max|maximum)$"#, options: .regularExpression) != nil {
            return .brightness(.max)
        }
        if q.range(of: #"^(min|minimum|lowest) brightness$|^brightness (min|minimum|lowest)$"#, options: .regularExpression) != nil {
            return .brightness(.min)
        }
        if q.range(of: #"^(turn (it |the volume )?up|volume up|louder|turn up the volume|increase (the )?volume)$"#, options: .regularExpression) != nil {
            return .volume(.up)
        }
        if q.range(of: #"^(turn (it |the volume )?down|volume down|quieter|softer|turn down the volume|decrease (the )?volume|lower (the )?volume)$"#, options: .regularExpression) != nil {
            return .volume(.down)
        }
        if q.range(of: #"^(mute|mute (the )?(volume|sound|phone))$"#, options: .regularExpression) != nil {
            return .volume(.mute)
        }
        if q.range(of: #"^(play|resume) (the )?music$|^(play|resume)$"#, options: .regularExpression) != nil {
            return .music(.play)
        }
        if q.range(of: #"^(pause|stop) (the )?music$|^pause$"#, options: .regularExpression) != nil {
            return .music(.pause)
        }
        if q.range(of: #"^(next|skip)( (song|track))?$|^skip (this )?(song|track)$"#, options: .regularExpression) != nil {
            return .music(.next)
        }
        if q.range(of: #"^(previous|last|go back)( (song|track))?$"#, options: .regularExpression) != nil {
            return .music(.previous)
        }
        if let timer = timerCommand(q) { return timer }
        return nil
    }

    private static func macCommand(_ q: String) -> Command? {
        let onMac = q.contains(" on my mac") || q.contains(" on the mac") || q.contains(" on mac")
            || q.hasPrefix("mac ") || q.hasPrefix("my mac ")
        let core = q
            .replacingOccurrences(of: #" on (my |the )?mac$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(my )?mac "#, with: "", options: .regularExpression)

        if q.range(of: #"^lock (my |the )?(mac|computer|laptop)$"#, options: .regularExpression) != nil {
            return .mac(action: "lock")
        }
        if q.range(of: #"^((what's|what is|how's|how is) )?(the |my )?mac('s)? battery( level| life)?$|^((what's|what is|how's|how is) )?(the |my )?battery( level| life)? on (my |the )?mac$|^is (my |the )?mac charging$|^how much battery (does|has) (my |the )?mac( got| have)?( left)?$"#,
                   options: .regularExpression) != nil {
            return .mac(action: "battery")
        }
        // No Mac named: "open Maps" opens the iPhone app.
        if !onMac, let m = core.range(of: #"^(open|launch) "#, options: .regularExpression) {
            let app = String(core[m.upperBound...]).trimmingCharacters(in: .whitespaces)
            if PhoneApps.url(for: app) != nil { return .openOnPhone(app: app) }
            return nil
        }
        guard onMac else { return nil }
        switch true {
        case core.range(of: #"^(open (a )?)?new tab$"#, options: .regularExpression) != nil:
            return .mac(action: "new_tab")
        case core.range(of: #"^(go to (the )?)?next tab$"#, options: .regularExpression) != nil:
            return .mac(action: "next_tab")
        case core.range(of: #"^(go (back )?to (the )?)?(previous|last) tab$"#, options: .regularExpression) != nil:
            return .mac(action: "previous_tab")
        case core.range(of: #"^(volume up|turn (it |the volume )?up|louder)$"#, options: .regularExpression) != nil:
            return .mac(action: "volume_up")
        case core.range(of: #"^(volume down|turn (it |the volume )?down|quieter)$"#, options: .regularExpression) != nil:
            return .mac(action: "volume_down")
        case core.range(of: #"^(mute|mute (the )?(volume|sound))$"#, options: .regularExpression) != nil:
            return .mac(action: "mute")
        case core.range(of: #"^(play|resume|pause|stop)( (the )?music)?$"#, options: .regularExpression) != nil:
            return .mac(action: "playpause")
        case core.range(of: #"^(next|skip)( (song|track))?$"#, options: .regularExpression) != nil:
            return .mac(action: "next")
        default:
            break
        }
        if let m = core.range(of: #"^(open|launch|start) "#, options: .regularExpression) {
            let app = String(core[m.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !app.isEmpty, app.count <= 40 { return .mac(action: "open", app: app) }
        }
        return nil
    }

    /// "run my Heading Home shortcut", "run shortcut Take a Break", "… on my Mac". Keeps the name's capitals.
    private static func shortcutCommand(_ text: String) -> Command? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"(?i)^(hey )?jarvis[,.]?\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^(please|can you|could you)\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[.?!,]+$"#, with: "", options: .regularExpression)
        var onMac = false
        if let r = t.range(of: #"(?i)\s+on\s+(my|the)\s+(mac ?book( pro| air)?|mac|imac|laptop|computer)$"#, options: .regularExpression) {
            onMac = true
            t.removeSubrange(r)
        }
        let patterns = [
            #"(?i)^(?:run|start)\s+(?:the\s+|my\s+)?shortcut\s+(?:called\s+|named\s+)?(.+)$"#,
            #"(?i)^(?:run|start)\s+(?:my\s+|the\s+)?(.+?)\s+shortcut$"#,
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let r = Range(m.range(at: 1), in: t) else { continue }
            let name = t[r].trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’ ").union(.whitespaces))
            if !name.isEmpty, name.count <= 60 { return .shortcut(name: name, onMac: onMac, confirmed: false) }
        }
        return nil
    }

    /// Shortcut names that suggest sending, paying or deleting: ask first.
    static func isRisky(_ shortcutName: String) -> Bool {
        shortcutName.range(of: #"(?i)\b(send|text|message|email|mail|pay|money|transfer|venmo|buy|order|purchase|delete|remove|erase|post|tweet|share|call|lock|unlock|door|garage)\b"#,
                           options: .regularExpression) != nil
    }

    /// One action waiting for a yes, valid for 30 seconds.
    enum Pending {
        private static var command: Command?
        private static var expires = Date.distantPast
        static var current: Command? { Date() < expires ? command : nil }
        static func set(_ c: Command) { command = c; expires = Date().addingTimeInterval(30) }
        static func clear() { command = nil; expires = .distantPast }
    }

    private static func timerCommand(_ q: String) -> Command? {
        // "set a timer for 5 minutes", "timer 30 seconds", "set a 10 minute timer"
        guard q.contains("timer") else { return nil }
        let words = q.split(separator: " ").map(String.init)
        var minutes = 0, seconds = 0, found = false
        for (i, w) in words.enumerated() {
            guard let n = number(w) else { continue }
            let unit = i + 1 < words.count ? words[i + 1] : ""
            if unit.hasPrefix("hour") { minutes += n * 60; found = true }
            else if unit.hasPrefix("min") { minutes += n; found = true }
            else if unit.hasPrefix("sec") { seconds += n; found = true }
        }
        guard found, minutes * 60 + seconds > 0, minutes <= 24 * 60 else { return nil }
        return .timer(minutes: minutes, seconds: seconds)
    }

    private static let numberWords: [String: Int] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40,
        "forty-five": 45, "sixty": 60, "ninety": 90,
    ]

    private static func number(_ w: String) -> Int? {
        Int(w) ?? numberWords[w]
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9' -]"#, with: " ", options: .regularExpression)
            .split(separator: " ").joined(separator: " ")
            .replacingOccurrences(of: #"^(hey )?jarvis |^(please |can you |could you )|( please| jarvis| for me)$"#,
                                  with: "", options: .regularExpression)
            // Every name for the computer means "mac": MacBook Pro, iMac, laptop …
            .replacingOccurrences(of: #"\b(macbook( pro| air)?|mac ?book|imac|mac mini|mac studio|laptop|computer)\b"#,
                                  with: "mac", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Running

    /// Runs the command and returns what Jarvis should say.
    @MainActor
    static func run(_ command: Command) async -> String {
        switch command {
        case .battery:
            UIDevice.current.isBatteryMonitoringEnabled = true
            let level = UIDevice.current.batteryLevel
            guard level >= 0 else { return "I can't read the battery just now, Sir." }
            let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
            return "Your phone is at \(Int((level * 100).rounded())) percent\(charging ? " and charging" : "")."

        case .flashlight(let on):
            guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
                return "This phone has no flashlight I can reach."
            }
            do {
                try device.lockForConfiguration()
                if on { try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel) }
                else { device.torchMode = .off }
                device.unlockForConfiguration()
                return on ? "Flashlight on." : "Flashlight off."
            } catch {
                return "The flashlight is busy, Sir."
            }

        case .brightness(let b):
            let screen = UIScreen.main
            switch b {
            case .up: screen.brightness = min(1, screen.brightness + 0.25)
            case .down: screen.brightness = max(0.05, screen.brightness - 0.25)
            case .max: screen.brightness = 1
            case .min: screen.brightness = 0.05
            }
            return "Brightness \(Int((screen.brightness * 100).rounded())) percent."

        case .volume(let level):
            let current = AVAudioSession.sharedInstance().outputVolume
            let target: Float
            switch level {
            case .up: target = min(1, current + 0.15)
            case .down: target = max(0, current - 0.15)
            case .mute: target = 0
            }
            VolumeControl.shared.set(target)
            return level == .mute ? "Muted." : "Volume \(Int((target * 100).rounded())) percent."

        case .music(let m):
            // iOS only lets apps control Apple Music playback directly.
            let player = MPMusicPlayerController.systemMusicPlayer
            switch m {
            case .play: player.play(); return "Playing."
            case .pause: player.pause(); return "Paused."
            case .next: player.skipToNextItem(); return "Next track."
            case .previous: player.skipToPreviousItem(); return "Previous track."
            }

        case .timer(let minutes, let seconds):
            return await scheduleTimer(totalSeconds: minutes * 60 + seconds, minutes: minutes, seconds: seconds)

        case .confirmPending:
            guard let pending = Pending.current else { return "There's nothing waiting for a yes." }
            Pending.clear()
            if case .shortcut(let name, let onMac, _) = pending {
                return await run(.shortcut(name: name, onMac: onMac, confirmed: true))
            }
            return await run(pending)

        case .cancelPending:
            Pending.clear()
            return "Cancelled."

        case .shortcut(let name, let onMac, let confirmed):
            if !confirmed, isRisky(name) {
                Pending.set(command)
                return "Shall I run \(name)\(onMac ? " on your Mac" : ""), Sir?"
            }
            if onMac { return await runOnMac(action: "shortcut", app: name) }
            var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
            c.queryItems = [
                URLQueryItem(name: "name", value: name),
                URLQueryItem(name: "x-success", value: "claudevision://shortcut-done"),
                URLQueryItem(name: "x-error", value: "claudevision://shortcut-failed?name=\(name)"),
                URLQueryItem(name: "x-cancel", value: "claudevision://shortcut-done"),
            ]
            guard let url = c.url, await UIApplication.shared.open(url) else {
                return "I couldn't open Shortcuts."
            }
            return "Running \(name)."

        case .openOnPhone(let app):
            guard let url = PhoneApps.url(for: app) else { return "I can't open that on the phone." }
            let opened = await UIApplication.shared.open(url)
            return opened ? "Opening \(PhoneApps.displayName(app))." : "\(PhoneApps.displayName(app)) isn't on your phone, Sir."

        case .mac(let action, let app):
            return await runOnMac(action: action, app: app)
        }
    }

    private static func scheduleTimer(totalSeconds: Int, minutes: Int, seconds: Int) async -> String {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else { return "I need notification permission for timers. You can allow it in Settings." }
        let content = UNMutableNotificationContent()
        content.title = "Timer done"
        content.body = describe(minutes: minutes, seconds: seconds) + " timer is up, Sir."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(totalSeconds), repeats: false)
        let request = UNNotificationRequest(identifier: "jarvis-timer-\(UUID().uuidString)", content: content, trigger: trigger)
        do {
            try await center.add(request)
            return "Timer set for \(describe(minutes: minutes, seconds: seconds))."
        } catch {
            return "I couldn't set that timer."
        }
    }

    private static func describe(minutes: Int, seconds: Int) -> String {
        var parts: [String] = []
        let h = minutes / 60, m = minutes % 60
        if h > 0 { parts.append("\(h) hour\(h == 1 ? "" : "s")") }
        if m > 0 { parts.append("\(m) minute\(m == 1 ? "" : "s")") }
        if seconds > 0 { parts.append("\(seconds) second\(seconds == 1 ? "" : "s")") }
        return parts.joined(separator: " ")
    }

    /// "Jarvis, stop" also halts anything Jarvis is doing on the Mac for a minute. Fire and forget.
    static func stopMac() {
        Task { _ = await runOnMac(action: "stop", app: nil) }
    }

    private static func runOnMac(action: String, app: String?) async -> String {
        let config = ClaudeConfig.load()
        guard !config.channelToken.isEmpty,
              let url = URL(string: "http://\(config.gatewayHost):\(config.gatewayPort)/instant") else {
            return "Connect to your Mac first, Sir."
        }
        var request = URLRequest(url: url, timeoutInterval: action == "shortcut" ? 90 : 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.channelToken)", forHTTPHeaderField: "Authorization")
        var body: [String: String] = ["action": action]
        if let app { body["app"] = app }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if let say = json?["say"] as? String { return say }
            return (response as? HTTPURLResponse)?.statusCode == 200 ? "Done." : "Your Mac didn't accept that."
        } catch {
            return "I can't reach your Mac right now."
        }
    }
}

/// iOS has no public volume API; the system volume slider inside a hidden MPVolumeView is the standard workaround.
@MainActor
final class VolumeControl {
    static let shared = VolumeControl()
    private let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))

    func set(_ value: Float) {
        if view.superview == nil,
           let window = UIApplication.shared.connectedScenes
               .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
            view.alpha = 0.01
            window.addSubview(view)
        }
        guard let slider = view.subviews.compactMap({ $0 as? UISlider }).first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            slider.value = value
        }
    }
}

/// iPhone apps Jarvis can open by voice. iOS only allows opening other apps through their link schemes.
enum PhoneApps {
    private static let schemes: [String: String] = [
        "maps": "maps://", "apple maps": "maps://", "google maps": "comgooglemaps://",
        "music": "music://", "apple music": "music://", "spotify": "spotify://", "youtube": "youtube://",
        "youtube music": "youtubemusic://", "podcasts": "podcasts://",
        "messages": "sms:", "mail": "message://", "gmail": "googlegmail://", "outlook": "ms-outlook://",
        "calendar": "calshow://", "photos": "photos-redirect://", "notes": "mobilenotes://",
        "reminders": "x-apple-reminderkit://", "files": "shareddocuments://", "wallet": "shoebox://",
        "weather": "weather://", "health": "x-apple-health://", "app store": "itms-apps://",
        "safari": "x-web-search://", "chrome": "googlechrome://", "google chrome": "googlechrome://",
        "whatsapp": "whatsapp://", "telegram": "tg://", "instagram": "instagram://", "slack": "slack://",
        "zoom": "zoomus://", "netflix": "nflx://", "uber": "uber://", "amazon": "com.amazon.mobile.shopping://",
        "tailscale": "tailscale://", "shortcuts": "shortcuts://", "settings": "app-settings:",
    ]

    private static func key(_ spoken: String) -> String {
        spoken.lowercased()
            .replacingOccurrences(of: #"^(the |my )|( app)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func url(for spoken: String) -> URL? {
        let k = key(spoken)
        if k == "settings" { return URL(string: UIApplication.openSettingsURLString) }
        return schemes[k].flatMap(URL.init(string:))
    }

    static func displayName(_ spoken: String) -> String {
        key(spoken).split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
