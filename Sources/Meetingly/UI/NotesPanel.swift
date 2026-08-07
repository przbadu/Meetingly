import AppKit
import Combine
import MeetinglyCore
import SwiftUI

/// FR-18: a floating, always-on-top notes panel that shows the live transcript and
/// takes timestamped notes. It floats above full-screen meeting apps where macOS
/// allows, is movable and resizable, and remembers its position.
@MainActor
final class NotesPanelController {
    static let shared = NotesPanelController()

    private var panel: NSPanel?
    private let environment = AppEnvironment.shared

    func show() {
        if let panel {
            panel.orderFrontRegardless()
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 520),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.title = "Meetingly"
        panel.isFloatingPanel = true
        panel.level = .floating
        // Joining all spaces plus fullScreenAuxiliary is what lets the panel sit over a
        // full-screen Zoom or Meet window.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .moveToActiveSpace]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 300, height: 220)
        panel.contentView = NSHostingView(
            rootView: NotesPanelView().environmentObject(environment))

        if let saved = environment.preferences.notesPanelFrame {
            panel.setFrame(NSRectFromString(saved), display: false)
        } else if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(
                NSPoint(x: frame.maxX - 400, y: frame.maxY - 560))
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: panel, queue: .main
        ) { [weak self] _ in self?.saveFrame() }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: panel, queue: .main
        ) { [weak self] _ in self?.saveFrame() }

        self.panel = panel
        panel.orderFrontRegardless()
    }

    private func saveFrame() {
        guard let panel else { return }
        environment.preferences.notesPanelFrame = NSStringFromRect(panel.frame)
    }

    /// FR-21: hiding the panel never stops the recording.
    func hide() {
        panel?.orderOut(nil)
    }

    var isVisible: Bool { panel?.isVisible ?? false }
}

struct NotesPanelView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var noteText = ""
    @State private var showTranscript = true
    @FocusState private var notesFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if !environment.warnings.isEmpty {
                warningBanner
                Divider()
            }

            if showTranscript {
                transcriptRegion
                Divider()
            }

            notesRegion
        }
        .frame(minWidth: 300, minHeight: 220)
        .background(.regularMaterial)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)

            Text(environment.activeMeeting?.title ?? "Not recording")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            Text(TimeFormat.clock(environment.elapsedMS))
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            LevelMeter(level: environment.inputLevel)
                .frame(width: 34, height: 12)

            Button {
                environment.addHighlight()
            } label: {
                Image(systemName: "star.fill")
            }
            .buttonStyle(.borderless)
            .help("Flag this moment for the summary")
            .disabled(!isRecording)

            Button {
                environment.togglePauseResume()
            } label: {
                Image(systemName: environment.captureState == .paused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(.borderless)
            .help(environment.captureState == .paused ? "Resume recording" : "Pause recording")
            .disabled(!isRecording)

            Button {
                environment.stopRecording()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.borderless)
            .help("Stop recording")
            .disabled(!isRecording)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var warningBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(environment.warnings, id: \.self) { warning in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(warning)
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }

    // MARK: - Transcript

    private var transcriptRegion: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Live transcript")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button {
                    withAnimation { showTranscript.toggle() }
                } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .help("Collapse the transcript")
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if environment.modelState != .ready {
                            // FR-22: notes-only mode when transcription is unavailable.
                            Text(modelStatusText)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                        }

                        // Live segments have not been assigned a row id yet, so
                        // position is their identity here.
                        ForEach(Array(environment.liveSegments.enumerated()), id: \.offset) { index, segment in
                            TranscriptLine(
                                label: segment.channel.displayLabel,
                                time: TimeFormat.clock(segment.startMS),
                                text: segment.text,
                                isProvisional: false)
                            .id(index)
                        }

                        // The provisional tail renders in a lighter style (PRD 10.3).
                        ForEach(Channel.allCases, id: \.self) { channel in
                            if let tail = environment.provisional[channel], !tail.isEmpty {
                                TranscriptLine(
                                    label: channel.displayLabel,
                                    time: "",
                                    text: tail,
                                    isProvisional: true)
                                .id("provisional-\(channel.rawValue)")
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: environment.liveSegments.count) { _, count in
                    guard count > 0 else { return }
                    withAnimation { proxy.scrollTo(count - 1, anchor: .bottom) }
                }
            }
        }
        .frame(minHeight: 120)
    }

    private var modelStatusText: String {
        switch environment.modelState {
        case .downloading:
            return "Transcription will run after the model finishes downloading (\(Int(environment.modelProgress * 100))%)."
        case .missing:
            return "No transcription model yet. This meeting is being recorded and will be transcribed once you download a model in Settings."
        default:
            return ""
        }
    }

    // MARK: - Notes

    private var notesRegion: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("My notes")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                if !showTranscript {
                    Button {
                        withAnimation { showTranscript.toggle() }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .help("Show the transcript")
                }
                Text("↩︎↩︎ starts a new timestamped note")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)

            TextEditor(text: $noteText)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .focused($notesFocused)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
                .onChange(of: noteText) { _, newValue in
                    // A blank line closes the current note and anchors the next one at
                    // the timestamp where typing resumes.
                    if newValue.hasSuffix("\n\n") {
                        environment.saveLiveNote(String(newValue.dropLast(2)))
                        environment.commitNoteAnchor()
                        noteText = ""
                    } else {
                        environment.saveLiveNote(newValue)
                    }
                }
        }
        .frame(minHeight: 90)
        .onAppear { notesFocused = true }
    }

    private var isRecording: Bool {
        environment.captureState == .recording || environment.captureState == .paused
    }

    private var statusColor: Color {
        switch environment.captureState {
        case .recording: return .red
        case .paused: return .orange
        default: return .secondary
        }
    }
}

struct TranscriptLine: View {
    let label: String
    let time: String
    let text: String
    let isProvisional: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(label == "You" ? Color.accentColor : Color.secondary)
                .frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(isProvisional ? .secondary : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !time.isEmpty {
                    Text(time)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 12)
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 1.5) {
                ForEach(0..<5, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(barColor(index))
                        .frame(width: max(2, geometry.size.width / 7))
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }

    private func barColor(_ index: Int) -> Color {
        // A simple 5-segment meter: enough to confirm the mic is live at a glance.
        let threshold = Float(index + 1) / 5.0 * 0.7
        guard level >= threshold else { return Color.secondary.opacity(0.2) }
        return index >= 4 ? .orange : .green
    }
}
