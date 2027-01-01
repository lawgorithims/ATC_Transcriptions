import SwiftUI

// The 3D view's pieces of the app's existing chrome. Each is its own small view so that the edit to the
// file that hosts it is one line. The palette is always passed in as a value; the model is read from the
// environment only for an action or a piece of state.

/// The strip in the opaque top chrome while the 3D view is up: what this picture is, what it is not, and
/// the way out.
///
/// It lives in the top chrome, like the strip for a plate on the map, so that it cannot be covered by
/// anything the picture draws and cannot scroll away. It is NOT gated on anything the pilot can switch
/// off: the caption is the statement that this is an advisory picture, and the moment it can be hidden it
/// stops being one.
///
/// ⚠️ The caption is never truncated. It wraps to as many lines as the width needs.
struct Flight3DStrip: View {

    let palette: Palette
    @EnvironmentObject var model: AppModel
    @State private var showInfo = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "view.3d")
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(Flight3DWording.title)
                    .font(.dsLabelBold)
                    .foregroundStyle(palette.text)
                Text(Flight3DWording.advisoryCaption)
                    .font(.dsLabelS)
                    .foregroundStyle(palette.textDim)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button {
                Haptics.impact(.light)
                showInfo = true
            } label: {
                Image(systemName: "info.circle").foregroundStyle(palette.textDim)
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("flight3d-info")
            .accessibilityLabel("About the 3D view")
            Button {
                Haptics.impact(.light)
                model.exitFlight3D()
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(palette.textDim)
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("flight3d-exit")
            .accessibilityLabel("Close 3D view")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(palette.surface)
        .accessibilityElement(children: .contain)     // or this identifier shadows the two buttons' own
        .accessibilityIdentifier("flight3d-strip")
        .sheet(isPresented: $showInfo) {
            Flight3DInfoSheet(palette: palette).environmentObject(model)
        }
    }
}

/// The rows under the top chrome: what is drawn and what is not (always), the note that the bank shown is
/// estimated (while it is), and one row for each thing the picture has to say about itself.
///
/// The layer line is always there. An empty sky and a dead traffic feed look the same in the picture, and
/// this line is where the pilot reads which one it is.
///
/// Never hit-testable: the rows lie over the picture, and every touch belongs to it.
struct Flight3DStatusStack: View {

    let palette: Palette
    @ObservedObject private var controller = Flight3DController.shared

    var body: some View {
        let status = controller.status
        VStack(spacing: 6) {
            row(status.layerLine, icon: "square.3.layers.3d", caution: false, id: "flight3d-layer-line")
            if status.showsAttitudeCaption {
                row(Flight3DWording.attitudeCaption, icon: "info.circle", caution: false, id: "flight3d-attitude-caption")
            }
            ForEach(status.chips) { chip in
                row(chip.text, icon: chip.isCaution ? "exclamationmark.triangle" : "info.circle",
                    caution: chip.isCaution, id: "flight3d-chip-\(chip.id)")
            }
        }
        .allowsHitTesting(false)
    }

    /// One row in the look of the map's status pills. The identifier is on the text itself, so a UI test
    /// reads the sentence verbatim as that element's label.
    private func row(_ text: String, icon: String, caution: Bool, id: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(caution ? palette.warn : palette.text)
                .accessibilityHidden(true)
            Text(text)
                .font(.dsLabel)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(id)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(palette.overlay, in: Capsule())
        .overlay(Capsule().stroke(caution ? palette.warn : palette.border, lineWidth: DS.Stroke.hairline))
        .foregroundStyle(palette.text)
    }
}

/// The two camera controls, in the place and the look of the chart's own side buttons: which way the
/// camera looks, and how much ground it takes in.
///
/// Both show the controller's mirrors of the camera, which outlive the view, so the buttons read the same
/// after the pilot has been to the chart and back.
struct Flight3DSideControls: View {

    let palette: Palette
    @ObservedObject private var controller = Flight3DController.shared

