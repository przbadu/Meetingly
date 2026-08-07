import AVFoundation
import AppKit
import Combine
import MeetinglyCore
import SwiftUI
import UniformTypeIdentifiers

/// FR-40: summary, notes, highlights, and the full timestamped transcript, with audio
/// playback synced to the transcript.
struct MeetingDetailView: View {
    @ObservedObject var model: LibraryModel
    let bundle: MeetingBundle
    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var player = AudioPlayerModel()

    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @State private var editingSegmentID: Int64?
    @State private var segmentDraft = ""
    @State private var isEditingSummary = false
    @State private var summaryDraft = SummaryPayload()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if let banner = captureBanner { BannerView(text: banner, kind: .warning) }
                    if let error = bundle.meeting.summaryError, bundle.meeting.summaryStatus != .complete {
                        VStack(alignment: .leading, spacing: 8) {
                            BannerView(text: error, kind: .warning)
                            if isBlockedOnConsent {
                                // The gate is deliberate, but it must never be a dead end.
                                // This is derived from the current provider rather than
                                // matched against the stored message, so meetings blocked
                                // by an earlier version still offer the way forward.
                                Button("Review what will be sent…") {
                                    environment.retrySummary(bundle.meeting.id)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    summarySection
                    notesSection
                    transcriptSection
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: player.currentMS) { _, newValue in
                guard player.isPlaying, let id = currentSegment(at: newValue)?.id else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if bundle.meeting.audioPath != nil {
                PlaybackBar(player: player, durationMS: bundle.meeting.durationMS)
            }
        }
        .toolbar { toolbarContent }
        .onAppear { player.load(path: bundle.meeting.audioPath) }
        .onDisappear { player.stop() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isEditingTitle {
                TextField("Title", text: $draftTitle)
                    .font(.system(size: 22, weight: .semibold))
                    .textFieldStyle(.plain)
                    .onSubmit {
                        model.rename(draftTitle)
                        isEditingTitle = false
                    }
            } else {
                Text(bundle.meeting.title)
                    .font(.system(size: 22, weight: .semibold))
                    .textSelection(.enabled)
                    .onTapGesture(count: 2) {
                        draftTitle = bundle.meeting.title
                        isEditingTitle = true
                    }
            }

            HStack(spacing: 8) {
                Text(bundle.meeting.startedAt, format: .dateTime.weekday(.wide).month().day().hour().minute())
                if bundle.meeting.durationMS > 0 {
                    Text("·")
                    Text(TimeFormat.duration(bundle.meeting.durationMS))
                }
                if let app = bundle.meeting.sourceApp {
                    Text("·")
                    Text(DetectionPolicy.displayName(for: app))
                }
                if bundle.meeting.audioPath == nil {
                    Text("·")
                    Text("Audio deleted")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            let attendees = bundle.meeting.attendeeNames
            if !attendees.isEmpty {
                Text(attendees.joined(separator: ", "))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            StatusChips(meeting: bundle.meeting)
        }
    }

    /// True when this meeting has no summary only because the configured provider has
    /// not been approved to receive meeting content yet (FR-32).
    private var isBlockedOnConsent: Bool {
        guard environment.preferences.isSummarizationConfigured,
            bundle.meeting.summaryStatus == .pending || bundle.meeting.summaryStatus == .failed
        else { return false }
        return !environment.isConfiguredEndpointTrusted()
    }

    private var captureBanner: String? {
        switch bundle.meeting.captureMode {
        case .micOnly:
            return "Only your side of this meeting was recorded - System Audio Recording was unavailable, so the other participants are missing and You/Others attribution doesn't apply."
        case .systemOnly:
            return "Your own voice is missing from this meeting - Microphone access was unavailable when it was recorded."
        case .none:
            return "No audio was captured for this meeting."
        case .full:
            return nil
        }
    }

    // MARK: - Summary

    @ViewBuilder
    private var summarySection: some View {
        SectionCard(title: "Summary") {
            if let payload = bundle.summary?.payload {
                if isEditingSummary {
                    SummaryEditor(payload: $summaryDraft) {
                        model.saveSummaryEdits(summaryDraft)
                        isEditingSummary = false
                    } onCancel: {
                        isEditingSummary = false
                    }
                } else {
                    SummaryReader(payload: payload)
                    HStack(spacing: 12) {
                        Button("Edit") {
                            summaryDraft = payload
                            isEditingSummary = true
                        }
                        Button("Regenerate…") { confirmRegenerate() }
                        Spacer()
                        // M5: a local-only thumbs rating; nothing leaves the Mac.
                        RatingControl(
                            rating: bundle.summary?.rating,
                            onRate: { model.rate($0) })
                    }
                    .font(.system(size: 12))
                    .padding(.top, 4)
                }
            } else if bundle.meeting.summaryStatus == .running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(environment.summaryProgress?.label ?? "Summarizing…")
                        .foregroundStyle(.secondary)
                }
            } else if !environment.preferences.isSummarizationConfigured {
                // FR-30: a call to action instead of a summary.
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        "Summarization is off. Point Meetingly at a local model (Ollama, LM Studio, llama.cpp) or your own OpenAI-compatible endpoint and it will summarize this meeting."
                    )
                    .foregroundStyle(.secondary)
                    Button("Set up summarization…") { SettingsWindowController.shared.show(tab: .summarization) }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        bundle.meeting.summaryStatus == .pending
                            ? "Summary pending."
                            : "No summary yet."
                    )
                    .foregroundStyle(.secondary)
                    Button("Summarize now") { environment.retrySummary(bundle.meeting.id) }
                }
            }
        }
    }

