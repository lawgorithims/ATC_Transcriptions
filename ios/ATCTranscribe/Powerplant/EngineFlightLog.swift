import Foundation

/// The numbers of a flight, to check the watch with at home: what each look at the sound gave, the altitudes that the watch took, when the
/// device was moved, and what the watch said. No sound, and no position. `ios/Tools/engine_replay` gives the same numbers to the watch
/// again: that shows how often it is wrong on real engines, and what a change of its limits would do.
///
/// Only a test build has one (`Features.engineRecorder`), and only a flight in which the pilot listens is logged. It lies beside the
/// recordings, to share or delete, and takes about 0.3 MB an hour.
///
/// CODING STANDARD: Power of Ten. One line per look, and one every 4 seconds for the altitude; every file call is checked.
@MainActor
final class EngineFlightLog {
    let directory: URL
    private(set) var folder: URL?
    private var file: FileHandle?
    private let encoder = EngineRecording.encoder()
    private var startedAt = 0.0, last = 0.0
    /// The last line was not written, or only a part of it: the disk is full.
    private var isBroken = false
    private var quality = EngineRecording.Quality()

    init(directory: URL? = nil) { self.directory = directory ?? EngineRecorder.directory }

    func begin(_ r: EngineFlightReport, at now: Double) {
        end("another flight began")
        let header = EngineRecording.Header(app: EngineRecorder.app, device: EngineRecorder.device, started: r.start, kind: .flight,
                                            callsign: r.callsign, type: r.type, powerplant: r.engine, about: ["aircraft": r.aircraftID.uuidString])
        guard let folder = EngineRecorder.makeFolder(header, in: directory), let file = EngineRecorder.openLog(folder) else { return }
        self.folder = folder
        self.file = file
        startedAt = now
        last = 0
        isBroken = false
        quality = EngineRecording.Quality()
        write(header)
        assert(self.file != nil)
    }

    func end(_ why: String) {
        guard let file else { return }
        write(EngineRecording.Event(t: last, event: .end, why: why, quality: quality))
        try? file.close()
        self.file = nil
        folder = nil
        assert(self.file == nil)
    }

    /// The altitude that the watch took.
    func climbed(_ air: FlightConditions, at now: Double) {
        guard let feet = air.altitudeFt, now >= startedAt else { return }
        note(EngineRecording.Event(t: now - startedAt, event: .air, feet: feet))
        assert(feet.isFinite)
    }

    func looked(_ heard: EngineFlightWatch.Heard, groundKt: Double?) {
        let look = heard.look
        quality.windows += 1
        if heard.isEngine { quality.heard += 1 }
        var e = EngineRecording.Event(t: look.time - startedAt, event: .look, knots: groundKt, isMoved: heard.isMoved ? true : nil)
        if look.isHeard {
            e.rpm = look.rpm
            e.spread = look.spread
            e.tones = EngineFlightLog.pack(look)
            e.jumps = look.unevenness.isFinite ? look.unevenness : nil
            e.jumpNoise = look.unevennessNoise
            e.level = look.levelDB.isFinite ? (look.levelDB * 10).rounded() / 10 : nil
            e.between = look.between.isFinite ? (look.between * 10).rounded() / 10 : nil
        }
        if look.swing > 0 {
            e.swing = look.swing
            e.top = look.top
            e.low = look.low
        }
        note(e)
        if let n = heard.notice { note(EngineRecording.Event(t: n.time - startedAt, event: .notice, kind: n.kind, isSure: n.isSure)) }
        assert(quality.heard <= quality.windows)
    }

    private func note(_ e: EngineRecording.Event) {
        last = max(last, e.t)
        write(e)
    }

    private func write<T: Encodable>(_ line: T) {
        guard let file, var data = try? encoder.encode(line) else { return }
        data.append(UInt8(ascii: "\n"))  // p10: alloc-ok a test build's log, a few times a minute
        do {
            // There is room again. What is left of the line that did not fit must not spoil this one.
            if isBroken { try file.write(contentsOf: Data([UInt8(ascii: "\n")])) }  // p10: alloc-ok a test build's log, after a full disk
            try file.write(contentsOf: data)
            isBroken = false
        } catch { isBroken = true }
    }

    // MARK: a look as bytes

    private static let parts = 4

    static func pack(_ look: EngineLook) -> Data {
        var all = [Float](repeating: 0, count: parts * CrankComb.slots)  // p10: alloc-ok a test build's log, a few times a minute
        for i in 0..<CrankComb.slots {
            all[i] = look.tones.re[i]
            all[CrankComb.slots + i] = look.tones.im[i]
            all[2 * CrankComb.slots + i] = look.noise[i]
            all[3 * CrankComb.slots + i] = look.inBand[i]
        }
        assert(all.count == parts * CrankComb.slots)
        return all.withUnsafeBufferPointer { Data(buffer: $0) }  // p10: alloc-ok a test build's log, a few times a minute
    }

    /// The look that the watch had. nil when the line is not one.
    static func look(_ e: EngineRecording.Event, map: HalfOrderMap) -> EngineLook? {
        guard e.event == .look else { return nil }
        var look = EngineLook()
        look.time = e.t
        if let swing = e.swing, let top = e.top, let low = e.low {
            look.swing = swing
            look.top = top
            look.low = low
        }
        guard let rpm = e.rpm, let spread = e.spread, let tones = e.tones, let jumpNoise = e.jumpNoise else { return look }
        guard tones.count == parts * CrankComb.slots * MemoryLayout<Float>.size else { return nil }
        var all = [Float](repeating: 0, count: parts * CrankComb.slots)  // p10: alloc-ok a log is read after the flight
        _ = all.withUnsafeMutableBytes { tones.copyBytes(to: $0) }
        look.rpm = rpm
        look.spread = spread
        look.unevenness = e.jumps ?? .nan
        look.unevennessNoise = jumpNoise
        for i in 0..<CrankComb.slots {
            look.tones.re[i] = all[i]
            look.tones.im[i] = all[CrankComb.slots + i]
            look.noise[i] = all[2 * CrankComb.slots + i]
            look.inBand[i] = all[3 * CrankComb.slots + i]
        }
        map.sumUp(&look)
        assert(look.isHeard)
        return look
    }
}
