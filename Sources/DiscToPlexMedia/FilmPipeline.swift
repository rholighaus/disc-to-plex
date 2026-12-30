import DiscToPlexCore
import Foundation

/// A ripped film or episode, confirmed against TMDB, ready to process.
public struct FilmJob: Sendable {
    public var rippedFile: URL
    public var item: LibraryItem
    public var discKind: DiscKind
    /// What the user chose for a version already in the library.
    public var existing: ExistingChoice = .skip

    public init(rippedFile: URL, item: LibraryItem, discKind: DiscKind) {
        self.rippedFile = rippedFile
        self.item = item
        self.discKind = discKind
    }
}

public struct PipelineConfig: Sendable {
    public var settings: Settings
    /// Local folder or mounted SMB share; Movies/… goes under it.
    public var destinationRoot: URL
    /// Staging area for encodes and subtitles.
    public var workingFolder: URL

    /// Looks up the library root again right before the copy (the share may have gone
    /// during a long encode). nil keeps `destinationRoot`.
    public var reconnect: (@Sendable () async throws -> URL)?

    public init(settings: Settings, destinationRoot: URL, workingFolder: URL,
                reconnect: (@Sendable () async throws -> URL)? = nil) {
        self.settings = settings
        self.destinationRoot = destinationRoot
        self.workingFolder = workingFolder
        self.reconnect = reconnect
    }
}

/// An encoded film with its sidecars in the working folder, waiting to be copied into
/// the library. Kept when the copy can't happen, so a retry needs no re-encode.
public struct PreparedFilm: Sendable {
    public var item: LibraryItem
    public var jobFolder: URL
    public var encoded: URL
    public var subtitles: [SubtitleKind: URL]
    public var missingSubtitles: [SubtitleKind: String]
    public var plan: MediaPlan
    public var scanType: ScanType?
    public var notes: [String]
    public var settings: Settings
    public var existing: ExistingChoice = .skip
    /// What the user should see although the film is fine.
    public var warnings: [String] = []

    public init(item: LibraryItem, jobFolder: URL, encoded: URL, subtitles: [SubtitleKind: URL], missingSubtitles: [SubtitleKind: String],
                plan: MediaPlan, scanType: ScanType?, notes: [String], settings: Settings) {
        self.item = item
        self.jobFolder = jobFolder
        self.encoded = encoded
        self.subtitles = subtitles
        self.missingSubtitles = missingSubtitles
        self.plan = plan
        self.scanType = scanType
        self.notes = notes
        self.settings = settings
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
    /// What the user should see although the film is in the library.
    public var warnings: [String] = []
}

public enum PipelineError: Error, Equatable, CustomStringConvertible {
    case alreadyInLibrary(URL)
    case probeFailed(String)
    /// The encode is done but the library can't be reached; `prepared` is kept for a retry.
    case libraryUnavailable(PreparedFilm, reason: String)

    public var description: String {
        switch self {
        case .alreadyInLibrary(let url): return "Already in the library: \(url.path)"
        case .probeFailed(let reason): return "Could not read the rip: \(reason)"
        case .libraryUnavailable(_, let reason): return reason
        }
    }

    public static func == (a: Self, b: Self) -> Bool { a.description == b.description }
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
        var notes: [String] = []

        // Fail before hours of encoding if the film is already there.
        let videoPath = config.destinationRoot.appending(path: job.item.videoPath(settings))
        if job.existing != .replace(job.item.videoPath(settings)), FileManager.default.fileExists(atPath: videoPath.path) {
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
        let planningContext = PlanningContext(discKind: job.discKind, originalLanguage: job.item.originalLanguage, scanType: scanType)
        let plan = try MediaPlanner.plan(media, context: planningContext, preferences: settings.planningPreferences)
        onEvent(.planned(plan.notes))

        // 4. Encode into the working folder.
        // Its own folder per try: ffmpeg never overwrites, so a leftover would block the film.
        let jobFolder = config.workingFolder.appending(path: "job-\(job.item.id)-\(UUID().uuidString.prefix(8))")
        do {
            return try await prepareAndDeliver(job, config: config, media: media, plan: plan, scanType: scanType, notes: notes,
                                               jobFolder: jobFolder, onEvent: onEvent)
        } catch PipelineError.libraryUnavailable(let prepared, let reason) {
            throw PipelineError.libraryUnavailable(prepared, reason: reason)      // the encode waits for "Retry Copy"
        } catch {
            if !settings.behaviour.keepTempFiles { try? await performer.perform(.remove(jobFolder)) }
            throw error
        }
    }

