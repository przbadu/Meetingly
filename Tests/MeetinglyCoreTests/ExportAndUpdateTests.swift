import XCTest

@testable import MeetinglyCore

final class MarkdownExporterTests: XCTestCase {

    private func bundle(
        notes: [String] = ["check with legal on the pricing page"],
        highlights: [Int] = [120_000],
        withSummary: Bool = true,
        withTranscript: Bool = true
    ) -> MeetingBundle {
        var meeting = TestFixtures.meeting(title: "Pricing sync", durationMS: 2_820_000)
        meeting.attendees = Meeting.encodedAttendees(["Maya Chen", "Dana Ruiz"])

        return MeetingBundle(
            meeting: meeting,
            segments: withTranscript
                ? [
                    Segment(
                        meetingId: meeting.id, startMS: 0, endMS: 3_000, channel: .me,
                        text: "Let's talk about the pricing page.", engine: "parakeet"),
                    Segment(
                        meetingId: meeting.id, startMS: 65_000, endMS: 68_000, channel: .them,
                        text: "Legal still has to sign off.", engine: "parakeet"),
                ] : [],
            notes: notes.enumerated().map {
                Note(meetingId: meeting.id, offsetMS: $0.offset * 60_000, text: $0.element)
            },
            highlights: highlights.map { Highlight(meetingId: meeting.id, offsetMS: $0) },
            gaps: [],
            summary: withSummary
                ? StoredSummary(
                    meetingId: meeting.id, model: "llama3.1:8b", json: TestFixtures.sampleSummaryJSON)
                : nil)
    }

    func testExportContainsAllFiveSummarySections() {
        // FR-43 with FR-33: the export carries the whole record.
        let markdown = MarkdownExporter.markdown(for: bundle())

        XCTAssertTrue(markdown.contains("# Pricing sync"))
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("### Key points"))
        XCTAssertTrue(markdown.contains("### Decisions"))
        XCTAssertTrue(markdown.contains("### Action items"))
        XCTAssertTrue(markdown.contains("### Open questions"))
        XCTAssertTrue(markdown.contains("## My notes"))
        XCTAssertTrue(markdown.contains("## Transcript"))
    }

    func testExportIsPlainCommonMark() {
        // FR-43: plain CommonMark, no proprietary syntax.
        let markdown = MarkdownExporter.markdown(for: bundle())
        XCTAssertFalse(markdown.contains("::: "), "no fenced directives")
        XCTAssertFalse(markdown.contains("[["), "no wiki links")
        XCTAssertFalse(markdown.contains("^["), "no footnote extensions")
        // Action items use standard task-list syntax, which CommonMark tools accept.
        XCTAssertTrue(markdown.contains("- [ ] "))
    }

    func testSpeakerLabelsAndTimestampsAppearInTheTranscript() {
        let markdown = MarkdownExporter.markdown(for: bundle())
        XCTAssertTrue(markdown.contains("**You** `00:00`"))
        XCTAssertTrue(markdown.contains("**Others** `01:05`"))
    }

    func testNotesCarryTheirTimelinePosition() {
        let markdown = MarkdownExporter.markdown(for: bundle(notes: ["first", "second"]))
        XCTAssertTrue(markdown.contains("`00:00` first"))
        XCTAssertTrue(markdown.contains("`01:00` second"))
    }

    func testGapsAreMarkedOnTheTimeline() {
        // FR-14 / FR-15: paused and sleep intervals are marked as gaps.
        var input = bundle()
        input.gaps = [
            Gap(meetingId: input.meeting.id, offsetMS: 30_000, durationMS: 90_000, reason: .paused)
        ]
        let markdown = MarkdownExporter.markdown(for: input)
        XCTAssertTrue(markdown.contains("Paused for 1m"))
    }

    func testExportWorksWithoutASummary() {
        // FR-30: without a configured provider there is simply no summary section.
        let markdown = MarkdownExporter.markdown(for: bundle(withSummary: false))
        XCTAssertFalse(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("## Transcript"))
    }

    func testSummaryOnlyOptionOmitsTheTranscript() {
        let markdown = MarkdownExporter.markdown(for: bundle(), options: .summaryOnly)
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertFalse(markdown.contains("## Transcript"))
    }

    func testMultilineContentDoesNotBreakListStructure() {
        var input = bundle(notes: ["line one\nline two"])
        input.segments = [
            Segment(
                meetingId: input.meeting.id, startMS: 0, endMS: 1000, channel: .me,
                text: "a\nb", engine: "e")
        ]
        let markdown = MarkdownExporter.markdown(for: input)
        let noteLine = markdown.split(separator: "\n").first { $0.contains("line one") }
        XCTAssertEqual(noteLine, "- `00:00` line one line two")
    }

    func testSuggestedFilenameIsFilesystemSafe() {
        var meeting = TestFixtures.meeting(title: "Q3/Q4 planning: roadmap?")
        meeting.startedAt = Date(timeIntervalSince1970: 1_754_560_000)
        let name = MarkdownExporter.suggestedFilename(for: meeting)
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains("?"))
        XCTAssertTrue(name.hasSuffix(".md"))
    }

    func testWritingToDiskRoundTrips() throws {
        try TestFixtures.withTemporarySupportDirectory { directory in
            let url = directory.appendingPathComponent("out.md")
            try MarkdownExporter.write(bundle(), to: url)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(text.contains("# Pricing sync"))
        }
    }
}

