import Foundation

/// One recording of engine sound: a folder with the sound as the microphone gave it (`sound.wav`), a log of what the
/// listener made of it (`log.jsonl`) and what the pilot noted (`notes.json`). Only a test build makes them
/// (`Features.engineRecorder`). They are for setting the listener's limits on real engines: the replay tool
/// (`ios/Tools/engine_replay`) plays them through the same code on a computer.
struct EngineRecording: Identifiable, Equatable {
    static let soundName = "sound.wav", logName = "log.jsonl", notesName = "notes.json"
    /// Of `sound.wav`, before the samples.
    static let soundHeaderBytes = 44

    /// What went wrong when there is no recording: one line of text each time, next to the recordings.
    static let problemsName = "problems.txt"

    enum Kind: String, Codable {
        case magCheck = "mag check", sound = "sound screen"
        /// Only the log: numbers about the engine in flight, and no sound (`EngineFlightLog`).
        case flight
    }

    /// The first line of the log. Recordings have to stay readable, so everything that is added to these types later has to be
    /// optional.
    struct Header: Codable, Equatable {
        var format = 1
        /// The app that recorded, with its version.
        var app = ""
        /// Model identifier and system version.
        var device = ""
        var started = Date()
        var kind = Kind.magCheck
        var callsign = ""
        var type = ""
        var powerplant = PowerplantSpec()
        /// Samples per second in `sound.wav`.
        var rate = 0
        /// What the audio system says about the microphone. Different devices have different ones.
        var microphone: [String: String] = [:]
        /// What the pilot said before: which run of the test this is, and more about the airplane.
        var about: [String: String] = [:]
    }

    /// Every other line. Only what belongs to its `event` is there.
    struct Event: Codable, Equatable {
        enum Kind: String, Codable {
            /// The pilot tapped a switch position.
            case tap
            /// The listener analyzed the last 2 s of sound.
            case window
            /// It took sound without analyzing it: there is not enough yet.
            case tick
            /// What the mag check shows changed.
            case state
            case result
            case startOver
            /// The state of the device, once a minute.
            case device
            /// Sound is missing here: the app did not run for more than 8 seconds. The listener had only the last 4 of them, and started over.
            case lost
            /// Sound is missing here that never came from the hardware.
            case gap
            case end
            // Of a flight.
            /// The listener looked at 8 seconds of sound, from `t` on.
            case look
            /// An altitude that the listener took.
            case air
            /// What the listener had to say about the engine.
            case notice
        }

        /// Seconds from the start of `sound.wav`.
        var t = 0.0
        /// 4 kHz samples since the start that the listener had taken or dropped by then. The replay goes by this: the sound
        /// file can be a block ahead.
        var taken: Int?
        var event: Kind
        var position: String?
        // window (`EngineWindowResult`)
        var rpm: Double?
        var confidence: Double?
        var between: Double?
        var floor: Double?
        var fire: Double?
        var clipped: Bool?
        /// tick, window: the microphone was overdriven in the sound that was taken.
        var loud: Bool?
        // state
        var isRead: Bool?
        var wait: String?
        var restart: String?
        var readings: [Int?]?
        // result
        var verdict: String?
        /// The BOTH before it, and the mag.
        var left: [Int]?
        var right: [Int]?
        /// The last BOTH before a mag. The pilot is asked whether the tach showed about that.
        var both: Int?
        var closing: String?
        var findings: [String]?
        /// How much rougher LEFT and RIGHT are, dB, and whether that is against BOTH alone (`MagCheckAssist.Comb`).
        var rises: [Double?]?
        var isBothRougher: Bool?
        // device
        var battery: Int?
        var charging: Bool?
        var heat: Int?
        // lost, gap, end
        var samples: Int?
        /// gap: the listener forgot what it had heard, because one piece of it was a hole (`EngineIntake.isHole`).
        var isHole: Bool?
        var why: String?
        /// end: is this recording of use?
        var quality: Quality?
        /// end: samples in the shortest and the longest block that the hardware delivered.
        var blocks: [Int]?
        // look. With `rpm`, everything that the watch gets, to the last digit: the replay has to come to the same notices.
        var spread: Double?
        /// 32 half orders each, as `Float`: the tones' two parts, their noise, and 1 where the microphone hears them.
        var tones: Data?
        var jumps: Double?
        var jumpNoise: Double?
        /// How far RPM swung, and between which values. Also when the look had no `rpm`.
        var swing: Double?
        var top: Double?
        var low: Double?
        /// Speed over the ground, and whether the device was moved.
        var knots: Double?
        var isMoved: Bool?
        /// For a reader: how loud the engine was, and the lines between the beats against one cylinder, dB.
        var level: Double?
        /// air
        var feet: Double?
        /// notice
        var kind: EngineNotice.Kind?
        var isSure: Bool?
    }

