import Foundation
import Combine
import Security
import CommonCrypto

struct BarkAccount: Codable {
    let server: URL
    let device: String
    let secret: String

    // 16 个可打印字符，便于在 Bark 的自定义密钥栏中填写。
    static func randomText() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<16).map { _ in alphabet.randomElement()! })
    }

    init(server: String, device: String, secret: String) throws {
        guard let url = URL(string: server), url.scheme == "https", url.host?.isEmpty == false,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.path.isEmpty || url.path == "/",
            device.range(of: "^[a-zA-Z0-9_-]{12,128}$", options: .regularExpression) != nil,
            secret.utf8.count == 16, secret.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw BarkError.configuration }
        self.server = url
        self.device = device
        self.secret = secret
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            server: values.decode(String.self, forKey: .server),
            device: values.decode(String.self, forKey: .device),
            secret: values.decode(String.self, forKey: .secret))
    }

    // Bark 的 AES-128-CBC 协议要求独立的可打印 IV，密钥和正文均不出现在 URL 中。
    func encrypted(_ fields: [String: String]) throws -> [String: String] {
        let bytes = [UInt8](try JSONEncoder().encode(fields))
        let iv = Self.randomText()
        var output = [UInt8](repeating: 0, count: bytes.count + kCCBlockSizeAES128)
        let capacity = output.count
        var written = 0
        guard
            CCCrypt(
                CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                CCOptions(kCCOptionPKCS7Padding), Array(secret.utf8), 16,
                Array(iv.utf8), bytes, bytes.count, &output, capacity, &written) == kCCSuccess
        else { throw BarkError.encryption }
        return ["ciphertext": Data(output.prefix(written)).base64EncodedString(), "iv": iv]
    }

    func request(_ fields: [String: String]) throws -> URLRequest {
        var request = URLRequest(url: server.appendingPathComponent("push"), timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = fields
        body["device_key"] = device
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }
}

enum BarkError: Error { case configuration, encryption, rejected, transient, keychain }

final class BarkTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }

    static func send(
        _ request: URLRequest, retries: Int = 2,
        perform: (URLRequest) async throws -> (Data, URLResponse) = deliver
    ) async throws {
        for attempt in 0...retries {
            try Task.checkCancellation()
            do {
                let (data, response) = try await perform(request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 429 || status >= 500 { throw BarkError.transient }
                guard status == 200, let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    result["code"] as? Int == 200
                else { throw BarkError.rejected }
                return
            } catch BarkError.rejected {
                throw BarkError.rejected
            } catch {
                if attempt == retries { throw error }
                try await Task.sleep(nanoseconds: attempt == 0 ? 3_000_000_000 : 12_000_000_000)
            }
        }
    }

    static func deliver(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request, delegate: BarkTransport())
    }
}

enum BarkVault {
    static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.djonehub.native") + ".bark",
            kSecAttrAccount as String: "Bark",
        ]
    }

    static func load() throws -> BarkAccount? {
        var q = query
        q[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw BarkError.keychain }
        return try JSONDecoder().decode(BarkAccount.self, from: data)
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BarkError.keychain }
    }

    static func save(_ account: BarkAccount) throws {
        let data = try JSONEncoder().encode(account)
        let attrs = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw BarkError.keychain }
        } else if status != errSecSuccess {
            throw BarkError.keychain
        }
    }
}

enum BarkMode: String { case off, notice, encrypted }

enum BarkMessage {
    static func fields(
        _ sms: SMSItem, mode: BarkMode, since: Date, account: BarkAccount
    ) throws -> [String: String]? {
        // 模块解析失败时，后端会用当前时间生成 PDU 诊断记录，不能当作新短信。
        guard mode != .off, !sms.isOutgoing, sms.timestamp >= since,
            !(sms.sender == "PDU" && sms.content?.hasPrefix("[短信解析失败]") == true)
        else { return nil }
        if mode == .notice {
            return ["title": "DJOneHub", "body": "收到一条新短信，请在 Mac 上查看。", "group": "DJOneHub"]
        }
        let time = sms.timestamp.formatted(date: .omitted, time: .shortened)
        var fields = [
            "title": (sms.sender ?? "新短信") + " · " + time,
            "body": sms.content ?? "", "group": "DJOneHub", "isArchive": "0",
        ]
        if let code = sms.code, !code.isEmpty { fields["copy"] = code }
        // 长短信预留 APNs 元数据空间。超过预算时仍然仅发送密文。
        let envelope = try account.encrypted(fields)
        guard try JSONEncoder().encode(envelope).count < 3600 else {
            return try account.encrypted(["title": "DJOneHub", "body": "短信过长，请在 Mac 查看全文。"])
        }
        return envelope
    }
}

