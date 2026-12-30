import SwiftUI
import AVFoundation
import Speech
import Security
import UserNotifications
import UIKit

private let mint = Color(red: 0.57, green: 0.93, blue: 0.82)
private let navy = Color(red: 0.07, green: 0.10, blue: 0.18)
private let panel = Color(red: 0.12, green: 0.17, blue: 0.27)

@main
struct ZariusApp: App {
    @UIApplicationDelegateAdaptor(NotificationDelegate.self) private var notifications

    var body: some Scene {
        WindowGroup {
            ChatView(notifications: notifications)
                .preferredColorScheme(.dark)
                .tint(mint)
        }
    }
}

final class NotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    @Published private(set) var token: String?
    @Published var status = ""
    @AppStorage("pushEnabled") private var enabled = false

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if enabled { application.registerForRemoteNotifications() }
        return true
    }

    @MainActor func enable() async {
        do {
            let allowed = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            enabled = allowed
            status = allowed ? "Registering this iPhone…" : "Notifications are disabled in iPhone Settings."
            if allowed { UIApplication.shared.registerForRemoteNotifications() }
        } catch {
            status = error.localizedDescription
        }
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        token = deviceToken.map { String(format: "%02x", $0) }.joined()
        status = ""
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        status = "Apple push registration failed. Check the app’s signing and Push Notifications capability."
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

struct ChatMessage: Decodable, Identifiable {
    let id: String
    let role: String
    let text: String
}

private struct LockoutApproval: Decodable, Identifiable {
    let id: String
    let account: String
    let domain: String
    let status: String
    let message: String?
}

private struct LockoutDecision: Encodable {
    let id: String
    let decision: String
}

private struct ChatSnapshot: Decodable {
    let lockoutApprovals: [LockoutApproval]?
    let messages: [ChatMessage]
    let busy: Bool
    let pushStatus: String
}

private struct Prompt: Encodable {
    var id = UUID()
    var text: String
}

private struct Device: Encodable { var token: String }
private struct BridgeError: Decodable { var error: String }
private struct RequestError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private enum PairingKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Zarius Desktop Pairing",
        kSecAttrAccount as String: "desktop"
    ]

    static func read() -> String {
        var parameters = query
        parameters[kSecReturnData as String] = true
        parameters[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(parameters as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ token: String) throws {
        let data = Data(token.utf8)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            if SecItemAdd(item as CFDictionary, nil) == errSecSuccess { return }
        }
        throw RequestError(message: "The pairing token could not be saved to Keychain.")
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
private final class ChatModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var lockoutApprovals: [LockoutApproval] = []
    @Published var submittingApproval: String?
    @Published var approvalError = ""
    private var submittedApprovals = Set<String>()
    @Published var busy = false
    @Published var sending = false
    @Published var connected = false
    @Published var error = ""
    @Published var pushStatus = ""
    @Published var address = UserDefaults.standard.string(forKey: "desktopAddress") ?? ""
    @Published var token = PairingKey.read()
    @Published var pairingRevision = UUID()
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private let player = AVSpeechSynthesizer()
    private var previousReply: String?
    private var firstSnapshot = true
    private var failedPrompt: Prompt?
    private var registeredToken: String?

    static func validAddress(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path) else { return nil }
        return parts.url
    }

    var paired: Bool { Self.validAddress(address) != nil && !token.isEmpty }

    func pair(address: String, token: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validAddress(address) != nil else { throw RequestError(message: "Enter the desktop’s HTTPS address.") }
        guard token.range(of: "^[A-Za-z0-9_-]{32,128}$", options: .regularExpression) != nil else {
            throw RequestError(message: "Enter the pairing token from your desktop.")
        }
        try PairingKey.save(token)
        UserDefaults.standard.set(address, forKey: "desktopAddress")
        self.address = address
        self.token = token
        messages = []
        lockoutApprovals = []
        submittingApproval = nil
        submittedApprovals = []
        approvalError = ""
        firstSnapshot = true
        previousReply = nil
        failedPrompt = nil
        registeredToken = nil
        busy = false
        connected = false
        error = ""
        pairingRevision = UUID()
    }

    private func request(_ path: String, body: Data? = nil) async throws -> Data {
        guard let base = Self.validAddress(address), !token.isEmpty else {
            throw RequestError(message: "Connect to your desktop first.")
        }
        let url = path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let HTTP = response as? HTTPURLResponse, (200..<300).contains(HTTP.statusCode) else {
            let detail = try? JSONDecoder().decode(BridgeError.self, from: data).error
            throw RequestError(message: detail ?? "The desktop bridge could not complete the request.")
        }
        return data
    }

    func refresh(readAloud: Bool, deviceToken: String?) async {
        guard paired else { return }
        let revision = pairingRevision
        do {
            let snapshot = try JSONDecoder().decode(ChatSnapshot.self, from: await request("v1/chat"))
            guard revision == pairingRevision, !Task.isCancelled else { return }
            messages = snapshot.messages
            lockoutApprovals = snapshot.lockoutApprovals ?? []
            let pendingIDs = Set(lockoutApprovals.filter { $0.status == "pending" }.map(\.id))
            submittedApprovals.formIntersection(pendingIDs)
            busy = snapshot.busy
            connected = true
            error = ""
            pushStatus = snapshot.pushStatus
            if let reply = messages.last(where: { $0.role == "assistant" }) {
                if readAloud && !firstSnapshot && reply.id != previousReply { speak(reply.text) }
                previousReply = reply.id
            }
            firstSnapshot = false
            if let deviceToken, pushStatus != "not_configured",
               pushStatus == "awaiting_device" || registeredToken != deviceToken {
                _ = try await request("v1/device", body: JSONEncoder().encode(Device(token: deviceToken)))
                if revision == pairingRevision { registeredToken = deviceToken }
            }
        } catch {
            guard revision == pairingRevision, !Task.isCancelled else { return }
            connected = false
            self.error = error.localizedDescription
        }
    }

    func approvalIsPending(_ approval: LockoutApproval) -> Bool {
        approval.status == "pending" && !submittedApprovals.contains(approval.id)
    }

    func decide(_ choice: String, for approval: LockoutApproval) async {
        guard connected, submittingApproval == nil, approvalIsPending(approval) else { return }
        let revision = pairingRevision
        submittingApproval = approval.id
        approvalError = ""
        defer {
            if revision == pairingRevision { submittingApproval = nil }
        }
        do {
            let body = try JSONEncoder().encode(LockoutDecision(id: approval.id, decision: choice))
            _ = try await request("v1/lockout-approvals", body: body)
            guard revision == pairingRevision else { return }
            submittedApprovals.insert(approval.id)
        } catch {
            guard revision == pairingRevision else { return }
            approvalError = error.localizedDescription
        }
    }

    func send(_ text: String) async -> Bool {
        guard !sending, !busy else { return false }
        sending = true
        defer { sending = false }
        let prompt = failedPrompt.flatMap { $0.text == text ? $0 : nil } ?? Prompt(text: text)
        let revision = pairingRevision
        do {
            _ = try await request("v1/prompts", body: JSONEncoder().encode(prompt))
            guard revision == pairingRevision else { return false }
            error = ""
            failedPrompt = nil
            busy = true
            return true
        } catch {
            guard revision == pairingRevision else { return false }
            failedPrompt = prompt
            self.error = error.localizedDescription
            return false
        }
    }

    func speak(_ text: String) {
        player.stopSpeaking(at: .immediate)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        player.speak(AVSpeechUtterance(string: text))
    }

    func silence() { player.stopSpeaking(at: .immediate) }
}