    /// Whether the sound is of use. Everything else can be put right at home: the replay can change the taps, the engine and
    /// the rules.
    struct Quality: Codable, Equatable {
        /// Readings in all, those in which the microphone was overdriven, and those in which an engine was found.
        var windows = 0, tooLoud = 0, heard = 0
        /// The loudest sample, as a share of full scale.
        var peak = 0.0

        enum Verdict: Equatable { case good, tooLoud, quiet, silent }
        /// A covered microphone, or no engine near. A run-up is far louder.
        static let quietPeak = 0.0056          // -45 dB
        var peakDB: Double { peak > 0 ? 20 * log10(peak) : -.infinity }
        var verdict: Verdict {
            guard peak > 0 else { return .silent }
            if tooLoud * 10 > windows { return .tooLoud }
            return peak < Quality.quietPeak ? .quiet : .good
        }
    }

    /// What the pilot saw, noted after the engine is off.
    struct Notes: Codable, Equatable {
        enum Place: String, Codable, CaseIterable { case lap, mount, seat, glareshield, other }
        enum Answer: String, Codable, CaseIterable { case yes, no, unsure }
        enum Rough: String, Codable, CaseIterable { case no, left, right, both }
        enum Engine: String, Codable, CaseIterable { case left, right, both }

        /// The tach showed about the RPM that the app read on BOTH. A wrong RPM is wrong by a quarter at least, so nobody has to
        /// read the tach to the last digit.
        var tachAgrees: Bool?
        /// What it showed, when it was something else.
        var tachBoth: Int?
        var place: Place?
        /// Of a twin: the listener hears both, and cannot tell which is which.
        var engine: Engine?
        /// The switch was where the app was told, each time.
        var switchFollowed: Answer?
        /// Where the engine felt rough to the pilot. `both`: on each of the two mags.
        var rough: Rough?
        var text = ""
        var isEmpty: Bool { self == Notes() }
    }

    let folder: URL
    let header: Header
    let seconds: Double
    let bytes: Int
    /// Of a mag check that got that far.
    let result: Event?
    /// nil when the app was ended in the middle of the recording.
    let quality: Quality?
    var notes: Notes

    var id: String { folder.lastPathComponent }
    var title: String { header.callsign.isEmpty ? header.type : header.callsign }
    var isTwin: Bool { header.powerplant.engineCount == 2 }
    /// The RPM on BOTH that `Notes.tachAgrees` is about.
    var askedBoth: Int? { result?.both ?? result?.left?.first }

    // MARK: files

