import XCTest
import Security
@testable import ATCTranscribe

/// The one local fact the account requirement turns on, and the two stores it is kept in.
///
/// What is at stake is a sign-in wall in front of a pilot who already has an account, at a strip
/// with no signal. The launch gate closes only when BOTH stores positively say "not registered",
/// so every test here is about one of two things: a registered device must keep reading as
/// registered when a store loses its copy or will not answer, and nothing but the pilot's own
/// sign-out may write the value that closes the gate.
///
/// Run against a fake Keychain and a private UserDefaults suite. The release gate's signed build
/// has a Keychain that never refuses, so the fake is the only place the refusing paths run at all,
/// the same reason `InstallIdentityFallbackTests` has one.
final class RegistrationLatchTests: XCTestCase {

    /// One account's worth of Keychain: what a read answers, whether a write lands, writes tried,
    /// and which accounts were touched.
    private final class FakeKeychain: KeychainStoring {
        var answer: KeychainBox.Lookup
        var acceptsWrites: Bool
        private(set) var writes = 0
        private(set) var accounts: [String] = []

        init(answer: KeychainBox.Lookup, acceptsWrites: Bool) {
            self.answer = answer
            self.acceptsWrites = acceptsWrites
        }

        func lookup(_ account: String) -> KeychainBox.Lookup {
            if !accounts.contains(account) { accounts.append(account) }
            return answer
        }

        func set(_ account: String, string value: String) -> Bool {
            if !accounts.contains(account) { accounts.append(account) }
            writes += 1
            guard acceptsWrites else { return false }
            answer = .found(Data(value.utf8))
            return true
        }
    }

    /// UserDefaults that counts the object writes made through it, which is the call the latch
    /// uses. Nothing else about it differs, so everything the latch reads is the real thing.
    private final class CountingDefaults: UserDefaults {
        private(set) var writes = 0

        override func set(_ value: Any?, forKey defaultName: String) {
            writes += 1
            super.set(value, forKey: defaultName)
        }
    }

    private typealias Reading = RegistrationLatch.Reading

