import SwiftUI
import Security

@main
struct ZariusMobileApp: App {
    var body: some Scene { WindowGroup { Home() } }
}

private struct Message: Decodable, Identifiable {
    let id: String
    let role: String
    let text: String
}

private struct Alert: Decodable, Identifiable {
    let id: String
    let account: String
    let domain: String
    let status: String
    let message: String?
}

private struct Snapshot: Decodable {
    let messages: [Message]
    let busy: Bool
    let lockoutApprovals: [Alert]?
}

private struct Prompt: Encodable {
    let id = UUID()
    let text: String
}

private struct Decision: Encodable {
    let id: String
    let decision: String
    let code: String
}

private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class PrivateSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum Pairing {
    static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "ZariusMobile",
        kSecAttrAccount as String: "DesktopPairing"
    ]
    static func read() -> String {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func save(_ token: String) throws {
        let value = Data(token.utf8)
        let status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Failure(message: "Could not update your pairing.") }
        var item = key
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw Failure(message: "Could not save your pairing.")
        }
    }
}

@MainActor
private final class Desktop: ObservableObject {
    @Published private(set) var messages: [Message] = []
    @Published private(set) var alerts: [Alert]? = nil
    @Published private(set) var busy = false
    @Published private(set) var submitting = false
    @Published private(set) var connected = false
    @Published private(set) var revision = UUID()
    @Published var error: String?
    private(set) var address = UserDefaults.standard.string(forKey: "desktopAddress") ?? ""
    private var token = Pairing.read()
    private let session = URLSession(configuration: .ephemeral, delegate: PrivateSession(), delegateQueue: nil)
    var paired: Bool { !address.isEmpty && !token.isEmpty }

    func pair(address: String, token: String) throws {
        guard let url = URLComponents(string: address), url.scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
              token.range(of: "^[A-Za-z0-9_-]{32,128}$", options: .regularExpression) != nil else {
            throw Failure(message: "Enter the private HTTPS address and pairing token from Zarius on Windows.")
        }
        try Pairing.save(token)
        UserDefaults.standard.set(address, forKey: "desktopAddress")
        self.address = address
        self.token = token
        connected = false
        busy = false
        submitting = false
        messages = []
        alerts = nil
        error = nil
        revision = UUID()
    }

    private func request(_ path: String, body: Data? = nil) async throws -> Data {
        guard paired, let base = URL(string: address) else { throw Failure(message: "Connect your desktop first.") }
        let url = path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw Failure(message: "The private desktop connection rejected the request.")
        }
        return data
    }

    func refresh() async {
        guard paired else { return }
        let current = revision
        do {
            let data = try await request("v1/chat")
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            guard revision == current, !Task.isCancelled else { return }
            messages = snapshot.messages
            alerts = snapshot.lockoutApprovals
            busy = snapshot.busy
            connected = true
        } catch {
            guard revision == current, !Task.isCancelled else { return }
            connected = false
        }
    }

    func send(_ text: String) async -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !busy, !submitting else { return false }
        return await submit("v1/prompts", body: Prompt(text: prompt))
    }

    func reply(_ choice: String, code: String, to alert: Alert) async -> Bool {
        guard connected, !submitting, alerts?.contains(where: { $0.id == alert.id && $0.status == "pending" }) == true else { return false }
        return await submit("v1/lockout-approvals", body: Decision(id: alert.id, decision: choice, code: code))
    }

    private func submit<T: Encodable>(_ path: String, body: T) async -> Bool {
        let current = revision
        submitting = true
        error = nil
        defer { if revision == current { submitting = false } }
        do {
            _ = try await request(path, body: JSONEncoder().encode(body))
            guard revision == current else { return false }
            await refresh()
            return revision == current
        } catch {
            guard revision == current else { return false }
            self.error = error.localizedDescription
            return false
        }
    }
}

