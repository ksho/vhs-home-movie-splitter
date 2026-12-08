import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Public surface

/// A way of copying a time range out of a file without re-encoding.
public enum CutMethod: String, CaseIterable, Sendable {
    /// `AVAssetExportSession` with the passthrough preset and a time range.
    case exportSession = "export-session"
    /// `AVMutableMovie.insertTimeRange` with the sample data copied, then a header write.
    case movieInsert = "movie-insert"
    /// Compressed samples read with a reader and written with a writer, the
    /// writer session starting at the requested start time.
    case readerWriterAtStart = "reader-writer-at-start"
    /// The same, with the writer session starting at the first sample the
    /// reader delivers (normally the keyframe at or before the request).
    case readerWriterFromKeyframe = "reader-writer-from-keyframe"
}

/// The container an experiment output is written to.
public enum CutContainer: String, CaseIterable, Sendable {
    case mp4
    case mov

    var fileType: AVFileType {
        switch self {
        case .mp4: return .mp4
        case .mov: return .mov
        }
    }

    /// The containers worth trying for a source with this file extension.
    public static func defaults(forExtension fileExtension: String) -> [CutContainer] {
        switch fileExtension.lowercased() {
        case "mp4", "m4v":
            return [.mp4]
        default:
            return [.mov, .mp4]
        }
    }
}

/// One requested cut, in source seconds.
public struct CutRequest: Sendable {
    public var label: String
    public var start: Double
    public var end: Double

    public init(label: String, start: Double, end: Double) {
        self.label = label
        self.start = start
        self.end = end
    }
}

/// What one method did for one request. `line` is the `CUTPROBE|row|...` text.
public struct CutExperimentResult: Sendable {
    public let clip: String
    public let cut: String
    public let method: CutMethod
    public let container: CutContainer
    /// The cut itself completed without throwing.
    public let succeeded: Bool
    /// The output could be reopened and measured.
    public let measured: Bool
    public let line: String
}

public enum CutExperimentError: Error, CustomStringConvertible {
    case failed(String)

    public var description: String {
        switch self {
        case .failed(let detail): return detail
        }
    }
}

/// Cuts a range out of a file with each candidate method and measures what
/// each output really contains, against what was asked for.
///
/// Every output line starts with `CUTPROBE|` so a log can be filtered with
/// grep. The experiment records; it does not judge.
public struct CutExperiment: Sendable {

    public init() {}

    static let columns: [String] = [
        "clip", "cut", "method", "container", "req_start", "req_end", "status",
        "out_duration", "first_visible_src", "last_visible_end_src",
        "start_error", "end_error",
        "repeated_before_start", "missing_in_range", "past_end",
        "physical_start_src", "hidden_frames",
        "edit_list", "edit_detail",
        "passthrough", "samples_matched", "codec", "codec_same",
        "audio_first_out", "audio_minus_video_ms", "audio_codec", "audio_codec_same",
        "detail",
    ]

    public static var headerLine: String {
        return "CUTPROBE|columns|" + columns.joined(separator: "|")
    }

    // MARK: - Keyframes and default cuts

    /// Presentation times, ascending, of the video track's sync samples.
    public func keyframeTimes(of url: URL) async throws -> [Double] {
        guard let table = try await SampleTable.read(url: url, mediaType: .video, referencesOnly: true) else { return [] }
        var times: [Double] = []
        for record in table.records where record.isSync {
            times.append(record.pts)
        }
        times.sort()
        return times
    }

    /// One cut starting on a keyframe and one starting half way between that
    /// keyframe and the next, both `length` seconds long, the first keyframe
    /// being at or after `startAfter`.
    public func defaultCuts(source: URL, startAfter: Double, length: Double) async throws -> [CutRequest] {
        let keyframes = try await keyframeTimes(of: source)
        let duration = try await AVURLAsset(url: source).load(.duration).seconds
        var index = 0
        while index + 1 < keyframes.count && keyframes[index] < startAfter {
            index += 1
        }
        guard index + 1 < keyframes.count else {
            throw CutExperimentError.failed("The file has too few keyframes after \(startAfter) s to pick cut points.")
        }
        let onKeyframe = keyframes[index]
        let midGroup = (keyframes[index] + keyframes[index + 1]) / 2.0
        let latestEnd = duration - 0.5
        var cuts: [CutRequest] = []
        let onEnd = min(onKeyframe + length, latestEnd)
        if onEnd > onKeyframe {
            cuts.append(CutRequest(label: "on-keyframe", start: onKeyframe, end: onEnd))
        }
        let midEnd = min(midGroup + length, latestEnd)
        if midEnd > midGroup {
            cuts.append(CutRequest(label: "mid-group", start: midGroup, end: midEnd))
        }
        guard !cuts.isEmpty else {
            throw CutExperimentError.failed("The file is too short for cuts of \(length) s after \(startAfter) s.")
        }
        return cuts
    }