    /// The log and the notes, one way for the app and the replay tool.
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// nil when the folder is not a recording. A last line that was cut short is left out.
    static func readLog(_ folder: URL) -> (header: Header, events: [Event])? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(logName)) else { return nil }
        let lines = data.split(separator: UInt8(ascii: "\n")), d = decoder()
        guard let first = lines.first, let header = try? d.decode(Header.self, from: first) else { return nil }
        return (header, lines.dropFirst().compactMap { try? d.decode(Event.self, from: $0) })
    }

    /// Reads only the lines of the log that a list shows: an hour of recording has thousands.
    init?(_ folder: URL) {
        let d = Self.decoder(), log = folder.appendingPathComponent(Self.logName), newline = UInt8(ascii: "\n")
        guard let data = try? Data(contentsOf: log, options: .mappedIfSafe),
              let header = try? d.decode(Header.self, from: data[..<(data.firstIndex(of: newline) ?? data.endIndex)]),
              header.rate > 0 || header.kind == .flight
        else { return nil }
        self.folder = folder
        self.header = header
        func last(_ kind: Event.Kind) -> Event? {
            data.range(of: Data("\"event\":\"\(kind.rawValue)\"".utf8), options: .backwards).flatMap { found in
                let start = data[..<found.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
                return try? d.decode(Event.self, from: data[start..<(data[found.upperBound...].firstIndex(of: newline) ?? data.endIndex)])
            }
        }
        result = last(.result)
        quality = last(.end)?.quality
        let size = (try? folder.appendingPathComponent(Self.soundName).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        bytes = size + (header.kind == .flight ? data.count : 0)
        seconds = header.kind == .flight ? (last(.end) ?? last(.look))?.t ?? 0 : Double(max(0, size - Self.soundHeaderBytes) / 2) / Double(header.rate)
        notes = (try? Data(contentsOf: folder.appendingPathComponent(Self.notesName)))
            .flatMap { try? Self.decoder().decode(Notes.self, from: $0) } ?? Notes()
    }

    /// All of them, newest first.
    static func all(in directory: URL) -> [EngineRecording] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap(EngineRecording.init)
            .sorted { ($0.header.started, $0.id) > ($1.header.started, $1.id) }
    }

    private static let zipPlace = FileManager.default.temporaryDirectory.appendingPathComponent("Engine recordings to share", isDirectory: true)

    /// iOS makes each zip file in a folder of its own with this name, and leaves it there when the app is ended meanwhile.
    static let systemZips = "CoordinatedZipFile"

    /// The last zip file goes when the next one is made, when a recording is deleted, and when the app starts. Not as soon as
    /// the share sheet closes: the app that gets it can still be reading it.
    static func deleteZip() {
        let files = FileManager.default
        try? files.removeItem(at: zipPlace)
        let left = (try? files.contentsOfDirectory(at: files.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for f in left where f.lastPathComponent.hasPrefix(systemZips) { try? files.removeItem(at: f) }
    }

    /// The folder as one zip file, in a temporary place, for the share sheet. Can take seconds: not on the main thread.
    static func zip(_ folder: URL) throws -> URL {
        deleteZip()
        try FileManager.default.createDirectory(at: zipPlace, withIntermediateDirectories: true)
        let out = zipPlace.appendingPathComponent(folder.lastPathComponent + ".zip")
        var failure: NSError?, made: Result<Void, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &failure) { zipped in
            made = Result { try FileManager.default.copyItem(at: zipped, to: out) }     // `zipped` is gone after this block
        }
        if let failure { throw failure }
        try made.get()
        return out
    }

    /// Returns whether they were saved.
    func save(_ n: Notes) -> Bool {
        guard let data = try? Self.encoder().encode(n) else { return false }
        return (try? data.write(to: folder.appendingPathComponent(Self.notesName), options: .atomic)) != nil
    }
}

/// What is in the folder with the recordings.
struct EngineRecordingList {
    /// Newest first.
    var all: [EngineRecording] = []
    /// When nothing could be recorded, and why. Newest first.
    var problems: [String] = []
    /// There is something to share or delete, even if it is a recording that cannot be read and is not in `all`.
    var isAnything = false
    /// A test build has left reports of flights, and this build has no list of them. They can only be deleted, with everything else.
    var hasFlights = false
    var isEmpty: Bool { !isAnything && !hasFlights }
}

extension EngineRecordingList {
    /// `except`: what is being written just now, a recording and the log of a flight.
    init(in directory: URL, except: URL?...) {
        let open = Set(except.compactMap { $0?.lastPathComponent })
        all = EngineRecording.all(in: directory).filter { !open.contains($0.id) }
        let text = (try? String(contentsOf: directory.appendingPathComponent(EngineRecording.problemsName), encoding: .utf8)) ?? ""
        problems = text.split(separator: "\n").reversed().map(String.init)
        isAnything = Self.names(directory).contains { !open.contains($0) }
    }

    private static func names(_ directory: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] }

    /// Also what no list shows: a recording that cannot be read, and the list of what was not recorded. But not what is being written just now,
    /// because the rest of it would go into a file that is gone. `flights`: what a test build noted about flights goes too, in a build that has no
    /// list of them. False: something could not be deleted.
    static func deleteAll(in directory: URL, flights: EngineFlightStore? = nil, except: URL?...) -> Bool {
        let open = Set(except.compactMap { $0?.lastPathComponent })
        var isDone = flights?.removeAll() ?? true
        for name in names(directory) where !open.contains(name) {
            if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) == nil { isDone = false }
        }
        return isDone
    }
}
