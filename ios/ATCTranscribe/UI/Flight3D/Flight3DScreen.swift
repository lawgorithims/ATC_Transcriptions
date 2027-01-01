import SwiftUI

/// The 3D flight view as the map tab shows it: the Metal picture, the text labels over it, a cover for
/// the times there is nothing to draw, and one invisible element that says what is on screen.
///
/// It stands where the chart engine stands, never beside it: the map screen mounts one or the other, so
/// only one renderer exists at a time.
///
/// ⚠️ Nothing in `body` may publish. The controller is told about the model by the hosted view's update,
/// which publishes nothing; the once-a-second check below runs in a timer callback, which may.
struct Flight3DScreen: View {

    @EnvironmentObject var model: AppModel
    @ObservedObject private var controller = Flight3DController.shared

    let feed: Flight3DFeed
    let topInsetPt: Double
    let bottomInsetPt: Double

    /// Once a second: the watchdog behind "Picture not updating", and the heat check, neither of which
    /// may depend on frames being drawn.
    ///
    /// ⚠️ Held in `@State`, not as a plain property. This view is made again on every publish of the model,
    /// several times a second, and a plain property would be a new timer each time: the subscription
    /// would follow it, and a timer that is replaced more often than it fires never fires.
    @State private var watchdogTick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            // The engine's identifier sits on the hosted view itself. On the stack it would shadow the
            // identifiers of the cover and the status element below.
            Flight3DMetalHost(feed: feed, topInsetPt: topInsetPt, bottomInsetPt: bottomInsetPt)
                .accessibilityIdentifier("map-engine-3d")
            Flight3DLabelCanvas(store: controller.labelStore, theme: Flight3DBridge.theme(model.theme),
                                overlay: model.palette.overlay)
            if controller.cover != .none { cover }
            statusProbe
        }
        .onReceive(watchdogTick) { _ in
            controller.checkWatchdog(nowS: Date().timeIntervalSinceReferenceDate)
        }
    }

    /// Opaque, so that a picture that is not there, or has stopped, is never mistaken for a live one.
    /// Which sentence is shown is decided in the core; only "not updating" offers a way out, because the
    /// other two end by themselves.
    private var cover: some View {
        ZStack {
            model.palette.bg
            VStack(spacing: 14) {
                Text(Flight3DWording.cover(controller.cover) ?? "")
                    .font(.dsHeadline)
                    .foregroundStyle(model.palette.text)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.cover == .notUpdating {
                    Button("Back to chart") { model.exitFlight3D() }
                        .buttonStyle(.outlinedProminent(model.palette))
                        .accessibilityIdentifier("flight3d-cover-exit")
                }
            }
            .padding(24)
        }
        .accessibilityElement(children: .contain)     // or this identifier shadows the button's own
        .accessibilityIdentifier("flight3d-cover")
    }

    /// What a UI test reads to learn what the picture holds (contacts, volumes, cover): pixels cannot be
    /// asked. It is one clear point, so it is read by existence and value and is never something to tap.
    private var statusProbe: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityIdentifier("flight3d-status")
            .accessibilityValue(controller.status.summary)
    }
}

/// The text labels of the frame on screen, drawn over the Metal picture.
///
/// One `Canvas`, not a view for each label: the labels arrive as screen points that move with every frame,
/// and a view hierarchy would be rebuilt many times a second. It observes the label store alone, so a
/// label change re-draws this canvas and nothing else.
///
/// The box drawn for a label is EXACTLY the box the core's layout reserved for it. The layout keeps labels
/// apart by those boxes, so a box drawn to the text's real measure instead would overlap its neighbours.
///
/// Never hit-testable: every touch belongs to the picture underneath.
struct Flight3DLabelCanvas: View {

    @ObservedObject var store: Flight3DLabelStore
    let theme: Flight3DTheme
    let overlay: Color

    private static let cornerRadiusPt: CGFloat = 3

    var body: some View {
        let palette = Flight3DPalette.make(theme)
        let normal = Self.color(palette.labelText)
        let dim = Self.color(palette.labelDim)
        let font = Font.system(size: Flight3DLimits.labelFontPt).monospacedDigit()
        Canvas { context, _ in
            for label in store.labels.prefix(Flight3DLimits.maxLabels) {
                let box = Self.box(of: label)
                context.fill(Path(roundedRect: box, cornerRadius: Self.cornerRadiusPt), with: .color(overlay))
                let text = Text(label.text).font(font).foregroundStyle(Self.isDim(label.kind) ? dim : normal)
                context.draw(text, at: CGPoint(x: box.midX, y: box.midY))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The layout's own box: as wide as the text's character count says, whatever the glyphs measure.
    static func box(of label: Flight3DLabel) -> CGRect {
        let widthPt = (Double(label.text.count) * Flight3DLimits.labelCharWidthPt).rounded(.up)
            + Flight3DLimits.labelBoxPadPt
        return CGRect(x: Double(label.xPt), y: Double(label.yPt), width: widthPt,
                      height: Flight3DLimits.labelLineHeightPt)
    }

    /// Old traffic, ordinary airspace and the range rings are background information and read dimmer.
    private static func isDim(_ kind: Flight3DLabelKind) -> Bool {
        kind == .trafficOld || kind == .airspace || kind == .rangeRing
    }

    /// The text colours come from the core's palette, which is what the night rule is tested on.
    private static func color(_ c: Flight3DColor) -> Color {
        Color(.sRGB, red: Double(c.r), green: Double(c.g), blue: Double(c.b), opacity: Double(c.a))
    }
}