    private func prepareAndDeliver(_ job: FilmJob, config: PipelineConfig, media: MediaInfo, plan: MediaPlan, scanType: ScanType?,
                                   notes: [String], jobFolder: URL,
                                   onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        let settings = config.settings
        var notes = notes
        let base = job.item.baseName
        let encoded = jobFolder.appending(path: "\(base).mkv")
        try await performer.perform(.createDirectory(jobFolder))
        let duration = media.durationSeconds
        try await performer.perform(
            .runTool(.ffmpeg, arguments: FFmpegArguments.encode(plan: plan, input: job.rippedFile.path, output: encoded.path, title: job.item.displayName),
                     writes: [encoded]),
            progress: { line in
                if let f = FFmpegProgress.fraction(line: line, durationSeconds: duration) { onEvent(.encoding(fraction: f)) }
            })

        // 5. Subtitles: first source that works, per wanted kind.
        var produced: [SubtitleKind: URL] = [:]
        var missing: [SubtitleKind: String] = [:]
        var extracted: [Int: URL] = [:]          // image tracks already pulled out for OCR
        var stalledAtAll = false
        let context = SubtitleContext(job: job, jobFolder: jobFolder, base: base,
                                      duration: duration, fps: media.video.first?.frameRate?.value)
        for target in plan.subtitles {
            onEvent(.subtitles(target.wanted))
            var reasons: [String] = []
            var failed = false, stalled = false
            for source in target.sources where produced[source.produces] == nil {
                try Task.checkCancellation()
                let file = jobFolder.appending(path: "\(base).\(source.language.alpha2 ?? source.language.code)\(suffix(source.produces)).srt")
                do {
                    if try await produce(source, into: file, context: context, extracted: &extracted, notes: &notes) {
                        produced[source.produces] = file
                        break
                    }
                    reasons.append(describe(source) + ": nothing usable")
                } catch {
                    try Task.checkCancellation()
                    reasons.append(describe(source) + ": \(error)")
                    failed = true
                    if error as? SubtitleOCRError == .stalled { stalled = true; stalledAtAll = true }
                }
            }
            if !target.sources.contains(where: { produced[$0.produces] != nil }) {
                // Most films have no forced lines (they are only for foreign-language
                // passages), so an empty forced track is normal: a note, not a warning.
                if target.wanted == .forced, !failed {
                    notes.append("Subtitles: no forced lines on the disc (\(reasons.joined(separator: "; "))).")
                    continue
                }
                let details = reasons.joined(separator: "; ")
                // After a hang the user needs to know what to do, not every source that was tried.
                missing[target.wanted] = stalled ? SubtitleOCRError.stalled.description : details
                notes.append("Subtitles: no \(target.wanted.rawValue) file. \(details)\(details.hasSuffix(".") ? "" : ".")")
            }
        }

        var prepared = PreparedFilm(item: job.item, jobFolder: jobFolder, encoded: encoded, subtitles: produced,
                                    missingSubtitles: missing, plan: plan, scanType: scanType, notes: notes, settings: settings)
        prepared.existing = job.existing
        // Another source filled in: without this, every later film would quietly skip its disc's subtitles.
        if stalledAtAll, !missing.values.contains(SubtitleOCRError.stalled.description) {
            prepared.warnings.append("The disc's subtitles weren't used: \(SubtitleOCRError.stalled.description)")
        }

        // 6. Find the library again: the share may have gone during the encode.
        try Task.checkCancellation()
        let root: URL
        if let reconnect = config.reconnect {
            do { root = try await reconnect() }
            catch { throw PipelineError.libraryUnavailable(prepared, reason: "Couldn't reach the library: \(error)") }
        } else {
            root = config.destinationRoot
        }
        try Task.checkCancellation()
        return try await deliver(prepared, to: root, onEvent: onEvent)
    }

