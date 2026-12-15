import SwiftUI

/// AppModel owns authentication and server validation. This view manages display and focus.
struct AccountPreferences: View {
    @ObservedObject var model: AppModel
    private enum Field: Hashable { case email, password }
    @FocusState private var focused: Field?

    private var canSignIn: Bool {
        !model.loginBusy && (model.serverProduction || !model.serverHost.trimmingCharacters(in: .whitespaces).isEmpty)
            && !model.loginEmail.trimmingCharacters(in: .whitespaces).isEmpty && !model.loginPassword.isEmpty
    }

    private var hint: String {
        if !model.serverSavedProduction {
            return L("settings.account.hint_custom_server")
        }
        return Edition.current == .cn
            ? L("account.initial_password_hint")
            : L("account.invited_email_hint")
    }

    var body: some View {
        PreferenceGroup {
            if model.accountSignedIn, !model.serverChoicePending {
                PreferenceRow(L("account.signed_in"), icon: "person.crop.circle", detail: model.accountEmail) {
                    Button(model.confirmingSignOut ? L("account.confirm_sign_out") : L("settings.account.sign_out")) {
                        model.requestSignOut()
                    }
                    .foregroundStyle(model.confirmingSignOut ? Color.red : Color.primary)
                    .disabled(model.loginBusy)
                }
            } else {
                credentials.padding(18)
            }
        }
        ServerNote(text: model.serverNote)
    }

    private var credentials: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsHint(hint)
            TextField(L("account.email_address"), text: $model.loginEmail)
                .textContentType(.username)
                .disableAutocorrection(true)
                .focused($focused, equals: .email)
                .onSubmit { focused = .password }
                .modifier(CredentialField(focused: focused == .email))
            SecureField(L("settings.account.password"), text: $model.loginPassword)
                .textContentType(.password)
                .focused($focused, equals: .password)
                .onSubmit { if canSignIn { model.signIn() } }
                .modifier(CredentialField(focused: focused == .password))
            Button {
                model.signIn()
            } label: {
                Text(model.loginBusy ? L("common.status.signing_in") : L("settings.account.sign_in"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(SettingsPrimaryButton())
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSignIn)
        }
    }
}

struct ServerNote: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            Label(text, systemImage: "info.circle")
                .clientText(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

private struct CredentialField: ViewModifier {
    let focused: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(ClientTypography.body.font)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(scheme == .dark ? Color.white.opacity(0.06) : .white, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                ControlHover { hover in
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(.primary.opacity(focused ? 0.64 : hover.highlighted ? 0.23 : 0.12),
                                      lineWidth: focused ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
            }
    }
}
