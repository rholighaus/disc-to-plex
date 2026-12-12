import DiscToPlexCore
import Foundation

/// A ripped main feature, confirmed against TMDB, ready to process.
public struct FilmJob: Sendable {
    public var rippedFile: URL
    public var movie: TMDBMovie
    public var discKind: DiscKind

    public init(rippedFile: URL, movie: TMDBMovie, discKind: DiscKind) {
        self.rippedFile = rippedFile
        self.movie = movie
        self.discKind = discKind
    }
}

public struct PipelineConfig: Sendable {
    public var settings: Settings
    /// Local folder or mounted SMB share; Movies/… goes under it.
    public var destinationRoot: URL
    /// Staging area for encodes and subtitles.
    public var workingFolder: URL

    public init(settings: Settings, destinationRoot: URL, workingFolder: URL) {
        self.settings = settings
        self.destinationRoot = destinationRoot
        self.workingFolder = workingFolder
    }
}

public enum PipelineEvent: Sendable, Equatable {
    case probing
    case measuringInterlace
    case planned([String])
    case encoding(fraction: Double)
    case subtitles(SubtitleKind)
    case copying
    case finished
}

public struct PipelineReport: Sendable {
    public var dryRun: Bool
    public var plan: MediaPlan
    public var scanType: ScanType?
    public var videoPath: URL
    public var subtitlePaths: [SubtitleKind: URL]
    /// Wanted subtitles that could not be produced, with the reason.
    public var missingSubtitles: [SubtitleKind: String]
    public var actions: [Action]
    public var notes: [String]
}

public enum PipelineError: Error, Equatable {
    case alreadyInLibrary(URL)
    case probeFailed(String)
}

/// Probe → measure interlacing → plan → encode → subtitles → copy → clean up.
///
/// Probing and interlace measurement only read the rip, so they also run in dry-run.
/// Everything that writes goes through `performer`.
public struct FilmPipeline: Sendable {
    let runner: ProcessRunning
    let tools: ToolLocator
    let performer: ActionPerformer
    let log: ActionLog
    let ocr: SubtitleOCR
    let downloader: SubtitleDownloading?

    public init(runner: ProcessRunning = SystemProcessRunner(), tools: ToolLocator = ToolLocator(),
                performer: ActionPerformer, log: ActionLog,
                ocr: SubtitleOCR = SubtitleOCR(), downloader: SubtitleDownloading? = nil) {
        self.runner = runner
        self.tools = tools
        self.performer = performer
        self.log = log
        self.ocr = ocr
        self.downloader = downloader
    }