    /// Copies a prepared film into the library and cleans up. Safe to call again after an
    /// interrupted copy: files already copied in full are kept, nothing is overwritten.
    /// Cancelling stops it until the film itself is in place; after that it finishes.
    public func deliver(_ prepared: PreparedFilm, to root: URL,
                        onEvent: @escaping @Sendable (PipelineEvent) -> Void = { _ in }) async throws -> PipelineReport {
        let item = prepared.item
        let videoPath = root.appending(path: item.videoPath(prepared.settings))
        onEvent(.copying)
        var subtitlePaths: [SubtitleKind: URL] = [:]
        var warnings: [String] = []
        do {
            // A share mount point that has gone: don't let createDirectory try /Volumes.
            if root.path.hasPrefix("/Volumes/"), !FileManager.default.fileExists(atPath: root.path) {
                throw DestinationError.missingFolder(root.path)
            }
            try await performer.perform(.createDirectory(videoPath.deletingLastPathComponent()))
            var replacing = false
            if case .replace(let old) = prepared.existing {
                replacing = true
                try await performer.perform(.replace(from: prepared.encoded, to: videoPath, old: root.appending(path: old)))
            } else {
                try await copyUnlessDone(prepared.encoded, to: videoPath)
            }
            // Unstructured, so a cancel now doesn't leave the film without its subtitles.
            (subtitlePaths, warnings) = try await Task { [replacing] in
                var paths: [SubtitleKind: URL] = [:]
                var warnings: [String] = []
                for (kind, file) in prepared.subtitles.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                    let dest = root.appending(path: item.subtitlePath(prepared.settings, language: .english, kind: kind))
                    do {
                        if replacing { try await performer.perform(.replace(from: file, to: dest, old: dest)) }
                        else { try await copyUnlessDone(file, to: dest) }
                        paths[kind] = dest
                    } catch ActionError.destinationExists {
                        // The film itself is in place, so this is no reason to call it failed.
                        warnings.append("Kept the \(kind.rawValue) subtitles that were already in the library, not this disc's: \(dest.lastPathComponent)")
                    }
                }
                // Made for the old file; they may not fit the new one, but aren't the app's to delete.
                for kind in SubtitleKind.allCases where replacing && prepared.subtitles[kind] == nil {
                    let old = root.appending(path: item.subtitlePath(prepared.settings, language: .english, kind: kind))
                    if FileManager.default.fileExists(atPath: old.path) {
                        warnings.append("The \(kind.rawValue) subtitles are still the ones from the old file: \(old.lastPathComponent)")
                    }
                }
                return (paths, warnings)
            }.value
        } catch let error as CancellationError {
            throw error
        } catch let error as ActionError {
            throw error                     // e.g. a different file already there: not a connection problem
        } catch {
            throw PipelineError.libraryUnavailable(prepared, reason: Self.copyFailure(error, root: root))
        }

        // 7. Clean up.
        if !prepared.settings.behaviour.keepTempFiles {
            try await performer.perform(.remove(prepared.jobFolder))
        }

        onEvent(.finished)
        return PipelineReport(dryRun: performer.isDryRun, plan: prepared.plan, scanType: prepared.scanType, videoPath: videoPath,
                              subtitlePaths: subtitlePaths, missingSubtitles: prepared.missingSubtitles, actions: log.actions,
                              notes: prepared.plan.notes + prepared.notes, warnings: prepared.warnings + warnings)
    }

    /// A file of the same size at the destination is our own finished copy from an
    /// earlier try; anything else goes through `.copy`, which never overwrites.
    private func copyUnlessDone(_ file: URL, to dest: URL) async throws {
        let fm = FileManager.default
        if !performer.isDryRun, fm.fileExists(atPath: dest.path),
           let a = try? fm.attributesOfItem(atPath: file.path)[.size] as? Int,
           let b = try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int, a == b {
            return
        }
        try await performer.perform(.copy(from: file, to: dest))
    }

    /// "No permission" under /Volumes usually means the share has gone and the path now
    /// points into the root-owned /Volumes folder.
    static func copyFailure(_ error: Error, root: URL) -> String {
        if root.path.hasPrefix("/Volumes/"), !FileManager.default.fileExists(atPath: root.path) {
            return "The share disconnected before the copy (\(root.path) is gone). The encoded film is kept."
        }
        if let ns = error as NSError?, ns.domain == NSCocoaErrorDomain,
           [NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(ns.code) {
            return "The library refused the copy (no write permission in \(root.path)). The encoded film is kept."
        }
        return "Copying to the library failed: \(error.localizedDescription) The encoded film is kept."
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
            let srt = try await ocr.read(track, forcedOnly: forcedOnly)
            guard !srt.isEmpty else { return false }
            try await performer.perform(.writeFile(file, contents: Data(srt.utf8)))
            notes.append("Subtitles: OCR of stream \(index) gave \(SRTParser.parse(srt).count) cues.")
            return true

        case .openSubtitles(let hearingImpaired, let foreignPartsOnly):
            guard let downloader else { throw SubtitleDownloadError.notConfigured }
            let hash = try? OpenSubtitlesHash.hash(of: context.job.rippedFile)   // read-only
            let query = context.job.item.subtitleQuery(hearingImpaired: hearingImpaired, foreignPartsOnly: foreignPartsOnly, movieHash: hash)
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