    private var suite = ""
    private var defaults: CountingDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // A suite of its own, so nothing here can read or leave a latch on the device running the
        // tests: a leftover `released` in the real defaults is a sign-in wall at the next launch.
        suite = "RegistrationLatchTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(CountingDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    private func latch(_ keychain: FakeKeychain) -> RegistrationLatch {
        RegistrationLatch(defaults: defaults, keychain: keychain)
    }

    private func registeredData() -> Data { Data(RegistrationLatch.registeredValue.utf8) }

    // MARK: Read, register, release

    /// A device nobody has written to. This is the one honest "not registered", and the only
    /// reading besides a sign-out that may close the gate.
    func testAFreshDeviceReadsAbsentInBothStores() {
        let reading = latch(FakeKeychain(answer: .absent, acceptsWrites: true)).read()
        XCTAssertEqual(reading, Reading(defaults: .absent, keychain: .absent))
        XCTAssertFalse(reading.isRegistered)
        XCTAssertFalse(reading.isReleased)
        XCTAssertTrue(AccountGate.isClosedAtLaunch(reading),
                      "a fresh install with a working Keychain is the launch that is asked to sign in")
    }

    /// A sign-in writes BOTH stores. One alone is not enough: UserDefaults is the copy that rides a
    /// backup onto a replacement iPad, the Keychain is the copy that survives delete-and-reinstall.
    func testRegisterWritesBothStores() {
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let reading = latch(keychain).register()

        XCTAssertEqual(reading, Reading(defaults: .registered, keychain: .registered))
        XCTAssertTrue(reading.isRegistered)
        XCTAssertFalse(reading.isReleased)
        XCTAssertEqual(defaults.string(forKey: RegistrationLatch.defaultsKey), "registered")
        XCTAssertEqual(keychain.answer, .found(registeredData()))
        XCTAssertEqual(latch(keychain).read(), reading,
                       "what register() returns must be what the next launch reads")
        XCTAssertFalse(AccountGate.isClosedAtLaunch(reading))
    }

    /// The launch back-fill calls `register()` on every launch of a registered device. It must
    /// find both stores already right and leave them alone.
    ///
    /// This matters most for the Keychain: `KeychainBox.set` is delete-then-add, so a rewrite at
    /// every launch is a moment at every launch when the item is gone, and an add the Keychain
    /// then refuses loses the copy for good.
    func testRegisterDoesNotRewriteAStoreThatIsAlreadyCorrect() {
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let subject = latch(keychain)
        subject.register()
        XCTAssertEqual(keychain.writes, 1)
        XCTAssertEqual(defaults.writes, 1)

        for _ in 0..<5 { subject.register() }
        XCTAssertEqual(keychain.writes, 1,
                       "register() rewrote a Keychain item that already said registered. Each "
                       + "rewrite deletes the item first; write only when the value differs.")
        XCTAssertEqual(defaults.writes, 1, "register() rewrote a defaults value that was already right")

        subject.release()
        subject.release()
        XCTAssertEqual(keychain.writes, 2, "one write for the sign-out, none for the repeat")
        XCTAssertEqual(defaults.writes, 2)
    }

    /// The pilot's own sign-out writes a VALUE to both stores, it does not delete.
    ///
    /// An empty store cannot be told from one nobody has written yet, and a device arriving from
    /// 1.0 or 1.0.1 has exactly that. `released` is the positive answer the next launch can act on.
    func testReleaseThenReadIsReleasedInBothStores() {
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let subject = latch(keychain)
        subject.register()

        let reading = subject.release()
        XCTAssertEqual(reading, Reading(defaults: .released, keychain: .released))
        XCTAssertEqual(subject.read(), reading)
        XCTAssertTrue(reading.isReleased)
        XCTAssertFalse(reading.isRegistered)
        XCTAssertEqual(defaults.string(forKey: RegistrationLatch.defaultsKey), "released",
                       "a sign-out must leave the string `released`, not remove the key: a removed "
                       + "key reads as absent, which on a device from 1.0 means nothing at all")
        XCTAssertTrue(AccountGate.isClosedAtLaunch(reading),
                      "after the pilot signs out, the NEXT launch asks for the account again")
    }

    /// Signing in again after a sign-out puts both stores back.
    func testSigningInAgainAfterASignOutRegistersAgain() {
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let subject = latch(keychain)
        subject.register()
        subject.release()
        XCTAssertEqual(subject.register(), Reading(defaults: .registered, keychain: .registered))
        XCTAssertFalse(subject.read().isReleased, "an old sign-out must not outlive the next sign-in")
    }

    // MARK: A store that lost its copy

    /// A replacement iPad restored from a backup: UserDefaults came across, the Keychain item did
    /// not (`KeychainBox` writes `...ThisDeviceOnly`). The device is registered, and the next
    /// `register()` gives the Keychain its copy back.
    func testARestoredIPadIsRegisteredAndGetsItsKeychainCopyBack() {
        defaults.set(RegistrationLatch.registeredValue, forKey: RegistrationLatch.defaultsKey)
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let subject = latch(keychain)

        let restored = subject.read()
        XCTAssertEqual(restored, Reading(defaults: .registered, keychain: .absent))
        XCTAssertTrue(restored.isRegistered, "one store saying yes is enough")
        XCTAssertFalse(AccountGate.isClosedAtLaunch(restored),
                       "a pilot whose iPad was replaced the night before a trip must not meet the "
                       + "sign-in screen on the ramp")

        XCTAssertEqual(subject.register(), Reading(defaults: .registered, keychain: .registered))
        XCTAssertEqual(keychain.writes, 1)
    }

    /// Deleted and reinstalled: the Keychain kept its copy, UserDefaults started empty.
    func testAReinstallIsRegisteredAndGetsItsDefaultsCopyBack() {
        let keychain = FakeKeychain(answer: .found(registeredData()), acceptsWrites: true)
        let subject = latch(keychain)

        let reinstalled = subject.read()
        XCTAssertEqual(reinstalled, Reading(defaults: .absent, keychain: .registered))
        XCTAssertTrue(reinstalled.isRegistered)
        XCTAssertFalse(AccountGate.isClosedAtLaunch(reinstalled))

        XCTAssertEqual(subject.register(), Reading(defaults: .registered, keychain: .registered))
        XCTAssertEqual(keychain.writes, 0, "the Keychain copy was already right and must be left alone")
    }

    // MARK: A Keychain that does not answer

    /// ⚠️ "COULD NOT FIND OUT" IS NOT "NOT REGISTERED".
    ///
    /// A device not unlocked since boot answers -25308 to a read of an item that IS stored, and an
    /// unsigned build answers -34018 to everything. Either one read as `absent` closes the gate on
    /// a registered pilot. It must read `unknown`, the gate must stay open, and a Keychain that
    /// would not look must not be written to.
    func testAKeychainThatWillNotLookReadsUnknownAndIsNeverWrittenTo() {
        for status in [errSecInteractionNotAllowed, errSecMissingEntitlement] {
            defaults.removeObject(forKey: RegistrationLatch.defaultsKey)
            let keychain = FakeKeychain(answer: .unavailable(status), acceptsWrites: true)
            let subject = latch(keychain)

            let fresh = subject.read()
            XCTAssertEqual(fresh, Reading(defaults: .absent, keychain: .unknown), "status \(status)")
            XCTAssertFalse(AccountGate.isClosedAtLaunch(fresh),
                           "a Keychain that answered \(status) closed the gate. That status is "
                           + "\"I did not look\", and it must read as unknown, never as absent.")

            XCTAssertEqual(subject.register(), Reading(defaults: .registered, keychain: .unknown))
            let released = subject.release()
            XCTAssertEqual(released, Reading(defaults: .released, keychain: .unknown))
            XCTAssertFalse(AccountGate.isClosedAtLaunch(released),
                           "one store saying released is not two positive negatives")
            XCTAssertEqual(keychain.writes, 0,
                           "a read the Keychain refused is not evidence about what is stored, so "
                           + "nothing may be written over it (status \(status))")
        }
    }

    /// The Keychain looks, finds nothing, and then refuses the write. The defaults copy alone
    /// carries the registration, and the write is tried again next time, never assumed.
    func testARefusedKeychainWriteStillRegistersAndIsRetried() {
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: false)
        let subject = latch(keychain)

        let reading = subject.register()
        XCTAssertEqual(reading, Reading(defaults: .registered, keychain: .absent),
                       "register() must report what the stores say afterwards, re-read, not what "
                       + "it tried to write")
        XCTAssertTrue(reading.isRegistered)
        XCTAssertFalse(AccountGate.isClosedAtLaunch(reading))

        subject.register()
        XCTAssertEqual(keychain.writes, 2, "a refused write is retried at the next register()")
    }

    /// A sign-out that only half lands leaves the device REGISTERED.
    ///
    /// Either store saying `registered` opens the gate, so the worst a failed write can do is skip
    /// the sign-in screen once. The other direction would be a wall nobody asked for.
    func testASignOutTheKeychainRefusedLeavesTheDeviceRegistered() {
        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let subject = latch(keychain)
        subject.register()

        keychain.acceptsWrites = false
        let reading = subject.release()
        XCTAssertEqual(reading, Reading(defaults: .released, keychain: .registered))
        XCTAssertTrue(reading.isRegistered)
        XCTAssertFalse(AccountGate.isClosedAtLaunch(reading),
                       "a half-finished sign-out must fail toward still registered")
    }

    // MARK: Values this code never wrote

    /// A defaults value of the wrong type, or a string that is neither of ours, is `unknown`.
    ///
    /// `bool(forKey:)` and `string(forKey:)` would both turn these into an answer: false, nil, or
    /// "1". Each of those reads as "not registered" one step later. Unknown is the honest reading,
    /// and unknown opens the gate.
    func testADefaultsValueThisCodeNeverWroteReadsUnknown() {
        let subject = latch(FakeKeychain(answer: .absent, acceptsWrites: true))
        func assertUnknown(_ what: String, line: UInt = #line) {
            let reading = subject.read()
            XCTAssertEqual(reading.defaults, .unknown, "\(what) in UserDefaults", line: line)
            XCTAssertFalse(AccountGate.isClosedAtLaunch(reading),
                           "\(what) in UserDefaults closed the gate. Read the key with "
                           + "object(forKey:) and treat anything that is not our string as unknown.",
                           line: line)
        }

        defaults.set(true, forKey: RegistrationLatch.defaultsKey)
        assertUnknown("a Bool true")
        defaults.set(false, forKey: RegistrationLatch.defaultsKey)
        assertUnknown("a Bool false")
        defaults.set(1, forKey: RegistrationLatch.defaultsKey)
        assertUnknown("an Int")
        defaults.set(registeredData(), forKey: RegistrationLatch.defaultsKey)
        assertUnknown("the right word as Data")
        defaults.set(["registered"], forKey: RegistrationLatch.defaultsKey)
        assertUnknown("an array")
        defaults.set("Registered", forKey: RegistrationLatch.defaultsKey)
        assertUnknown("the right word in the wrong case")
        defaults.set("", forKey: RegistrationLatch.defaultsKey)
        assertUnknown("an empty string")
    }

    /// The same for the Keychain: an item that is there but does not hold one of our two words.
    func testAKeychainItemThisCodeNeverWroteReadsUnknown() {
        let strange: [Data] = [Data("yes".utf8), Data(), Data([0xFF, 0xFE, 0x00]), Data("registered\n".utf8)]
        for data in strange {
            let reading = latch(FakeKeychain(answer: .found(data), acceptsWrites: true)).read()
            XCTAssertEqual(reading, Reading(defaults: .absent, keychain: .unknown),
                           "a Keychain item holding \(Array(data)) must read unknown")
            XCTAssertFalse(AccountGate.isClosedAtLaunch(reading))
        }
    }

    /// A sign-in replaces whatever was there, in both stores.
    func testRegisterReplacesAValueThisCodeNeverWrote() {
        defaults.set(true, forKey: RegistrationLatch.defaultsKey)
        let keychain = FakeKeychain(answer: .found(Data("yes".utf8)), acceptsWrites: true)
        XCTAssertEqual(latch(keychain).register(), Reading(defaults: .registered, keychain: .registered))
    }

    /// The three small translations, one answer at a time.
    func testEachStoreAnswerIsTranslatedOnItsOwnTerms() {
        XCTAssertEqual(RegistrationLatch.answer(defaultsValue: nil), .absent)
        XCTAssertEqual(RegistrationLatch.answer(defaultsValue: "registered"), .registered)
        XCTAssertEqual(RegistrationLatch.answer(defaultsValue: "released"), .released)
        XCTAssertEqual(RegistrationLatch.answer(defaultsValue: "something else"), .unknown)
        XCTAssertEqual(RegistrationLatch.answer(defaultsValue: true), .unknown)

        XCTAssertEqual(RegistrationLatch.answer(lookup: .absent), .absent)
        XCTAssertEqual(RegistrationLatch.answer(lookup: .unavailable(errSecInteractionNotAllowed)), .unknown)
        XCTAssertEqual(RegistrationLatch.answer(lookup: .unavailable(errSecMissingEntitlement)), .unknown)
        XCTAssertEqual(RegistrationLatch.answer(lookup: .found(registeredData())), .registered)
        XCTAssertEqual(RegistrationLatch.answer(lookup: .found(Data("released".utf8))), .released)

        XCTAssertEqual(RegistrationLatch.answer(text: "registered"), .registered)
        XCTAssertEqual(RegistrationLatch.answer(text: "released"), .released)
        XCTAssertEqual(RegistrationLatch.answer(text: "absent"), .unknown,
                       "no stored word means absent: only a missing value does")
    }

    // MARK: Where it is kept

    /// The names the latch is stored under, pinned by value.
    ///
    /// Renaming any of them orphans every latch already written: each registered device then
    /// reads absent/absent at the next launch and meets the sign-in screen. And the Keychain
    /// account must not be one of the two a 401 removes (`AccountStore.clearLocalCredential`), or
    /// the server ending a session would end the registration with it.
    func testTheLatchLivesWhereItAlwaysHas() {
        XCTAssertEqual(RegistrationLatch.defaultsKey, "atc.account.deviceRegistration")
        XCTAssertEqual(RegistrationLatch.keychainService, "com.flycommsight.atctranscribe.account")
        XCTAssertEqual(RegistrationLatch.keychainAccount, "device-registration")
        XCTAssertEqual(RegistrationLatch.registeredValue, "registered")
        XCTAssertEqual(RegistrationLatch.releasedValue, "released")
        XCTAssertFalse(["session-token", "account-snapshot"].contains(RegistrationLatch.keychainAccount),
                       "the latch is stored under an account that clearLocalCredential() removes, "
                       + "so a 401 would clear the registration. Give it an account of its own.")

        let keychain = FakeKeychain(answer: .absent, acceptsWrites: true)
        let subject = latch(keychain)
        subject.register()
        subject.release()
        _ = subject.read()
        XCTAssertEqual(keychain.accounts, [RegistrationLatch.keychainAccount],
                       "the latch touched a Keychain account that is not its own")

        let device = RegistrationLatch.device()
        XCTAssertTrue(device.defaults === UserDefaults.standard)
        XCTAssertEqual((device.keychain as? KeychainBox)?.service, RegistrationLatch.keychainService)
    }
}
