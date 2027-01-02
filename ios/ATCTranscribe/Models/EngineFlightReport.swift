import Foundation

/// Something that the listener noticed about the engine in flight, with the numbers that show why.
///
/// A number that nobody knows is nil: JSON has no NaN.
struct EngineMoment: Codable, Equatable, Identifiable {
    /// The sound at a half order between the beats, where a healthy engine is quiet. 1: as loud as when one cylinder has stopped.
    struct Tone: Codable, Equatable {
        var order: Double
        var before: Double?
        var now: Double?
    }

    var id = UUID()
    var date: Date
    /// Seconds after the start of the report.
    var at: Double
    var kind: EngineNotice.Kind
    /// Enough to interrupt the pilot. The others were only likely, and are for the list after landing.
    var isSure: Bool
    var rpm: Double?
    /// Before.
    var usualRPM: Double?
    /// Of `rpmSwings`: how high it goes. `rpm` is how low.
    var topRPM: Double?
    /// Of `rpmSlides`: for so many seconds RPM has been going down. Of `rpmDips` and `rpmSwings`: for so long it has dropped or swung.
    var slidFor: Double?
    /// Of `uneven`: how far RPM jumps from one quarter second to the next, now and usually.
    var jumps: Double?
    var usualJumps: Double?
    /// How the strength of the beat changed, dB.
    var beatDB: Double?
    var tones: [Tone] = []
    var altitudeFt: Double?
    var groundKt: Double?
}

/// One flight in which the engine was listened to.
struct EngineFlightReport: Codable, Equatable, Identifiable {
    /// RPM over the flight, how far it jumps from one quarter second to the next, and the sound between the beats. nil: not heard.
    struct Point: Codable, Equatable {
        /// Seconds after the start.
        var at: Double
        var rpm: Double?
        var jumps: Double?
        /// 1: as loud as when one cylinder has stopped.
        var between: Double?
    }

    /// A time in which nothing was listened to. Without it, an empty list looks like praise.
    struct Gap: Codable, Equatable {
        /// The names are kept in files.
        enum Why: String, Codable, CaseIterable {
            /// Another app was in front, or the device had locked itself.
            case hidden
            /// Live transcription had the microphone.
            case busy
            case lowPower, hot, lowBattery
            /// It could not be started, or brought no sound.
            case microphone
        }
        /// Seconds after the start.
        var at: Double
        var seconds: Double
        /// nil: nobody knows.
        var why: Why?
    }

    var id = UUID()
    var aircraftID: UUID
    var callsign = ""
    var type = ""
    var engine: PowerplantSpec
    var start: Date
    /// nil: the app was closed in flight.
    var end: Date?
    /// Looks at the sound, 8 seconds each; those in which the engine was heard; and those that were compared with earlier ones.
    var looks = 0, heard = 0, compared = 0
    var moments: [EngineMoment] = []
    var points: [Point] = []
    var gaps: [Gap] = []
    /// Something was noticed, and the pilot has not seen the list of it yet.
    var isUnread = false
    /// A notice that was told in flight and not closed yet, in this report or in the one before it of the same flight. When iOS has ended the app, it
    /// comes back with this.
    var openNotice: EngineMoment.ID?
    /// Without an end: for so many seconds after the start the app was known to run.
    var ranFor: Double?
    /// The airplane was seen on the ground since then. Until that is known, the flight can go on after the next start of the app.
    var isOver: Bool?

    var title: String { callsign.isEmpty ? type : callsign }
    /// So far something is known about the flight.
    var through: Date { end ?? start.addingTimeInterval(max(points.last?.at ?? 0, moments.last?.at ?? 0, ranFor ?? 0)) }
}

extension EngineMoment {
    /// The lines between the beats up to this half order are drawn. The higher ones are lost in the wind.
    static let drawnSlots = 16
    /// With more noise than this in a line, as a share of what one cylinder makes, it says nothing.
    static let mostNoise: Float = 0.6

    /// `time`: seconds after the start of the report.
    init(_ n: EngineNotice, map: HalfOrderMap, at time: Double, date: Date, air: FlightConditions) {
        func known(_ v: Double) -> Double? { v.isFinite ? v : nil }
        self.init(date: date, at: time, kind: n.kind, isSure: n.isSure, rpm: known(n.rpm), usualRPM: known(n.usualRPM))
        topRPM = known(n.topRPM)
        slidFor = n.kind.isOfRPM ? known(n.time - n.since) : nil
        let share = n.kind == .uneven ? (rpm ?? .nan) / 1_000 : .nan          // the watch counts in thousandths of RPM
        jumps = known(n.jumps * share)
        usualJumps = known(n.usualJumps * share)
        altitudeFt = air.altitudeFt
        groundKt = air.groundKt
        guard !n.kind.isOfRPM, n.now.count > 0 else { return }
        if n.before.count > 0 { beatDB = known(n.now.levelDB - n.before.levelDB) }
        for i in 0..<EngineMoment.drawnSlots where map.isBetween[i] {
            let tone = Tone(order: HalfOrderMap.order(i), before: EngineMoment.cylinders(n.before, map, i), now: EngineMoment.cylinders(n.now, map, i))
            if tone.before != nil || tone.now != nil { tones.append(tone) }
        }
        assert(tones.count <= EngineMoment.drawnSlots)
    }

    private static func cylinders(_ m: LookMean, _ map: HalfOrderMap, _ i: Int) -> Double? {
        let one = map.cylinder(m.power, m.inBand, at: i)
        guard m.inBand[i] > 0, one > 0, m.noise[i] < mostNoise * one else { return nil }
        return Double((m.power[i] / one).squareRoot())
    }
}

/// The last flights, a small file for each. They stay on this device, and out of its backup.
struct EngineFlightStore {
    static let most = 20
    static let folderName = "Engine flights"
    let directory: URL

    init(directory: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        self.directory = directory ?? base.appendingPathComponent(EngineFlightStore.folderName, isDirectory: true)
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    private var files: [URL] { (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] }
    var isEmpty: Bool { files.isEmpty }

    /// Newest first. A file that cannot be read, from another version perhaps, is left alone.
    func load() -> [EngineFlightReport] {
        let d = EngineRecording.decoder()
        return files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? d.decode(EngineFlightReport.self, from: $0) } }
            .sorted { $0.start > $1.start }
    }

    @discardableResult
    func save(_ r: EngineFlightReport) -> Bool {
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
              let data = try? EngineRecording.encoder().encode(r) else { return false }
        var folder = directory, stays = URLResourceValues()
        stays.isExcludedFromBackup = true
        try? folder.setResourceValues(stays)
        return (try? data.write(to: file(r.id), options: .atomic)) != nil
    }

    func remove(_ r: EngineFlightReport) { try? FileManager.default.removeItem(at: file(r.id)) }

    /// Also what `load` cannot read. False: something could not be deleted.
    func removeAll() -> Bool {
        var isDone = true
        for f in files where (try? FileManager.default.removeItem(at: f)) == nil { isDone = false }
        return isDone
    }
}