    // MARK: - Running

    /// Cuts every request with every method into every container, measures
    /// each output, and reports through `log`. Outputs go to `outputDirectory`
    /// when given (and stay there); otherwise to a temporary folder that is
    /// removed afterwards.
    public func run(
        source: URL,
        label: String,
        cuts: [CutRequest],
        containers: [CutContainer],
        methods: [CutMethod] = CutMethod.allCases,
        outputDirectory: URL? = nil,
        log: (String) -> Void
    ) async throws -> [CutExperimentResult] {
        guard let video = try await SampleTable.read(url: source, mediaType: .video) else {
            throw CutExperimentError.failed("The source has no video track.")
        }
        let audio = try await SampleTable.read(url: source, mediaType: .audio)
        let sourceInfo = SourceInfo(video: video, audio: audio)

        var keyframeCount = 0
        var largestGap = 0.0
        var previous: Double?
        var firstKeyframes: [String] = []
        for record in video.sortedByTime where record.isSync {
            keyframeCount += 1
            if let previous {
                largestGap = max(largestGap, record.pts - previous)
            }
            previous = record.pts
            if firstKeyframes.count < 8 {
                firstKeyframes.append(Self.seconds(record.pts))
            }
        }
        let sourceDuration = try await AVURLAsset(url: source).load(.duration).seconds
        var sourceLine = "CUTPROBE|source|clip=\(label)"
        sourceLine += "|duration=\(Self.seconds(sourceDuration))"
        sourceLine += "|frame_duration=\(Self.seconds(sourceInfo.frameDuration))"
        sourceLine += "|video_samples=\(video.records.count)"
        sourceLine += "|video_codec=\(video.formatCode)"
        sourceLine += "|audio_codec=\(audio?.formatCode ?? "none")"
        sourceLine += "|keyframes=\(keyframeCount)"
        sourceLine += "|largest_keyframe_gap=\(Self.seconds(largestGap))"
        sourceLine += "|first_keyframes=\(firstKeyframes.joined(separator: ","))"
        log(sourceLine)

        let workDirectory: URL
        if let outputDirectory {
            workDirectory = outputDirectory
        } else {
            workDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("vhs-cutprobe-\(UUID().uuidString)")
        }
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer {
            if outputDirectory == nil {
                try? FileManager.default.removeItem(at: workDirectory)
            }
        }

        var results: [CutExperimentResult] = []
        for cut in cuts {
            for container in containers {
                for method in methods {
                    let name = "\(label)-\(cut.label)-\(method.rawValue).\(container.rawValue)"
                    let output = workDirectory.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: output)

                    var succeeded = false
                    var measured = false
                    var values = Self.blankRow(label: label, cut: cut, method: method, container: container)
                    do {
                        try await Self.perform(method, source: source, request: cut, container: container, output: output)
                        succeeded = true
                        let measurement = try await Self.measure(output: output, request: cut, source: sourceInfo)
                        for (key, value) in measurement {
                            values[key] = value
                        }
                        values["status"] = "ok"
                        measured = true
                    } catch {
                        values["status"] = succeeded ? "unreadable" : "error"
                        values["detail"] = Self.clean(String(describing: error))
                    }
                    let line = Self.row(values)
                    log(line)
                    results.append(CutExperimentResult(
                        clip: label,
                        cut: cut.label,
                        method: method,
                        container: container,
                        succeeded: succeeded,
                        measured: measured,
                        line: line
                    ))
                }
            }
        }
        return results
    }

    // MARK: - Cutting

    private static func perform(
        _ method: CutMethod,
        source: URL,
        request: CutRequest,
        container: CutContainer,
        output: URL
    ) async throws {
        switch method {
        case .exportSession:
            try await exportWithSession(source: source, request: request, container: container, output: output)
        case .movieInsert:
            try await insertIntoMovie(source: source, request: request, container: container, output: output)
        case .readerWriterAtStart:
            try await copyWithReaderAndWriter(
                source: source, request: request, container: container, output: output, fromKeyframe: false
            )
        case .readerWriterFromKeyframe:
            try await copyWithReaderAndWriter(
                source: source, request: request, container: container, output: output, fromKeyframe: true
            )
        }
    }

    private static func range(for request: CutRequest) -> CMTimeRange {
        return CMTimeRange(
            start: CMTime(seconds: request.start, preferredTimescale: 6000),
            end: CMTime(seconds: request.end, preferredTimescale: 6000)
        )
    }

    private static func exportWithSession(
        source: URL,
        request: CutRequest,
        container: CutContainer,
        output: URL
    ) async throws {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw CutExperimentError.failed("Could not create a passthrough export session.")
        }
        guard session.supportedFileTypes.contains(container.fileType) else {
            throw CutExperimentError.failed(
                "The passthrough session does not support \(container.rawValue) for this source."
            )
        }
        session.outputURL = output
        session.outputFileType = container.fileType
        session.timeRange = range(for: request)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        guard session.status == .completed else {
            let detail = session.error.map { String(describing: $0) } ?? "status \(session.status.rawValue)"
            throw CutExperimentError.failed("Export session failed: \(detail)")
        }
    }

    private static func insertIntoMovie(
        source: URL,
        request: CutRequest,
        container: CutContainer,
        output: URL
    ) async throws {
        let asset = AVURLAsset(url: source)
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: output, options: nil)
        try movie.insertTimeRange(range(for: request), of: asset, at: .zero, copySampleData: true)
        try movie.writeHeader(to: output, fileType: container.fileType, options: .addMovieHeaderToDestination)
    }

    private static func copyWithReaderAndWriter(
        source: URL,
        request: CutRequest,
        container: CutContainer,
        output: URL,
        fromKeyframe: Bool
    ) async throws {
        let asset = AVURLAsset(url: source)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range(for: request)
        let writer = try AVAssetWriter(outputURL: output, fileType: container.fileType)

        var lanes: [CopyLane] = []
        let mediaTypes: [AVMediaType] = [.video, .audio]
        for mediaType in mediaTypes {
            let tracks = try await asset.loadTracks(withMediaType: mediaType)
            guard let track = tracks.first else { continue }
            let formats = try await track.load(.formatDescriptions)
            let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(readerOutput) else {
                throw CutExperimentError.failed("The reader refused the \(mediaType.rawValue) track.")
            }
            reader.add(readerOutput)

            let hint: CMFormatDescription? = formats.first
            let input = AVAssetWriterInput(mediaType: mediaType, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            if mediaType == .video {
                input.transform = try await track.load(.preferredTransform)
            }
            guard writer.canAdd(input) else {
                throw CutExperimentError.failed("The writer refused passthrough \(mediaType.rawValue) in \(container.rawValue).")
            }
            writer.add(input)
            lanes.append(CopyLane(output: readerOutput, input: input))
        }
        guard !lanes.isEmpty else {
            throw CutExperimentError.failed("The source has no audio or video track.")
        }

        guard reader.startReading() else {
            throw CutExperimentError.failed("The reader did not start: \(String(describing: reader.error))")
        }
        guard writer.startWriting() else {
            throw CutExperimentError.failed("The writer did not start: \(String(describing: writer.error))")
        }

        var sessionStart = range(for: request).start
        if fromKeyframe {
            guard let first = lanes[0].peek(), first.isValid else {
                throw CutExperimentError.failed("The reader delivered no video sample.")
            }
            sessionStart = first
        }
        writer.startSession(atSourceTime: sessionStart)

        var idle = 0
        while !lanes.allSatisfy({ $0.finished }) {
            let moved = try CopyLane.step(&lanes)
            if writer.status == .failed {
                throw CutExperimentError.failed("The writer failed: \(String(describing: writer.error))")
            }
            if reader.status == .failed {
                throw CutExperimentError.failed("The reader failed: \(String(describing: reader.error))")
            }
            if moved {
                idle = 0
            } else {
                try await Task.sleep(nanoseconds: 2_000_000)
                idle += 1
                if idle > 15_000 {
                    throw CutExperimentError.failed("The writer stopped accepting samples.")
                }
            }
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw CutExperimentError.failed(
                "The writer finished with status \(writer.status.rawValue): \(String(describing: writer.error))"
            )
        }
    }

    // MARK: - Measuring

    private struct SourceInfo {
        let video: SampleTable
        let audio: SampleTable?
        let frameDuration: Double
        let firstPTS: Double
        let sortedPTS: [Double]
        let sizes: [Int]

        init(video: SampleTable, audio: SampleTable?) {
            self.video = video
            self.audio = audio
            let times = video.sortedByTime.map { $0.pts }
            sortedPTS = times
            firstPTS = times.first ?? 0
            if times.count > 1, let first = times.first, let last = times.last {
                frameDuration = (last - first) / Double(times.count - 1)
            } else {
                frameDuration = 1.0 / 30.0
            }
            sizes = video.records.map { $0.size }
        }
    }

    private static func measure(
        output: URL,
        request: CutRequest,
        source: SourceInfo
    ) async throws -> [String: String] {
        var values: [String: String] = [:]

        guard let outVideo = try await SampleTable.read(url: output, mediaType: .video) else {
            throw CutExperimentError.failed("The output has no video track.")
        }
        guard !outVideo.records.isEmpty else {
            throw CutExperimentError.failed("The output video track has no samples.")
        }
        let decoded = try await SampleTable.readDecoded(url: output)
        let outAudio = try await SampleTable.read(url: output, mediaType: .audio)

        let asset = AVURLAsset(url: output)
        values["out_duration"] = seconds(try await asset.load(.duration).seconds)

        let videoEdits = try await editSummary(asset: asset, mediaType: .video)
        let audioEdits = try await editSummary(asset: asset, mediaType: .audio)
        values["edit_list"] = videoEdits.present ? "yes" : "no"
        var detail = "v:" + videoEdits.text
        if outAudio != nil {
            detail += " a:" + audioEdits.text
        }
        values["edit_detail"] = detail

        values["codec"] = outVideo.formatCode
        values["codec_same"] = outVideo.formatCode == source.video.formatCode ? "yes" : "no"
        values["hidden_frames"] = String(outVideo.records.count - decoded.count)

        // Which source samples are these? Byte sizes in decode order identify
        // them when the stream was copied; a re-encode matches nothing.
        let outSizes = outVideo.records.map { $0.size }
        let match = matchSizes(source: source.sizes, output: outSizes)
        let matchedCount = match?.length ?? 0
        let passthrough: String
        if matchedCount == outSizes.count {
            passthrough = "yes"
        } else if matchedCount >= min(4, outSizes.count) {
            passthrough = "partial"
        } else {
            passthrough = "no"
        }
        values["passthrough"] = passthrough
        values["samples_matched"] = "\(matchedCount)/\(outSizes.count)"

        let decodedTimes = decoded.map { $0.pts }.sorted()
        let firstDecoded = decodedTimes.first ?? 0

        var offset: Double?
        if let match, passthrough != "no" {
            let sourceFirst = source.video.records[match.index].pts
            offset = outVideo.records[0].pts - sourceFirst
        }

        if let offset {
            let fd = source.frameDuration
            let tolerance = fd / 2.0
            var visibleKeys = Set<Int>()
            var firstVisible = Double.greatestFiniteMagnitude
            var lastVisible = -Double.greatestFiniteMagnitude
            var before = 0
            var past = 0
            for time in decodedTimes {
                let sourceTime = time - offset
                visibleKeys.insert(Int(((sourceTime - source.firstPTS) / fd).rounded()))
                firstVisible = min(firstVisible, sourceTime)
                lastVisible = max(lastVisible, sourceTime)
                if sourceTime < request.start - tolerance { before += 1 }
                if sourceTime >= request.end - tolerance { past += 1 }
            }
            var missing = 0
            for time in source.sortedPTS where time >= request.start - tolerance && time < request.end - tolerance {
                let key = Int(((time - source.firstPTS) / fd).rounded())
                if !visibleKeys.contains(key) { missing += 1 }
            }
            var physicalStart = Double.greatestFiniteMagnitude
            for record in outVideo.records {
                physicalStart = min(physicalStart, record.pts - offset)
            }
            values["first_visible_src"] = seconds(firstVisible)
            values["last_visible_end_src"] = seconds(lastVisible + fd)
            values["start_error"] = seconds(firstVisible - request.start)
            values["end_error"] = seconds(lastVisible + fd - request.end)
            values["repeated_before_start"] = String(before)
            values["missing_in_range"] = String(missing)
            values["past_end"] = String(past)
            values["physical_start_src"] = seconds(physicalStart)
        }

        if let outAudio, let firstAudio = outAudio.sortedByTime.first {
            values["audio_first_out"] = seconds(firstAudio.pts)
            values["audio_minus_video_ms"] = String(format: "%.1f", (firstAudio.pts - firstDecoded) * 1000.0)
            values["audio_codec"] = outAudio.formatCode
            if let sourceAudio = source.audio {
                values["audio_codec_same"] = outAudio.formatCode == sourceAudio.formatCode ? "yes" : "no"
            }
        } else if source.audio != nil {
            values["audio_codec"] = "missing"
            values["audio_codec_same"] = "no"
        } else {
            values["audio_codec"] = "none"
        }
        return values
    }

    /// Finds where `output` appears inside `source`, as the longest run of
    /// equal values starting at an equal first value. Returns nil when
    /// nothing lines up.
    static func matchSizes(source: [Int], output: [Int]) -> (index: Int, length: Int)? {
        guard let first = output.first, !source.isEmpty else { return nil }
        var bestIndex = -1
        var bestLength = 0
        var index = 0
        while index < source.count {
            if source[index] == first {
                var length = 0
                while length < output.count && index + length < source.count
                    && source[index + length] == output[length] {
                    length += 1
                }
                if length == output.count {
                    return (index, length)
                }
                if length > bestLength {
                    bestLength = length
                    bestIndex = index
                }
            }
            index += 1
        }
        if bestIndex < 0 { return nil }
        return (bestIndex, bestLength)
    }

    private static func editSummary(
        asset: AVURLAsset,
        mediaType: AVMediaType
    ) async throws -> (present: Bool, text: String) {
        let tracks = try await asset.loadTracks(withMediaType: mediaType)
        guard let track = tracks.first else { return (false, "none") }
        let segments = try await track.load(.segments)
        var parts: [String] = []
        var present = segments.count > 1
        for segment in segments {
            let mapping = segment.timeMapping
            if segment.isEmpty {
                present = true
                parts.append("empty@\(seconds(mapping.target.start.seconds))+\(seconds(mapping.target.duration.seconds))")
            } else {
                let sourceStart = mapping.source.start.seconds
                let targetStart = mapping.target.start.seconds
                if abs(sourceStart - targetStart) > 0.0005 { present = true }
                parts.append(
                    "src\(seconds(sourceStart))+\(seconds(mapping.source.duration.seconds))"
                        + ">dst\(seconds(targetStart))"
                )
            }
        }
        return (present, "n=\(segments.count)[" + parts.joined(separator: ";") + "]")
    }

    // MARK: - Formatting

    private static func blankRow(
        label: String,
        cut: CutRequest,
        method: CutMethod,
        container: CutContainer
    ) -> [String: String] {
        var values: [String: String] = [:]
        values["clip"] = label
        values["cut"] = cut.label
        values["method"] = method.rawValue
        values["container"] = container.rawValue
        values["req_start"] = seconds(cut.start)
        values["req_end"] = seconds(cut.end)
        return values
    }

    private static func row(_ values: [String: String]) -> String {
        var cells: [String] = []
        for column in columns {
            let value = values[column] ?? "n/a"
            cells.append(clean(value))
        }
        return "CUTPROBE|row|" + cells.joined(separator: "|")
    }

    static func seconds(_ value: Double) -> String {
        return String(format: "%.3f", value)
    }

    private static func clean(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "|", with: "/")
        result = result.replacingOccurrences(of: "\n", with: " ")
        result = result.replacingOccurrences(of: "\r", with: " ")
        return result
    }
}