    var body: some View {
        let behind = controller.cameraMode == .chase
        let range = String(format: "%.0f", controller.rangeNm)
        VStack(spacing: 0) {
            Button {
                Haptics.impact(.light)
                controller.toggleCameraMode()
            } label: {
                Image(systemName: behind ? "airplane" : "arrow.down.to.line")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(palette.text)
                    .frame(width: 46, height: 46)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("flight3d-camera-mode")
            .accessibilityLabel(behind ? "Camera: behind" : "Camera: above")
            Divider().frame(width: 28).overlay(palette.border)
            Button {
                Haptics.impact(.light)
                controller.cycleRange()
            } label: {
                Text(range)
                    .font(.system(size: 17, weight: .bold).monospacedDigit())
                    .foregroundStyle(palette.text)
                    .frame(width: 46, height: 46)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("flight3d-range")
            .accessibilityLabel("Range \(range) nautical miles")
        }
        .background(palette.overlay, in: RoundedRectangle(cornerRadius: DS.Radius.r4))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(palette.border, lineWidth: DS.Stroke.control))
    }
}

/// The way into the 3D view from the map: one button with the side stack's own background and border, so
/// it reads as part of that stack. Absent where the 3D view is not available, so nothing on screen offers
/// what cannot be opened.
struct Flight3DEntryButton: View {

    let palette: Palette
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.flight3DAvailable {
            Button {
                Haptics.impact(.light)
                model.requestFlight3D()
            } label: {
                Image(systemName: "view.3d")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(palette.text)
                    .frame(width: 46, height: 46)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            .background(palette.overlay, in: RoundedRectangle(cornerRadius: DS.Radius.r4))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(palette.border, lineWidth: DS.Stroke.control))
            .accessibilityIdentifier("map-3d-toggle")
            .accessibilityLabel(Flight3DWording.title)
        }
    }
}

/// The second way in, as the last row of the layers panel. It is there for the pilot who has hidden the
/// map's side buttons: without it that setting would take the 3D view away with them.
struct Flight3DLayerRow: View {

    let palette: Palette
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.flight3DAvailable {
            Button {
                model.requestFlight3D()
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "view.3d")
                        .frame(width: 20)
                        .foregroundStyle(palette.textDim)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Flight3DWording.title)
                            .font(.callout)
                            .foregroundStyle(palette.text)
                        Text("Advisory picture of terrain, airspace and traffic")
                            .font(.dsLabelS)
                            .foregroundStyle(palette.textDim)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.dsLabelS)
                        .foregroundStyle(palette.textDim)
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("layer-3d-view")
        }
    }
}

/// What the 3D view is and is not, in full, behind the strip's info button. The sentences are the core's;
/// the terrain grid's own advisory is printed as its file gives it.
struct Flight3DInfoSheet: View {

    let palette: Palette
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let paragraphs = Flight3DWording.infoParagraphs(
            terrainAdvisory: Flight3DController.terrain.gridHeader?.advisory,
            bankSynthesised: Flight3DLimits.synthesiseBank)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.dsBody)
                            .foregroundStyle(palette.text)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .background(palette.bg)
            .navigationTitle(Flight3DWording.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(palette.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .accessibilityIdentifier("flight3d-info-sheet")
    }
}

/// Closes the 3D view whenever something asks to SEE the chart: a plate put on the map (from any tab), a
/// new map focus, a new search highlight, a procedure previewed.
///
/// One modifier on the map screen's always-mounted body, not four closures written there: that modifier
/// chain has twice been cut back to stay inside what the type-checker will take.
///
/// ⚠️ `onChange` sees only a CHANGE. Picking the same object a second time changes none of these values;
/// that case is closed where the pick is made, in the model. Leaving is silent when the 3D view is not
/// up, because `exitFlight3D` does and says nothing then.
struct Flight3DAutoExit: ViewModifier {

    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        content
            .onChange(of: model.plateOverlay != nil) { _, on in
                if on { model.exitFlight3D(say: Flight3DWording.closedForChart) }
            }
            .onChange(of: model.mapFocus) { _, focus in
                if focus != nil { model.exitFlight3D(say: Flight3DWording.closedForChart) }
            }
            .onChange(of: model.searchHighlight?.id) { _, id in
                if id != nil { model.exitFlight3D(say: Flight3DWording.closedForChart) }
            }
            .onChange(of: model.previewedProcedure?.id) { _, id in
                if id != nil { model.exitFlight3D(say: Flight3DWording.closedForChart) }
            }
    }
}
