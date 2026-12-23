import SwiftUI
import CryptoKit
import Security

/// Phrase gate for the Existing Grok Bot relay ("Ask my bot …").
enum BotVoice {
    /// Apple Speech often swaps "bot" for these. Applied only to the invocation prefix,
    /// never to words inside the question (e.g. "ask my bot about my boss").
    private static let botAlternates =
        #"bot|boss|bought|both|bob|boat|butt|bud|box|bart|pot|body|baud|bott|bop|bark"#

    private static var invocationRegex: String {
        #"^\s*(?:(?:please|can you|could you|hey)\s+)?ask\s+(?:my(?:\s+grok)?|grok|the)\s+(?:"#
            + botAlternates + #")"#
    }

    /// Normalize a mis-heard invocation to "Ask my bot …" when a request follows.
    static func correctInvocation(_ raw: String) -> String {
        let re = invocationRegex + #"(?!['’])(?=[\s,.:;!?-]+[^\s\p{P}])"#
        guard let prefix = raw.range(of: re, options: [.caseInsensitive, .regularExpression]) else { return raw }
        return "Ask my bot" + raw[prefix.upperBound...]
    }

    /// Returns the question after a recognized "Ask my bot" prefix (including STT mishears), or nil.
    /// Apple Speech mishears "Grok" as these.
    private static let grokWord =
        #"(?:(?:crock|croc|grok|grog|crook|rock)[\s-]?pots?|grok|grock|groc|growk|grog|grogg|groch|grak|grawk|grohk|gro?ck|crock|croc|krok|brock|broke|groke|grow|grows|growth|grub|rock|rok|crook|grokk|g\.?r\.?o\.?k)"#

    /// Other ways of saying it: "ask Grok …", "ask a question on Grok bot …",
    /// "question for my Grok bot …", "Grok bot, …". All become "Ask my bot …".
    static func alternatePhrasing(_ raw: String) -> String {
        let bot = #"(?:\s+(?:"# + botAlternates + #"))?"#
        let grok = #"(?:my\s+|the\s+)?"# + grokWord + bot
        let patterns = [
            #"^\s*(?:(?:please|can you|could you|hey)\s+)?ask\s+(?:(?:a|this|my)\s+)?question\s+(?:on|to|for|with|in)\s+"# + grok,
            #"^\s*(?:(?:please|can you|could you|hey)\s+)?(?:a\s+)?question\s+for\s+"# + grok,
            #"^\s*(?:(?:please|can you|could you|hey)\s+)?ask\s+"# + grok,
            #"^\s*(?:hey\s+)?"# + grokWord + #"\s+(?:"# + botAlternates + #")(?=\s*[,.:;!?-])"#,
            #"^\s*(?:hey\s+)?(?:crock|croc|grok|grog)[\s-]?pots?(?=\s*[,.:;!?-])"#,
            // No comma: "Grok bot what's the weather", "crockpot tell me a joke".
            #"^\s*(?:hey\s+)?(?:"# + grokWord + #"\s+(?:"# + botAlternates + #")|(?:crock|croc|grok|grog)[\s-]?pots?)(?=\s+(?:what|what's|who|who's|how|when|where|why|which|tell|can|could|would|is|are|do|does|did|give|summarize|find|search|show|explain|please|write|translate)\b)"#,
        ]
        for p in patterns {
            let re = p + #"(?=[\s,.:;!?-]+[^\s\p{P}])"#
            if let r = raw.range(of: re, options: [.caseInsensitive, .regularExpression]) {
                return "Ask my bot" + raw[r.upperBound...]
            }
        }
        return raw
    }

