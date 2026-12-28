import SwiftUI

struct BarkSettingsRow: View {
    @ObservedObject private var push = BarkPush.shared
    @State private var showingSettings = false

    private var label: String {
        switch push.mode {
        case .off: return "已关闭"
        case .encrypted: return "加密全文"
        case .notice: return "仅提醒"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Label("Bark 短信推送", systemImage: "iphone.radiowaves.left.and.right")
                .font(.callout.bold())
            Text(push.status).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(label).foregroundStyle(.secondary)
            Button("设置…") {
                push.loadAccount()
                showingSettings = true
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)))
        .sheet(isPresented: $showingSettings) {
            BarkSettingsView(push: push, label: label)
        }
    }
}

private struct BarkSettingsView: View {
    @ObservedObject var push: BarkPush
    let label: String
    @Environment(\.dismiss) private var dismiss
    @State private var server = "https://api.day.app"
    @State private var device = ""
    @State private var secret = ""
    @State private var answer = ""
    @State private var feedback = ""
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Bark 短信推送", systemImage: "lock.shield").font(.title2.bold())
                Spacer()
                Text(label).foregroundStyle(.secondary)
            }
            if let account = push.account {
                settings(account)
            } else {
                enrollment
            }
            if !feedback.isEmpty || !push.status.isEmpty {
                Text(feedback.isEmpty ? push.status : feedback)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Divider()
            HStack {
                if push.account != nil {
                    Button("移除设备…", role: .destructive) { confirmRemoval = true }
                        .disabled(push.testing)
                        .confirmationDialog("关闭推送并从本机钥匙串移除 Bark 密钥？", isPresented: $confirmRemoval) {
                            Button("移除设备", role: .destructive) {
                                do {
                                    try push.unlink()
                                    feedback = ""
                                    answer = ""
                                } catch { feedback = "无法移除，请检查钥匙串权限。" }
                            }
                        }
                    Button("关闭推送") { push.disable() }.disabled(push.testing || push.mode == .off)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: 510).fixedSize(horizontal: false, vertical: true)
    }

    private var enrollment: some View {
        Group {
            Text("在 iPhone 的 Bark 中复制设备密钥。请只填写密钥，不要粘贴完整的推送链接。")
            TextField("HTTPS 服务器地址（不含路径）", text: $server)
            SecureField("设备密钥", text: $device)
            SecureField("已有 AES-128-CBC 密钥（可选，16 个可打印 ASCII 字符）", text: $secret)
            Text("留空会生成新的加密密钥。密钥仅保存在本机钥匙串中，保存后仍需选择推送方式。")
                .font(.callout).foregroundStyle(.secondary)
            Button("保存设备") {
                do {
                    let value = try BarkAccount(
                        server: server.trimmingCharacters(in: .whitespacesAndNewlines),
                        device: device.trimmingCharacters(in: .whitespacesAndNewlines),
                        secret: secret.isEmpty ? BarkAccount.randomText() : secret)
                    try push.configure(value)
                    device = ""
                    secret = ""
                    feedback = ""
                } catch BarkError.configuration {
                    feedback = "请检查 HTTPS 地址、设备密钥和加密密钥格式。"
                } catch {
                    feedback = "无法保存，请检查钥匙串权限。"
                }
            }
            .disabled(device.isEmpty)
            .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private func settings(_ account: BarkAccount) -> some View {
        Text(account.server.host ?? "Bark").foregroundStyle(.secondary)
        HStack {
            Text("仅发送新短信提醒，不包含号码和正文。")
            Spacer()
            Button("仅提醒") { push.enableNotice() }.disabled(push.testing || push.mode == .notice)
        }
        Divider()
        Text("加密全文").font(.headline)
        Text("在 iPhone 的 Bark「推送加密」中选择 AES-128-CBC。已填入配套密钥可直接测试，否则请复制密钥到 Key 栏并保存。每条推送都带有独立 IV。")
        HStack {
            Button("复制加密密钥") {
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(account.secret, forType: .string)
                let count = board.changeCount
                feedback = "密钥已复制，60 秒后清除。"
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                    if board.changeCount == count { board.clearContents() }
                    if feedback.hasPrefix("密钥已复制") { feedback = "" }
                }
            }
            Button("发送加密测试") {
                answer = ""
                feedback = ""
                Task { await push.test() }
            }
            .disabled(push.testing)
            .buttonStyle(.borderedProminent)
        }
        if push.awaitingCode {
            HStack {
                TextField("四位配对码", text: $answer).frame(width: 125)
                Button("验证并开启") { push.verify(answer) }.disabled(answer.count != 4)
            }
        }
    }
}
