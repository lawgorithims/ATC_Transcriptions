import Foundation

struct Flight3DSceneRequest: Equatable, Sendable {
    var epoch: Int
    var plan: Flight3DTerrainPlan
    var volumes: [Flight3DVolumeInput]               // already limited to the airspace radius by the bridge
    var route: [F3Coord]                             // at most maxRoutePoints
    var sceneTopM: Double
    var theme: Flight3DTheme
    var signature: Int                               // the Flight3DInputs.sceneSignature it was built for
}

struct Flight3DStaticScene: Sendable {
    let epoch: Int
    let signature: Int
    let frame: Flight3DLocalFrame
    let surface: Flight3DTerrainSurface
    let terrain: Flight3DMesh
    let airspace: Flight3DAirspaceResult
    let route: [F3Coord]
    let sceneTopM: Double
    let palette: Flight3DPalette
}

enum Flight3DSceneBuilder {
    /// Pure and Sendable in, Sendable out: runs off the main thread.
    static func build(_ request: Flight3DSceneRequest, window: Flight3DTerrainWindow) -> Flight3DStaticScene {
        preconditionFailure("WP8")
    }
    /// max(sceneTopFloorFt, altitude + sceneTopStepFt rounded up to a multiple of sceneTopStepFt), in metres,
    /// keeping `current` while the altitude is within sceneTopHysteresisFt of a step boundary.
    static func sceneTopM(ownAltitudeM: Double?, current: Double?) -> Double { preconditionFailure("WP8") }
}
