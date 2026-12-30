import SwiftUI
import UIKit

/// The shape drawn for YOUR aircraft on both chart engines. A display preference only: the colour is
/// never the pilot's to choose, because it carries GPS integrity (blue / orange / red — see
/// `ChartMapView.Coordinator.integrityTint`) and every style below is tinted by that ladder.
///
/// ⚠️ EVERY SHAPE MUST POINT EAST AT ZERO ROTATION. Both engines pre-bake `rot = course - 90`, the
/// convention the original SF "airplane" glyph satisfied by pointing right. The shapes are authored
/// nose-UP (easier to read and to compare with the design mock-up) and turned to nose-east in
/// `points(_:)`; a shape that skipped that turn would put the airplane 90° off its track.
enum OwnshipIconStyle: String, CaseIterable, Identifiable {
    case arrowhead, disc, highWing, lowWing, jet, ring

    /// Picked by the pilot from six mock-ups: a bold dart reads its heading at a glance and covers
    /// less chart than the old disc.
    static let defaultStyle: OwnshipIconStyle = .arrowhead
    static let storageKey = "atc.map.ownshipIcon"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .arrowhead: return "Arrowhead"
        case .disc:      return "Classic disc"
        case .highWing:  return "High-wing"
        case .lowWing:   return "Low-wing"
        case .jet:       return "Swept jet"
        case .ring:      return "Ring and pointer"
        }
    }

    /// Read on every image request, not cached, so a change in Settings reaches a map that is
    /// already on screen the next time it redraws ownship.
    static var current: OwnshipIconStyle {
        UserDefaults.standard.string(forKey: storageKey).flatMap(OwnshipIconStyle.init) ?? defaultStyle
    }

    // MARK: drawing

    /// Nose-up outlines in a 32-unit box (nose toward y = 0). Straight segments only: at 32 pt the
    /// nose curve of the mock-up is below a pixel, so a polygon is the same picture.
    private var noseUpOutline: [CGPoint] {
        func pts(_ a: [(CGFloat, CGFloat)]) -> [CGPoint] { a.map { CGPoint(x: $0.0, y: $0.1) } }
        switch self {
        case .arrowhead:
            return pts([(16, 2), (28, 29), (16, 22.5), (4, 29)])
        case .highWing:
            return pts([(16, 2), (17.4, 3), (17.6, 5), (17.6, 9), (30, 9), (30, 12.5), (17.6, 12.5), (17, 22),
                        (22, 23), (22, 25.5), (16.8, 25.5), (16, 29), (15.2, 25.5), (10, 25.5), (10, 23),
                        (15, 22), (14.4, 12.5), (2, 12.5), (2, 9), (14.4, 9), (14.4, 5), (14.6, 3)])
        case .lowWing:
            return pts([(16, 2), (17.2, 3), (17.5, 6), (17.5, 11), (29, 14), (29, 16.5), (17.3, 16.5),
                        (16.9, 23), (21, 25), (21, 27), (16, 26.5), (11, 27), (11, 25), (15.1, 23),
                        (14.7, 16.5), (3, 16.5), (3, 14), (14.5, 11), (14.5, 6), (14.8, 3)])
        case .jet, .disc:                                // .disc draws the SF glyph instead
            return pts([(16, 1.5), (17.3, 2.8), (17.6, 6), (17.6, 11), (30, 18.5), (30, 21), (17.6, 17),
                        (17.2, 24.5), (21.5, 27.5), (21.5, 29.5), (16, 28), (10.5, 29.5), (10.5, 27.5),
                        (14.8, 24.5), (14.4, 17), (2, 21), (2, 18.5), (14.4, 11), (14.4, 6), (14.7, 2.8)])
        case .ring:
            return pts([(16, 6), (21.5, 20), (16, 17), (10.5, 20)])
        }
    }

    /// Nose-up 32-unit outline → nose-EAST path in a `d`-point square, scaled about the centre by `k`.
    private func path(d: CGFloat, k: CGFloat = 1) -> UIBezierPath {
        let s = d / 34                                   // 32-unit art plus a 1-unit margin each side
        let p = UIBezierPath()
        for (i, q) in noseUpOutline.enumerated() {
            let ex = 32 - q.y, ey = q.x                  // rotate +90°: nose-up → nose-east
            let pt = CGPoint(x: d / 2 + (ex - 16) * s * k, y: d / 2 + (ey - 16) * s * k)
            i == 0 ? p.move(to: pt) : p.addLine(to: pt)
        }
        p.close()
        p.lineJoinStyle = .round
        return p
    }

    /// The symbol in `fill`. White outline for dark bases, a dark hairline for white sectionals —
    /// ownship has to stay readable over every chart, same rule as the traffic chevron.
    ///
    /// `hollow` is for a last known position: an outline with the chart showing through, in any shape.
    func image(fill: UIColor, d: CGFloat = 32, hollow: Bool = false) -> UIImage {
        if hollow { return hollowImage(line: fill, d: d) }
        assert(d > 8, "ownship icon: too small to draw")
        let edge = UIColor.black.withAlphaComponent(0.6)
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let s = d / 34
            switch self {
            case .disc:
                let r = CGRect(x: 0, y: 0, width: d, height: d).insetBy(dx: 1.5, dy: 1.5)
                fill.setFill(); UIBezierPath(ovalIn: r).fill()
                let ring = UIBezierPath(ovalIn: r); ring.lineWidth = 1.5
                UIColor.white.withAlphaComponent(0.9).setStroke(); ring.stroke()
                // The original symbol, kept exactly: the SF "airplane" glyph already points east.
                let cfg = UIImage.SymbolConfiguration(pointSize: d / 2, weight: .black)
                let g = (UIImage(systemName: "airplane", withConfiguration: cfg) ?? UIImage())
                    .withTintColor(.white, renderingMode: .alwaysOriginal)
                g.draw(in: CGRect(x: (d - g.size.width) / 2, y: (d - g.size.height) / 2,
                                  width: g.size.width, height: g.size.height))
            case .ring:
                let r = CGRect(x: d / 2 - 12 * s, y: d / 2 - 12 * s, width: 24 * s, height: 24 * s)
                let o = UIBezierPath(ovalIn: r)
                o.lineWidth = 4.5 * s; edge.setStroke(); o.stroke()
                o.lineWidth = 2.6 * s; fill.setStroke(); o.stroke()
                let a = path(d: d); a.lineWidth = 1 * s
                fill.setFill(); a.fill(); edge.setStroke(); a.stroke()
            case .arrowhead, .highWing, .lowWing, .jet:
                let p = path(d: d)
                fill.setFill(); p.fill()
                p.lineWidth = 1.6 * s; UIColor.white.setStroke(); p.stroke()
                p.lineWidth = 0.6 * s; edge.setStroke(); p.stroke()
            }
        }
    }

    private func hollowImage(line: UIColor, d: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let s = d / 34
            let p = path(d: d, k: 0.94)
            if self == .disc || self == .ring {
                p.append(UIBezierPath(ovalIn: CGRect(x: 2 * s, y: 2 * s, width: 30 * s, height: 30 * s)))
            }
            p.lineWidth = 4.6 * s; UIColor.white.withAlphaComponent(0.9).setStroke(); p.stroke()
            p.lineWidth = 2.2 * s; line.setStroke(); p.stroke()
        }
    }

    /// Ownship with no known direction of travel, whatever shape the pilot picked.
    static func dotImage(fill: UIColor, d: CGFloat = 32, hollow: Bool = false) -> UIImage {
        assert(d > 8, "ownship dot: too small to draw")
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let s = d / 34
            let r = CGRect(x: d / 2 - 8 * s, y: d / 2 - 8 * s, width: 16 * s, height: 16 * s)
            let p = UIBezierPath(ovalIn: r)
            if hollow {
                p.lineWidth = 4.6 * s; UIColor.white.withAlphaComponent(0.9).setStroke(); p.stroke()
                p.lineWidth = 2.2 * s; fill.setStroke(); p.stroke()
                return
            }
            fill.setFill(); p.fill()
            p.lineWidth = 2.6 * s; UIColor.white.setStroke(); p.stroke()
            p.lineWidth = 0.6 * s; UIColor.black.withAlphaComponent(0.6).setStroke(); p.stroke()
        }
    }
}

