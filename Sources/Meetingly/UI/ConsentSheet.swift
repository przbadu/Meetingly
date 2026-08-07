import MeetinglyCore
import SwiftUI

/// FR-32: before the first send to a provider that is not this Mac, Meetingly states
/// exactly what will be transmitted and to which host, and the user decides.
///
/// This is the only place in the app where meeting content is about to leave the
/// machine, so the copy is specific rather than reassuring: it names the host, names
/// each category of content, and says plainly what is *not* sent.
struct ConsentSheet: View {
    let host: String
    let reachability: ProviderProfile.Reachability
    let model: String
    /// What the summary will actually be built from, so the numbers are concrete.
    let segmentCount: Int
    let noteCount: Int
    let highlightCount: Int

    let onAllow: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 26))
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send this meeting to \(host)?")
                        .font(.system(size: 17, weight: .semibold))
                    Text(locationLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("What will be sent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                row("text.alignleft", "The full transcript", detail: "\(segmentCount) lines")
                row("square.and.pencil", "Your typed notes", detail: countLabel(noteCount, "note"))
                row(
                    "star", "The moments you flagged",
                    detail: countLabel(highlightCount, "highlight"))
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("What will not be sent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                row("waveform.slash", "The audio recording", detail: "never leaves this Mac")
                row("person.crop.circle.badge.xmark", "Any account or identifier", detail: "there isn't one")
            }

            Text(explanation)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Text("Remembered for \(host). Meetingly asks again if you change the endpoint.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Not now", action: onDecline)
                    .keyboardShortcut(.cancelAction)
                Button("Allow and summarize", action: onAllow)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func row(_ symbol: String, _ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(title)
            Spacer(minLength: 8)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
    }

    private func countLabel(_ count: Int, _ noun: String) -> String {
        count == 0 ? "none" : "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    private var symbol: String {
        switch reachability {
        case .loopback: return "checkmark.shield"
        case .privateNetwork: return "house"
        case .internet: return "globe"
        }
    }

    private var tint: Color {
        reachability == .internet ? .orange : .accentColor
    }

    private var locationLabel: String {
        switch reachability {
        case .loopback: return "On this Mac"
        case .privateNetwork: return "A machine on your local network · \(model)"
        case .internet: return "A host on the internet · \(model)"
        }
    }

    private var explanation: String {
        switch reachability {
        case .loopback:
            return "This provider runs on this Mac, so nothing actually leaves the machine."
        case .privateNetwork:
            return "\(host) is a private address, so this looks like a model server on your own network rather than a cloud service. The content still leaves this Mac, so Meetingly asks once before sending it."
        case .internet:
            return "\(host) is on the internet. Your transcript and notes will be handled under that provider's terms, using your own API key. Meetingly never proxies, stores, or sees this traffic."
        }
    }
}
