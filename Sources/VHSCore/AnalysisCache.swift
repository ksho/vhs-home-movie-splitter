import CryptoKit
import Foundation

/// Persists the expensive part of analysis.
///
/// Decoding a multi-gigabyte tape takes minutes; re-running detection over
/// already-computed samples takes milliseconds. Caching the samples is what
/// makes threshold tuning practical — change a number, see the new
/// segmentation immediately, without touching the source file again.
public struct AnalysisCache: Sendable {

    public struct Entry: Codable, Sendable {
        public var samples: [FrameSample]
        public var info: MediaInfo
        public var observations: [CachedObservation]
        public var samplingSettings: SamplingSettings

        public init(
            samples: [FrameSample],
            info: MediaInfo,
            observations: [CachedObservation],
            samplingSettings: SamplingSettings
        ) {
            self.samples = samples
            self.info = info
            self.observations = observations
            self.samplingSettings = samplingSettings
        }
    }

    /// `StampObservation` is not `Codable` in its own right; this is its
    /// on-disk shape.
    public struct CachedObservation: Codable, Sendable {
        public var time: Double
        public var stamp: BurnInStamp

        public init(time: Double, stamp: BurnInStamp) {
            self.time = time
            self.stamp = stamp
        }
    }

    private let directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = base.appendingPathComponent("VHSSplitter/Analysis", isDirectory: true)
        }
    }

    public func load(for url: URL, settings: SamplingSettings) -> Entry? {
        guard let key = try? cacheKey(for: url, settings: settings) else { return nil }
        let path = directory.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    public func store(_ entry: Entry, for url: URL, settings: SamplingSettings) {
        guard let key = try? cacheKey(for: url, settings: settings) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: directory.appendingPathComponent("\(key).json"))
    }

    public func clear() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    /// Keyed on identity *and* on the settings that produced the samples, so a
    /// changed sample rate never silently reuses the wrong data. Detection
    /// thresholds are deliberately excluded — those replay from cache, which
    /// is the entire point.
    private func cacheKey(for url: URL, settings: SamplingSettings) throws -> String {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values.fileSize ?? 0
        let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0

        let identity = [
            url.standardizedFileURL.path,
            String(size),
            String(format: "%.0f", modified),
            String(settings.samplesPerSecond),
            String(settings.analysisWidth),
            String(settings.analysisHeight),
        ].joined(separator: "|")

        let digest = SHA256.hash(data: Data(identity.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