    /// Just the invocation with no question yet: "ask Grok bot", "ask crockpot", "Grok bot",
    /// "ask a question on Grok bot". Jarvis then asks what to send.
    static func isBareInvocation(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let lead = #"^(?:(?:please|can you|could you|hey|okay|ok)\s+)*"#
        let ask = #"(?:(?:ask|talk to|open|use)\s+(?:(?:a|this|my)\s+)?(?:question\s+)?(?:(?:on|to|for|with|in)\s+)?|(?:a\s+)?question\s+for\s+)?"#
        let who = #"(?:my\s+|the\s+)?(?:"# + grokWord + #"(?:\s+(?:"# + botAlternates + #"))?|(?:"# + botAlternates + #"))"#
        let re = lead + ask + who + "$"
        guard t.range(of: re, options: [.caseInsensitive, .regularExpression]) != nil else { return false }
        // A bare "rock"/"growth"/"bot" alone is not an invocation; it needs "ask…" or "Grok"/"bot" pairing.
        let lower = t.lowercased()
        return lower.contains("ask") || lower.contains("question") || lower.contains("talk to")
            || lower.range(of: #"(grok|grog|crock|croc)"#, options: .regularExpression) != nil
    }

    /// "Ask Research bot what's new", "Coach bot, plan my week", "ask my Coach …" → that bot.
    /// Returns the bot's name and the question ("" when only the bot was named).
    static func namedRequest(_ raw: String, names: [String]) -> (name: String, question: String)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in names.sorted(by: { $0.count > $1.count }) {
            var core = name.trimmingCharacters(in: .whitespaces)
            if core.lowercased().hasSuffix(" bot") { core = String(core.dropLast(4)) }
            guard !core.isEmpty else { continue }
            let n = NSRegularExpression.escapedPattern(for: core)
                .replacingOccurrences(of: " ", with: #"\s+"#)
            let lead = #"^(?:(?:please|can you|could you|hey|okay|ok)\s+)*"#
            let patterns = [
                lead + #"(?:ask|tell|message|talk to)\s+(?:a\s+question\s+(?:on|to|for)\s+)?(?:my\s+|the\s+)?"# + n + #"(?:\s+(?:"# + botAlternates + #"))?(?=$|[\s,.:;!?-])"#,
                lead + n + #"\s+(?:"# + botAlternates + #")(?=$|[\s,.:;!?-])"#,
            ]
            for p in patterns {
                if let r = text.range(of: p, options: [.caseInsensitive, .regularExpression]) {
                    let q = String(text[r.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                    return (name, q)
                }
            }
        }
        return nil
    }

    static func request(_ raw: String, enabled: Bool) -> String? {
        guard enabled else { return nil }
        let input = correctInvocation(alternatePhrasing(raw))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let re = #"^(?:(?:please|can you|could you)\s+)?ask\s+(?:my(?:\s+grok)?|grok|the)\s+(?:"#
            + botAlternates + #")\b"#
        guard let r = input.range(of: re, options: [.anchored, .caseInsensitive, .regularExpression]),
              r.upperBound == input.endIndex || input[r.upperBound].isWhitespace || input[r.upperBound].isPunctuation
        else { return nil }

        let question = String(input[r.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return question.isEmpty ? nil : question
    }
}

private final class NoBotRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Webhook → Grok Bot routine → Mac MCP `openvision_reply` → spoken answer on the phone.
extension Notification.Name {
    static let botsChanged = Notification.Name("botsChanged")
}

struct BotRelay: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name = "Grok"
    var webhook = ""
    var key = ""
    var tunnel = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Grok"
        webhook = try c.decodeIfPresent(String.self, forKey: .webhook) ?? ""
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        tunnel = try c.decodeIfPresent(String.self, forKey: .tunnel) ?? ""
    }

    /// "Grok" → "Grok bot", "Research bot" stays as is: how Jarvis says the name.
    var spokenName: String {
        name.lowercased().hasSuffix("bot") ? name : name + " bot"
    }

    // MARK: Several bots (all share the Mac relay)

    private static var listQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ClaudeVision.botRelay",
            kSecAttrAccount as String: "bots"
        ]
    }

    /// Every saved bot, the default (first) one first. Falls back to the single bot saved by older versions.
    static func all() -> [BotRelay] {
        var q = listQuery
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
           let bots = try? JSONDecoder().decode([BotRelay].self, from: data) {
            return bots
        }
        return loadLegacy().map { [$0] } ?? []
    }

    static func saveAll(_ bots: [BotRelay]) throws {
        let attrs: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(bots),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var code = SecItemUpdate(listQuery as CFDictionary, attrs as CFDictionary)
        if code == errSecItemNotFound {
            code = SecItemAdd(listQuery.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        guard code == errSecSuccess else { throw Problem("Could not save the bot in Keychain.") }
        SecItemDelete(query as CFDictionary) // the old single-bot item
        UserDefaults.standard.set(!bots.isEmpty, forKey: "existingBot.enabled")
        UserDefaults.standard.set(bots.map(\.name), forKey: "existingBot.names")
        NotificationCenter.default.post(name: .botsChanged, object: nil)
    }

    /// Saved bot names, readable even while the phone is locked (no secrets).
    static var names: [String] { UserDefaults.standard.stringArray(forKey: "existingBot.names") ?? [] }

    static func named(_ name: String) -> BotRelay? {
        all().first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ClaudeVision.botRelay",
            kSecAttrAccount as String: "routine"
        ]
    }

    /// The default bot.
    static func load() -> Self? { all().first }

    private static func loadLegacy() -> Self? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    struct Problem: LocalizedError {
        var text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    private func https(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.fragment == nil else {
            throw Problem("Use the full HTTPS URLs from Grok Bot and the tunnel.")
        }
        return url
    }

    private static func randomSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    mutating func save() throws {
        webhook = webhook.trimmingCharacters(in: .whitespacesAndNewlines)
        tunnel = tunnel.trimmingCharacters(in: .whitespacesAndNewlines)
        key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.lowercased().hasPrefix("bearer ") { key = String(key.dropFirst(7)) }
        if key.lowercased().hasPrefix("authorization: bearer ") { key = String(key.dropFirst(22)) }
        let relay = try https(tunnel)
        let target = try https(webhook)
        guard target.host != relay.host, !target.path.isEmpty, !key.isEmpty, !key.contains(where: \.isWhitespace),
              relay.query == nil, ["", "/", "/mcp"].contains(relay.path) else {
            throw Problem("Check the routine URL, key and tunnel. The routine URL must come from Grok Bot.")
        }
        if relay.path == "/mcp" { tunnel = relay.deletingLastPathComponent().absoluteString }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "Grok" }
        var bots = Self.all()
        if bots.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            throw Problem("Another bot is already called \(name). Pick a different name.")
        }
        if let i = bots.firstIndex(where: { $0.id == id }) { bots[i] = self } else { bots.append(self) }
        // All bots reply through the same Mac relay.
        for i in bots.indices { bots[i].tunnel = tunnel }
        try Self.saveAll(bots)
    }

    static func remove(id: String) {
        try? saveAll(all().filter { $0.id != id })
    }

    static func disconnect() {
        SecItemDelete(query as CFDictionary)
        try? saveAll([])
    }

    nonisolated(unsafe) private static var lastHealthy: [String: Date] = [:]

    func ask(_ question: String, onStatus: (@MainActor (String) -> Void)? = nil) async throws -> String {
        await onStatus?("Checking the Mac tunnel…")
        guard !question.isEmpty else { throw Problem("Say ask my bot followed by your question.") }
        let relay = try https(tunnel)
        let target = try https(webhook)
        let session = URLSession(configuration: .ephemeral, delegate: NoBotRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        // The health check costs a round trip; skip it if the relay answered in the last 10 minutes.
        if Date().timeIntervalSince(Self.lastHealthy[tunnel] ?? .distantPast) > 600 {
            var health = URLRequest(url: relay.appendingPathComponent("health"), timeoutInterval: 8)
            health.cachePolicy = .reloadIgnoringLocalCacheData
            let (hello, status) = try await session.data(for: health)
            let service = (try? JSONSerialization.jsonObject(with: hello) as? [String: Any])?["service"] as? String
            guard (status as? HTTPURLResponse)?.statusCode == 200,
                  service == "OpenVision" || service == "VisionClaude"
            else { throw Problem("The Mac relay is offline. Check the tunnel URL.") }
            Self.lastHealthy[tunnel] = Date()
        }
        try Task.checkCancellation()

        let secret = SHA256.hash(data: Data(Self.randomSecret().utf8)).map { String(format: "%02x", $0) }.joined()
        let id = SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
        var post = URLRequest(url: target, timeoutInterval: 20)
        post.httpMethod = "POST"
        post.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONEncoder().encode([
            "request_id": id,
            "question": String(question.prefix(1500)),
            "source": "visionclaude"
        ])
        await onStatus?("Mac relay reached. Sending the request to Grok Bot…")
        let (_, ack) = try await session.data(for: post)
        guard (ack as? HTTPURLResponse)?.statusCode == 200 else {
            throw Problem("Grok Bot rejected the webhook. Check the routine URL, key and status.")
        }

        var read = URLRequest(url: relay.appendingPathComponent("reply"), timeoutInterval: 8)
        read.httpMethod = "POST"
        read.httpBody = Data("{}".utf8)
        read.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            let remaining = max(0, Int(ceil(deadline.timeIntervalSinceNow)))
            await onStatus?(
                "Webhook accepted. Waiting for openvision_reply (\(remaining)s left). Check the Grok Bot routine for an approval prompt."
            )
            try await Task.sleep(nanoseconds: 500_000_000)
            let data: Data, response: URLResponse
            do { (data, response) = try await session.data(for: read) } catch {
                Self.lastHealthy[tunnel] = nil
                if Task.isCancelled { throw error }
                throw Problem("The Mac relay is offline. Check the tunnel URL.")
            }
            if (response as? HTTPURLResponse)?.statusCode == 204 { continue }
            struct Reply: Decodable { let answer: String }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let answer = try? JSONDecoder().decode(Reply.self, from: data).answer else {
                Self.lastHealthy[tunnel] = nil
                throw Problem("The reply connector is unavailable. Check your Mac.")
            }
            return String(answer.prefix(2000))
        }
        throw Problem(
            "Webhook accepted, but no matching reply arrived. Check the latest routine run in Grok Bot. It must call openvision_reply with the original request_id."
        )
    }
}

/// Settings → Grok Bots: every bot you can talk to, plus the shared Mac relay.
struct BotRelayView: View {
    @State private var bots: [BotRelay] = []
    @State private var tunnel = ""
    @State private var feedback = ""