/// Settings → Aircraft: choose the ownship shape. Previews are drawn by the same code the maps use,
/// turned to 045° so the heading is visible, in nominal blue.
struct OwnshipIconPickerCard: View {
    @EnvironmentObject var model: AppModel
    @AppStorage(OwnshipIconStyle.storageKey) private var raw = OwnshipIconStyle.defaultStyle.rawValue

    var body: some View {
        let p = model.palette
        let selected = OwnshipIconStyle(rawValue: raw) ?? .defaultStyle
        Card(title: "Map icon") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                ForEach(OwnshipIconStyle.allCases) { style in
                    let on = style == selected
                    Button {
                        Haptics.impact(.light)
                        raw = style.rawValue
                    } label: {
                        VStack(spacing: 6) {
                            Image(uiImage: style.image(fill: .systemBlue, d: 40))
                                .rotationEffect(.degrees(-45))      // east-pointing art → 045°
                                .frame(width: 44, height: 44)
                            Text(style.title).font(.dsLabelS)
                                .foregroundStyle(on ? p.accent : p.text)
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(on ? p.accentMuted : Color.clear)
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2)
                            .stroke(on ? p.accent : p.hairline, lineWidth: on ? 1.5 : 0.5))
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ownship-icon-\(style.rawValue)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Text("How your aircraft is drawn on the map. Its colour still shows GPS quality: "
                 + "blue is good, orange is degraded. It is a plain dot until GPS gives a direction of travel.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