    // MARK: - Notes

    @ViewBuilder
    private var notesSection: some View {
        if !bundle.notes.isEmpty || !bundle.highlights.isEmpty {
            SectionCard(title: "My notes") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(bundle.notes) { note in
                        HStack(alignment: .top, spacing: 8) {
                            TimestampButton(ms: note.offsetMS) { player.seek(toMS: note.offsetMS) }
                            Text(note.text)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if !bundle.highlights.isEmpty {
                        Divider().padding(.vertical, 2)
                        HStack(spacing: 6) {
                            Image(systemName: "star.fill").foregroundStyle(.yellow)
                            Text("Highlights")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            ForEach(bundle.highlights) { highlight in
                                TimestampButton(ms: highlight.offsetMS) {
                                    player.seek(toMS: highlight.offsetMS)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Transcript

    @ViewBuilder
    private var transcriptSection: some View {
        SectionCard(title: "Transcript") {
            if bundle.segments.isEmpty {
                Text(
                    bundle.meeting.transcriptionStatus == .pending
                        ? "Transcription pending. Meetingly will transcribe this meeting as soon as a model is available."
                        : bundle.meeting.transcriptionError
                            ?? "No transcript for this meeting."
                )
                .foregroundStyle(.secondary)
                if bundle.meeting.transcriptionStatus == .failed, bundle.meeting.audioPath != nil {
                    Button("Try again") { environment.retranscribe(bundle.meeting.id) }
                }
            } else {
                // FR-41: in-transcript find with match highlighting.
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find in transcript", text: $model.transcriptQuery)
                        .textFieldStyle(.plain)
                    if !model.transcriptQuery.isEmpty {
                        Text("\(matchCount) match\(matchCount == 1 ? "" : "es")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            model.transcriptQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                .padding(.bottom, 8)

                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(interleaved, id: \.key) { entry in
                        switch entry.content {
                        case .gap(let gap):
                            HStack {
                                Rectangle().fill(.quaternary).frame(height: 1)
                                Text("\(gap.reason.displayLabel) · \(TimeFormat.duration(gap.durationMS))")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                Rectangle().fill(.quaternary).frame(height: 1)
                            }
                        case .segment(let segment):
                            transcriptRow(segment)
                                .id(segment.id)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func transcriptRow(_ segment: Segment) -> some View {
        let isCurrent = player.isPlaying && currentSegment(at: player.currentMS)?.id == segment.id

        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(segment.channel.displayLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(segment.channel == .me ? Color.accentColor : .secondary)
                TimestampButton(ms: segment.startMS) { player.seek(toMS: segment.startMS) }
            }
            .frame(width: 58, alignment: .leading)

            if editingSegmentID == segment.id {
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $segmentDraft)
                        .font(.system(size: 13))
                        .frame(minHeight: 60)
                        .scrollContentBackground(.hidden)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    HStack {
                        Button("Save") {
                            if let id = segment.id { model.updateSegment(id: id, text: segmentDraft) }
                            editingSegmentID = nil
                        }
                        .keyboardShortcut(.return, modifiers: .command)
                        Button("Cancel") { editingSegmentID = nil }
                    }
                    .font(.system(size: 11))
                }
            } else {
                highlightedText(segment.text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                    .padding(.horizontal, 4)
                    .background(
                        isCurrent ? Color.accentColor.opacity(0.14) : .clear,
                        in: RoundedRectangle(cornerRadius: 4)
                    )
                    // FR-27: transcripts are editable in the detail view.
                    .onTapGesture(count: 2) {
                        segmentDraft = segment.text
                        editingSegmentID = segment.id
                    }
                    .help("Double-click to correct this line")
            }
        }
    }

    /// FR-41: matches are highlighted.
    private func highlightedText(_ text: String) -> Text {
        let needle = model.transcriptQuery.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return Text(text) }

        var result = Text("")
        var remainder = Substring(text)
        while let range = remainder.range(of: needle, options: .caseInsensitive) {
            result = result + Text(remainder[..<range.lowerBound])
            result =
                result
                + Text(remainder[range]).bold().foregroundColor(.orange)
            remainder = remainder[range.upperBound...]
        }
        return result + Text(remainder)
    }

    private var matchCount: Int {
        let needle = model.transcriptQuery.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return 0 }
        return bundle.segments.reduce(0) { total, segment in
            total + segment.text.ranges(of: needle, caseInsensitive: true).count
        }
    }

    private enum Entry {
        case segment(Segment)
        case gap(Gap)
    }

    private struct KeyedEntry {
        let key: String
        let content: Entry
    }

    private var interleaved: [KeyedEntry] {
        var entries: [KeyedEntry] = []
        let gaps = bundle.gaps.sorted { $0.offsetMS < $1.offsetMS }
        var gapIndex = 0
        for segment in bundle.segments.sorted(by: { $0.startMS < $1.startMS }) {
            while gapIndex < gaps.count, gaps[gapIndex].offsetMS <= segment.startMS {
                entries.append(
                    KeyedEntry(key: "gap-\(gaps[gapIndex].id ?? 0)", content: .gap(gaps[gapIndex])))
                gapIndex += 1
            }
            entries.append(KeyedEntry(key: "seg-\(segment.id ?? 0)", content: .segment(segment)))
        }
        while gapIndex < gaps.count {
            entries.append(
                KeyedEntry(key: "gap-\(gaps[gapIndex].id ?? 0)", content: .gap(gaps[gapIndex])))
            gapIndex += 1
        }
        return entries
    }

    private func currentSegment(at ms: Int) -> Segment? {
        bundle.segments.last { $0.startMS <= ms }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup {
            Button {
                Clipboard.copy(MarkdownExporter.markdown(for: bundle))
                environment.statusMessage = "Copied as Markdown."
            } label: {
                Label("Copy as Markdown", systemImage: "doc.on.doc")
            }
            .help("Copy the whole meeting as Markdown")

            Button { exportMarkdown() } label: {
                Label("Export…", systemImage: "square.and.arrow.up")
            }
            .help("Export this meeting as a Markdown file")

            if bundle.meeting.audioPath != nil {
                Button { exportAudio() } label: {
                    Label("Export Audio…", systemImage: "waveform")
                }
            }

            Menu {
                Toggle(
                    "Keep this recording's audio",
                    isOn: Binding(
                        get: { bundle.meeting.keepAudio ?? environment.preferences.keepRecordings },
                        set: { model.setKeepAudio($0) }))
                if bundle.meeting.audioPath != nil {
                    Button("Re-transcribe with the current model…") { confirmRetranscribe() }
                }
                Divider()
                Button("Delete Meeting…", role: .destructive) { confirmDelete() }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }

    private func exportMarkdown() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = MarkdownExporter.suggestedFilename(for: bundle.meeting)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? MarkdownExporter.write(bundle, to: url)
    }

    private func exportAudio() {
        guard let path = bundle.meeting.audioPath else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(bundle.meeting.title).caf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: url)
    }

    private func confirmRegenerate() {
        // FR-36: Regenerate warns before overwriting edited content.
        if bundle.summary?.edited == true {
            let alert = NSAlert()
            alert.messageText = "Regenerate this summary?"
            alert.informativeText = "Your edits to this summary will be replaced."
            alert.addButton(withTitle: "Regenerate")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        environment.regenerateSummary(bundle.meeting.id)
    }

    private func confirmRetranscribe() {
        // FR-29: a warning states edits will be lost.
        let alert = NSAlert()
        alert.messageText = "Re-transcribe this meeting?"
        alert.informativeText =
            "The transcript will be rebuilt from the recording with the current model. Any corrections you made to the transcript will be lost."
        alert.addButton(withTitle: "Re-transcribe")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        environment.retranscribe(bundle.meeting.id)
    }

    private func confirmDelete() {
        let alert = NSAlert()
        alert.messageText = "Delete \"\(bundle.meeting.title)\"?"
        alert.informativeText =
            "Its audio, transcript, notes, summary, and search entries will be removed permanently."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        environment.deleteMeeting(bundle.meeting.id)
        model.reload()
    }
}

// MARK: - Supporting views

struct SectionCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SummaryReader: View {
    let payload: SummaryPayload

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !payload.overview.isEmpty {
                Text(payload.overview)
                    .font(.system(size: 14))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            bulletList("Key points", payload.keyPoints)
            bulletList("Decisions", payload.decisions)
            if !payload.actionItems.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Action items").font(.system(size: 12, weight: .semibold))
                    ForEach(Array(payload.actionItems.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "square").foregroundStyle(.secondary)
                            Text(ownerPrefix(item) + item.task)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            bulletList("Open questions", payload.openQuestions)
        }
    }

    private func ownerPrefix(_ item: SummaryPayload.ActionItem) -> String {
        let owner = item.owner.trimmingCharacters(in: .whitespaces)
        guard !owner.isEmpty, owner.lowercased() != "unassigned" else { return "" }
        return "\(owner): "
    }

    @ViewBuilder
    private func bulletList(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 12, weight: .semibold))
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(item)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// FR-36: summaries are editable.
struct SummaryEditor: View {
    @Binding var payload: SummaryPayload
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            labelled("Overview") {
                TextEditor(text: $payload.overview)
                    .frame(minHeight: 60)
                    .scrollContentBackground(.hidden)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            }
            listEditor("Key points", binding: $payload.keyPoints)
            listEditor("Decisions", binding: $payload.decisions)
            labelled("Action items (one per line, \"Owner: task\")") {
                TextEditor(text: actionItemsBinding)
                    .frame(minHeight: 70)
                    .scrollContentBackground(.hidden)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            }
            listEditor("Open questions", binding: $payload.openQuestions)

            HStack {
                Button("Save", action: onSave).keyboardShortcut(.return, modifiers: .command)
                Button("Cancel", action: onCancel)
            }
        }
        .font(.system(size: 12))
    }

    private var actionItemsBinding: Binding<String> {
        Binding(
            get: {
                payload.actionItems
                    .map { $0.owner.isEmpty ? $0.task : "\($0.owner): \($0.task)" }
                    .joined(separator: "\n")
            },
            set: { text in
                payload.actionItems = text.split(separator: "\n").compactMap { line in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard !parts.isEmpty else { return nil }
                    if parts.count == 2 {
                        return SummaryPayload.ActionItem(
                            owner: parts[0].trimmingCharacters(in: .whitespaces),
                            task: parts[1].trimmingCharacters(in: .whitespaces))
                    }
                    return SummaryPayload.ActionItem(
                        owner: "Unassigned", task: String(line).trimmingCharacters(in: .whitespaces))
                }
            })
    }

    @ViewBuilder
    private func listEditor(_ title: String, binding: Binding<[String]>) -> some View {
        labelled("\(title) (one per line)") {
            TextEditor(
                text: Binding(
                    get: { binding.wrappedValue.joined(separator: "\n") },
                    set: {
                        binding.wrappedValue = $0.split(separator: "\n").map(String.init)
                            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    })
            )
            .frame(minHeight: 56)
            .scrollContentBackground(.hidden)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    @ViewBuilder
    private func labelled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            content()
        }
    }
}

struct RatingControl: View {
    let rating: Int?
    let onRate: (Int?) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text("Useful?").font(.system(size: 11)).foregroundStyle(.secondary)
            Button {
                onRate(rating == 1 ? nil : 1)
            } label: {
                Image(systemName: rating == 1 ? "hand.thumbsup.fill" : "hand.thumbsup")
            }
            .buttonStyle(.borderless)
            Button {
                onRate(rating == -1 ? nil : -1)
            } label: {
                Image(systemName: rating == -1 ? "hand.thumbsdown.fill" : "hand.thumbsdown")
            }
            .buttonStyle(.borderless)
        }
        .help("Stays on this Mac - Meetingly sends no ratings anywhere")
    }
}

struct TimestampButton: View {
    let ms: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(TimeFormat.clock(ms))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help("Play from here")
    }
}

struct BannerView: View {
    enum Kind {
        case warning, info
    }
    let text: String
    let kind: Kind

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(kind == .warning ? .orange : .accentColor)
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            (kind == .warning ? Color.orange : Color.accentColor).opacity(0.10),
            in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Playback

@MainActor
final class AudioPlayerModel: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published var currentMS = 0
    @Published private(set) var isAvailable = false

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(path: String?) {
        stop()
        guard let path, FileManager.default.fileExists(atPath: path) else {
            isAvailable = false
            return
        }
        player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
        player?.prepareToPlay()
        isAvailable = player != nil
    }

    func togglePlay() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            timer?.invalidate()
        } else {
            player.play()
            isPlaying = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let player = self.player else { return }
                    self.currentMS = Int(player.currentTime * 1000)
                    if !player.isPlaying {
                        self.isPlaying = false
                        self.timer?.invalidate()
                    }
                }
            }
        }
    }

    /// FR-40: clicking a transcript line starts playback at that timestamp.
    func seek(toMS ms: Int) {
        guard let player else { return }
        player.currentTime = Double(ms) / 1000
        currentMS = ms
        if !player.isPlaying { togglePlay() }
    }

    func stop() {
        player?.stop()
        player = nil
        timer?.invalidate()
        timer = nil
        isPlaying = false
        currentMS = 0
    }
}

struct PlaybackBar: View {
    @ObservedObject var player: AudioPlayerModel
    let durationMS: Int

    var body: some View {
        HStack(spacing: 12) {
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 16)
            }
            .buttonStyle(.borderless)
            .disabled(!player.isAvailable)

            Text(TimeFormat.clock(player.currentMS))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()

            Slider(
                value: Binding(
                    get: { Double(player.currentMS) },
                    set: { player.seek(toMS: Int($0)) }),
                in: 0...Double(max(durationMS, 1))
            )
            .disabled(!player.isAvailable)

            Text(TimeFormat.clock(durationMS))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

extension String {
    func ranges(of needle: String, caseInsensitive: Bool) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var search = startIndex..<endIndex
        while let found = range(
            of: needle, options: caseInsensitive ? [.caseInsensitive] : [], range: search)
        {
            result.append(found)
            guard found.upperBound < endIndex else { break }
            search = found.upperBound..<endIndex
        }
        return result
    }
}