final class UpdateCheckerTests: XCTestCase {

    private let feed = """
        <?xml version="1.0" standalone="yes"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>
            <title>Meetingly</title>
            <item>
              <title>Version 1.1.0</title>
              <description><![CDATA[<p>Faster transcription.</p>]]></description>
              <sparkle:minimumSystemVersion>14.4</sparkle:minimumSystemVersion>
              <enclosure url="https://example.com/Meetingly-1.1.0.dmg"
                         sparkle:version="1.1.0"
                         sparkle:shortVersionString="1.1.0"
                         sparkle:edSignature="AAAA"
                         length="12345"
                         type="application/octet-stream"/>
            </item>
            <item>
              <title>Version 1.0.0</title>
              <enclosure url="https://example.com/Meetingly-1.0.0.dmg"
                         sparkle:version="1.0.0"
                         length="12000"
                         type="application/octet-stream"/>
            </item>
          </channel>
        </rss>
        """

    func testParsesTheAppcast() throws {
        let items = try AppcastParser.parse(Data(feed.utf8))
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].version, "1.1.0")
        XCTAssertEqual(items[0].edSignature, "AAAA")
        XCTAssertEqual(items[0].lengthBytes, 12345)
        XCTAssertEqual(items[0].minimumSystemVersion, "14.4")
        XCTAssertTrue(items[0].releaseNotes?.contains("Faster transcription") == true)
    }

    func testVersionComparisonIsNumeric() {
        XCTAssertTrue(VersionCompare.isNewer("1.2.10", than: "1.2.9"))
        XCTAssertFalse(VersionCompare.isNewer("1.2.9", than: "1.2.10"))
        XCTAssertTrue(VersionCompare.isNewer("2.0", than: "1.9.9"))
        XCTAssertFalse(VersionCompare.isNewer("1.0.0", than: "1.0.0"))
        XCTAssertEqual(VersionCompare.compare("1.0", "1.0.0"), .orderedSame)
    }

    func testSignatureVerificationAcceptsAGoodSignature() throws {
        // FR-54: nothing is offered to the user unless it verifies against the
        // public key baked into the app.
        let key = Curve25519PrivateKeyFixture()
        let payload = Data("a pretend disk image".utf8)
        let signature = try key.sign(payload)

        XCTAssertTrue(
            UpdateChecker.verify(
                data: payload, signatureBase64: signature, publicKeyBase64: key.publicKeyBase64))
    }

    func testSignatureVerificationRejectsTamperedPayload() throws {
        let key = Curve25519PrivateKeyFixture()
        let signature = try key.sign(Data("original".utf8))

        XCTAssertFalse(
            UpdateChecker.verify(
                data: Data("tampered".utf8), signatureBase64: signature,
                publicKeyBase64: key.publicKeyBase64))
    }

    func testSignatureVerificationRejectsAnotherKey() throws {
        let signer = Curve25519PrivateKeyFixture()
        let attacker = Curve25519PrivateKeyFixture()
        let payload = Data("update".utf8)
        let signature = try attacker.sign(payload)

        XCTAssertFalse(
            UpdateChecker.verify(
                data: payload, signatureBase64: signature, publicKeyBase64: signer.publicKeyBase64))
    }

    func testGarbageSignatureIsRejectedNotCrashing() {
        XCTAssertFalse(
            UpdateChecker.verify(
                data: Data("x".utf8), signatureBase64: "not base64!!", publicKeyBase64: "also bad"))
    }

    func testDisabledUpdatesMakeNoNetworkRequest() async {
        // FR-54: with update checks disabled the app performs no update-related requests.
        // A URL that would fail loudly if it were ever fetched.
        let checker = UpdateChecker(
            feedURL: URL(string: "http://127.0.0.1:1/appcast.xml")!, publicKeyBase64: "")
        do {
            _ = try await checker.checkForUpdate(currentVersion: "1.0.0", enabled: false)
            XCTFail("expected .disabled")
        } catch {
            XCTAssertEqual(error as? UpdateError, .disabled)
        }
    }

    func testUnsignedUpdatesAreRefused() async {
        let checker = UpdateChecker(
            feedURL: URL(string: "https://example.com/appcast.xml")!, publicKeyBase64: "key")
        let item = AppcastItem(
            version: "2.0", shortVersion: "2.0",
            downloadURL: URL(string: "https://example.com/x.dmg")!, lengthBytes: 1,
            edSignature: nil)
        do {
            _ = try await checker.downloadAndVerify(item)
            XCTFail("expected .signatureMissing")
        } catch {
            XCTAssertEqual(error as? UpdateError, .signatureMissing)
        }
    }
}