// MARK: - Compressed and decoded sample tables

struct SampleRecord {
    var pts: Double
    var duration: Double
    var size: Int
    var isSync: Bool
}

/// Every sample buffer a reader delivers for one track.
struct SampleTable {
    var records: [SampleRecord]
    var formatCode: String

    var sortedByTime: [SampleRecord] {
        return records.sorted { $0.pts < $1.pts }
    }

    /// Compressed samples, in decode order, exactly as stored. With
    /// `referencesOnly` the media data is not read, so sizes come back empty.
    static func read(url: URL, mediaType: AVMediaType, referencesOnly: Bool = false) async throws -> SampleTable? {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: mediaType)
        guard let track = tracks.first else { return nil }
        return try collect(asset: asset, track: track, settings: nil, referencesOnly: referencesOnly)
    }

    /// Decoded video frames, as a player would present them.
    static func readDecoded(url: URL) async throws -> [SampleRecord] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { return [] }
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ]
        let table = try collect(asset: asset, track: track, settings: settings)
        return table.records
    }

    // Blocking reads live in a synchronous function so no async context
    // calls copyNextSampleBuffer directly.
    private static func collect(
        asset: AVAsset,
        track: AVAssetTrack,
        settings: [String: Any]?,
        referencesOnly: Bool = false
    ) throws -> SampleTable {
        let reader = try AVAssetReader(asset: asset)
        let output: AVAssetReaderOutput
        if referencesOnly {
            output = AVAssetReaderSampleReferenceOutput(track: track)
        } else {
            output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw CutExperimentError.failed("The reader refused the track.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw CutExperimentError.failed("The reader did not start: \(String(describing: reader.error))")
        }

        var records: [SampleRecord] = []
        var code = "none"
        while let buffer = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(buffer) == 0 { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            if !time.isValid { continue }
            if code == "none", let description = CMSampleBufferGetFormatDescription(buffer) {
                code = fourCCString(CMFormatDescriptionGetMediaSubType(description))
            }
            let length = CMSampleBufferGetDuration(buffer)
            let duration = length.isValid ? length.seconds : 0.0
            var isSync = true
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) {
                let list = attachments as? [[CFString: Any]]
                if let first = list?.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
                    isSync = !notSync
                }
            }
            records.append(SampleRecord(
                pts: time.seconds,
                duration: duration,
                size: CMSampleBufferGetTotalSampleSize(buffer),
                isSync: isSync
            ))
        }
        if reader.status == .failed {
            throw CutExperimentError.failed("The reader failed: \(String(describing: reader.error))")
        }
        return SampleTable(records: records, formatCode: code)
    }
}