    var body: some View {
        Form {
            Section {
                ForEach(bots) { bot in
                    NavigationLink {
                        BotEditView(bot: bot, tunnel: tunnel, isDefault: bot.id == bots.first?.id, onDone: reload)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bot.spokenName)
                            Text(bot.id == bots.first?.id ? "Default · “ask Grok …”, “ask my bot …”" : "“ask \(bot.spokenName) …”")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { idx in
                    for i in idx { BotRelay.remove(id: bots[i].id) }
                    reload()
                }
                NavigationLink {
                    BotEditView(bot: Self.newBot(after: bots), tunnel: tunnel, isDefault: bots.isEmpty, onDone: reload)
                } label: {
                    Label("Add bot", systemImage: "plus.circle")
                }
            } header: {
                Text("Your bots")
            } footer: {
                Text("Each bot needs its own read-only webhook routine and the OpenVision connector (same tunnel and Authorization header for all). The first bot answers “ask Grok …” and the Grok Bot chip; others get their own chip and answer to their name.")
            }

            if !feedback.isEmpty { Section { Text(feedback) } }
        }
        .navigationTitle("Grok Bots")
        .onAppear(perform: reload)
    }

    private func reload() {
        bots = BotRelay.all()
        tunnel = bots.first?.tunnel ?? ""
    }

    private static func newBot(after bots: [BotRelay]) -> BotRelay {
        var b = BotRelay()
        b.name = bots.isEmpty ? "Grok" : ""
        b.tunnel = bots.first?.tunnel ?? ""
        return b
    }
}

/// Add or change one bot.
struct BotEditView: View {
    @State var bot: BotRelay
    var tunnel: String
    var isDefault: Bool
    var onDone: () -> Void
    @State private var feedback = ""
    @State private var test: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private var busy: Bool { test != nil }