private struct Home: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var desktop = Desktop()
    @State private var draft = ""
    @State private var showingConnection = false
    @State private var address = ""
    @State private var token = ""
    @State private var pairingError = ""
    @State private var approvalCodes: [String: String] = [:]

    var body: some View {
        TabView {
            NavigationStack {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if desktop.messages.isEmpty {
                                Text("Ask Zarius a question.").foregroundStyle(.secondary)
                            }
                            ForEach(desktop.messages) { message in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(message.role == "user" ? "You" : "Zarius").font(.caption.bold())
                                    Text(message.text).textSelection(.enabled)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                                .id(message.id)
                            }
                        }.padding()
                    }
                    .onChange(of: desktop.messages.last?.id) { _, id in
                        if let id { scroll.scrollTo(id, anchor: .bottom) }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    HStack {
                        TextField("Message Zarius", text: $draft, axis: .vertical).lineLimit(1...4)
                        Button("Send") {
                            let submitted = draft
                            Task { if await desktop.send(submitted), draft == submitted { draft = "" } }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!desktop.connected || desktop.busy || desktop.submitting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.padding().background(.regularMaterial)
                }
                .navigationTitle("Zarius")
                .toolbar { connectionButton }
            }.tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
            NavigationStack {
                List {
                    if let alerts = desktop.alerts {
                        if alerts.isEmpty { Text("No lockout alerts.").foregroundStyle(.secondary) }
                        ForEach(alerts) { alert in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(alert.account).font(.headline)
                                Text(alert.domain).foregroundStyle(.secondary)
                                if alert.status == "pending" {
                                    Text("Unlock this account?")
                                    SecureField("Code from Outlook", text: Binding(
                                        get: { approvalCodes[alert.id, default: ""] },
                                        set: { approvalCodes[alert.id] = $0 }
                                    )).autocorrectionDisabled().textInputAutocapitalization(.never)
                                    HStack {
                                        Button("No") { submit("no", for: alert) }.buttonStyle(.bordered)
                                        Button("Yes, unlock") { submit("yes", for: alert) }.buttonStyle(.borderedProminent)
                                    }.disabled(!desktop.connected || desktop.submitting ||
                                               approvalCodes[alert.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                } else if let message = alert.message {
                                    Text(message).font(.subheadline)
                                }
                            }.padding(.vertical, 5)
                        }
                    } else {
                        Text(desktop.connected ? "This desktop connection has no Outlook alert feed." : "Connect to Zarius on Windows to see alerts.")
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Outlook alerts")
                .toolbar { connectionButton }
            }.tabItem { Label("Alerts", systemImage: "tray") }
        }
        .sheet(isPresented: $showingConnection) {
            NavigationStack {
                Form {
                    TextField("Private HTTPS address", text: $address)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Pairing token", text: $token)
                    if !pairingError.isEmpty { Text(pairingError).foregroundStyle(.red) }
                    Button("Connect") {
                        do {
                            try desktop.pair(address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                                             token: token.trimmingCharacters(in: .whitespacesAndNewlines))
                            token = ""
                            showingConnection = false
                        } catch { pairingError = error.localizedDescription }
                    }
                }.navigationTitle("Connect desktop")
            }
        }
        .alert("Zarius", isPresented: Binding(get: { desktop.error != nil }, set: { if !$0 { desktop.error = nil } })) {
            Button("OK") { desktop.error = nil }
        } message: { Text(desktop.error ?? "") }
        .task(id: Sync(phase: phase, revision: desktop.revision)) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await desktop.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var connectionButton: some View {
        Button(desktop.connected ? "Connected" : "Connect") {
            address = desktop.address
            token = ""
            pairingError = ""
            showingConnection = true
        }
    }

    private func submit(_ choice: String, for alert: Alert) {
        let code = approvalCodes[alert.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            if await desktop.reply(choice, code: code, to: alert) {
                approvalCodes.removeValue(forKey: alert.id)
            }
        }
    }

    private struct Sync: Equatable {
        let phase: ScenePhase
        let revision: UUID
    }
}