    public func run(_ job: FilmJob, config: PipelineConfig,
                    onEvent: @escaping @Sendable (PipelineEvent) -> Void = { _ in }) async throws -> PipelineReport {
        let settings = config.settings
        let naming = settings.naming
        let movie = job.movie
        var notes: [String] = []

        // Fail before hours of encoding if the film is already there.
        let videoPath = config.destinationRoot.appending(path: naming.moviePath(title: movie.title, year: movie.year, tmdbID: movie.id))
        if FileManager.default.fileExists(atPath: videoPath.path) {
            throw PipelineError.alreadyInLibrary(videoPath)
        }

        // 1. Probe (read-only).
        onEvent(.probing)
        let probe = try await runner.runChecked(try tools.locate(.ffprobe), arguments: FFmpegArguments.probe(input: job.rippedFile.path))
        let media: MediaInfo
        do { media = try FFProbeParser.parse(Data(probe.stdout.utf8)) }
        catch { throw PipelineError.probeFailed(String(describing: error)) }

        // 2. Measure interlacing when it can matter (read-only).
        var scanType: ScanType?
        if settings.encoding.videoMode == .hevc, let v = media.video.first, needsInterlaceCheck(v, discKind: job.discKind) {
            onEvent(.measuringInterlace)
            let idet = try await runner.run(try tools.locate(.ffmpeg),
                                            arguments: FFmpegArguments.idet(input: job.rippedFile.path, videoStreamIndex: v.index))
            if let counts = ScanDetector.parse(idet.stderr) {
                scanType = ScanDetector.classify(counts, frameRate: v.frameRate)
                notes.append("Interlace check: \(counts.topFieldFirst + counts.bottomFieldFirst) of \(counts.determined) frames combed → \(scanType?.rawValue ?? "undecided").")
            }
        }

        // 3. Plan.
        let planningContext = PlanningContext(discKind: job.discKind, originalLanguage: movie.language, scanType: scanType)
        let plan = try MediaPlanner.plan(media, context: planningContext, preferences: settings.planningPreferences)
        onEvent(.planned(plan.notes))

        // 4. Encode into the working folder.
        let base = PlexNaming.baseName(title: movie.title, year: movie.year, tmdbID: movie.id)
        let jobFolder = config.workingFolder.appending(path: "job-\(movie.id)")
        let encoded = jobFolder.appending(path: "\(base).mkv")
        try await performer.perform(.createDirectory(jobFolder))
        let titleTag = movie.year.map { "\(movie.title) (\($0))" } ?? movie.title
        let duration = media.durationSeconds
        try await performer.perform(
            .runTool(.ffmpeg, arguments: FFmpegArguments.encode(plan: plan, input: job.rippedFile.path, output: encoded.path, title: titleTag),
                     writes: [encoded]),
            progress: { line in
                if let f = FFmpegProgress.fraction(line: line, durationSeconds: duration) { onEvent(.encoding(fraction: f)) }
            })

        // 5. Subtitles: first source that works, per wanted kind.
        var produced: [SubtitleKind: URL] = [:]
        var missing: [SubtitleKind: String] = [:]
        var extracted: [Int: URL] = [:]          // image tracks already pulled out for OCR
        let context = SubtitleContext(job: job, jobFolder: jobFolder, base: base,
                                      duration: duration, fps: media.video.first?.frameRate?.value)
        for target in plan.subtitles {
            onEvent(.subtitles(target.wanted))
            var reasons: [String] = []
            for source in target.sources where produced[source.produces] == nil {
                let file = jobFolder.appending(path: "\(base).\(source.language.alpha2 ?? source.language.code)\(suffix(source.produces)).srt")
                do {
                    if try await produce(source, into: file, context: context, extracted: &extracted, notes: &notes) {
                        produced[source.produces] = file
                        break
                    }
                    reasons.append(describe(source) + ": nothing usable")
                } catch {
                    reasons.append(describe(source) + ": \(error)")
                }
            }
            if !target.sources.contains(where: { produced[$0.produces] != nil }) {
                missing[target.wanted] = reasons.joined(separator: "; ")
                notes.append("Subtitles: no \(target.wanted.rawValue) file. \(missing[target.wanted]!).")
            }
        }

        // 6. Copy into the library (never overwrites).
        onEvent(.copying)
        try await performer.perform(.createDirectory(videoPath.deletingLastPathComponent()))
        try await performer.perform(.copy(from: encoded, to: videoPath))
        var subtitlePaths: [SubtitleKind: URL] = [:]
        for (kind, file) in produced.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            let dest = config.destinationRoot.appending(path: naming.subtitlePath(title: movie.title, year: movie.year, tmdbID: movie.id, language: .english, kind: kind))
            try await performer.perform(.copy(from: file, to: dest))
            subtitlePaths[kind] = dest
        }
        notes.append("Plex scan: not implemented yet (Phase 5).")

        // 7. Clean up.
        if !settings.behaviour.keepTempFiles {
            try await performer.perform(.remove(jobFolder))
        }

