import Foundation

struct Flight3DInputs: Equatable, Sendable {
    var ownship: Flight3DOwnshipInput
    var contacts: [Flight3DContactInput]
    var ownTail: String?
    var layers: Flight3DLayers
    var theme: Flight3DTheme
    var thermalSlow: Bool                            // the app's thermalSerious flag: fills off, chip
    var sceneSignature: Int                          // theme, toggles, TFR ids and windows, route, airspace table
}

struct Flight3DSceneNeed: Equatable, Sendable {
    var epoch: Int                                   // the epoch number to give the request
    var centre: F3Coord
    var sceneTopM: Double
    var signature: Int
}

/// The whole per-frame decision: WHAT is drawn and WHERE. Value type, main-actor confined by its owner.
struct Flight3DEngine: Sendable {
    init() { preconditionFailure("WP8") }
    var camera: Flight3DCamera
    private(set) var scene: Flight3DStaticScene?
    /// Stores the sample; feeds the ownship filter and the traffic tracker from the SAME sample, so the traffic
    /// altitude anchor is `inputs.ownship.altitudeMSLm` (nil when old, missing or last-known).
    mutating func ingest(_ inputs: Flight3DInputs, nowS: TimeInterval) { preconditionFailure("WP8") }
    /// Non-nil when a new static scene should be built: none yet, signature changed, ownship further than
    /// reanchorDistanceNm from the anchor, or the scene top changed. nil without a position.
    func sceneNeed(nowS: TimeInterval) -> Flight3DSceneNeed? { preconditionFailure("WP8") }
    /// Ignores a scene whose epoch is older than the one held.
    mutating func adopt(_ scene: Flight3DStaticScene) { preconditionFailure("WP8") }
    /// Forgets the static scene (the renderer that held its buffers is gone). Keeps the camera, the ownship
    /// filter, the traffic tracker and the epoch counter, so `sceneNeed` is non-nil again and the next epoch
    /// number is higher than any issued before.
    mutating func dropScene() { preconditionFailure("WP8") }
    /// Fills `frame` and `labels` in place (capacity kept, no allocation in steady state). Batches in the fixed
    /// order of the spec. Returns false, touching nothing, when there is no scene, no pose or no camera solution.
    mutating func compose(nowS: TimeInterval, viewport: Flight3DViewport, frame: inout Flight3DFrame,
                          labels: inout [Flight3DLabel]) -> Bool {
        preconditionFailure("WP8")
    }
    /// Valid in every state, including no position (cover waitingForPosition) and no scene (cover preparing).
    func status(nowS: TimeInterval) -> Flight3DStatus { preconditionFailure("WP8") }
    /// `status(nowS:)` when something that feeds it changed since the last non-nil answer, else nil. The check
    /// compares a small key of numbers and builds no string, so it may be called every frame.
    mutating func statusIfChanged(nowS: TimeInterval) -> Flight3DStatus? { preconditionFailure("WP8") }
    /// Earliest time at which time alone changes the picture while nothing animates: the smaller of the
    /// traffic tracker's and the camera's. nil when none.
    func nextTimedChangeS(nowS: TimeInterval) -> TimeInterval? { preconditionFailure("WP8") }
}
