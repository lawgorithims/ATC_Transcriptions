import AuthenticationServices
import SwiftUI

/// Sign in, or create an account.
///
/// Shown in two places. On a device that has not registered an account it is the middle of the
/// sign-in screen the app opens on (`AccountGateView`). And it is still the page behind
/// Settings → Account, where a pilot whose session has ended signs in again. It has no
/// `NavigationStack` of its own in either: Settings pushes it, and the gate needs none.
///
/// An account is required from this build, but this view is not what requires it and not what
/// lets a pilot past. `AccountGate` decides whether the screen is up, and `AccountGateView` owns
/// "Continue without signing in". So this stays an ordinary form that blocks nothing by itself.
/// `UI/ConsoleView.swift` records what a non-dismissible cover cost this app once — *"bricked,
/// with no way out but a reinstall"* — and the way out of the account screen must never come to
/// depend on anything in here succeeding.
struct SignInView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var account: AccountStore

    private enum Mode: String, CaseIterable {
        case signIn = "Sign in"
        case create = "Create account"
    }

    /// ⚠️ A DEVICE THAT HAS NEVER SIGNED IN OPENS ON "CREATE ACCOUNT".
    ///
    /// This defaulted to `.signIn` for everyone, which put a first-time pilot on the wrong half of
    /// the screen: they type the email and password they have just invented, and the server quite
    /// correctly answers "Incorrect email or password." Nothing in that sentence hints that the
    /// account does not exist yet — it reads as though they have one and have got it wrong, which
    /// is the most confusing thing the screen can say to someone who has never been here.
    ///
    /// The mirror case is much gentler: a returning pilot who lands on Create and enters their real
    /// address gets "An account with that email already exists.", which names the problem and
    /// points at the fix. So the default follows `hasEverSignedIn`, and where that bit is wrong the
    /// error it produces is the harmless one.
    @State private var mode: Mode = AccountStore.hasEverSignedIn ? .signIn : .create
    @State private var email = ""
    @State private var password = ""
    @State private var name = ""

    /// One nonce per attempt, replaced every time the button builds a request. Apple echoes it into
    /// the identity token and the server compares it — see `AppleSignIn.makeNonce`.
    @State private var appleNonce = AppleSignIn.makeNonce()

    @Environment(\.openURL) private var openURL

    private var canSubmit: Bool {
        !account.isWorking
            && Self.looksLikeEmail(email.trimmingCharacters(in: .whitespaces))
            && password.count >= 8
    }

    /// Mirrors `isValidEmail` in the website's `lib/validation.ts`, which is what will actually
    /// judge this.
    ///
    /// The check here was `email.contains("@")`, which is laxer than the server's — so `me@gmail`
    /// enabled the button, cost a network round trip, and came back rejected with "Enter a valid
    /// email address." Verified against production: `probe@example` is a 400. Matching the rule
    /// means the button simply stays dim until the address can actually succeed.
    ///
    /// Deliberately no stricter than the server either: an address this accepts and the server
    /// rejects is a confusing round trip, and one the server accepts and THIS rejects is a button
    /// that never lights up for a perfectly good address, which is worse.
    static func looksLikeEmail(_ value: String) -> Bool {
        guard value.count <= 254 else { return false }
        return value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
    }

    var body: some View {
        let p = model.palette
        ScrollView {
            VStack(spacing: 16) {
                accountNotice(p)

                Card(title: mode.rawValue) {
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("account-mode")

                    if mode == .create {
                        field(p, "Name", text: $name, id: "account-name",
                              placeholder: "Optional", keyboard: .default,
                              capitalization: .words, content: .name)
                    }
                    field(p, "Email", text: $email, id: "account-email",
                          placeholder: "you@example.com", keyboard: .emailAddress,
                          capitalization: .never, content: .username)
                    secureField(p)

                    if let error = account.errorMessage {
                        Text(error)
                            .font(.dsLabelS).foregroundStyle(p.bad)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("account-error")
                    }

                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 8) {
                            if account.isWorking { ProgressView().controlSize(.small) }
                            Text(mode == .signIn ? "Sign in" : "Create account")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.outlinedProminent(p))
                    .disabled(!canSubmit)
                    .opacity(canSubmit ? 1 : 0.5)
                    .accessibilityIdentifier("account-submit")

                    // ⚠️ THE CONSENT LINE BELONGS NEXT TO THE BUTTON THAT CONSTITUTES CONSENT.
                    // There is a legal footnote at the bottom of this page saying the same thing,
                    // and on the Sign in tab it is visible — but the Create tab is a field taller,
                    // which pushed the footnote below the fold of the Settings sheet. So on the one
                    // tab where creating an account IS the act of agreeing, the agreement had
                    // scrolled out of sight. The links stay in the footnote; the sentence comes here.
                    if mode == .create {
                        Text("Creating an account means you agree to the Terms of Service and "
                             + "acknowledge the Privacy Policy, linked below.")
                            .font(.dsLabelS).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("account-consent-inline")
                    }

                    if mode == .signIn {
                        Button("Forgot your password?") {
                            openURL(URL(string: "https://obeliskaerospace.com/forgot-password")!)
                        }
                        .font(.dsLabelS)
                        .foregroundStyle(p.accent)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("account-forgot")
                    }
                }

                federatedCard(p)
                legalFootnote(p)
            }
            .padding(16)
        }
        // Dragging the form puts the keyboard away. On the screen the app opens on there is no
        // page to go back to, and the way out sits under the form, where the keyboard comes up.
        .scrollDismissesKeyboard(.interactively)
        .background(p.bg)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: email) { _, _ in account.errorMessage = nil }
        .onChange(of: password) { _, _ in account.errorMessage = nil }
        .onChange(of: mode) { _, _ in account.errorMessage = nil }
    }

    // MARK: Pieces

    /// The first thing on the page: why Obelisk asks for an account, or that this one was signed out.
    ///
    /// ⚠️ ONE REASON, AND ONLY THE TRUE ONE: the pilot's plan is held on the account. Nothing is sold
    /// in this build and every feature is unlocked, and the notice says that too, so nobody reads a
    /// required account as a paywall. Do not add reasons here that the app does not act on.
    ///
    /// A device that has registered and then lost its session (it aged out, or the password was
    /// changed on the website) gets the other sentence. Nothing is being asked of that pilot at
    /// launch, and the app keeps working, so the notice says so.
    private func accountNotice(_ p: Palette) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle").font(.dsLabel).foregroundStyle(p.accent)
            Text(noticeText)
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("account-notice")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.surfaceAlt)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r4))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(p.border, lineWidth: 1))
    }

    private var noticeText: String {
        if account.isDeviceRegistered && !account.isSignedIn {
            return "You were signed out of your account. Sign in again when you can. Obelisk keeps "
                + "working in the meantime."
        }
        return "Obelisk needs an account. Your plan lives on it. Nothing is sold in this version, "
            + "and every feature is unlocked."
    }

    private func federatedCard(_ p: Palette) -> some View {
        Card(title: "Or continue with") {
            SignInWithAppleButton(.continue) { request in
                appleNonce = AppleSignIn.makeNonce()
                AppleSignIn.configure(request, nonce: appleNonce)
            } onCompletion: { result in
                switch result {
                case .success(let authorization):
                    do {
                        let credential = try AppleSignIn.credential(from: authorization)
                        Task {
                            await account.signInWithApple(identityToken: credential.identityToken,
                                                          nonce: appleNonce,
                                                          fullName: credential.fullName)
                        }
                    } catch {
                        account.report(error)
                    }
                case .failure(let error):
                    account.report(AppleSignIn.mapError(error))
                }
            }
            // Apple ships three styles and none of them is red. On the night theme the whole app
            // emits red only, to protect dark adaptation, so take the darkest option there rather
            // than putting a white rectangle in front of a pilot at altitude.
            .signInWithAppleButtonStyle(model.theme == .day ? .black
                                        : model.theme == .night ? .black : .white)
            .frame(height: 44)
            .disabled(account.isWorking)
            .accessibilityIdentifier("account-apple")

            Button {
                Task { await account.signInWithGoogle() }
            } label: {
                Text("Continue with Google").frame(maxWidth: .infinity)
            }
            .buttonStyle(.outlined(p))
            .disabled(account.isWorking)
            .accessibilityIdentifier("account-google")

            Text("Either one creates an account the first time you use it. If you already signed "
                 + "up on obeliskaerospace.com, use the same method and you'll land on the same "
                 + "account.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func legalFootnote(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("By creating an account you agree to the Terms of Service and acknowledge the "
                 + "Privacy Policy.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Button("Privacy Policy") {
                    openURL(URL(string: "https://obeliskaerospace.com/legal/privacy")!)
                }
                .accessibilityIdentifier("account-privacy")
                Button("Terms of Service") {
                    openURL(URL(string: "https://obeliskaerospace.com/legal/terms")!)
                }
                .accessibilityIdentifier("account-terms")
            }
            .font(.dsLabelS)
            .foregroundStyle(p.accent)
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2)
    }

    // MARK: Fields

    private func field(_ p: Palette, _ label: String, text: Binding<String>, id: String,
                       placeholder: String, keyboard: UIKeyboardType,
                       capitalization: TextInputAutocapitalization,
                       content: UITextContentType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.dsLabel).foregroundStyle(p.textDim)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain).autocorrectionDisabled()
                .textInputAutocapitalization(capitalization)
                .keyboardType(keyboard)
                .textContentType(content)
                // The palette's colour, not the system's: this form is now the first screen an
                // unregistered pilot sees, and on the night theme the system's text is white.
                .font(.dsLabel).foregroundStyle(p.text)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                .accessibilityIdentifier(id)
        }
    }

    private func secureField(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Password").font(.dsLabel).foregroundStyle(p.textDim)
            SecureField(mode == .create ? "At least 8 characters" : "Your password", text: $password)
                .textFieldStyle(.plain)
                .textContentType(mode == .create ? .newPassword : .password)
                .font(.dsLabel).foregroundStyle(p.text)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                .accessibilityIdentifier("account-password")
            if mode == .create {
                Text("8 characters or more.").font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
    }

    private func submit() async {
        let trimmedEmail = email.trimmingCharacters(in: .whitespaces)
        switch mode {
        case .signIn:
            await account.signIn(email: trimmedEmail, password: password)
        case .create:
            let trimmedName = name.trimmingCharacters(in: .whitespaces)
            await account.signUp(email: trimmedEmail,
                                 password: password,
                                 name: trimmedName.isEmpty ? nil : trimmedName)
        }
        if account.isSignedIn { password = "" }
    }
}
