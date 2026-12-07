import ArgumentParser
import Foundation
import VHSCore

/// Cuts a stretch out of a real file with each candidate lossless method and
/// prints what each output really contains. Every line starts with `CUTPROBE|`.
struct CutProbe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cut-probe",
        abstract: "Measure how each lossless cutting method behaves on one file.",
        discussion: """
        Cuts two ranges, one starting on a keyframe and one starting half way \
        to the next, with every method, and prints one CUTPROBE| line per \
        result: where the output really starts and ends against the request, \
        frames repeated or missing, whether the video was copied without \
        re-encoding, edit lists, and the audio offset. Filter with \
        `grep '^CUTPROBE|'`.
        """
    )

    @Argument(help: "The video file to cut from.")
    var file: String

    @Option(help: "Use the first keyframe at or after this many seconds as the first cut start.")
    var startAfter: Double = 30

    @Option(help: "Length of each test cut, in seconds.")
    var length: Double = 10

    @Option(help: "Keep the cut files in this folder instead of deleting them.")
    var keepIn: String?

    func run() async throws {
        let url = URL(fileURLWithPath: file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ValidationError("\(file) does not exist.")
        }
        let experiment = CutExperiment()
        let cuts = try await experiment.defaultCuts(source: url, startAfter: startAfter, length: length)
        let containers = CutContainer.defaults(forExtension: url.pathExtension)
        var keepURL: URL?
        if let keepIn {
            keepURL = URL(fileURLWithPath: keepIn, isDirectory: true)
        }
        let label = url.deletingPathExtension().lastPathComponent

        print(CutExperiment.headerLine)
        _ = try await experiment.run(
            source: url,
            label: label,
            cuts: cuts,
            containers: containers,
            outputDirectory: keepURL,
            log: { line in
                print(line)
                fflush(stdout)
            }
        )
    }
}