        onEvent(.finished)
        return PipelineReport(dryRun: performer.isDryRun, plan: plan, scanType: scanType, videoPath: videoPath,
                              subtitlePaths: subtitlePaths, missingSubtitles: missing, actions: log.actions,
                              notes: plan.notes + notes)
    }

    struct SubtitleContext {
        var job: FilmJob
        var jobFolder: URL
        var base: String
        var duration: Double?
        var fps: Double?
    }

    /// Produces one sidecar from one source. Returns false when the source yields nothing.
    /// In dry-run, sources that would need written files to continue are assumed to work.
    func produce(_ source: SubtitleSource, into file: URL, context: SubtitleContext,
                 extracted: inout [Int: URL], notes: inout [String]) async throws -> Bool {
        let input = context.job.rippedFile.path
        switch source.origin {
        case .discText(let index):
            try await performer.perform(.runTool(.ffmpeg,
                arguments: FFmpegArguments.extractTextSubtitle(input: input, streamIndex: index, output: file.path), writes: [file]))
            return true

        case .discOCR(let index, let forcedOnly):
            let track: URL
            if let done = extracted[index] {
                track = done
            } else {
                track = context.jobFolder.appending(path: "track-\(index).mks")
                try await performer.perform(.runTool(.ffmpeg,
                    arguments: FFmpegArguments.extractImageSubtitle(input: input, streamIndex: index, output: track.path), writes: [track]))
                extracted[index] = track
            }
            if performer.isDryRun {
                notes.append("Subtitles: would OCR stream \(index)\(forcedOnly ? " (forced captions only)" : "") into \(file.lastPathComponent).")
                try await performer.perform(.writeFile(file, contents: Data()))
                return true
            }
            let ocr = self.ocr
            let srt = try await Task.detached(priority: .utility) {
                try ocr.srt(fromMatroska: try Data(contentsOf: track), forcedOnly: forcedOnly)
            }.value
            guard !srt.isEmpty else { return false }
            try await performer.perform(.writeFile(file, contents: Data(srt.utf8)))
            notes.append("Subtitles: OCR of stream \(index) gave \(SRTParser.parse(srt).count) cues.")
            return true

        case .openSubtitles(let hearingImpaired, let foreignPartsOnly):
            guard let downloader else { throw SubtitleDownloadError.notConfigured }
            let hash = try? OpenSubtitlesHash.hash(of: context.job.rippedFile)   // read-only
            let query = OpenSubtitlesClient.Query(tmdbID: context.job.movie.id, hearingImpaired: hearingImpaired,
                                                  foreignPartsOnly: foreignPartsOnly, movieHash: hash)
            let candidates = try await downloader.candidates(query, videoFPS: context.fps)
            guard !candidates.isEmpty else { return false }
            if performer.isDryRun {
                notes.append("Subtitles: would download OpenSubtitles file \(candidates[0].fileID) (\(candidates[0].release ?? "no release name")).")
                try await performer.perform(.writeFile(file, contents: Data()))
                return true
            }
            // Each download uses quota: try at most two, keep the first whose timing fits.
            for candidate in candidates.prefix(2) {
                let text = try await downloader.download(candidate)
                let cues = SRTParser.parse(text)
                if let duration = context.duration, !OpenSubtitlesClient.timingFits(cues, filmDuration: duration) {
                    notes.append("Subtitles: OpenSubtitles file \(candidate.fileID) does not fit the runtime; skipped.")
                    continue
                }
                try await performer.perform(.writeFile(file, contents: Data(SRTWriter.write(cues).utf8)))
                notes.append("Subtitles: downloaded OpenSubtitles file \(candidate.fileID).")
                return true
            }
            return false
        }
    }

    func describe(_ source: SubtitleSource) -> String {
        switch source.origin {
        case .discText(let i): return "text stream \(i)"
        case .discOCR(let i, let forcedOnly): return "OCR of stream \(i)\(forcedOnly ? " (forced only)" : "")"
        case .openSubtitles(let hi, _): return "OpenSubtitles\(hi ? " SDH" : "")"
        }
    }

    func needsInterlaceCheck(_ v: VideoStream, discKind: DiscKind) -> Bool {
        if v.fieldOrder != .progressive { return true }
        // DVDs often flag film content oddly; always measure them.
        return discKind == .dvd || v.codec == "mpeg2video" || v.codec == "vc1"
    }

    func suffix(_ kind: SubtitleKind) -> String {
        switch kind {
        case .regular: return ""
        case .sdh: return ".sdh"
        case .forced: return ".forced"
        }
    }
}