// MARK: - Sample copying

/// One track's way through a reader-to-writer copy.
private struct CopyLane {
    let output: AVAssetReaderTrackOutput
    let input: AVAssetWriterInput
    var pending: CMSampleBuffer?
    var finished = false

    init(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput) {
        self.output = output
        self.input = input
    }

    /// Reads ahead one sample and returns its presentation time.
    mutating func peek() -> CMTime? {
        if pending == nil {
            pending = output.copyNextSampleBuffer()
        }
        guard let pending else { return nil }
        return CMSampleBufferGetPresentationTimeStamp(pending)
    }

    /// Moves what the inputs will take. Returns whether anything moved.
    static func step(_ lanes: inout [CopyLane]) throws -> Bool {
        var moved = false
        for index in lanes.indices {
            if lanes[index].finished { continue }
            while lanes[index].input.isReadyForMoreMediaData {
                var buffer = lanes[index].pending
                lanes[index].pending = nil
                if buffer == nil {
                    buffer = lanes[index].output.copyNextSampleBuffer()
                }
                guard let next = buffer else {
                    lanes[index].input.markAsFinished()
                    lanes[index].finished = true
                    moved = true
                    break
                }
                if !lanes[index].input.append(next) {
                    throw CutExperimentError.failed("The writer refused a sample.")
                }
                moved = true
            }
        }
        return moved
    }
}
