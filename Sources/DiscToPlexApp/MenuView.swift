import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

struct MenuView: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !model.problems.isEmpty || model.lastError != nil { problems }
            if model.updater.waitsForQueue || model.updater.availableVersion != nil { update }
            Divider()
            if model.queue.jobs.isEmpty {
                Text("Insert a DVD or Blu-ray.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                // The menu-bar window offers its content no height, so a ScrollView (or
                // ViewThatFits) collapses to nothing. Rows take their own height; only a
                // long queue, or very long messages, scroll at a fixed height.
                if model.queue.jobs.count <= 3, messageLength < 1000 {
                    jobRows.fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView { jobRows }.frame(height: 420)
                }
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 360)
        .onAppear { model.refreshStatus() }
    }

    /// Messages are shown in full, so a long tool error can be taller than the screen.
    private var messageLength: Int {
        model.queue.jobs.reduce(0) { sum, job in
            var length = job.warnings.reduce(0) { $0 + $1.count }
            length += job.stall?.count ?? 0
            if case .failed(let reason) = job.state { length += reason.count }
            return sum + length
        }
    }

    private var jobRows: some View {
        VStack(spacing: 8) {
            ForEach(model.queue.jobs) { job in
                if model.queue.isFirstOfDisc(job) { discHeader(job) }
                JobRow(job: job, confirm: { showTitleWindow(job) }, cancel: { model.queue.cancel(job) },
                       retry: { model.queue.retryDelivery(job) }, ripAgain: { model.queue.ripAgain(job) },
                       stopping: model.queue.stoppingRip)
            }
        }
    }

    /// Above the episodes of one disc.
    private func discHeader(_ job: Job) -> some View {
        let episodes = model.queue.jobs.filter { $0.sharesDisc(with: job) }
        return HStack {
            Text("\(job.item?.title ?? "") · \(episodes.filter(\.state.isFinished).count) of \(episodes.count) finished")
                .font(.caption.bold()).foregroundStyle(.secondary)
            Spacer()
            if episodes.filter({ !$0.state.isFinished }).count > 1 {
                Button("Cancel All") { model.queue.cancelDisc(job) }.controlSize(.small)
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Disc to Plex").font(.headline)
            Spacer()
            if model.settings.behaviour.dryRun {
                Text("DRY RUN")
                    .font(.caption.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.orange.opacity(0.25), in: Capsule())
                    .foregroundStyle(.orange)
                    .help("Nothing is written, moved or deleted. Turn off in Settings → General.")
            }
        }
    }

    private var problems: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
            if let error = model.lastError {
                Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var update: some View {
        HStack {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
            if model.updater.waitsForQueue {
                Text("The update installs when all films are done or cleared.").font(.caption)
            } else if let version = model.updater.availableVersion {
                Text("Version \(version) is available").font(.caption)
                Spacer()
                Button("Update…") { model.updater.check() }.controlSize(.small)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Open Disc Folder…") { model.openDiscFile() }
            Spacer()
            if model.queue.jobs.contains(where: { $0.state.isFinished }) {
                Button("Clear Finished") { model.queue.removeFinished() }
            }
            Button {
                NSApp.activate()
                openSettings()
            } label: { Image(systemName: "gearshape") }
                .help("Settings")
            Button {
                NSApp.terminate(nil)
            } label: { Image(systemName: "power") }
                .help("Quit")
        }
        .buttonStyle(.borderless)
    }

    private func showTitleWindow(_ job: Job) {
        TitleWindowPresenter.shared.show(model, job: job, replacing: true)
        NSApp.activate()
    }
}

struct JobRow: View {
    let job: Job
    let confirm: () -> Void
    let cancel: () -> Void
    var retry: () -> Void = {}
    var ripAgain: () -> Void = {}
    /// A rip that has ended for the user but still holds its drive.
    var stopping: Job?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon).foregroundStyle(tint)
                Text(job.displayName).lineLimit(1)
                Spacer()
                if job.state == .needsConfirmation, job.earlierAttempt != nil {
                    Button("Rip Again", action: ripAgain).controlSize(.small)
                    Button("Other…", action: confirm).controlSize(.small)
                } else if job.state.needsUser {
                    Button("Confirm…", action: confirm).controlSize(.small)
                } else if case .waitingForLibrary = job.state {
                    Button("Retry Copy", action: retry).controlSize(.small)
                    Button(action: cancel) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Give up (the encoded film stays in the working folder)")
                } else if !job.state.isFinished {
                    Button(action: cancel) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Cancel")
                }
            }
            if let progress = job.progress, !job.state.isFinished {
                ProgressView(value: progress)
            }
            Text(status).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if job.ejectsAfterUnlock {
                Label("The disc will be ejected when you unlock your Mac.", systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let stall = job.stall {
                Label(stall, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            ForEach(job.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var status: String {
        switch job.state {
        case .reading, .ripping, .processing: return job.step
        case .needsConfirmation:
            if let earlier = job.earlierName { return "Same disc as before: rip \(earlier) again?" }
            return "Waiting for you to confirm the title"
        case .needsTitlePick: return "Several titles fit: pick one"
        case .waitingToRip where stopping != nil && job.waitingForSpace == nil:
            return "Waiting for the rip of \(stopping!.displayName) to stop. If it doesn't within a minute, unplug its drive and plug it back in. You may have to confirm the disc again."
        case .waitingToRip: return job.waitingForSpace ?? (job.item?.isEpisode == true ? "Waiting to be ripped" : "Waiting for the other disc to finish ripping")
        case .waitingToProcess: return "Ripped; waiting to encode"
        case .waitingForLibrary(let reason): return reason
        case .done: return job.notes.last ?? (job.isDryRun ? "Dry run finished" : "Done")
        case .skipped(let reason): return reason
        case .failed(let reason): return reason
        case .cancelled: return "Cancelled"
        }
    }

    private var icon: String {
        switch job.state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled, .skipped: return "minus.circle"
        case .needsConfirmation, .needsTitlePick: return "questionmark.circle.fill"
        case .waitingForLibrary: return "externaldrive.badge.exclamationmark"
        default: return job.disc.kind == .dvd ? "opticaldisc" : "opticaldisc.fill"
        }
    }

    private var tint: Color {
        switch job.state {
        case .done: return .green
        case .failed: return .red
        case .needsConfirmation, .needsTitlePick, .waitingForLibrary: return .orange
        default: return .secondary
        }
    }
}