/// Test-only Ed25519 key pair.
import CryptoKit

struct Curve25519PrivateKeyFixture {
    private let key = Curve25519.Signing.PrivateKey()

    var publicKeyBase64: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func sign(_ data: Data) throws -> String {
        try key.signature(for: data).base64EncodedString()
    }
}

final class PreferencesTests: XCTestCase {

    func testDefaultsMatchThePrivacyPosture() {
        let preferences = Preferences(store: InMemoryKeyValueStore())

        // FR-49 / NFR-3: no telemetry by default.
        XCTAssertFalse(preferences.diagnosticsEnabled)
        // FR-17: transcript-only storage by default.
        XCTAssertFalse(preferences.keepRecordings)
        // FR-30: summarization is off until the user configures a provider.
        XCTAssertFalse(preferences.isSummarizationConfigured)
        // FR-8: calendar access is off by default.
        XCTAssertFalse(preferences.calendarTitlingEnabled)
        // Section 12: the consent disclosure must be acknowledged before recording.
        XCTAssertFalse(preferences.hasAcknowledgedConsentDisclosure)
        // Section 12: the courtesy notice is off by default.
        XCTAssertFalse(preferences.courtesyNoticeEnabled)
        // FR-1: detection is on so the product works out of the box.
        XCTAssertTrue(preferences.detectionEnabled)
        // FR-42: Spotlight indexing on by default, disableable.
        XCTAssertTrue(preferences.spotlightIndexingEnabled)
        // PRD 10.4: default provider context.
        XCTAssertEqual(preferences.summarizationContextTokens, 4096)
        // FR-6: 30-second grace period.
        XCTAssertEqual(preferences.endGracePeriodSeconds, 30)
    }

    func testChangesNotifyObserversSoSettingsApplyWithoutRestart() {
        // FR-45: changes apply without an app restart.
        let preferences = Preferences(store: InMemoryKeyValueStore())
        var changed: [String] = []
        preferences.onChange = { changed.append($0) }

        preferences.keepRecordings = true
        preferences.detectionEnabled = false

        XCTAssertEqual(changed, [Preferences.Keys.keepRecordings, Preferences.Keys.detectionEnabled])
    }

