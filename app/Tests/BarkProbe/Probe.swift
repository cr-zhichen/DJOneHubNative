import CommonCrypto
import Foundation

// 仅用临时生成的测试数据。网络响应由闭包提供，不读取钥匙串或用户短信。
@main
enum BarkProbe {
    static func main() async throws {
        let origin = "https://example.invalid"
        let account = try BarkAccount(server: origin, device: UUID().uuidString, secret: BarkAccount.randomText())
        for (url, key) in [
            ("http://example.invalid", account.secret), (origin + "/device", account.secret),
            (origin + "?token=test", account.secret), (origin, "short")
        ] {
            let data = try JSONEncoder().encode(["server": url, "device": account.device, "secret": key])
            let value = try? JSONDecoder().decode(BarkAccount.self, from: data)
            precondition(value == nil)
        }

        let now = Date()
        func message(sender: String = "sender", body: String = "测试验证码 123456", outgoing: Bool = false) -> SMSItem {
            SMSItem(backendID: nil, sender: sender, content: body, code: "123456", timestamp: now,
                    moduleStorage: nil, moduleIndex: nil, archived: nil, direction: outgoing ? "out" : "in")
        }
        let sms = message()
        func payload(_ sms: SMSItem, mode: BarkMode = .encrypted, since: Date = .distantPast) throws -> [String: String]? {
            try BarkMessage.fields(sms, mode: mode, since: since, account: account)
        }

        let skipped = try [
            payload(sms, mode: .off), payload(sms, since: now.addingTimeInterval(1)),
            payload(message(outgoing: true)), payload(message(sender: "PDU", body: "[短信解析失败] test"))
        ]
        precondition(skipped.allSatisfy { $0 == nil })
        let notice = try payload(sms, mode: .notice)!
        precondition(Set(notice.keys) == ["title", "body", "group"])
        precondition(!notice.values.joined().contains("sender") && !notice.values.joined().contains("123456"))
        let first = try payload(sms)!
        let second = try payload(sms)!
        precondition(Set(first.keys) == ["iv", "ciphertext"] && first["iv"] != second["iv"])
        let fields = try decrypt(first, secret: account.secret)
        precondition(fields["body"] == sms.content && fields["copy"] == sms.code && fields["title"]!.contains("sender"))
        let long = try payload(message(body: String(repeating: "长", count: 4096)))!
        let fallback = try decrypt(long, secret: account.secret)
        precondition(fallback["body"]!.contains("过长") && fallback["copy"] == nil)

        let request = try account.request(first)
        precondition(request.httpMethod == "POST" && request.url?.absoluteString == origin + "/push")
        let json = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
        precondition(Set(json.keys) == ["device_key", "iv", "ciphertext"] && json["device_key"] == account.device)
        var attempts = 0
        try await BarkTransport.send(request) { request in
            attempts += 1
            let status = attempts == 1 ? 503 : 200
            return (Data(#"{"code":200}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        precondition(attempts == 2)
        for status in [200, 302, 403] {
            do {
                try await BarkTransport.send(request) { request in
                    (Data(#"{"code":400}"#.utf8),
                     HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                fatalError("错误响应未被拒绝")
            } catch BarkError.rejected {}
        }
        print("Bark 离线验证通过")
    }

    static func decrypt(_ envelope: [String: String], secret: String) throws -> [String: String] {
        let bytes = [UInt8](Data(base64Encoded: envelope["ciphertext"]!)!)
        var output = [UInt8](repeating: 0, count: bytes.count)
        var length = 0
        let result = CCCrypt(
            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
            Array(secret.utf8), 16, Array(envelope["iv"]!.utf8), bytes, bytes.count, &output, bytes.count, &length)
        precondition(result == kCCSuccess)
        return try JSONDecoder().decode([String: String].self, from: Data(output.prefix(length)))
    }
}