@MainActor
final class BarkPush: ObservableObject {
    static let shared = BarkPush()
    @Published private(set) var account: BarkAccount?
    @Published private(set) var mode: BarkMode = .off
    @Published private(set) var status = ""
    @Published private(set) var testing = false
    @Published private(set) var awaitingCode = false

    private var challenge = ""
    private var since = Date.distantFuture
    private var jobs = [UUID: Task<Void, Never>]()
    private let defaults = UserDefaults.standard

    private init() {
        // 不使用 Bark 的用户不访问钥匙串，也不发起网络请求。
        guard let start = defaults.object(forKey: "barkSince") as? Date,
            let saved = defaults.string(forKey: "barkMode"),
            let mode = BarkMode(rawValue: saved), mode != .off
        else { return }
        loadAccount()
        if account != nil {
            since = start
            self.mode = mode
        }
    }

    func loadAccount() {
        guard account == nil else { return }
        do {
            account = try BarkVault.load()
        } catch {
            status = "无法读取钥匙串，请检查访问权限。"
        }
    }

    func configure(_ value: BarkAccount) throws {
        try BarkVault.save(value)
        setMode(.off)
        account = value
    }

    func unlink() throws {
        try BarkVault.remove()
        setMode(.off)
        account = nil
    }

    func disable() { setMode(.off) }
    func enableNotice() { setMode(.notice) }

    private func setMode(_ value: BarkMode) {
        jobs.values.forEach { $0.cancel() }
        jobs.removeAll()
        awaitingCode = false
        challenge = ""
        since = Date()
        mode = value
        defaults.set(since, forKey: "barkSince")
        defaults.set(mode.rawValue, forKey: "barkMode")
        status = ""
    }

    func test() async {
        guard let account, !testing else { return }
        testing = true
        defer { testing = false }
        awaitingCode = false
        status = "正在发送加密测试…"
        challenge = String(Int.random(in: 1000...9999))
        do {
            let fields = try account.encrypted([
                "title": "DJOneHub · 加密测试", "body": "配对码 " + challenge + "，请在 Mac 上输入。", "isArchive": "0",
            ])
            try await BarkTransport.send(account.request(fields), retries: 0)
            awaitingCode = true
            status = "请输入 iPhone 最新通知中的四位配对码。"
        } catch {
            status = "测试失败，请检查网络和设备密钥。"
        }
    }

    func verify(_ answer: String) {
        guard awaitingCode, !challenge.isEmpty, answer == challenge else {
            status = "配对码不正确，请查看最新通知。"
            return
        }
        setMode(.encrypted)
        status = "已验证，后续新短信将加密推送。"
    }

    func receive(_ messages: [SMSItem]) {
        guard let account, mode != .off else { return }
        for sms in messages {
            do {
                guard let fields = try BarkMessage.fields(sms, mode: mode, since: since, account: account) else {
                    continue
                }
                let request = try account.request(fields)
                let id = UUID()
                jobs[id] = Task {
                    defer { jobs[id] = nil }
                    do {
                        try await BarkTransport.send(request)
                        if !Task.isCancelled {
                            status = "Bark 已接受推送 · " + Date().formatted(date: .omitted, time: .standard)
                        }
                    } catch {
                        if !Task.isCancelled { status = "推送失败，请在 Mac 上查看短信。" }
                    }
                }
            } catch {
                status = "短信加密失败，未发送。"
            }
        }
    }
}