    func testEveryPreferenceWriteNotifiesWithItsOwnKey() {
        // The UI republishes on this callback so controls bound to a preference
        // actually re-render. A write that notifies with the wrong key - or not at
        // all - leaves the control looking dead while the value silently changes.
        let preferences = Preferences(store: InMemoryKeyValueStore())
        var observed: [String] = []
        preferences.onChange = { observed.append($0) }

        preferences.hasAcknowledgedConsentDisclosure = true
        preferences.hasCompletedOnboarding = true
        preferences.courtesyNoticeEnabled = true
        preferences.spotlightIndexingEnabled = false
        preferences.audioRetentionDays = 30
        preferences.summarizationModel = "llama3.1:8b"

        XCTAssertEqual(
            observed,
            [
                Preferences.Keys.consentAcknowledged,
                Preferences.Keys.hasCompletedOnboarding,
                Preferences.Keys.courtesyNoticeEnabled,
                Preferences.Keys.spotlight,
                Preferences.Keys.retentionDays,
                Preferences.Keys.summaryModel,
            ])

        // And the values must actually be readable back, not just announced.
        XCTAssertTrue(preferences.hasAcknowledgedConsentDisclosure)
        XCTAssertEqual(preferences.audioRetentionDays, 30)
    }

    func testConsentAcknowledgementGatesRecording() {
        // Section 12: the disclosure must be acknowledged once before Record is enabled.
        let preferences = Preferences(store: InMemoryKeyValueStore())
        XCTAssertFalse(preferences.hasAcknowledgedConsentDisclosure)
        preferences.hasAcknowledgedConsentDisclosure = true
        XCTAssertTrue(preferences.hasAcknowledgedConsentDisclosure)
    }

    func testSummarizationRequiresBothURLAndModel() {
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "http://localhost:11434/v1"
        XCTAssertFalse(preferences.isSummarizationConfigured, "a model name is also required")
        preferences.summarizationModel = "llama3.1:8b"
        XCTAssertTrue(preferences.isSummarizationConfigured)
    }

    func testSecretsRoundTrip() {
        let store = InMemorySecretStore()
        store.setSecret("sk-test", for: SecretAccounts.summarizationAPIKey)
        XCTAssertEqual(store.secret(for: SecretAccounts.summarizationAPIKey), "sk-test")
        store.setSecret(nil, for: SecretAccounts.summarizationAPIKey)
        XCTAssertNil(store.secret(for: SecretAccounts.summarizationAPIKey))
    }
}

final class PermissionModelTests: XCTestCase {

    func testDegradedModesAreDescribedNotTreatedAsErrors() {
        // PRD 11.1: degraded behavior is a product requirement, not an error state.
        let micOnly = CaptureCapability(microphone: .granted, systemAudio: .denied)
        XCTAssertEqual(micOnly.mode, .micOnly)
        XCTAssertTrue(micOnly.canRecord)
        XCTAssertTrue(micOnly.banner!.contains("other participants aren't"))

        let tapOnly = CaptureCapability(microphone: .denied, systemAudio: .granted)
        XCTAssertEqual(tapOnly.mode, .systemOnly)
        XCTAssertTrue(tapOnly.canRecord)
        XCTAssertTrue(tapOnly.banner!.contains("your side isn't"))

        let neither = CaptureCapability(microphone: .denied, systemAudio: .denied)
        XCTAssertFalse(neither.canRecord)
        XCTAssertNotNil(neither.banner)

        let full = CaptureCapability(microphone: .granted, systemAudio: .granted)
        XCTAssertNil(full.banner, "no banner when everything works")
    }

    func testOnlyTheFourDocumentedPermissionsExist() {
        // PRD Section 11: the app never requests Screen Recording, Accessibility,
        // Input Monitoring, Contacts, Location, or Full Disk Access.
        XCTAssertEqual(
            Set(PermissionKind.allCases.map(\.rawValue)),
            ["microphone", "systemAudio", "notifications", "calendar"])
        XCTAssertEqual(PermissionKind.allCases.filter(\.isCore).count, 2)
    }

    func testEveryPermissionExplainsItselfAndItsDegradation() {
        for kind in PermissionKind.allCases {
            XCTAssertFalse(kind.rationale.isEmpty, "\(kind) needs a plain-language rationale (FR-51)")
            XCTAssertFalse(kind.degradation.isEmpty, "\(kind) needs documented degradation")
            XCTAssertNotNil(kind.settingsURL, "\(kind) needs a System Settings deep link")
        }
    }
}
