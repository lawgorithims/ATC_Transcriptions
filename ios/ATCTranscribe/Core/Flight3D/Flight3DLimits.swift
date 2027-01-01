import Foundation

// Flight 3D pure core. Every file in this folder imports Foundation and nothing else, and names no type from
// outside the folder, so the whole core compiles and is tested on Linux and in the macOS probe tool.
// Units are in names: M metres, Ft feet, Nm nautical miles, Deg degrees, Kt knots, Fpm feet per minute,
// S seconds, Pt view points, Px drawable pixels. Times are TimeInterval seconds on one monotone clock chosen
// by the caller; nothing in the core reads a clock.

/// Every cap and tuning constant. Nothing else in the feature holds a bare number that bounds a loop or a buffer.
///
/// They live in one place because they are coupled: the dynamic vertex and index caps must hold the whole
/// ribbon budget (8 vertices and 18 indices a segment) plus the glyphs, the terrain caps are the cell cap
/// times four and six, and the rim cap equals the ribbon budget. Change one and read the others.
///
/// ⚠️ A cap is a promise that nothing traps when it is hit: the item is dropped, counted, and the count
/// reaches the screen. Raising a cap without checking the buffers sized from it breaks that promise.
enum Flight3DLimits {
    // Raster
    static let rasterSampleCount = 4                 // 1 is the documented fallback; the ONLY source for MSAA
    static let pixelBudgetPx = 3_200_000
    static let pixelBudgetSlowPx = 1_600_000
    // Layouts
    static let vertexFloats = 8                      // x y z r g b a aux
    static let vertexBytes = 32
    static let uniformBlockFloats = 64               // 256 bytes
    static let uniformBlockCount = 2                 // block 0 world, block 1 clip (identity)
    static let maxBatches = 128
    static let maxDynamicVertices = 57_344
    static let maxDynamicIndices = 122_880
    // Terrain
    static let terrainHalfRows = 60                  // cells north and south of the anchor
    static let terrainMaxHalfCols = 96
    static let terrainHalfExtentNm = 60.0
    static let maxTerrainCells = 23_040              // 120 x 192
    static let maxTerrainVertices = 92_160           // 4 per cell
    static let maxTerrainIndices = 138_240           // 6 per cell
    static let reanchorDistanceNm = 6.0
    static let fadeRingStartNm = 46.0
    static let fadeRingEndNm = 54.0
    static let hazeDistanceNm = 40.5                 // 0.75 x fadeRingEndNm
    static let hazeMax = 0.85
    static let contourIntervalM = 152.4              // 500 ft
    static let contourStrength = 0.35
    static let contourGateLo = 1.0e-5                // contour indices per pixel; below this no contour ink
    static let gridStrength = 0.16
    static let lineHalfWidthPx = 0.6
    static let hillshadeHorizontalGain = 4.0         // lighting only; geometry is never exaggerated
    // Awareness
    static let warningClearanceM = 30.48             // 100 ft
    static let cautionClearanceM = 304.8             // 1,000 ft
    static let awarenessMix = 0.70
    static let awarenessAgreementM = 30.0            // drawn altitude vs AGL-reading altitude
    static let lowNoteBelowConservativeAglM = 304.8  // 1,000 ft; metres, like the three values it is compared with
    static let hatchPeriodPt = 8.0
    static let groundEnterBelowKt = 30.0
    static let groundExitAtOrAboveKt = 40.0
    static let groundMaxAboveSurfaceM = 60.0         // slow AND this close to the drawn surface = on the ground
    static let groundExitAboveSurfaceM = 90.0        // higher than this above the drawn surface = airborne at any speed
    // Airspace
    static let airspaceRadiusNm = 40.0
    static let maxVolumes = 96
    static let maxLiveTfrVolumes = 32
    static let maxRingVertices = 256
    static let maxAirspaceVertices = 49_152
    static let maxAirspaceIndices = 147_456
    static let maxRimPoints = 6_000                  // = maxRibbonSegments: one rim point is one ribbon segment
    static let wallAlpha: Float = 0.10
    static let wallAlphaSafety: Float = 0.14         // TFR, P, R
    static let floorCapAlpha: Float = 0.12
    static let ceilingCapAlpha: Float = 0.05
    static let upcomingAlphaScale: Float = 0.5
    static let sceneTopFloorFt = 18_000.0
    static let sceneTopStepFt = 6_000.0
    static let sceneTopHysteresisFt = 500.0
    static let surfaceFloorBelowLowestM = 50.0
    static let areaGateRelative = 1.0e-6
    static let minRingAreaM2 = 30_000.0
    static let resortEyeMoveM = 500.0
    static let minGroundTransmission = 0.5
    static let minGroundTransmissionShare = 0.90
    // Traffic
    static let trafficRadiusNm = 40.0
    static let maxContacts = 64
    static let trafficEaseS = 0.6
    static let trafficSnapNm = 2.0
    static let trafficHollowAfterS = 15.0
    static let trafficRemoveAfterS = 60.0
    static let trafficAgeTextStepS = 5.0
    static let trendThresholdFpm = 500.0
    static let echoIdentityRadiusNm = 0.3
    static let echoIdentityVerticalFt = 300.0
    static let echoKinematicRadiusNm = 0.15
    static let echoKinematicVerticalFt = 200.0
    static let echoKinematicTrackDeg = 20.0
    static let echoKinematicSpeedKt = 15.0
    static let echoKinematicSnapshots = 3
    static let trafficSpanPt = 26.0
    static let trafficMinSpanM = 30.0
    static let groundRingSpanShare = 0.75            // ground ring radius = share x the glyph's span
    static let groundDiscSpanShare = 0.5             // ground disc radius = share x the glyph's span
    static let ghostAlpha: Float = 0.35
    static let poleDashCount = 8
    // Ownship (the first four equal Core/OwnshipMotion.swift:54-61; yawFreezeBelowKt equals :40)
    static let ownshipMaxExtrapolationS = 2.0
    static let ownshipMinExtrapolationKt = 15.0
    static let ownshipEaseS = 0.6
    static let ownshipSnapNm = 0.25
    static let altitudeEaseS = 0.6
    static let altitudeSnapM = 150.0
    static let synthesiseBank = true                 // false: model flies wings level and the caption goes
    static let bankMaxDeg = 30.0
    static let bankMinSpeedKt = 40.0
    static let bankMaxFixAgeS = 2.0
    static let bankEaseS = 1.2
    static let ownshipSpanPt = 46.0
    static let ownshipMinSpanM = 12.0
    static let headingEaseS = 0.5
    static let integrityRingCautionSpanShare = 0.8   // ring radius = share x the ownship span
    static let integrityRingWarningSpanShare = 1.1
    static let integrityRingSegments = 24
    // Camera
    static let rangeStepsNm: [Double] = [5, 10, 20]
    static let chaseTetherShare = 0.12               // tether = max(share x range, chaseMinTetherNm)
    static let chaseMinTetherNm = 0.5
    static let aboveTetherShare = 0.35
    static let aboveElevationDeg = 60.0
    static let framingHorizonMin = 0.02              // clamps of the framing fractions of the full view height
    static let framingAircraftMax = 0.95
    static let framingMinGap = 0.05                  // aircraft at least this far below the horizon line
    static let minElevationDeg = 8.0
    static let maxElevationDeg = 80.0
    static let dragYawDegPerPt = 0.35
    static let dragElevationDegPerPt = 0.25
    static let orbitReturnAfterS = 10.0
    static let orbitReturnEaseS = 0.8
    static let yawFollowEaseS = 1.0
    static let yawFreezeBelowKt = 2.9
    static let minEyeClearanceM = 30.0
    static let nearShare = 0.05                      // near = clamp(share x eye-to-ownship distance, nearMinM, nearMaxM)
    static let nearMinM = 5.0
    static let nearMaxM = 100.0
    static let farM = 200_000.0
    // Lines
    static let maxRibbonSegments = 6_000             // 8 vertices and 18 indices each
    static let featherPx = 1.0
    static let rimWidthPt = 1.5
    static let rimSafetyWidthPt = 2.0
    static let routeWidthPt = 3.0
    static let stalkWidthPt = 1.0
    static let poleWidthPt = 1.5
    static let ringWidthPt = 1.0
    static let dashLengthM = 400.0
    static let circleSegments = 12                   // traffic ground rings
    static let rangeRingSegments = 48
    static let maxRoutePoints = 256
    static let routeLiftMinM = 30.0
    static let ringLiftMinM = 5.0                    // ground rings and stalk feet
    static let rimLiftMinM = 20.0                    // ground rims of airspace volumes
    // Labels
    static let maxLabels = 28
    static let labelCharWidthPt = 7.4
    static let labelLineHeightPt = 15.0
    static let labelGapPt = 10.0
    static let labelBoxPadPt = 8.0                   // box width = ceil(count x labelCharWidthPt) + this
    static let labelFontPt = 12.0                    // system font, monospaced digits
    static let labelSlotCount = 4                    // right, left, above, below
    static let labelHideAboveSpeedPtPerS = 250.0     // non-critical labels hide during fast camera motion
    // Pacing
    static let fpsFast = 30
    static let fpsSteady = 15
    static let fpsSlow = 10
    static let speedFastPtPerS = 40.0
    static let speedSteadyPtPerS = 8.0
    static let thermalExitAfterS = 180.0
    static let watchdogNoFrameS = 2.0
    static let watchdogBuildS = 6.0
}