@MainActor
private final class Dictation: ObservableObject {
    @Published var recording = false
    @Published var error = ""
    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer()
    private var recognitionTask: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var tapInstalled = false
    private var generation = UUID()

    func start(update: @escaping (String) -> Void) async {
        let attempt = UUID()
        generation = attempt
        error = ""
        let speech: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        let microphone = await AVAudioApplication.requestRecordPermission()
        guard attempt == generation else { return }
        guard speech == .authorized, microphone else {
            error = "Allow microphone and speech recognition access in iPhone Settings."
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            error = "Speech recognition is unavailable. You can still type a prompt."
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement)
            try audio.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw RequestError(message: "No microphone is available.")
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            self.request = request
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
            tapInstalled = true
            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, failure in
                let spoken = result?.bestTranscription.formattedString
                let finished = result?.isFinal == true || failure != nil
                Task { @MainActor in
                    guard let self, self.generation == attempt else { return }
                    if let spoken { update(spoken) }
                    if let failure, spoken == nil { self.error = failure.localizedDescription }
                    if finished { self.stop() }
                }
            }
            engine.prepare()
            try engine.start()
            recording = true
        } catch {
            stop()
            self.error = error.localizedDescription
        }
    }

    func stop() {
        guard recording || tapInstalled else {
            generation = UUID()
            return
        }
        generation = UUID()
        engine.stop()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        request?.endAudio()
        recognitionTask?.cancel()
        request = nil
        recognitionTask = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

@MainActor
private struct ChatView: View {
    @ObservedObject var notifications: NotificationDelegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var chat = ChatModel()
    @StateObject private var voice = Dictation()
    @AppStorage("speakReplies") private var speakReplies = false
    @State private var draft = ""
    @State private var showingSettings = false
    @State private var requestingMicrophone = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                USBAvatar().frame(width: 41, height: 53).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Zarius").font(.title2.bold())
                    Text(chat.connected ? "Desktop connected" : chat.paired ? "Desktop offline" : "Connect your desktop")
                        .font(.caption).foregroundStyle(chat.connected ? mint : .secondary)
                }
                Spacer()
                Button { showingSettings = true } label: {
                    Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("Settings")
            }.padding(.horizontal, 19).padding(.vertical, 12)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if chat.messages.isEmpty && chat.lockoutApprovals.isEmpty { welcome }
                        ForEach(chat.lockoutApprovals) { approval in
                            lockoutApprovalCard(approval)
                        }
                        if !chat.approvalError.isEmpty {
                            Text(chat.approvalError)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                        ForEach(chat.messages) { message in
                            messageRow(message).id(message.id)
                        }
                        if chat.busy {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Zarius is working…").font(.footnote)
                            }.foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 0).id("bottom")
                    }.padding(18)
                }.onChange(of: chat.messages.last?.id) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo("bottom", anchor: .bottom) }
                }
            }
            composer
        }
        .background(navy.ignoresSafeArea())
        .sheet(isPresented: $showingSettings) {
            SettingsView(chat: chat, notifications: notifications, speakReplies: $speakReplies)
        }
        .task(id: SyncKey(phase: phase, revision: chat.pairingRevision, device: notifications.token)) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await chat.refresh(readAloud: speakReplies && !voice.recording, deviceToken: notifications.token)
                try? await Task.sleep(for: .seconds(chat.connected ? 1.5 : 3))
            }
        }
        .onChange(of: phase) { _, phase in
            if phase != .active && voice.recording { voice.stop() }
        }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            USBAvatar().frame(width: 66, height: 84).accessibilityHidden(true)
            Text(chat.paired ? "Ask Zarius anything" : "Meet Zarius").font(.title2.bold())
            Text(chat.paired ? "Speak or type to continue your desktop chat." :
                    "Connect to your Windows assistant to talk from your iPhone.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !chat.paired {
                Button("Connect desktop") { showingSettings = true }
                    .fontWeight(.semibold).buttonStyle(.borderedProminent).tint(mint)
                    .foregroundStyle(navy)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 34)
    }

    private func messageRow(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(message.role == "user" ? "You" : "Zarius")
                    .font(.caption.weight(.semibold)).foregroundStyle(mint)
                Spacer()
                if message.role == "assistant" {
                    Button { chat.speak(message.text) } label: {
                        Image(systemName: "speaker.wave.2").frame(minWidth: 34, minHeight: 28)
                    }.accessibilityLabel("Read reply aloud")
                }
            }
            Text(message.text).font(.body).textSelection(.enabled)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(message.role == "user" ? mint.opacity(0.11) : panel,
                    in: RoundedRectangle(cornerRadius: 16))
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !voice.error.isEmpty || !chat.error.isEmpty {
                Text(voice.error.isEmpty ? chat.error : voice.error)
                    .font(.caption).foregroundStyle(.orange)
            }
            if voice.recording { Text("Listening… Tap the microphone to stop.").font(.caption).foregroundStyle(mint) }
            HStack(alignment: .bottom, spacing: 9) {
                Button(action: toggleMic) {
                    Image(systemName: voice.recording ? "stop.fill" : "mic.fill")
                        .frame(width: 44, height: 44)
                        .background(voice.recording ? Color.red.opacity(0.27) : panel,
                                    in: RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityLabel(voice.recording ? "Stop dictation" : "Start dictation")
                .disabled(!chat.paired || requestingMicrophone)
                TextField("Message Zarius", text: $draft, axis: .vertical)
                    .lineLimit(1...5).padding(11).frame(minHeight: 44)
                    .background(panel, in: RoundedRectangle(cornerRadius: 12))
                Button {
                    voice.stop()
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { if await chat.send(text), draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" } }
                } label: {
                    Image(systemName: "arrow.up").fontWeight(.bold)
                        .frame(width: 44, height: 44).foregroundStyle(navy)
                        .background(mint, in: RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityLabel("Send prompt")
                .disabled(!chat.paired || chat.busy || chat.sending ||
                          draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(.horizontal, 16).padding(.vertical, 11)
    }

    private func toggleMic() {
        if voice.recording { voice.stop(); return }
        let prefix = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        chat.silence()
        requestingMicrophone = true
        Task {
            defer { requestingMicrophone = false }
            await voice.start { spoken in
                draft = prefix.isEmpty ? spoken : prefix + " " + spoken
            }
            if phase != .active { voice.stop() }
        }
    }

    private func lockoutApprovalCard(_ approval: LockoutApproval) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Account lockout").font(.headline)
            LabeledContent("Account", value: approval.account)
            LabeledContent("Domain", value: approval.domain)
            if chat.approvalIsPending(approval) {
                Text("Unlock this account?").font(.subheadline)
                HStack {
                    Button("No") { Task { await chat.decide("no", for: approval) } }
                        .buttonStyle(.bordered)
                    Button("Yes, unlock") { Task { await chat.decide("yes", for: approval) } }
                        .buttonStyle(.borderedProminent)
                }
                .disabled(!chat.connected || chat.submittingApproval != nil)
            } else if approval.status == "pending" {
                Text("Decision sent. Waiting for Lockout Desk.")
                    .font(.footnote)
            } else if let message = approval.message {
                Text(message).font(.footnote)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private struct SyncKey: Equatable {
        var phase: ScenePhase
        var revision: UUID
        var device: String?
    }
}

@MainActor
private struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var chat: ChatModel
    @ObservedObject var notifications: NotificationDelegate
    @Binding var speakReplies: Bool
    @State private var address = ""
    @State private var token = ""
    @State private var error = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Desktop connection") {
                    TextField("HTTPS desktop address", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Pairing token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save connection") {
                        do { try chat.pair(address: address, token: token); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                }
                Section("Voice and replies") {
                    Toggle("Read new replies aloud", isOn: $speakReplies)
                    Button("Enable reply notifications") { Task { await notifications.enable() } }
                    Text(notifications.status.isEmpty ? pushDescription : notifications.status)
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { address = chat.address; token = chat.token }
        }
    }

    private var pushDescription: String {
        switch chat.pushStatus {
        case "registered", "accepted_by_apns": return "This iPhone is registered for desktop reply alerts."
        case "delivery_failed": return "The last push request failed. Check the desktop’s APNs setup."
        case "awaiting_device": return "The desktop is waiting for this iPhone to register."
        default: return "Background alerts require Apple push to be configured on the desktop."
        }
    }
}

private struct USBAvatar: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 20, size.height / 26)
            let offset = CGPoint(x: (size.width - 20 * scale) / 2, y: (size.height - 26 * scale) / 2)
            func block(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
                let rect = CGRect(x: offset.x + x * scale, y: offset.y + y * scale,
                                  width: w * scale, height: h * scale)
                context.fill(Path(rect), with: .color(color))
            }
            block(6, 0, 9, 10, .gray)
            block(7, 1, 7, 8, .white.opacity(0.85))
            block(8, 3, 2, 2, navy)
            block(11, 3, 2, 2, navy)
            block(3, 8, 15, 15, .black)
            block(4, 9, 13, 13, mint.opacity(0.78))
            block(5, 11, 11, 7, panel)
            block(7, 13, 2, 2, mint)
            block(12, 13, 2, 2, mint)
            block(9, 16, 3, 1, mint)
            block(8, 20, 4, 1, .orange)
            block(1, 17, 3, 2, .white)
            block(17, 17, 3, 2, .white)
            block(5, 23, 4, 3, mint)
            block(12, 23, 4, 3, mint)
        }
    }
}
