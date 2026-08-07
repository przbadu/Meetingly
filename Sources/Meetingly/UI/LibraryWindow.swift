import AppKit
import AVFoundation
import Combine
import MeetinglyCore
import SwiftUI
import UniformTypeIdentifiers

/// FR-38 / FR-50: a separate library window, following native macOS conventions.
@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate {
    static let shared = LibraryWindowController()

    private var window: NSWindow?
    private let model = LibraryModel()

    /// Checked by the other window controllers before dropping back to accessory mode.
    /// Matching on window title would also match the notes panel, which is titled
    /// "Meetingly" too, and would strand the Dock icon.
    var isShowing: Bool { window?.isVisible ?? false }

    func show(selecting meetingID: String? = nil) {
        model.reload()
        if let meetingID { model.selectedID = meetingID }

        if let window {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_040, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.title = "Meetingly"
        window.minSize = NSSize(width: 760, height: 460)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(
            rootView: LibraryView(model: model).environmentObject(AppEnvironment.shared))
        self.window = window

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// FR-50: the Dock icon goes away again once the window closes.
    func windowWillClose(_ notification: Notification) {
        guard !SettingsWindowController.shared.isVisible,
            !OnboardingWindowController.shared.isVisible
        else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var query = ""
    @Published var filters = SearchFilters()
    @Published var results: [SearchResult] = []
    @Published var selectedID: String?
    @Published var bundle: MeetingBundle?
    @Published var sourceApps: [String] = []
    @Published var transcriptQuery = ""

    private let store = AppEnvironment.shared.store
    private var cancellables: Set<AnyCancellable> = []

    init() {
        // NFR-10: search must feel instant; debouncing keeps typing smooth on a large
        // corpus without waiting on every keystroke.
        $query
            .removeDuplicates()
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)

        $selectedID
            .removeDuplicates()
            .sink { [weak self] id in self?.loadBundle(id) }
            .store(in: &cancellables)
    }

    func reload() {
        results = (try? store.search(query, filters: filters)) ?? []
        sourceApps = (try? store.sourceApps()) ?? []
        if selectedID == nil || !results.contains(where: { $0.meeting.id == selectedID }) {
            selectedID = results.first?.meeting.id
        } else {
            loadBundle(selectedID)
        }
    }

    func loadBundle(_ id: String?) {
        guard let id else {
            bundle = nil
            return
        }
        bundle = try? store.bundle(meetingId: id)
    }

    func rename(_ title: String) {
        guard let id = selectedID else { return }
        try? store.updateMeeting(id: id) { $0.title = title }
        reload()
    }

    func updateSegment(id: Int64, text: String) {
        try? store.updateSegmentText(id: id, text: text)
        loadBundle(selectedID)
    }

    func setKeepAudio(_ keep: Bool?) {
        guard let id = selectedID else { return }
        try? store.updateMeeting(id: id) { $0.keepAudio = keep }
        loadBundle(id)
    }

    func rate(_ value: Int?) {
        guard let id = selectedID else { return }
        try? store.rateSummary(meetingId: id, rating: value)
        loadBundle(id)
    }

    func saveSummaryEdits(_ payload: SummaryPayload) {
        guard let id = selectedID, let existing = bundle?.summary else { return }
        guard let json = try? payload.encodedJSON() else { return }
        try? store.saveSummary(
            StoredSummary(
                meetingId: id, createdAt: existing.createdAt, model: existing.model, json: json,
                edited: true, rating: existing.rating))
        loadBundle(id)
    }
}

struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            if let bundle = model.bundle {
                MeetingDetailView(model: model, bundle: bundle)
                    .id(bundle.meeting.id)
            } else {
                emptyState
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 760, minHeight: 460)
        .onAppear { model.reload() }
        .onReceive(environment.$meetings) { _ in model.reload() }
        // FR-32: the one moment meeting content is about to leave the Mac.
        .sheet(item: $environment.pendingConsent) { pending in
            ConsentSheet(
                host: pending.host,
                reachability: pending.reachability,
                model: pending.model,
                segmentCount: pending.segmentCount,
                noteCount: pending.noteCount,
                highlightCount: pending.highlightCount,
                onAllow: {
                    environment.grantConsentAndSummarize()
                    model.reload()
                },
                onDecline: { environment.declineConsent() })
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedID) {
                ForEach(model.results) { result in
                    MeetingRow(result: result)
                        .tag(result.meeting.id)
                        .contextMenu {
                            Button("Delete Meeting…", role: .destructive) {
                                confirmDelete(result.meeting)
                            }
                        }
                }
            }
            .listStyle(.sidebar)

            Divider()
            filterBar
        }
        .searchable(text: $model.query, placement: .sidebar, prompt: "Search meetings")
        .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: Binding(
                get: { model.filters.sourceApp ?? "" },
                set: {
                    model.filters.sourceApp = $0.isEmpty ? nil : $0
                    model.reload()
                }
            )) {
                Text("All apps").tag("")
                ForEach(model.sourceApps, id: \.self) { app in
                    Text(DetectionPolicy.displayName(for: app)).tag(app)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 140)

            Picker("", selection: Binding(
                get: { DateRange.from(filters: model.filters) },
                set: {
                    $0.apply(to: &model.filters)
                    model.reload()
                }
            )) {
                ForEach(DateRange.allCases, id: \.self) { range in
                    Text(range.label).tag(range)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 130)

            Spacer()
            Text("\(model.results.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(8)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text(model.results.isEmpty && model.query.isEmpty ? "No meetings yet" : "No matches")
                .font(.title3)
            Text(
                model.results.isEmpty && model.query.isEmpty
                    ? "Join a call and Meetingly will offer to record it, or start a recording from the menu bar."
                    : "Try a different search or clear the filters."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func confirmDelete(_ meeting: Meeting) {
        let alert = NSAlert()
        alert.messageText = "Delete \"\(meeting.title)\"?"
        alert.informativeText =
            "Its audio, transcript, notes, summary, and search entries will be removed permanently."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        environment.deleteMeeting(meeting.id)
        model.reload()
    }
}

enum DateRange: String, CaseIterable {
    case any, today, week, month

    var label: String {
        switch self {
        case .any: return "Any date"
        case .today: return "Today"
        case .week: return "Past week"
        case .month: return "Past month"
        }
    }

    func apply(to filters: inout SearchFilters) {
        let now = Date()
        switch self {
        case .any: filters.from = nil
        case .today: filters.from = Calendar.current.startOfDay(for: now)
        case .week: filters.from = now.addingTimeInterval(-7 * 86_400)
        case .month: filters.from = now.addingTimeInterval(-30 * 86_400)
        }
        filters.to = nil
    }

    static func from(filters: SearchFilters) -> DateRange {
        guard let from = filters.from else { return .any }
        let age = Date().timeIntervalSince(from)
        if age <= 86_400 { return .today }
        if age <= 7 * 86_400 + 60 { return .week }
        return .month
    }
}

struct MeetingRow: View {
    let result: SearchResult

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(result.meeting.title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)

            HStack(spacing: 6) {
                Text(result.meeting.startedAt, format: .dateTime.month().day().hour().minute())
                if result.meeting.durationMS > 0 {
                    Text("·")
                    Text(TimeFormat.duration(result.meeting.durationMS))
                }
                if let app = result.meeting.sourceApp {
                    Text("·")
                    Text(DetectionPolicy.displayName(for: app))
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)

            if !result.snippet.isEmpty {
                Text(result.snippet)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            StatusChips(meeting: result.meeting)
        }
        .padding(.vertical, 3)
    }
}

struct StatusChips: View {
    let meeting: Meeting

    var body: some View {
        HStack(spacing: 4) {
            if meeting.transcriptionStatus == .pending || meeting.transcriptionStatus == .running {
                Chip(text: "Transcription pending", color: .orange)
            }
            if meeting.transcriptionStatus == .failed {
                Chip(text: "Transcription failed", color: .red)
            }
            if meeting.summaryStatus == .pending {
                Chip(text: "Summary pending", color: .orange)
            }
            if meeting.summaryStatus == .running {
                Chip(text: "Summarizing", color: .accentColor)
            }
            if meeting.captureMode == .micOnly {
                Chip(text: "Mic only", color: .secondary)
            }
            if meeting.captureMode == .systemOnly {
                Chip(text: "System audio only", color: .secondary)
            }
        }
    }
}

struct Chip: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}
