import SwiftUI
import UIKit

/// The one-time offer to download every US chart the pilot's tier includes.
struct FullChartOffer: Equatable {
    let layers: [ChartLayer]
    let packs: Int, bytes: Int
    let needsWiFi: Bool

    private static let key = "atc.fullChartsOffered"
    static func isAnswered(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: key) }
    static func setAnswered(_ d: UserDefaults = .standard) { d.set(true, forKey: key) }

    /// UI tests start the app with the onboarding answered on the command line. An alert over their first screen
    /// would fail them, so they have to ask for it.
    static var isAllowedHere: Bool {
        let args = CommandLine.arguments
        if args.contains("--offer-full-charts") { return true }
        return !args.contains("-atc.onboardingDismissed")
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    /// Any sheet, cover or alert, whichever tab put it up.
    @MainActor static var somethingIsPresented: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .contains { $0.rootViewController?.presentedViewController != nil }
    }

    /// nil when there is nothing to offer yet: no chart tier, no working chart list, no room, or all of it here or
    /// asked for already.
    @MainActor static func current(_ library: ChartLibrary,
                                   can: @MainActor (Capability) -> Bool = { EntitlementStore.shared.can($0) }) async -> FullChartOffer? {
        let layers = FlightPacker.layers.filter { $0.capability.map(can) ?? false }
        guard !layers.isEmpty, await library.warm(), library.serverHasCharts,
              !library.askedLayers.isSuperset(of: layers),
              let all = library.coverage(layers: layers), !all.absent.isEmpty, library.spaceProblem(all.toGet) == nil else { return nil }
        return FullChartOffer(layers: layers, packs: all.absent.count, bytes: all.absent.reduce(0) { $0 + $1.bytes },
                              needsWiFi: await library.connection() == .needsWiFi)
    }

    @MainActor var message: String {
        let device = DeviceName.short
        return "Get the \(packs) charts not yet on this \(device) (\(layers.map(\.title).joined(separator: ", "))), so none is missing "
            + "in the air. That is \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)). "
            + (needsWiFi ? "It starts when you are on Wi-Fi. " : "")
            + "You can also do this later in Settings \u{203A} Downloads."
    }
}

struct FullChartOfferAlert: ViewModifier {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var account: AccountStore

    func body(content: Content) -> some View {
        // The offer waits for the sign-in screen. That screen is an overlay, not a presentation, so
        // `somethingIsPresented` cannot see it, and an alert would come up over the sign-in form. The
        // offer itself is kept, and is shown when the gate opens.
        content.alert("Download every US chart?",
                      isPresented: Binding(get: {
                                               // In a launch that began behind the sign-in screen, the
                                               // offer also waits for a stop: that screen can go away
                                               // because the aircraft started to move, and the offer's
                                               // own quiet-moment check ran before that.
                                               model.fullChartOffer != nil && account.gateIsOpen
                                                   && !(account.askedAtLaunch && model.isRealAircraftMoving)
                                           },
                                           set: { _ in }),
                      presenting: model.fullChartOffer) { _ in
            Button("Download") { model.answerFullChartOffer(true) }
            Button("Not now", role: .cancel) { model.answerFullChartOffer(false) }
        } message: { Text($0.message) }
    }
}
