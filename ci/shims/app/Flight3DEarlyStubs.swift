import SwiftUI

// CI ONLY, TEMPORARY. Stand-ins for the two types the Flight 3D Metal view names before the files that
// define them are written. Remove this file when Flight3DController.swift and Flight3DBridge.swift exist.
struct Flight3DFeed: Equatable {}

@MainActor final class Flight3DController: NSObject, ObservableObject {
    static let shared = Flight3DController()
    private override init() { super.init() }
    var isSlow: Bool { false }
    func attach(view: Flight3DMetalView, model: AppModel) { view.controller = self }
    func detach(view: Flight3DMetalView) { view.controller = nil }
    func rendererFailed(model: AppModel?) {}
    func update(model: AppModel, feed: Flight3DFeed) {}
    func setInsets(topPt: Double, bottomPt: Double) {}
    func viewportChanged(widthPt: Double, heightPt: Double, scale: Double) {}
    func drag(dxPt: Double, dyPt: Double) {}
    func endDrag() {}
}
