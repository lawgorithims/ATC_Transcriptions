import SwiftUI

/// Settings → Account. Shows the sign-in form or the account, depending on state.
///
/// One entry point for both so the Settings row never has to know, and so signing in or out
/// swaps the page in place instead of popping the navigation stack out from under the pilot.
struct AccountScreen: View {
    @EnvironmentObject var account: AccountStore

    var body: some View {
        if account.isSignedIn {
            AccountView()
        } else {
            SignInView()
        }
    }
}

/// The signed-in account: who you are, what your subscription says, and the two ways out.
///
/// # The two ways out wait for the aircraft to stop
///
/// An account is required now, so Sign out and Delete account both bring the sign-in screen back
/// the next time the app opens. Neither is offered while the aircraft is moving. The buttons here
/// are disabled as a courtesy; the guarantee is in `AccountStore`, which refuses both and says why
/// in `errorMessage`, because this view reads `isMoving` only when something else redraws it.
///
/// # What is deliberately NOT here
///
/// There is no upgrade button, no price, and no link to a page that sells anything. App Store
/// guideline 3.1.1 forbids buttons, external links or other calls to action pointing at a
/// purchasing mechanism other than in-app purchase, and that prohibition covers a "subscribe on
/// our website" link however politely it is worded. Showing the *status* of a subscription bought
/// elsewhere is what 3.1.3(b) permits for a multiplatform service, so this page reports and stops.
///
/// When the StoreKit rail lands (M3) the upgrade path belongs here as a real in-app purchase, and
/// `HANDOFF_MONETIZATION.md` §10 has the order of work.
struct AccountView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var account: AccountStore

    @State private var confirmingSignOut = false
    @State private var confirmingDelete = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        let p = model.palette
        ScrollView {
            VStack(spacing: 16) {
                identityCard(p)
                subscriptionCard(p)
                sessionCard(p)
                dangerCard(p)
                legalCard(p)
            }
            .padding(16)
        }
        .background(p.bg)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Quietly re-read on open, so the plan on screen is not a week-old cache.
            await account.refresh()
        }
        // The store's refusal stays in `errorMessage` until something clears it. Once this view
        // sees the aircraft stopped, the sentence is no longer true, so it goes.
        .onChange(of: account.isMoving) { _, moving in
            if !moving, account.errorMessage == AccountStore.waitUntilStopped {
                account.errorMessage = nil
            }
        }
        .alert("Sign out?", isPresented: $confirmingSignOut) {
            Button("Cancel", role: .cancel) { }
            Button("Sign out", role: .destructive) {
                // A new attempt starts clean: an old refusal must not follow the pilot onto the
                // sign-in form this turns into.
                account.errorMessage = nil
                Task { await account.signOut() }
            }
        } message: {
            Text("Your downloaded charts, plates and notes stay on this device. Nothing is deleted. "
                 + "The sign-in screen returns the next time Obelisk opens.")
        }
        .alert("Delete your account?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) { }
            Button("Delete account", role: .destructive) {
                account.errorMessage = nil
                Task { _ = await account.deleteAccount() }
            }
        } message: {
            Text("This permanently deletes your account, signs you out everywhere and cancels any "
                 + "active subscription immediately. It cannot be undone. Charts and notes already "
                 + "on this device are not affected. You will need an account the next time "
                 + "Obelisk opens.")
        }
    }

    // MARK: Cards

    private func identityCard(_ p: Palette) -> some View {
        Card(title: "Signed in") {
            if let user = account.user {
                VStack(alignment: .leading, spacing: 4) {
                    if let name = user.name, !name.isEmpty {
                        Text(name).font(.dsHeadline).foregroundStyle(p.text)
                    }
                    Text(user.email)
                        .font(.dsDataMono).foregroundStyle(user.name == nil ? p.text : p.textDim)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("account-email-shown")
                }
                // ⚠️ "EMAIL NOT YET VERIFIED." USED TO SHOW HERE, AND IT WAS A DEAD END.
                //
                // `emailVerified` defaults to false in the website's schema and is only ever set
                // true by Google or Apple asserting it. Nothing sends a verification email —
                // `sendMail` has exactly one caller in that whole codebase and it is the
                // password-reset route — and there is no verify endpoint and no resend. So every
                // account created with an email and a password displayed a problem, permanently,
                // with nothing anywhere in the app or the site that could clear it.
                //
                // Telling someone their account is in a bad state and offering no way out is worse
                // than saying nothing, and nothing is gated on this flag today in any case.
                //
                // WHEN VERIFICATION LANDS: put this back WITH a resend button beside it, not
                // before. The flag is still decoded and still correct — it is only the unactionable
                // display of it that is gone.
            }
        }
    }

    private func subscriptionCard(_ p: Palette) -> some View {
        let entitlement = account.entitlement
        return Card(title: "Subscription") {
            HStack(spacing: 8) {
                Circle()
                    .fill(entitlement?.active == true ? p.good : p.textDim)
                    .frame(width: 8, height: 8)
                Text(entitlement?.planLabel ?? "Unknown")
                    .font(.dsLabelBold).foregroundStyle(p.text)
                    .accessibilityIdentifier("account-plan")
            }

            if let entitlement, entitlement.active, let end = entitlement.currentPeriodEnd {
                Text(entitlement.cancelAtPeriodEnd
                     ? "Ends \(Self.dateText(end))."
                     : "Renews \(Self.dateText(end)).")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }

            // The honest statement of what this build does, and it is worth being explicit: the
            // entitlement layer grants every capability in this build (see EntitlementStore), so a
            // pilot without a subscription is not missing anything yet and should not be left
            // wondering what they lost. The same two facts are on the sign-in screen, in the same
            // words, so a required account is not read as a paywall.
            Text("Nothing is sold in this version. Every feature is unlocked, whatever this says.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Sign out and Delete account are refused while the aircraft is moving. True when this view
    /// can see that for itself, and also once the store has refused an attempt: `isMoving` is a
    /// plain computed value that publishes nothing, so the view's own reading of it can be old,
    /// and the store's refusal is the one that cannot be.
    private var waitingForStop: Bool {
        account.isMoving || account.errorMessage == AccountStore.waitUntilStopped
    }

    private func stoppedNote(_ p: Palette, id: String) -> some View {
        // The second sentence is for the case the first gets wrong: with no new speed from the
        // receiver, the last one stands, so an aircraft that was moving when GPS went quiet reads
        // as moving until a slower fix arrives or the app is started again.
        Text(AccountStore.waitUntilStopped + " If the aircraft is parked, close and reopen Obelisk.")
            .font(.dsLabelS).foregroundStyle(p.warn)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    private func sessionCard(_ p: Palette) -> some View {
        let moving = account.isMoving
        return Card(title: "This device") {
            // The server has refused this session, and AccountStore is holding the sign-out until
            // the aircraft stops. Said plainly here rather than left as a surprise at the next
            // preflight — and it is the only place the pilot can find out.
            if account.sessionEndedPendingLanding {
                Text("This session has ended on the server. You'll stay signed in until the "
                     + "aircraft is stopped. After that, sign in again when you can. Obelisk keeps "
                     + "working in the meantime.")
                    .font(.dsLabelS).foregroundStyle(p.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account-session-ended-pending")
            }

            Button {
                confirmingSignOut = true
            } label: {
                HStack(spacing: 8) {
                    if account.isWorking { ProgressView().controlSize(.small) }
                    Text("Sign out")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.outlined(p))
            .disabled(account.isWorking || moving)
            .opacity(moving ? 0.5 : 1)
            .accessibilityIdentifier("account-signout")

            // The store's refusal of a sign-out lands in `errorMessage`, and this is the line that
            // shows it next to the button that was pressed.
            if waitingForStop { stoppedNote(p, id: "account-signout-wait") }

            Text("Signs out this device only. Other devices and the website stay signed in.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dangerCard(_ p: Palette) -> some View {
        let moving = account.isMoving
        return Card(title: "Delete account") {
            Text("Removes your account, every sign-in session, any linked Apple or Google identity "
                 + "and your subscription records, and cancels an active subscription immediately.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)

            // Anything else that went wrong with a deletion, in the server's words or ours. The
            // wait-for-a-stop refusal is not an error, and gets the same quiet line as above.
            if waitingForStop {
                stoppedNote(p, id: "account-delete-wait")
            } else if let error = account.errorMessage {
                Text(error)
                    .font(.dsLabelS).foregroundStyle(p.bad)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account-delete-error")
            }

            Button {
                confirmingDelete = true
            } label: {
                Text("Delete account").frame(maxWidth: .infinity)
            }
            .buttonStyle(.plainHaptic)
            .font(.dsLabel)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .foregroundStyle(p.bad)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2)
                .stroke(p.bad, lineWidth: DS.Stroke.control))
            .disabled(account.isWorking || moving)
            .opacity(moving ? 0.5 : 1)
            .accessibilityIdentifier("account-delete")
        }
    }

    private func legalCard(_ p: Palette) -> some View {
        Card(title: "Legal") {
            Button("Privacy Policy") {
                openURL(URL(string: "https://obeliskaerospace.com/legal/privacy")!)
            }
            Button("Terms of Service") {
                openURL(URL(string: "https://obeliskaerospace.com/legal/terms")!)
            }
        }
        .font(.dsLabel)
        .foregroundStyle(p.accent)
        .buttonStyle(.plain)
    }

    private static func dateText(_ date: Date) -> String {
        date.formatted(.dateTime.month(.wide).day().year())
    }
}
