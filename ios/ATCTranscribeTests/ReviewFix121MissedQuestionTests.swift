import SwiftUI
import XCTest
@testable import ATCTranscribe

/// MISSED asks its question where it can be seen. The console is laid out in a window the size of each device, with
/// a real approach active, and the buttons are looked for in it.
@MainActor
final class MissedQuestionPlaceTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: "atc.map.tfrs")
        FlightPlan.clear()
    }
    override func tearDown() {
        window?.isHidden = true
        window = nil
        _ = setReadable(false)
        UserDefaults.standard.removeObject(forKey: "atc.map.tfrs")
        UserDefaults.standard.removeObject(forKey: "atc.airport")
        FlightPlan.clear()
        super.tearDown()
    }

    private func console(_ m: AppModel, _ size: CGSize, _ wide: UserInterfaceSizeClass, _ tall: UserInterfaceSizeClass) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let view = ConsoleView()
            .environmentObject(m).environmentObject(m.widgetStore).environmentObject(m.flightRecorder)
            .environmentObject(m.logbook).environmentObject(ModelDownloadManager()).environmentObject(NotesStore())
            .environmentObject(MetarStore()).environmentObject(ForecastStore()).environmentObject(TafStore())
            .environmentObject(BatteryDiagnostics()).environmentObject(EntitlementStore.shared)
            .environmentObject(AccountStore())
            .environment(\.horizontalSizeClass, wide).environment(\.verticalSizeClass, tall)
        let w = UIWindow(windowScene: scene)
        w.frame = CGRect(origin: .zero, size: size)
        w.rootViewController = UIHostingController(rootView: view)
        w.isHidden = false
        window = w
    }

    /// SwiftUI builds its accessibility elements only while something is there to read them. This is what the UI
    /// test runner switches on; false when it cannot be.
    private func setReadable(_ on: Bool) -> Bool {
        let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? ""
        guard let lib = dlopen(root + "/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let f = dlsym(lib, "_AXSSetAutomationEnabled") else { return false }
        unsafeBitCast(f, to: (@convention(c) (Int32) -> Void).self)(on ? 1 : 0)
        return true
    }

    /// Where the control with this label is. SwiftUI's elements give their label and not their identifier here.
    private func find(_ label: String) -> CGRect? {
        guard let window else { return nil }
        var queue: [NSObject] = [window], seen = 0
        while !queue.isEmpty, seen < 20_000 {
            let o = queue.removeFirst(); seen += 1
            if o.accessibilityLabel == label { return o.accessibilityFrame }
            queue += (o.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            let n = o.accessibilityElementCount()
            if n != NSNotFound, n > 0 { queue += (0..<min(n, 500)).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
            if let v = o as? UIView { queue += v.subviews }
        }
        return nil
    }

    private func settle(_ seconds: Double = 1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    func testTheQuestionIsOnTheScreen() throws {
        try XCTSkipUnless(setReadable(true), "the accessibility elements cannot be read here")
        let proc = try XCTUnwrap(CIFP.approachProper(airport: "KBED", ident: "R23"))
        for (size, wide, tall) in [(CGSize(width: 844, height: 390), UserInterfaceSizeClass.compact, UserInterfaceSizeClass.compact),
                                   (CGSize(width: 375, height: 667), .compact, .regular),
                                   (CGSize(width: 1194, height: 834), .regular, .regular)] {
            let m = AppModel()
            m.diagnosticActive = true
            m.airport = "KBED"
            m.activateApproach(proc, entry: .vectors)
            XCTAssertNotNil(m.activeApproach)
            try console(m, size, wide, tall)
            settle(3)
            let missed = try XCTUnwrap(find("MISSED"), "no MISSED in \(size)")
            m.armMissedApproach()
            settle()
            let accept = try XCTUnwrap(find("Accept"), "no question in \(size)")
            XCTAssertLessThan(accept.maxY, size.height - 60, "Accept is under the tab bar or off the screen")
            XCTAssertEqual(find("MISSED")?.minY ?? 0, missed.minY, accuracy: 1, "MISSED moved under the finger")
            XCTAssertGreaterThanOrEqual(accept.minY, missed.maxY - 1, "a double tap on MISSED must not land on Accept")
            XCTAssertLessThan(accept.minY - missed.maxY, 60, "the approach's own rows push it down in \(size)")
            window?.isHidden = true
        }
    }
}
