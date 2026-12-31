import Foundation

/// A 16-bit mono WAV file that is whole after every `append`: the two sizes in its header are written again each time. So
/// a recording can be read even when the app was ended in the middle of it.
///
/// CODING STANDARD: Power of Ten. Plain file calls, each result checked. After one that failed nothing more is
/// written (`isGood`), and what is there stays readable.
final class WavFile {
    static let headerBytes = EngineRecording.soundHeaderBytes
    /// The sizes in the header have 32 bits.
    static let maxSamples = Int(UInt32.max / 2) - headerBytes

    let rate: Int
    private(set) var count = 0          // samples
    private(set) var isGood = true
    private var file: Int32
    private var header = [UInt8](repeating: 0, count: WavFile.headerBytes)

    /// nil when the file cannot be made.
    init?(path: String, rate: Int) {
        guard rate > 0, rate < 1_000_000 else { return nil }
        self.rate = rate
        file = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard file >= 0 else { return nil }
        fillHeader()
        isGood = header.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) } == WavFile.headerBytes
        guard isGood else { return nil }
        assert(count == 0)
    }

    deinit { close() }

    @discardableResult
    func append(_ samples: UnsafeBufferPointer<Int16>) -> Bool {
        guard isGood, file >= 0, samples.count <= WavFile.maxSamples - count else { return false }
        guard samples.count > 0 else { return true }
        let bytes = 2 * samples.count
        isGood = Darwin.write(file, samples.baseAddress, bytes) == bytes
        guard isGood else { return false }
        count += samples.count
        fillHeader()
        isGood = header.withUnsafeBytes { pwrite(file, $0.baseAddress, $0.count, 0) } == WavFile.headerBytes
        assert(count <= WavFile.maxSamples)
        return isGood
    }

    func close() {
        guard file >= 0 else { return }
        if Darwin.close(file) != 0 { isGood = false }
        file = -1
        assert(file < 0)
    }

    private func fillHeader() {
        let data = 2 * count
        put("RIFF", 0); put(36 + data, 4, bytes: 4); put("WAVE", 8)
        put("fmt ", 12); put(16, 16, bytes: 4); put(1, 20, bytes: 2); put(1, 22, bytes: 2)      // PCM, one channel
        put(rate, 24, bytes: 4); put(2 * rate, 28, bytes: 4); put(2, 32, bytes: 2); put(16, 34, bytes: 2)
        put("data", 36); put(data, 40, bytes: 4)
        assert(header.count == WavFile.headerBytes)
    }

    private func put(_ name: StaticString, _ at: Int) {
        assert(name.utf8CodeUnitCount == 4 && at + 4 <= header.count)
        for i in 0..<4 { header[at + i] = name.utf8Start[i] }
    }

    /// Lowest byte first.
    private func put(_ value: Int, _ at: Int, bytes: Int) {
        assert(value >= 0 && value <= Int(UInt32.max) && at + bytes <= header.count)
        for i in 0..<bytes { header[at + i] = UInt8((value >> (8 * i)) & 0xFF) }
    }
}
