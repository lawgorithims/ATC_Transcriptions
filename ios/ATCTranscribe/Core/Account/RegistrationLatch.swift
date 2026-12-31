import Foundation

/// The one local fact the account requirement turns on: **has this device registered an account?**
///
/// # Why this is not the session
///
/// An account is required from this build on, and the obvious way to enforce that is to look at
/// whether the pilot is signed in. That would be a lockout machine. The session is the server's to
/// end: it ages out after thirty unused days, a 401 clears it, a password change on the website
/// kills it, and one bad deploy can answer 401 to every pilot at once. Tie the requirement to the
/// session and each of those puts a sign-in wall in front of a pilot at the next airport, which may
/// be a strip with no signal.
///
/// So there are two values. The **session** (`AccountStore.state` and its token) is network-derived
/// and may end; when it does, Settings says "sign in again" and nothing else changes. The
/// **registration** is this type: local, written when a sign-in succeeds, and cleared only by the
/// pilot's own Sign out or Delete account. Nothing the network says can clear it, so once a device
/// has registered, the launch gate (`AccountGate.isClosedAtLaunch`) never closes again on its own.
///
/// # Two stores, because each fails differently
///
/// - **UserDefaults** rides a device backup onto a replacement iPad, where the Keychain item below
///   does not follow (`KeychainBox` writes `...ThisDeviceOnly`). It cannot say "I did not look".
/// - **The Keychain** is expected to survive delete-and-reinstall. That is the usual iOS
///   behaviour, and nobody has measured it on the export-signed build; if it does not, a
///   reinstalled app reads as a fresh install and is asked again, with the same ways past. And it
///   answers honestly when it cannot look: `-25308` before first unlock, `-34018` in an unsigned
///   build. That honesty is what lets the gate tell "not registered" from "could not find out".
///
/// The read rule is in `AccountGate`: either store saying `registered` opens the gate, and so does
/// either store answering `unknown`. Only two positive negatives close it.
///
/// # A sign-out writes a value, it does not delete
///
/// "Unknown is never negative" means an empty store cannot be told from a store nobody has written
/// yet, and a device arriving from 1.0 or 1.0.1 has exactly that. So the pilot's own sign-out
/// writes the string `released` to both stores: a positive answer the next launch can act on,
/// without weakening the rule for everybody else.
struct RegistrationLatch {

    /// What one store says.
    enum Answer: Equatable {
        /// An account was registered on this device.
        case registered
        /// The pilot signed out or deleted the account, by their own choice.
        case released
        /// The store looked and holds nothing.
        case absent
        /// The store did not answer, or holds something this code never wrote.
        case unknown
    }

    struct Reading: Equatable {
        let defaults: Answer
        let keychain: Answer

        /// Any store saying yes is enough. A store that lost its copy is healed at the next launch.
        var isRegistered: Bool { defaults == .registered || keychain == .registered }
        /// The pilot's own sign-out or deletion is on record somewhere.
        var isReleased: Bool { defaults == .released || keychain == .released }
    }

    static let defaultsKey = "atc.account.deviceRegistration"
    /// The same service as the credential, and deliberately NOT one of the accounts
    /// `AccountStore.clearLocalCredential()` removes: a 401 clears the credential and must leave this.
    static let keychainService = "com.flycommsight.atctranscribe.account"
    static let keychainAccount = "device-registration"
    static let registeredValue = "registered"
    static let releasedValue = "released"

    let defaults: UserDefaults
    let keychain: any KeychainStoring

    /// The latch on this device.
    static func device() -> RegistrationLatch {
        RegistrationLatch(defaults: .standard, keychain: KeychainBox(service: keychainService))
    }

    // MARK: Read

    func read() -> Reading {
        Reading(defaults: Self.answer(defaultsValue: defaults.object(forKey: Self.defaultsKey)),
                keychain: Self.answer(lookup: keychain.lookup(Self.keychainAccount)))
    }

    /// `object(forKey:)`, not `string(forKey:)` or `bool(forKey:)`: a value of the wrong type is
    /// something this code never wrote, and that is `unknown`, not `absent`.
    static func answer(defaultsValue: Any?) -> Answer {
        guard let defaultsValue else { return .absent }
        guard let text = defaultsValue as? String else { return .unknown }
        return answer(text: text)
    }

    /// `lookup`, never the folded `data()`/`string()`: those turn "the Keychain did not answer" into
    /// nil, which here would read as "not registered" and close the gate on a registered device.
    static func answer(lookup: KeychainBox.Lookup) -> Answer {
        switch lookup {
        case .absent:
            return .absent
        case .unavailable:
            return .unknown
        case .found(let data):
            return answer(text: String(decoding: data, as: UTF8.self))
        }
    }

    static func answer(text: String) -> Answer {
        switch text {
        case registeredValue: return .registered
        case releasedValue:   return .released
        default:              return .unknown
        }
    }

    // MARK: Write

    /// Record that this device has registered. Returns what the stores say afterwards, re-read:
    /// the Bool `KeychainBox.set` returns can say yes for a duplicate it did not replace.
    @discardableResult
    func register() -> Reading { write(Self.registeredValue) }

    /// Record the pilot's own sign-out or deletion, so the gate asks again at the NEXT launch.
    @discardableResult
    func release() -> Reading { write(Self.releasedValue) }

    /// Each store is written only when it does not already say `value`, so a routine launch does
    /// not rewrite anything. A Keychain that would not look is not written to either: its refusal
    /// reads as `unknown`, which opens the gate, and that is the safe direction.
    private func write(_ value: String) -> Reading {
        if defaults.string(forKey: Self.defaultsKey) != value {
            defaults.set(value, forKey: Self.defaultsKey)
        }
        switch keychain.lookup(Self.keychainAccount) {
        case .unavailable:
            break
        case .found(let data) where String(decoding: data, as: UTF8.self) == value:
            break
        case .found, .absent:
            _ = keychain.set(Self.keychainAccount, string: value)
        }
        return read()
    }

    // MARK: Test seam

    /// Clear this device's latch. The latch outlives a store instance, so a test that does not
    /// reset it leaks into the next one, the same reason as
    /// `AccountStore.resetHasEverSignedInForTests()`.
    static func resetDeviceForTests() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        KeychainBox(service: keychainService).remove(keychainAccount)
    }
}
