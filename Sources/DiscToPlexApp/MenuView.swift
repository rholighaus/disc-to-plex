import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

struct MenuView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !model.problems.isEmpty || model.lastError != nil { problems }
            Divider()
            if model.queue.jobs.isEmpty {
                Text("Insert a DVD or Blu-ray.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.queue.jobs) { job in
                            JobRow(job: job, confirm: showTitleWindow, cancel: { model.queue.cancel(job) })
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 360)
        .onAppear { model.refreshTools() }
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

    private func showTitleWindow() {
        openWindow(id: WindowID.title)
        NSApp.activate()
    }
}

struct JobRow: View {
    let job: Job
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon).foregroundStyle(tint)
                Text(job.displayName).lineLimit(1)
                Spacer()
                if job.state.needsUser {
                    Button("Confirm…", action: confirm).controlSize(.small)
                } else if !job.state.isFinished {
                    Button(action: cancel) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Cancel")
                }
            }
            if let progress = job.progress, !job.state.isFinished {
                ProgressView(value: progress)
            }
            Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var status: String {
        switch job.state {
        case .reading, .ripping, .processing: return job.step
        case .needsConfirmation: return "Waiting for you to confirm the title"
        case .needsTitlePick: return "Several titles fit: pick one"
        case .waitingToRip: return "Waiting for the drive"
        case .waitingToProcess: return "Ripped; waiting to encode"
        case .done: return job.notes.last ?? (job.isDryRun ? "Dry run finished" : "Done")
        case .failed(let reason): return reason
        case .cancelled: return "Cancelled"
        }
    }

    private var icon: String {
        switch job.state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "minus.circle"
        case .needsConfirmation, .needsTitlePick: return "questionmark.circle.fill"
        default: return job.disc.kind == .dvd ? "opticaldisc" : "opticaldisc.fill"
        }
    }

    private var tint: Color {
        switch job.state {
        case .done: return .green
        case .failed: return .red
        case .needsConfirmation, .needsTitlePick: return .orange
        default: return .secondary
        }
    }
}