    var body: some View {
        Form {
            Section {
                TextField("Name (e.g. Research, Coach)", text: $bot.name)
                    .textInputAutocapitalization(.words)
                SecureField("Routine webhook URL", text: $bot.webhook)
                SecureField("Routine key", text: $bot.key)
                TextField("Mac tunnel URL (shared by all bots)", text: $bot.tunnel)
            } header: {
                Text(isDefault ? "Default bot" : "Bot")
            } footer: {
                Text("Say “ask \(bot.name.isEmpty ? "Name" : bot.spokenName) …”. Use a short name that’s easy to say. Paste the webhook URL and key from this bot’s routine, and the tunnel base address (no /mcp). Changing the tunnel here updates it for every bot.")
            }
            .disabled(busy)
            .autocorrectionDisabled()

            Section {
                Button("Save") {
                    do {
                        try bot.save()
                        feedback = "Saved. Test the connection below."
                        onDone()
                    } catch {
                        feedback = error.localizedDescription
                    }
                }
                Button("Test connection") {
                    let saved = bot
                    test = Task { @MainActor in
                        defer { test = nil }
                        do {
                            let result = try await saved.ask(
                                "Connection test. Call the OpenVision tool openvision_reply exactly once with the webhook request_id unchanged and answer set to VisionClaude connected. Do not use Gmail or other tools. A chat response alone will not reach the phone.",
                                onStatus: { feedback = $0 }
                            )
                            feedback = "Reply received. " + result
                        } catch {
                            feedback = Task.isCancelled
                                ? "Stopped waiting. A submitted routine may still finish."
                                : error.localizedDescription
                        }
                    }
                }
                .disabled(bot.webhook.isEmpty || bot.key.isEmpty || bot.tunnel.isEmpty)
                if BotRelay.all().contains(where: { $0.id == bot.id }) {
                    Button("Remove this bot", role: .destructive) {
                        BotRelay.remove(id: bot.id)
                        onDone()
                        dismiss()
                    }
                }
            }
            .disabled(busy)

            Section {
                if busy {
                    HStack {
                        ProgressView()
                        Spacer()
                        Button("Cancel test") { test?.cancel() }
                    }
                }
                if !feedback.isEmpty { Text(feedback) }
            }
        }
        .onAppear { if bot.tunnel.isEmpty { bot.tunnel = tunnel } }
        .onDisappear { test?.cancel() }
        .navigationTitle(bot.name.isEmpty ? "New bot" : bot.spokenName)
    }
}
