import ArgumentParser
import Foundation
import VHSCore

/// Runs the detector on a tape and checks the result against a truth file the
/// owner wrote by hand. See docs/truth-file-format.md.
struct Eval: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "eval",
        abstract: "Check a run against a hand-written truth file; exits non-zero on any failure.",
        discussion: """
        Reports how many true boundaries were found by an automatic cut, how \
        many only by a suggested cut, how many were missed, and how many \
        automatic cuts were false. With --export-dir it also decodes the \
        exported files to count lost frames of picture and measure the blank \
        at each end of every file. Any non-zero measure is a failure.
        """
    )

    @Argument(help: "The truth file (JSON).")
    var truth: String

    @Option(help: "The tape to analyse. Defaults to the truth file's \"source\", beside the truth file.")
    var tape: String?

    @Option(help: "Folder of exported files to measure for lost picture and blank at the ends.")
    var exportDir: String?

    @Option(help: "Most blank allowed at either end of an exported file, in seconds.")
    var endTolerance: Double = Evaluation.defaultEndTolerance

    @OptionGroup var options: DetectionOptions

    func run() async throws {
        let truthURL = URL(fileURLWithPath: truth)
        let truthFile: TruthFile
        do {
            truthFile = try TruthFile.load(from: truthURL)
        } catch let error as TruthFileError {
            throw ValidationError(error.localizedDescription)
        }

        let tapeURL = try resolveTape(truthFile: truthFile, truthURL: truthURL)

        // Suggestions must stay suggestions: the report counts them apart
        // from automatic cuts.
        var settings = options.pipelineSettings
        settings.applySuggestions = false

        let pipeline = SplitterPipeline()
        let analysis = try await pipeline.analyse(url: tapeURL, settings: settings, progress: reportProgress)
        clearProgressLine()

        // A truth file for another tape would fail every measure for no
        // reason the owner could see.
        if abs(analysis.info.duration - truthFile.duration) > 2 {
            let truthText = String(format: "%.1f", truthFile.duration)
            let tapeText = String(format: "%.1f", analysis.info.duration)
            throw ValidationError(
                "The truth file says the tape is \(truthText)s long, but \(tapeURL.lastPathComponent) is \(tapeText)s."
            )
        }

        var measurements: [ExportMeasurement]?
        if let exportDir {
            let folder = URL(fileURLWithPath: exportDir, isDirectory: true)
            let found = try await ExportMeasurement.measureFolder(
                folder,
                backend: AVFoundationBackend(),
                settings: settings.detection,
                sampling: settings.sampling
            )
            if found.isEmpty {
                throw ValidationError("No video files could be read in \(exportDir).")
            }
            measurements = found
        }

        let cuts = Evaluation.cuts(of: analysis, settings: settings.detection)
        let report = Evaluation.evaluate(
            truth: truthFile,
            automaticCuts: cuts.automatic,
            suggestedCuts: cuts.suggested,
            exports: measurements,
            endTolerance: endTolerance
        )
        printEvaluation(report)
        if !report.passes { throw ExitCode.failure }
    }

    private func resolveTape(truthFile: TruthFile, truthURL: URL) throws -> URL {
        if let tape {
            return URL(fileURLWithPath: tape)
        }
        guard let source = truthFile.source else {
            throw ValidationError("Name the tape with --tape, or add a \"source\" to the truth file.")
        }
        let folder = truthURL.deletingLastPathComponent()
        return URL(fileURLWithPath: source, relativeTo: folder).standardizedFileURL
    }

    private func printEvaluation(_ report: EvaluationReport) {
        print("")
        print("Boundaries")
        print("  found by an automatic cut:        \(report.foundByAutomaticCount)")
        print("  found only by a suggested cut:    \(report.foundBySuggestionCount)")
        print("  missed:                           \(report.missedCount)")
        for result in report.boundaries where result.finding == .foundBySuggestion {
            print("    suggested only: \(result.label)")
        }
        for result in report.boundaries where result.finding == .missed {
            print("    MISSED: \(result.label)")
        }

        print("")
        print("False automatic cuts: \(report.falseCuts.count)")
        for cut in report.falseCuts {
            print("    at \(formatTimecode(cut.time)): \(cut.reason)")
        }

        if let export = report.export {
            print("")
            print("Export (\(export.files.count) files)")
            print("  picture frames expected:  \(export.expectedPictureFrames)")
            print("  picture frames found:     \(export.deliveredPictureFrames)")
            print("  lost frames:              \(export.lostFrames)")
            let worst = String(format: "%.2f", export.worstBlank)
            let allowed = String(format: "%.2f", export.endTolerance)
            print("  worst blank at an end:    \(worst)s (allowed \(allowed)s)")
            for line in export.blankOverTolerance {
                print("    TOO MUCH BLANK: \(line)")
            }
        } else {
            print("")
            print("Export: not measured (give --export-dir to measure lost frames and blank at the ends).")
        }

        print("")
        print(report.passes ? "PASS" : "FAIL")
    }
}
