import SwiftUI
import TokenTrackerCore

/// The private TokenTracker account is separate from the provider credentials below.
struct CloudAccountCard: View {
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject var model: CloudAccountModel
    @State private var email = ""
    @State private var code = ""
    @FocusState private var enteringCode: Bool

    // Keep the account wall scrollable. In a narrow window the four verification
    // controls wrap as one row below the email address, including in English.
    private var controlsWidth: CGFloat {
        if model.session != nil || model.needsRemoval { return 246 }
        return model.pendingEmail == nil ? 360 : 434
    }

    var body: some View {
        Group {
            if model.configured || model.needsRemoval {
                AdaptiveLayout(.fixedTrailing(minLeadingWidth: 328, trailingWidth: controlsWidth,
                                               spacing: 12, equalHeight: true)) {
                    summary.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    controls.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                }
            } else {
                summary.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .card()
        .onChange(of: model.pendingEmail) { _, pending in
            code = ""
            if pending == nil, model.session != nil { email = "" }
        }
        .onChange(of: model.phase.busy) { _, busy in
            if !busy && model.pendingEmail != nil { enteringCode = true }
        }
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Image(systemName: model.session == nil ? "person.crop.circle" : "checkmark.icloud")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Color.brand)
                .frame(width: 38, height: 38)
                .background(Color.brand.opacity(0.09), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(L10n.text("TokenTracker 账号")).font(.headline)
                        .fixedSize(horizontal: true, vertical: false)
                    if let address = model.session?.email ?? model.pendingEmail {
                        Text(verbatim: address).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(address)
                    }
                }
                detail.font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if model.phase.busy { ProgressView().controlSize(.small) }
            if model.needsRemoval {
                Button(L10n.text("重试清除登录信息")) { model.retryRemoval() }
            } else if model.session != nil {
                Button(L10n.text("立即同步")) { model.sync() }.disabled(model.phase.busy)
                Button(L10n.text("退出登录")) { model.signOut() }.buttonStyle(.borderless)
            } else if model.configured {
                login.disabled(model.phase.busy)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let message = model.message {
            Text(message).foregroundStyle(model.phase == .failed ? Color.red : Color.secondary)
        } else if let time = model.lastSuccess {
            Text(L10n.text("\(model.deviceCount) 台设备 · 上次同步 \(time.formatted(date: .omitted, time: .shortened))"))
        } else if !model.configured {
            Text(L10n.text("尚未配置云端服务"))
        } else if model.session != nil {
            Text(L10n.text("正在同步设置与统计摘要…"))
        } else {
            Text(L10n.text("仅限已开通的邮箱。登录后同步偏好和近 730 天用量摘要，不上传对话或密钥。"))
        }
    }

    @ViewBuilder private var login: some View {
        if model.pendingEmail == nil {
            TextField(L10n.text("邮箱"), text: $email, prompt: Text(L10n.text("邮箱地址")))
                .textContentType(.emailAddress)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 145, idealWidth: 204, maxWidth: 245)
                .onSubmit { requestCode() }
            Button(L10n.text("获取验证码")) { requestCode() }
                .buttonStyle(.borderedProminent)
                .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else {
            SecureField(L10n.text("4 位验证码"), text: $code)
                .textContentType(.oneTimeCode)
                .textFieldStyle(.roundedBorder)
                .frame(width: 108)
                .focused($enteringCode)
                .onAppear { enteringCode = true }
                .onSubmit { verify() }
            Button(L10n.text("登录")) { verify() }.buttonStyle(.borderedProminent)
                .disabled(Self.verificationCode(code) == nil)
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let seconds = max(0, Int(ceil(model.resendAfter.timeIntervalSince(tick.date))))
                Button(seconds > 0 ? L10n.text("\(seconds) 秒后重发") : L10n.text("重新发送")) {
                    code = ""
                    if let address = model.pendingEmail { model.requestCode(email: address) }
                }
                .monospacedDigit().disabled(seconds > 0)
            }
            Button(L10n.text("更换邮箱")) { model.changeEmail() }.buttonStyle(.borderless)
        }
    }

    private func requestCode() {
        if !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.requestCode(email: email) }
    }

    // Do not truncate a pasted longer code or silently drop embedded characters.
    static func verificationCode(_ input: String) -> String? {
        let digits = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return digits.wholeMatch(of: /[0-9]{4}/) == nil ? nil : digits
    }

    private func verify() {
        guard let digits = Self.verificationCode(code) else { return }
        model.signIn(code: digits)
        code = ""
    }
}
