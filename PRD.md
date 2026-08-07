# Meetingly - Product Requirements Document

**Status:** Draft v0.1 | **Date:** 2026-08-07 | **Owner:** przbadu

## 1. Executive Summary

Meetingly is a privacy-first macOS menu bar app that turns any meeting into an accurate, actionable record without a bot ever joining the call.
It is built for individual professionals on Apple Silicon Macs - engineering managers, consultants, and anyone whose conversations are confidential - who want great notes without ceremony.
Three pillars define the product.
First, app-agnostic native capture: CoreAudio process taps record the meeting app's audio alongside the microphone, so any app that plays sound on the Mac works, with no per-platform integration and no visible participant.
Second, fully local transcription: downloadable speech-to-text engines run entirely on-device, and audio never leaves the machine.
Third, bring-your-own-LLM summarization: a user-configured provider (a local runtime such as Ollama, or the user's own API key) turns the transcript and the user's own in-meeting notes into a structured summary with decisions and action items.
Everything is stored locally in open, exportable formats, with no account and no telemetry by default.

## Table of Contents

1. Executive Summary
2. Problem & Opportunity
3. Target Users & Personas
4. Goals & Non-Goals
5. Success Metrics
6. Product Principles & Differentiators
7. User Journeys
8. Functional Requirements
9. Non-Functional Requirements
10. Technical Architecture
11. Permissions & Privacy Model
12. Consent & Legal Considerations
13. Milestones & Phasing
14. Risks & Mitigations
15. Open Questions
16. Out of Scope for v1
17. Glossary

## 2. Problem & Opportunity

### The job to be done

Knowledge workers spend a large share of their week in meetings, and the value of those meetings decays the moment the call ends.
Decisions, commitments, and action items live briefly in working memory and then evaporate.
Taking thorough notes by hand solves the memory problem but creates a worse one: the note-taker stops being a full participant in the conversation.
Meeting-notes tools exist to resolve this tension - let people stay present in the call while still walking away with an accurate, actionable record.

### Why existing tools fall short

The current generation of tools gets the job done at an unacceptable cost in privacy, social friction, coverage, or price:

- **Bots that join the call.**
  Otter- and Fireflies-style assistants appear as a visible "recorder" participant.
  This changes the social dynamics of the meeting, gets blocked by host settings and IT policy, requires awkward consent theater at the top of every call, and simply cannot attend meetings the user joins from a client's tenant.
- **Cloud-only processing.**
  Audio, transcripts, and notes are uploaded to a vendor's servers for transcription and summarization.
  For anyone under NDA, in a regulated industry, or simply unwilling to hand a third party a searchable archive of every conversation they have, this is disqualifying.
  Vendor data-retention and model-training policies are opaque and change over time.
- **Per-seat SaaS pricing.**
  Recurring per-user fees are priced for enterprise procurement, not for an individual who wants a tool that respects them.
  Users pay forever for compute that their own laptop could do for free.
- **Chrome-only capture.**
  Browser-extension recorders can only hear calls that happen in a Chrome tab.
  Native Zoom, Microsoft Teams, Slack huddles, Webex, and FaceTime - where a huge share of real meetings happen - are invisible to them.

### Why now: the technical opening

Two recent developments make a fundamentally better product possible:

1. **CoreAudio process taps.**
   Modern macOS exposes a sanctioned, driverless API for capturing the audio of individual applications alongside the microphone.
   No virtual audio devices, no kernel extensions, no bot in the call, no per-app integrations - if an app plays meeting audio on the Mac, it can be captured cleanly with the user's permission.
2. **Strong local speech-to-text models.**
   Whisper-class speech models now run faster than real time on Apple Silicon with accuracy that rivals cloud transcription services, entirely on-device.

Together these unlock a product that was not previously feasible: app-agnostic meeting capture and transcription that never sends a byte of audio off the user's Mac, has no visible presence in the call, and has near-zero marginal cost per meeting.
Meetingly is built to occupy exactly this opening.

## 3. Target Users & Personas

Meetingly targets individual professionals on macOS who take many calls, care about what happens to the content of those calls, and want great notes without ceremony.
Two personas cover the core of this audience.

### Persona 1: Maya - privacy-conscious engineering manager

- **Profile:** Engineering manager at a mid-size tech company, M-series MacBook Pro, 20-25 meetings per week across Zoom, Google Meet, and Slack huddles.
- **Context:** Back-to-back 1:1s, planning sessions, and incident reviews.
  Many conversations involve sensitive personnel or unreleased product information.
  Her IT policy forbids third-party recording bots, and she personally finds them off-putting in 1:1s.
- **Pain today:** She half-listens while typing fragmentary notes, then spends evenings reconstructing action items.
  Items from 1:1s slip through, which damages trust with her reports.
- **What she needs from Meetingly:** Capture that just works regardless of which app the call is in, a trustworthy guarantee that audio never leaves her machine, and a summary that is organized around the few keywords she managed to jot down, ready before she walks into the next call.
- **Buying behavior:** Will pay for a personal tool out of pocket if it is clearly safe to use at work; would never get a per-seat cloud recorder past security review.

### Persona 2: Daniel - independent consultant handling confidential client calls

- **Profile:** Solo management consultant, 8-12 client calls per week, often joining each client's own conferencing stack (Teams for one client, Webex for another, Meet for a third).
- **Context:** Every engagement is under NDA.
  Uploading a client call to a transcription SaaS could be a contract breach; inviting a bot into a client's meeting is unprofessional and frequently blocked by the client's host settings anyway.
- **Pain today:** He records nothing, takes handwritten notes, and bills hours writing them up.
  Details get lost between similar engagements, and follow-up emails take too long to produce.
- **What he needs from Meetingly:** One tool that hears every client's platform, a defensible privacy story he can state plainly to clients ("nothing leaves my laptop"), summaries and action items he can polish into a client-ready follow-up in minutes, and the option to use his own local LLM so that even summarization involves no third party.
- **Buying behavior:** Allergic to another monthly subscription; strongly prefers software he owns and controls.

### Secondary audience

Founders, lawyers, healthcare-adjacent professionals, and researchers with similar confidentiality constraints fit the same usage pattern as the two personas above and are served without additional product work.
They are noted here as an expansion audience, not designed for separately in v1.

## 4. Goals & Non-Goals

### Product goals

1. **G1 - App-agnostic capture with no bot.**
   Capture meeting audio (system audio of the conferencing app plus the user's microphone) via CoreAudio process taps for any macOS app or browser, with nothing joining the call and no visible participant.
2. **G2 - Fully local transcription.**
   Transcribe on-device using local speech-to-text engines on Apple Silicon; no audio ever leaves the Mac.
3. **G3 - Notes-enhanced summaries.**
   Produce summaries structured around the user's own in-meeting notes, using the transcript to expand fragments into complete, accurate meeting records with decisions and action items.
4. **G4 - Immediate results.**
   Deliver the transcript and summary within a minute of the call ending, and always before the user's next meeting starts (targets in NFR-7).
5. **G5 - Bring-your-own-LLM.**
   Support summarization via any OpenAI-compatible provider the user configures - an auto-detected local runtime such as Ollama with one-click setup, or the user's own API key and endpoint; Meetingly never proxies user content through its own servers.
6. **G6 - Data ownership.**
   Store all meetings, transcripts, and notes locally in open, exportable formats (Markdown export at minimum) with no lock-in.
7. **G7 - Native simplicity.**
   Feel like a first-class macOS app - menu bar presence, standard conventions, minimal configuration - and make the default path (start capture, take light notes, get a summary) require essentially zero learning.
8. **G8 - Transparent permissions and consent posture.**
   Request only the OS permissions capture genuinely requires, explain each one in plain language, and make recording state unmistakably visible to the user at all times.

### Non-goals

1. **NG1 - No meeting bot.**
   Meetingly will never join calls as a participant or integrate with conferencing platforms' bot APIs.
2. **NG2 - No hosted processing service.**
   Meetingly will not operate cloud transcription or summarization infrastructure, and will not store user content server-side.
3. **NG3 - Not a real-time translation tool.**
   Live translation and multilingual interpretation are out of scope.
4. **NG4 - Not a team collaboration platform.**
   No shared workspaces, multi-user accounts, comments, or per-seat administration in v1; Meetingly is a single-user tool.
5. **NG5 - Not cross-platform in v1.**
   macOS on Apple Silicon only; no Windows, Linux, iOS, or web client.
6. **NG6 - No video or screen recording.**
   Audio, notes, and text artifacts only.
7. **NG7 - Not a compliance-recording or legal-archival system.**
   Meetingly does not manage recording-consent obligations; users remain responsible for complying with applicable consent laws, and the product's role is limited to making its own behavior transparent (see Section 12).
8. **NG8 - Not a live meeting coach.**
   No real-time talking points, objection handling, or in-call AI assistance.
9. **NG9 - Not a calendar or scheduling product.**
   Any calendar awareness is limited to lightweight context (e.g. naming a meeting), not scheduling features.

## 5. Success Metrics

### Measurement philosophy

Meetingly is local-first, so success measurement must be too.
There is no default telemetry.
Metrics come from three channels, in order of preference:

1. **Local-only analytics.**
   The app computes its own usage and quality statistics on-device and shows them to the user (e.g. in an "Insights" view).
   These never leave the Mac and exist even if the user shares nothing.
2. **Opt-in anonymous telemetry.**
   Off by default, presented once with a plain-language description.
   If enabled, it transmits only event names, coarse timing buckets, model/hardware class, and app version - never audio, transcripts, notes, meeting titles, or any persistent user identifier.
   Every event that can be sent is inspectable by the user before opting in.
3. **Inherently server-side signals.**
   Download counts, update-check volume (a coarse active-install proxy), and license or purchase events.
   These involve no meeting content by construction.

FR-49 and NFR-3 codify this stance: the shipped product contains no telemetry by default, and the opt-in channel described here is strictly optional, content-free, and inspectable before opt-in.
Whether the opt-in channel ships in v1 at all is tracked as Open Question 6 in Section 15.

All targets below are evaluated over the opt-in cohort plus qualitative channels (support, reviews, interviews), and we accept the sampling bias that opt-in implies rather than compromise the privacy posture.

### Metrics and targets

| ID | Category | Metric | Target | Measurement channel |
|----|----------|--------|--------|---------------------|
| M1 | Activation | New installs that capture and transcribe their first meeting within 7 days | >= 60% | Opt-in telemetry (milestone event); local milestone always recorded |
| M2 | Retention proxy | Activated users still capturing >= 3 meetings/week in weeks 2-4 | >= 40% | Opt-in telemetry (weekly count bucket); update-check volume as cross-check |
| M3 | Quality - speed | Time from call hang-up to completed summary (60-min meeting, baseline Apple Silicon, recommended local model class per Section 10.4) | < 60 s median (aligned with NFR-7) | Local timing; coarse bucket via opt-in telemetry |
| M4 | Quality - reliability | Transcription completion rate: capture sessions ending with a complete saved transcript (no dropped audio, crash, or truncation) | >= 99% | Local session ledger; failure-class event via opt-in telemetry |
| M5 | Quality - usefulness | Summary rating (lightweight thumbs up/down after each summary) | >= 70% positive among raters | Local; aggregate ratio via opt-in telemetry |
| M6 | Quality - usefulness | Heavy-edit rate: summaries the user substantially rewrites before export | < 20% | Local edit-distance heuristic; bucket via opt-in telemetry |
| M7 | Stability | Crash-free capture sessions | >= 99.5% | Opt-in crash reporting (scrubbed, content-free) |
| M8 | Performance | Live transcription real-time factor on baseline hardware while keeping the Mac usable | RTF < 0.5 within the NFR-8 CPU ceiling (30% of total system capacity) | Internal benchmarks; local perf counters |
| M9 | Business | Download-to-paid conversion (if/when a paid license exists) | Baseline in first 90 days, then improve | Server-side purchase events (content-free) |

Summarization-provider configuration is tracked as a separate funnel step (target: >= 40 percent of activated users within 14 days) rather than folded into M1, since Meetingly is fully functional without summarization.

### Explicit anti-metrics

We deliberately do not measure anything requiring content inspection: no word-error-rate sampling of user audio, no server-side summary evaluation, no per-user behavioral profiles.
Transcription accuracy is validated pre-release on public benchmark datasets and internal test recordings, not on user data.

## 6. Product Principles & Differentiators

### Principles

1. **Privacy-first, local-first, by default and by architecture.**
   Audio, transcripts, and notes live on the user's Mac.
   Privacy is not a settings toggle or a policy promise; it is the absence of any pathway for content to leave the device unless the user explicitly configures one (their own LLM provider).
   The honest one-sentence pitch - "nothing leaves your laptop" - must remain literally true.
2. **The user's notes are the spine.**
   Meetingly is not a recap generator.
   The user's own fragmentary in-meeting notes define what mattered; the transcript supplies the substance.
   The output should read like the notes the user would have written with unlimited time, not like a machine's generic minutes.
3. **Capture where the audio is, not where the meeting is.**
   By tapping application audio at the OS level, Meetingly is indifferent to which conferencing product is used.
   New platform, niche tool, client's weird stack - if it makes sound on the Mac, it works, with zero per-platform integration.
4. **Nothing joins the call.**
   No bot, no visible participant, no changed meeting dynamics.
   The corollary is honesty toward the user: recording state is always clearly visible, the product never helps conceal a recording, and responsibility for lawful, appropriate use remains with the user (see Section 12).
5. **Bring your own intelligence.**
   Summarization runs against whatever the user plugs in - a local runtime such as Ollama, or their own API key - and stays off until they configure one.
   Meetingly is never a middleman for content and never charges rent on someone else's model.
6. **Own your data forever.**
   Open formats, one-click Markdown export, no proprietary silo.
   Deleting the app must leave the user with everything they created.
7. **Native and simple.**
   A real macOS app with macOS manners: menu bar capture control, standard shortcuts, respect for system appearance, and a default flow with nothing to configure.
   Every added option must justify itself against the simplicity budget.

### Differentiators

The defining differentiator is the combination of **notes-enhanced summaries** with a **fully local pipeline** - competitors offer one or the other, not both:

| Dimension | Bot recorders (Otter/Fireflies-style) | No-bot desktop recap tools (cloud-processed) | Meetingly |
|-----------|--------------------------------------|----------------------------------------------|-----------|
| Presence in call | Visible bot participant | None | None |
| Capture coverage | Platforms with bot APIs; often blocked | Desktop audio | Any macOS app via CoreAudio process taps |
| Transcription | Cloud | Cloud or mixed | 100% on-device |
| Summarization | Cloud, generic recap | Cloud, notes-aware | Notes-enhanced, BYO-LLM (local runtime or user's own key) |
| Content leaves device | Always | Yes | Never (unless user configures own provider) |
| Pricing model | Per-seat subscription | Subscription | User-owned; no per-seat SaaS dependency for core value |
| Data lock-in | Vendor archive | Vendor archive | Local, open, exportable |

In one line: Meetingly is the only meeting-notes tool that turns your own rough notes into a complete record of any call, on any app, with nothing joining the meeting and nothing leaving your Mac.

## 7. User Journeys

### Journey A: First-run setup

Persona: Maya, the engineering manager from Section 3, installs Meetingly on her M-series MacBook Pro the evening before a day of back-to-back calls.

1. Maya downloads the notarized DMG from the Meetingly website, drags Meetingly into Applications, and launches it.
2. A welcome window opens with a one-screen privacy statement: recordings, transcripts, and notes stay on this Mac, and nothing is sent anywhere unless she later configures a summarization provider herself.
3. She clicks Continue and Meetingly requests Microphone access.
   The onboarding screen explains why before the macOS system prompt appears, and she clicks Allow.
4. Meetingly then requests System Audio Recording access (used to capture the other participants' voices from the meeting app).
   As with the microphone, an explanation screen precedes the standard one-time system prompt, and Maya clicks Allow; the screen notes the System Settings > Privacy & Security path only as the recovery route if the prompt is ever declined.
5. Meetingly asks to send Notifications so it can offer to record when a meeting starts.
   She allows this as well.
6. The Transcription Model step appears.
   The recommended on-device model (default size, roughly 600 MB; see Section 10.3) is preselected, with larger options listed alongside their disk, RAM, and accuracy trade-offs.
   She clicks Download and watches an inline progress bar; the download is resumable and verified after completion.
7. While the model downloads, the optional Summarization step appears.
   Meetingly has auto-detected Ollama running at `localhost:11434` and offers it as a one-click provider; a custom OpenAI-compatible endpoint field is also available.
   Maya selects Ollama.
   (She could also click Skip; Meetingly works fully without summarization.)
8. Onboarding offers "Start Meetingly at login".
   She enables it.
9. Onboarding closes.
   The Meetingly icon now sits in the menu bar in its idle state, and a short "You're ready" screen offers a 10-second mic test, which she runs to confirm audio levels.
10. Total time excluding the model download: under two minutes.
    Meetingly is now idle in the menu bar, using negligible resources, waiting for her first meeting.

### Journey B: A meeting, end to end (happy path)

1. At 10:00, Maya clicks the Zoom link in her calendar and joins the call.
2. Within a few seconds of Zoom activating her microphone, Meetingly detects the meeting and posts a notification: "Meeting detected in Zoom - record it?" with Record and Dismiss buttons.
   No audio has been captured yet.
3. She clicks Record.
   The menu bar icon switches to a clearly visible recording state with an elapsed timer, and capture of her mic and the system audio begins.
4. The notes panel opens as a compact floating window she can move to the side of her screen.
   The top region shows the live transcript scrolling in near real time; the bottom region is a free-form notes field.
5. As colleagues talk, she types "check with legal on the pricing page" into the notes field.
   The note is automatically timestamped against the meeting timeline.
6. When a decision is made, she clicks the panel's Highlight button to flag the moment for the summary.
7. Audio is being written to disk in short finalized chunks throughout, so even a crash or power loss would preserve the meeting up to the last few seconds.
8. At 10:47 the call ends and Zoom releases the microphone.
   Meetingly detects the end of the meeting and, after a short grace period, stops the recording automatically and confirms with a subtle notification.
9. The last seconds of audio are transcribed, and because Ollama is configured, Meetingly assembles the transcript, her typed notes, and her highlights and requests a summary.
   Everything happens on her machine.
10. About thirty seconds later a notification arrives: "Summary ready: Zoom - Aug 7, 10:02".
    Clicking it opens the meeting in the Meetingly library.
11. The detail view shows the generated summary at the top - overview, key points, decisions, action items, and open questions (her "legal" note appears as an action item) - with the full timestamped transcript and her notes below.
12. She fixes one misheard product name directly in the transcript, edits an action item's wording, and clicks Copy as Markdown to paste the notes into her team's Slack channel herself.

### Journey C: Reviewing and searching a past meeting

1. Three weeks later, Maya needs to recall what was decided about the pricing rollout, but does not remember which meeting it was in.
2. She presses Cmd+Space and types "pricing rollout" into Spotlight.
   Because Meetingly indexes meeting titles, summaries, and transcripts with Core Spotlight, the meeting "Zoom - Aug 7, 10:02" appears in the results.
3. She selects the result.
   Meetingly opens (launching if needed) directly to that meeting's detail view.
4. Alternatively, she could have opened the Meetingly library window from the menu bar and used the in-app search field, which searches titles, transcripts, notes, and summaries and supports filtering by date range and source app.
5. In the detail view, she uses in-transcript find for "pricing"; matches are highlighted and she jumps between them.
6. Because she has "Keep recordings" enabled in Settings, clicking a highlighted transcript line starts audio playback from that exact timestamp so she can hear the original phrasing, with the transcript following along in sync.
7. Satisfied, she exports the meeting as a Markdown file to attach to the project doc.
8. Later, she deletes an unrelated old meeting from the library; its audio, transcript, notes, summary, and Spotlight index entries are removed together.

## 8. Functional Requirements

Priorities use MoSCoW: Must, Should, Could.
IDs are sequential across the whole section.

### 8.1 Meeting Detection

- **FR-1 (Must)** Meetingly detects when a meeting starts in any app - Zoom, Microsoft Teams, Slack huddles, Webex, FaceTime, browser-based meetings such as Google Meet, or an unrecognized client - using local signals only: any process starting sustained microphone use signals a call, filtered against a denylist of known non-meeting mic users (mechanism in Section 10.2).
  - Joining a Zoom call triggers detection within 5 seconds of the mic activating.
  - A meeting in an unrecognized app still triggers a generic prompt ("AppName started using your microphone - record?").
  - Detection works with no network access and performs no network calls.
  - Known non-meeting mic users (dictation, Siri, Voice Memos) do not trigger a prompt; the exclusion list is user-editable (FR-5).
- **FR-2 (Must)** On detection, Meetingly posts a native notification offering to record (the record prompt), with explicit Record and Dismiss actions.
  - The notification names the detected app (e.g., "Meeting detected in Zoom").
  - Clicking Record starts capture within 2 seconds.
  - Clicking Dismiss records nothing and creates no meeting entry.
- **FR-3 (Must)** No audio is captured before the user consents.
  If the user ignores the record prompt, it times out silently.
  - With the prompt unanswered, no audio file exists on disk for that meeting.
  - The prompt auto-dismisses after 60 seconds; the menu bar item continues to offer "Record this meeting" for the remainder of the detected meeting.
  - Starting recording mid-meeting captures from that moment forward only.
- **FR-4 (Must)** The user can manually start and stop a recording from the menu bar at any time, independent of detection.
  - "Start Recording" is available in the menu bar menu even when no meeting is detected.
  - A manual recording produces a normal meeting entry with transcript and (if configured) summary.
- **FR-5 (Should)** Detection is configurable per app, plus a global on/off switch and a per-app "always ask / never ask" preference.
  - Disabling detection for Zoom suppresses all Zoom prompts; other apps still prompt.
  - With global detection off, Meetingly never observes mic-usage signals and only manual recording is possible.
- **FR-6 (Must)** Meetingly detects meeting end (meeting app releases the mic or exits) and stops the recording after a short grace period.
  - Hanging up a Zoom call stops the recording within a 30-second grace period, with a notification confirming the stop.
  - If the same app reacquires the mic within the grace period (e.g., a brief reconnect), recording continues without splitting the meeting; a different app acquiring the mic ends the current meeting immediately and triggers a new detection (FR-7).
- **FR-7 (Must)** Back-to-back meetings produce separate meeting records.
  - Ending one call and joining another - after the FR-6 grace period for the same app, or immediately for a different app - yields two distinct library entries, each with its own audio, transcript, and summary.
  - The second meeting's record prompt appears even while the first meeting's summarization is still running.
  - One recording runs at a time in v1: a meeting detected while another recording is active is surfaced via the prompt and menu bar, and starting it requires stopping the current recording; this limitation is stated in the UI.
- **FR-8 (Could)** With user opt-in, Meetingly reads the local calendar (EventKit) to title detected meetings after the matching calendar event.
  - A meeting overlapping the event "Design Review" is titled "Design Review".
  - With access granted, attendee names from the matching event are stored on the meeting, shown in the detail view, and included in the summarization prompt.
  - Calendar access is off by default and calendar data never leaves the device.

### 8.2 Recording & Capture

- **FR-9 (Must)** Meetingly captures both the user's microphone and system audio (other participants) using native macOS APIs (CoreAudio process tap plus AVAudioEngine; see Section 10.1), with no kernel extensions or virtual audio drivers.
  - Installation requires no driver, restart, or audio-device change.
  - A recorded Zoom call plays back with both the user's voice and remote participants audible.
  - Mic and system audio are captured as distinguishable channels to support "You vs Others" attribution (FR-28).
  - If the default input or output device changes mid-recording (e.g., AirPods connect), capture continues on the new device without user action; any gap is bounded (under 2 seconds) and marked on the timeline, and the detection listener follows the new default input.
- **FR-10 (Must)** If Microphone permission is denied or revoked, Meetingly degrades gracefully and guides the user to fix it (degradation details in Section 11.1).
  - Attempting to record without mic permission shows an explanation with a button that deep-links to the correct System Settings pane; the app never crashes or records silence unannounced.
  - The user may proceed with system-audio-only recording after an explicit warning that their own voice will be missing.
  - Once permission is granted in System Settings, recording works without relaunching the app.
- **FR-11 (Must)** If System Audio Recording permission is denied, Meetingly offers mic-only recording with a clear warning and a settings deep link (see Section 11.1).
  - A mic-only recording is labeled as such in the library.
- **FR-12 (Must)** Audio is written to disk in short, individually finalized chunks throughout the recording (crash-safe capture; see NFR-11).
  - Force-quitting the app mid-meeting and relaunching preserves all audio except at most the last 10 seconds.
  - Chunks are assembled into a single seamless recording for playback and transcription.
  - Before starting a recording, Meetingly checks free disk space and warns below a threshold (default 2 GB); if the disk fills mid-recording, capture stops gracefully, all finalized chunks and notes are preserved, and the user is notified.
  - Model downloads verify sufficient free space before starting (FR-24).
- **FR-13 (Must)** Recording state is always clearly visible.
  - While capturing, the menu bar icon shows an unambiguous recording indicator with elapsed time.
  - Stopping capture returns the indicator to idle within 1 second.
- **FR-14 (Must)** The user can pause and resume a recording.
  - Paused intervals capture no audio and are marked as gaps in the transcript timeline.
  - Meeting-end detection stays active while paused: if the meeting app releases the mic during a pause, the recording stops and is processed after the normal FR-6 grace period, with the paused interval marked as a gap.
- **FR-15 (Must)** If the machine sleeps mid-meeting, no captured audio is lost and the user can continue cleanly.
  - On sleep, the current chunk is finalized; on wake, if the meeting is still active, Meetingly prompts to resume recording into the same meeting.
  - The gap is marked in the transcript timeline; audio recorded before sleep transcribes normally.
  - If the meeting ended during sleep, the recording is closed and processed as a completed meeting.
- **FR-16 (Must)** The user can discard a recording, immediately and permanently.
  - "Discard" during or right after a meeting deletes all audio chunks, partial transcripts, and notes for that meeting and creates no library entry.
- **FR-17 (Must)** Audio is stored compressed (stereo Opus; encoding and footprint in Section 10.5) and is deleted after successful transcription by default; a "Keep recordings" setting (global, with per-meeting override) retains it.
  - With default settings, the Opus file is deleted once the final transcript is committed, while transcript, notes, and summary are retained.
  - With Keep recordings enabled, audio is retained for playback (FR-40) and re-transcription (FR-29).
  - Audio is never deleted before its transcription completes successfully; pending or failed transcriptions always preserve audio (FR-25, NFR-13).

### 8.3 Notes Panel

- **FR-18 (Must)** During recording, a floating, always-on-top notes panel shows the live transcript as it is produced.
  - New utterances appear in the panel within 5 seconds of being spoken (see NFR-6).
  - The panel floats above full-screen meeting apps where macOS allows, is movable and resizable, and remembers its position.
- **FR-19 (Must)** The panel includes a free-form notes field; typed notes are timestamped against the meeting timeline.
  - A note typed at minute 12 is anchored at 12:00 in the saved meeting and shown alongside the transcript.
  - Notes autosave continuously; a crash loses at most the sentence being typed.
- **FR-20 (Must)** A one-click Highlight action flags the current moment.
  - Each highlight stores a timestamp, appears in the meeting detail view, and is passed to summarization as a point of emphasis.
- **FR-21 (Should)** The panel can collapse to a compact pill or be hidden entirely, and reopened from the menu bar; hiding it never stops the recording.
  - With the panel hidden, the menu bar indicator still shows recording state.
- **FR-22 (Must)** The panel functions in notes-only mode when live transcription is unavailable (e.g., model not yet downloaded).
  - Without a model, the transcript region shows a clear status ("Transcription will run after the model finishes downloading") while notes and highlights work normally.

### 8.4 Transcription & Model Management

- **FR-23 (Must)** Transcription runs fully on-device using a locally stored speech-to-text engine and model; audio is never sent to any cloud STT service.
  - Transcription completes with networking disabled at the OS level.
  - Live (streaming) transcription runs during the meeting; any backlog is finished shortly after the meeting ends.
- **FR-24 (Must)** A model manager lets the user download, switch, and delete transcription models (see Section 10.3).
  - Each model lists download size, disk footprint, peak RAM requirement, and an accuracy/speed indication; a recommended default is preselected during onboarding.
  - Downloads show progress, survive app restart (resumable), and are checksum-verified before activation; a failed verification discards the file and offers retry.
  - Deleting an unused model frees its disk space immediately.
- **FR-25 (Must)** If a meeting starts before any model is downloaded, recording still works and transcription happens later.
  - The record prompt appears and audio is captured normally with no model present.
  - When the model finishes downloading, queued meetings transcribe automatically and the user is notified on completion.
  - The library entry shows "Transcription pending" status in the interim.
- **FR-26 (Should)** Language is auto-detected per meeting, with a manual override in Settings and per-meeting (requires a multilingual engine; see Section 10.3).
  - A meeting held in Spanish produces a Spanish transcript without configuration.
- **FR-27 (Should)** Transcripts are editable in the detail view.
  - Corrections persist, are reflected in search and Spotlight after reindexing, and do not alter the audio.
- **FR-28 (Should)** Transcript lines are attributed as "You" or "Others" based on the mic/system-audio channel split.
  - In a two-party call, the user's own utterances are labeled "You" with at least 95 percent accuracy under normal echo-cancelled conditions.
- **FR-29 (Could)** A past meeting can be re-transcribed with a different (e.g., larger) model, provided its audio was kept.
  - Re-transcription replaces the transcript after confirmation; preserving user edit history is not required, and a warning states edits will be lost.

### 8.5 Summarization

- **FR-30 (Must)** Summarization runs only against a user-configured LLM provider; when none is configured, the feature is disabled and no summarization network traffic occurs.
  - With no provider configured, meeting detail views show a "Set up summarization" call to action instead of a summary, and a network audit shows zero LLM traffic.
- **FR-31 (Must)** Supported providers: local OpenAI-compatible servers (Ollama, LM Studio, etc.) and remote OpenAI-compatible providers reached via a user-supplied endpoint with optional API key.
  - Onboarding and Settings auto-detect a local Ollama instance and offer one-click setup; when no model is installed, the setup recommends the default local model class defined in Section 10.4.
  - API keys are stored in the macOS Keychain, never in plain-text config files.
  - A "Test connection" button verifies the endpoint and reports actionable errors.
- **FR-32 (Must)** Before the first send to a remote (non-localhost) provider, Meetingly obtains explicit consent describing exactly what will be transmitted.
  - The consent sheet states that the transcript, notes, and highlights of the meeting will be sent to the named host; declining aborts the send and leaves the meeting unsummarized.
  - Consent is remembered per provider and re-requested if the provider's host changes.
- **FR-33 (Must)** When a provider is configured, a summary is generated automatically after each meeting ends.
  - The summary contains overview, key points, decisions, action items, and open questions sections.
  - The user's typed notes and highlights are included in the prompt and reflected in the output (a flagged moment appears in the summary).
  - A notification announces summary completion and deep-links to the meeting.
- **FR-34 (Must)** If the provider is unreachable or errors, the meeting is fully preserved and summarization is retried.
  - Transcript, notes, and audio are saved regardless of summarization outcome.
  - Meetingly retries with backoff for a bounded period, then marks the meeting "Summary pending" with a one-click Retry.
  - Queued summaries run automatically the next time the provider is reachable.
- **FR-35 (Must)** All summaries are produced via the chunked map-reduce pipeline by default, regardless of transcript length or provider context size (see Section 10.4); the pipeline never branches on provider capability.
  - Stress case: a 3-hour meeting summarized against a 4K-context local model completes successfully with all five summary sections populated and no silent truncation.
  - Chunking is invisible to the user beyond a progress indication.
- **FR-36 (Should)** Summaries are editable, and the user can regenerate a summary on demand.
  - Manual edits persist; Regenerate warns before overwriting edited content.
- **FR-37 (Could)** The summarization prompt template is user-customizable, with a one-click reset to default.
  - A modified template changes subsequent summaries; reset restores stock behavior exactly.

### 8.6 Meeting Library & Search

- **FR-38 (Must)** A library window lists all meetings with title, date and time, duration, source app, and a summary snippet, newest first.
  - A just-completed meeting appears at the top of the list within 2 seconds of processing.
- **FR-39 (Should)** Meetings are auto-titled sensibly (calendar event name when FR-8 is enabled, otherwise app plus date), and titles are editable.
  - Renaming a meeting updates the library, search, and Spotlight index.
- **FR-40 (Must)** The meeting detail view shows summary, notes, highlights, and the full timestamped transcript, with audio playback synced to the transcript.
  - Clicking a transcript line starts playback at that timestamp; during playback the current line is visibly tracked.
  - If audio was deleted (transcript-only policy), the view functions without playback controls.
- **FR-41 (Must)** In-app full-text search covers titles, transcripts, notes, and summaries, with date-range and source-app filters.
  - Searching a phrase spoken in one meeting returns that meeting with a matching-context snippet.
  - In-transcript find highlights all matches and supports next/previous navigation.
- **FR-42 (Must)** Meetings are indexed with Core Spotlight; results deep-link into the app.
  - A phrase from a meeting summary typed into Spotlight surfaces the meeting; selecting it opens Meetingly directly to that meeting's detail view.
  - Deleting a meeting removes its Spotlight entries; disabling a "Spotlight indexing" setting removes all entries.
- **FR-43 (Should)** Meetings export as Markdown (summary, notes, transcript) via file export and Copy as Markdown; audio exports as a standard file.
  - The exported Markdown reimports cleanly into common tools (plain CommonMark, no proprietary syntax).
- **FR-44 (Must)** Deleting a meeting permanently removes its audio, transcript, notes, summary, and search/Spotlight index entries after confirmation.
  - After deletion, no file for that meeting remains in the app's storage directory and no search surface returns it.

### 8.7 Settings

- **FR-45 (Must)** A native macOS Settings window organizes preferences into General, Detection, Models, Summarization, and Storage & Privacy.
  - Every user-configurable behavior in this PRD is reachable from Settings; changes apply without app restart.
- **FR-46 (Should)** Storage & Privacy shows total disk usage, per-meeting sizes, and a retention policy that can auto-delete kept audio (keeping transcripts) after a configurable age.
  - Setting "delete audio after 30 days" removes only audio older than 30 days on the next daily maintenance pass, preserving transcripts, notes, and summaries.
- **FR-47 (Should)** Launch at login is a single toggle using the native login-items API.
  - The toggle state stays in sync with System Settings > Login Items.
- **FR-48 (Should)** A global keyboard shortcut starts/stops recording.
  - The shortcut is user-assignable and works while any app is frontmost.
- **FR-49 (Must)** Meetingly contains no telemetry, analytics, or crash reporting by default; any diagnostics channel is strictly opt-in, content-free, and inspectable before opt-in.
  - With diagnostics off (default), a full network capture shows zero analytics traffic; local diagnostic logs contain no meeting content and are user-viewable and deletable.
  - If the opt-in channel ships (Open Question 6), it transmits only event names, coarse buckets, hardware class, and app version - never audio, transcripts, notes, meeting titles, or persistent user identifiers.

### 8.8 App Shell & Distribution

- **FR-50 (Must)** Meetingly runs as a menu bar app with a separate library window, following native macOS design conventions.
  - The app supports light and dark appearance, standard keyboard shortcuts, and native controls throughout; it does not appear in the Dock unless the library window is open.
- **FR-51 (Must)** A first-run onboarding flow covers the privacy statement, the three permissions (with plain-language rationale before each system prompt), model download, and optional summarization setup.
  - Each permission and the summarization step can be skipped; skipped items surface later as actionable in-app prompts, and the app remains stable with any subset granted.
- **FR-52 (Must)** System requirements: macOS 14.4 (Sonoma) or later on Apple Silicon - the floor set by the CoreAudio process-tap APIs and their consent flow (Section 10.1).
  - Launching on an unsupported configuration shows a clear requirements message rather than failing obscurely.
- **FR-53 (Must)** Distribution is a Developer ID-signed, notarized direct-download DMG.
  - Gatekeeper opens the app on a clean machine with no security warnings beyond the standard first-open confirmation.
- **FR-54 (Must)** In-app updates check a signed feed, install only with user consent, and can be disabled.
  - With update checks disabled, the app performs no update-related network requests.
- **FR-55 (Must)** All user data lives in the app's local data directory in documented, open formats (SQLite metadata plus standard audio and text files), requiring no account of any kind.
  - The app is fully functional without ever presenting a login, and a user can locate and copy their raw meeting files from disk.

## 9. Non-Functional Requirements

### 9.1 Privacy & Security

- **NFR-1 (Must)** Audio, transcripts, notes, highlights, and summaries never leave the device, with exactly one exception: the transcript, user notes, and highlights sent to the user-configured LLM provider, and only after configuration (FR-30) and, for remote hosts, explicit consent (FR-32).
  - Verified by a full network capture across install, onboarding, recording, transcription, and library use with no provider configured: zero outbound traffic containing meeting content.
- **NFR-2 (Must)** The app's complete network surface is enumerable and minimal: model downloads from the hosts listed in the signed model manifest (currently HuggingFace) over TLS (user-initiated), the optional signed update feed (disableable), the user-configured provider endpoint, and - only when the user enables it - the strictly opt-in diagnostics channel of FR-49.
  Nothing else, ever.
- **NFR-3 (Must)** No accounts, and no telemetry, analytics, or remote crash reporting by default; the only permitted remote diagnostics channel is the strictly opt-in, content-free one specified in FR-49.
- **NFR-4 (Must)** Secrets (LLM API keys) are stored in the macOS Keychain; all meeting data resides in the app's dedicated data directory (Section 10.5) with default file protections, and the app never syncs data to any cloud service on its own.
  App Sandbox adoption is constrained by process-tap compatibility and is decided alongside the distribution channel (Open Question 2).

### 9.2 Performance

- **NFR-5 (Must)** With the default model, live transcription sustains RTF <= 1.0 (processing time divided by audio duration; lower is better - see Glossary), keeping up with live speech on the performance floor machine: Apple Silicon M1, 8 GB RAM.
  Machines below this floor are unsupported for live transcription; recording still works and transcription may lag.
- **NFR-6 (Must)** Live transcript latency: an utterance appears in the notes panel within 5 seconds of being spoken (p95) on the floor machine.
- **NFR-7 (Must)** Summarization latency: the summary request is dispatched within 5 seconds of meeting end.
  Target end-to-end summary time for a 60-minute meeting is 60 seconds or less against the recommended local model class (Section 10.4) on the floor machine.
  For remote providers, the provider's latency governs, and any wait over 10 seconds shows progress in the UI.
- **NFR-8 (Must)** Resource ceilings while simultaneously recording and live-transcribing on the floor machine: sustained average CPU at or below 30 percent of total system capacity (p95 over any 5-minute window), and the UI remains responsive (no main-thread stall over 100 ms).
- **NFR-9 (Must)** Memory: at or below 2.0 GB resident including the loaded default model while recording and transcribing; at or below 150 MB when idle in the menu bar with no model loaded.
- **NFR-10 (Should)** Library search returns results within 500 ms for a corpus of 1,000 meetings (roughly 750 hours of transcript) on the floor machine; the library window opens within 2 seconds.

### 9.3 Reliability

- **NFR-11 (Must)** Crash-safe recording: audio is flushed to disk in finalized chunks at least every 10 seconds, so an app crash, force-quit, or power loss loses no more than 10 seconds of audio.
- **NFR-12 (Must)** Recovery on relaunch: after an unclean exit, Meetingly detects the interrupted recording, reassembles all finalized chunks into a valid meeting, queues transcription for the recovered audio, and offers to resume recording if the meeting is still in progress.
- **NFR-13 (Must)** Pipeline isolation: a transcription failure never loses or corrupts audio, and a summarization failure never loses or corrupts the transcript or notes; each stage is independently retryable.
- **NFR-14 (Should)** Endurance: a continuous 4-hour meeting records, transcribes, and summarizes successfully within the resource ceilings of NFR-8 and NFR-9, with no degradation in transcript latency over the session.

### 9.4 Storage Footprint

- **NFR-15 (Must)** Recorded audio consumes no more than 30 MB per meeting-hour compressed, and transcript, notes, and index data no more than 1 MB per meeting-hour; the stereo Opus encoding specified in Section 10.5 targets roughly 7 MB per meeting-hour, well inside this ceiling.
  100 hours of kept meetings therefore fits in roughly 3 GB even at the ceiling, and Settings shows actual usage (FR-46).
- **NFR-16 (Should)** The application plus the default transcription model occupies no more than 2 GB on disk; optional larger models state their size before download, and the retention policy (FR-46) provides a bounded steady-state footprint.

### 9.5 Battery & Energy

- **NFR-17 (Must)** During a meeting on battery, Meetingly's added drain (recording plus live transcription) is at most 10 percentage points of battery per hour beyond the meeting app alone on an M1 MacBook Air; background work runs at utility/background QoS so meeting apps keep priority.
- **NFR-18 (Should)** Meetingly never prevents system sleep except while actively recording, avoids sustained peak loads that trigger thermal throttling on fanless machines, and defers non-urgent work (e.g., re-transcription, index maintenance) while on battery.

## 10. Technical Architecture

Meetingly is a single native macOS application with a strictly local pipeline.
Every stage below runs on-device; the only component that can touch the network is the summarization adapter, and only when the user points it at a non-local provider.

```mermaid
flowchart LR
    DET["Meeting Detection<br/>mic-in-use listener"] --> CAP
    subgraph CAP["Audio Capture"]
        MIC["AVAudioEngine<br/>microphone"] --> MIX["Stereo interleave<br/>mic = L / tap = R"]
        TAP["CoreAudio process tap<br/>(meeting app output)"] --> MIX
    end
    MIX --> TR["Rolling transcription<br/>20-30 s windows, per channel"]
    TR --> ST[("Storage<br/>SQLite via GRDB + Opus audio")]
    ST --> SUM["Summarization<br/>user-configured provider"]
    SUM --> ST
    ST --> LIB["Library UI +<br/>Core Spotlight index"]
```

### 10.1 Audio Capture Layer

**System audio via CoreAudio process taps.**
The other participants' audio is captured with a CoreAudio process tap: a `CATapDescription` scoped to the audio process object of the meeting application (Zoom, Teams, or the browser hosting Meet), created with `AudioHardwareCreateProcessTap`, attached to a private aggregate device, and read from an IOProc.
This taps only the audio that one process is playing, not the whole system mix, so music or notification sounds from other apps never enter the recording.

**Microphone via AVAudioEngine.**
The user's own voice is captured with `AVAudioEngine` on the default input device, with voice processing enabled so echo cancellation removes speaker bleed when the user is not wearing headphones.

**Stereo channel scheme: mic = Left, tap = Right.**
The two sources are resampled to a common rate and interleaved into a single stereo stream: microphone on the left channel, process tap on the right.
This gives speaker attribution for free: everything on L is "You" and everything on R is "Others" by construction (FR-28).
Attribution becomes a channel lookup instead of a probabilistic diarization model, which means zero extra compute, deterministic results, and no attribution errors between the user and remote participants.
The `me`/`them` channel identifiers in code correspond to the "You"/"Others" labels shown in the UI.
(Distinguishing individual remote speakers from each other is out of scope for v1; the tap channel is labeled "Others" collectively.)

**Why not ScreenCaptureKit.**
ScreenCaptureKit can capture system audio, but it requires the Screen Recording TCC permission.
Asking a privacy-first notes app for screen-recording rights is disproportionate, alarming to users, and grants far more capability than we need.
The process-tap route requires only an audio-capture consent, which matches what the app actually does.

**Why not a virtual audio driver.**
Loopback-style virtual devices (BlackHole and similar) require installing a driver or system extension, silently rewire the user's audio routing, commonly break device switching and sample-rate handling, and need their own install/uninstall lifecycle.
That is fragile, invasive, and not a native macOS experience.
Process taps are a first-party API that needs no installation beyond the app itself.

### 10.2 Meeting Detection

**Mic-in-use as the primary signal.**
Meetingly installs a CoreAudio property listener for `kAudioDevicePropertyDeviceIsRunningSomewhere` on the default input device.
The listener fires whenever any process opens the microphone and observes only device state, never audio, so it needs no permission and consumes effectively zero power while idle.

**Identifying the calling process.**
When the property flips to running, Meetingly enumerates the system's audio process objects (`kAudioHardwarePropertyProcessObjectList`), finds the process whose input is active (`kAudioProcessPropertyIsRunningInput`), and reads its bundle identifier.
That process object is exactly what the `CATapDescription` in 10.1 needs, so detection directly names the tap target.
The bundle identifier also drives the record prompt ("Zoom just started using the microphone - record?") and the default meeting title.

**EventKit is metadata only, and fully optional.**
If the user grants calendar access, Meetingly matches the detection timestamp against the current calendar event to prefill the meeting title and attendee list (FR-8).
Calendar data is never used to trigger or gate recording; detection works identically with calendar access denied or never requested.

### 10.3 Transcription Layer

**Engine abstraction.**
All speech-to-text runs behind a single protocol so engines are interchangeable and new ones can ship without touching the pipeline:

```swift
protocol TranscriptionEngine {
    var id: String { get }
    var displayName: String { get }
    var isAvailable: Bool { get }              // model downloaded / OS supported
    var supportedLanguages: [Locale.Language] { get }
    var peakMemoryEstimate: UInt64 { get }     // bytes, shown in model picker

    func prepare() async throws                // load weights into memory
    func transcribe(_ window: AudioWindow) async throws -> [TranscriptSegment]
    func unload()                              // release RAM between meetings
}

struct TranscriptSegment {
    let startMS: Int
    let endMS: Int
    let channel: Channel                       // .me (L) or .them (R)
    let text: String
    let isFinal: Bool                          // false while still in the rolling tail
}
```

**Engines.**

| Engine | Backing | Download | Languages | Selection |
| --- | --- | --- | --- | --- |
| Parakeet TDT 0.6B | parakeet-mlx (Apple Silicon MLX) | ~600 MB | English | Default |
| WhisperKit large-v3-turbo | WhisperKit (Core ML) | ~1.5 GB | Multilingual | User opt-in for non-English meetings |
| Apple SpeechAnalyzer | System framework, macOS 26+ | No app-managed download (OS fetches assets on first use) | System-provided set | Auto-selected when the OS provides it |

On macOS 26 and later, SpeechAnalyzer is preferred out of the box because it requires no app-managed download and no model management; the OS fetches its speech assets on first use, which may require a network connection once.
Users can still switch engines in Settings.

**Rolling window transcription.**
Audio is kept in a ring buffer, and every few seconds the engine transcribes the trailing 20-30 second window of each channel independently.
Overlapping outputs are stabilized by agreement between successive passes: text that repeats across passes is committed as final and written to storage, while the tail remains provisional and renders in a lighter style in the live view.
This yields live-feeling transcription with the accuracy of full-window context, without ever re-processing the entire meeting.

**Model manifest and downloads.**
Models are described by a signed manifest bundled with the app (and refreshed only via app updates, not background fetches).
Each entry carries: model id, engine, display name, languages, download size, peak RAM requirement, HuggingFace download URL(s), SHA-256 checksum, and license.
Downloads use a background `URLSession` configuration so they survive app relaunches, are resumable, and are verified against the manifest checksum before activation (FR-24).
Verified models are moved atomically into `~/Library/Application Support/Meetingly/Models/`.
The model picker always shows download size and RAM requirement before the user commits to a download, and models can be deleted from Settings to reclaim disk.

### 10.4 Summarization Layer

**One adapter, every provider.**
Summarization goes through a single OpenAI-compatible chat-completions client configured by exactly three fields: base URL, API key (optional, stored in the Keychain), and model name.
This one adapter covers Ollama, LM Studio, llama.cpp server, and vLLM locally, and OpenRouter, Groq, and OpenAI in the cloud, with presets for the common local base URLs (for example `http://localhost:11434/v1` for Ollama).
No provider-specific SDKs, no per-provider code paths.

**Recommended local model.**
The recommended local summarization model is an 8B-class instruct model at Q4 quantization, which handles meeting summarization well and fits a 16 GB Mac alongside the meeting app.
The one-click Ollama setup suggests this model class when none is installed, and the performance targets in NFR-7 and M3 are measured against it.
On 8 GB machines a smaller quantized model is required at reduced summary quality; the officially supported floor is Open Question 4.

**Map-reduce by default.**
The transcript is sliced into 10-minute windows; each window is summarized independently (map), and the window summaries plus the user's notes are merged in a final pass (reduce).
A 10-minute window of conversation is roughly 2,000-2,700 tokens, so every map call fits comfortably inside a 4K context with the prompt.
Because map-reduce is the default for everyone, a 4K-context model on Ollama and a 200K-context cloud model produce structurally identical behavior: same windows, same prompts, same output schema.

**Token counting and context warnings.**
Each provider profile has a configurable context length (default 4,096).
A conservative token estimator checks every request before it is sent; if a request would exceed the configured context, Meetingly warns the user and automatically shrinks the window rather than silently truncating.

**Structured output.**
Every summarization call requests strict JSON (via `response_format` where the server supports it, prompt-enforced with a parse-and-retry fallback otherwise):

```json
{
  "overview": "string",
  "key_points": ["string"],
  "decisions": ["string"],
  "action_items": [{ "owner": "string", "task": "string" }],
  "open_questions": ["string"]
}
```

The overview, key points, decisions, action items, and open questions fields back the five summary sections required by FR-33.

**Notes-aware prompting.**
Anything the user typed into the notes panel during the meeting, plus any highlights (FR-20), is injected into the summarization prompt as high-priority context, so the user's own emphasis shapes the summary, decisions, and action items.

### 10.5 Storage

**SQLite via GRDB.**
All structured data lives in a single SQLite database managed with GRDB, in `~/Library/Application Support/Meetingly/`.
An FTS5 virtual table over segments, notes, and summaries powers instant library search.

```sql
CREATE TABLE meetings (
  id TEXT PRIMARY KEY,                 -- UUID
  started_at DATETIME NOT NULL,
  ended_at DATETIME,
  title TEXT NOT NULL,                 -- calendar title or "Zoom - Aug 7, 10:02"
  source_app TEXT,                     -- bundle id of the tapped process
  calendar_event_id TEXT,              -- optional EventKit identifier
  attendees TEXT,                      -- JSON array of names from EventKit; NULL without calendar access
  audio_path TEXT,                     -- NULL once audio is deleted
  keep_audio INTEGER                   -- NULL = follow global setting; 1/0 = per-meeting override
);

CREATE TABLE segments (
  id INTEGER PRIMARY KEY,
  meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
  start_ms INTEGER NOT NULL,
  end_ms INTEGER NOT NULL,
  channel TEXT NOT NULL CHECK (channel IN ('me', 'them')),
  text TEXT NOT NULL,
  engine TEXT NOT NULL
);

CREATE TABLE summaries (
  id INTEGER PRIMARY KEY,
  meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
  created_at DATETIME NOT NULL,
  model TEXT NOT NULL,
  json TEXT NOT NULL                   -- schema from 10.4
);

CREATE TABLE notes (
  id INTEGER PRIMARY KEY,
  meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
  created_at DATETIME NOT NULL,
  offset_ms INTEGER NOT NULL,          -- position on the meeting timeline (elapsed recorded, non-paused time)
  text TEXT NOT NULL
);

CREATE TABLE highlights (
  id INTEGER PRIMARY KEY,
  meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
  offset_ms INTEGER NOT NULL,          -- flagged moment on the meeting timeline
  created_at DATETIME NOT NULL
);

CREATE TABLE models (
  id TEXT PRIMARY KEY,                 -- e.g. "parakeet-tdt-0.6b"
  engine TEXT NOT NULL,
  version TEXT NOT NULL,
  size_bytes INTEGER NOT NULL,
  sha256 TEXT NOT NULL,
  installed_at DATETIME,
  path TEXT
);
```

**Audio.**
Meeting audio is encoded to stereo Opus at roughly 7 MB per hour.
The default policy is transcript-only: the Opus file is deleted once the final transcript is committed, retaining transcript, notes, and summary (FR-17) - privacy-first users expect it, and it keeps the library from growing multi-GB.
Enabling "Keep recordings" retains audio for playback (FR-40) and re-transcription (FR-29), and the retention policy (FR-46) can age kept audio out after a configurable time.
A per-meeting "keep audio" toggle overrides the global setting.
Audio whose transcription is pending or failed is always preserved regardless of policy (FR-25, NFR-13).

### 10.6 App Shell

- **Menu bar app.**
  Meetingly lives in an `NSStatusItem`; the status icon reflects state (idle, meeting detected, recording, summarizing) and the menu is the primary control surface.
  There is no Dock icon by default (FR-50).
- **SwiftUI throughout.**
  The notes panel, library window, and settings are SwiftUI, following native macOS conventions for typography, spacing, and light/dark appearance.
- **Launch at login.**
  Registered via `SMAppService.mainApp`, toggleable in Settings (FR-47), using the system-standard consent UI.
- **Updates.**
  Sparkle 2 with an EdDSA-signed appcast, distributed outside the Mac App Store under Developer ID with notarization and the hardened runtime (FR-53, FR-54).
  Update checks are the only background network call in the default configuration (see FR-49 for the opt-in diagnostics channel) and can be disabled in Settings.
- **Global hotkey.**
  A user-configurable hotkey (default toggles recording / opens the notes panel) registered with `RegisterEventHotKey`, which requires no Accessibility or Input Monitoring permission (FR-48).
- **Core Spotlight.**
  Meeting titles, summaries, and transcript excerpts are indexed as `CSSearchableItem`s so meetings surface in system-wide Spotlight search (FR-42).
  The index is on-device only and entries are removed immediately when a meeting is deleted.

## 11. Permissions & Privacy Model

Meetingly's permission posture is minimal by design: two permissions for the core job, two optional ones for convenience, and nothing else, ever.
The app never requests Screen Recording, Accessibility, Input Monitoring, Contacts, Location, or Full Disk Access.

### 11.1 Permission Inventory and Degradation on Denial

| Permission | Mechanism | Required? | Purpose |
| --- | --- | --- | --- |
| Microphone | `NSMicrophoneUsageDescription` (TCC: Microphone) | Core | Capture the user's side of the conversation (L channel) |
| System Audio Recording | `NSAudioCaptureUsageDescription` (TCC audio-capture consent for process taps) | Core | Capture other participants via the process tap (R channel) |
| Calendars | EventKit, `NSCalendarsFullAccessUsageDescription` | Optional | Prefill meeting titles and attendee metadata |
| Notifications | `UNUserNotificationCenter` authorization | Optional | "Meeting detected" nudge and "summary ready" alerts |

Core permissions (Microphone, System Audio Recording) and Notifications are requested during onboarding, each with a plain-language rationale screen immediately before the system prompt (FR-51); Calendars is requested in context, when the user first enables calendar titling in Settings.
The app must degrade gracefully on every denial; the exact degraded behavior is a product requirement (FR-10, FR-11), not an error state:

- **Microphone denied.**
  Recording still works in tap-only mode: remote participants are captured and transcribed on the "Others" channel, but the user's own voice is absent from transcript and audio.
  The meeting view shows a persistent, non-blocking banner explaining that "your side isn't being recorded" with a one-click deep link to System Settings > Privacy & Security > Microphone.
  Nothing crashes, and no repeated permission prompts are shown.
- **System Audio Recording denied.**
  Recording still works in mic-only mode: the user's voice is captured and transcribed, remote participants are not.
  You/Others attribution is unavailable and the transcript is labeled accordingly.
  The same style of banner explains what is missing and links to the relevant System Settings pane.
  Meeting detection (Section 10.2) continues to work, since the mic-in-use listener observes device state and needs no permission.
- **Calendar denied (or never requested).**
  Zero functional loss to capture, transcription, or summarization.
  Meetings are titled from the detected app and timestamp ("Zoom - Aug 7, 10:02") instead of the calendar event name, and no attendee metadata is attached.
  Meetingly never re-prompts; the feature can be enabled later from Settings.
- **Notifications denied.**
  The "meeting detected - start recording?" nudge and "summary ready" alerts are not shown.
  The same states are still communicated through the menu bar icon, and the user can always start or stop recording manually from the menu or global hotkey.

If both core permissions are denied, Meetingly cannot record; it remains a functional viewer for the existing library and shows a single clear setup screen explaining which permissions the core feature needs.

### 11.2 Data-Flow Statement

**What data exists.**
Meeting audio (stereo Opus; deleted after successful transcription by default, retained under the Keep recordings setting or per-meeting override, see FR-17 and FR-46), transcripts, summaries, user notes, meeting metadata (title, timestamps, source app, optional calendar event id and attendees), downloaded model weights, app settings, and any summarization API key.

**Where it lives.**
Everything lives on the user's Mac: the SQLite database and Opus files in `~/Library/Application Support/Meetingly/`, model weights in `~/Library/Application Support/Meetingly/Models/`, API keys in the macOS Keychain, and Spotlight entries in the on-device Core Spotlight index.
There is no Meetingly cloud, no account, no sync service, and no analytics or telemetry by default; the only permitted exception is the strictly opt-in, content-free diagnostics channel of FR-49.

**What ever leaves the machine, and under whose control.**
Exactly four network flows can exist, each user-controlled:

1. **Model downloads (inbound only).**
   Fetching a transcription model from HuggingFace happens only when the user explicitly chooses a model.
   Content is downloaded; no user data is uploaded.
2. **Update checks.**
   Sparkle contacts the Meetingly appcast to check for new versions.
   This can be disabled in Settings, and no meeting data, identifiers, or system profile is transmitted.
3. **Summarization requests.**
   Transcript text, the user's notes, and highlights are sent to the provider the user configured, and nowhere else.
   With a local provider (Ollama, LM Studio, llama.cpp, vLLM), nothing leaves the machine at all.
   With a cloud provider (OpenAI, OpenRouter, Groq), the transcript and notes go to that provider under the user's own API key and that provider's data terms; Meetingly never proxies, stores, or observes this traffic on any server of its own.
4. **Opt-in diagnostics (off by default).**
   If the user enables the FR-49 channel, event names, coarse buckets, hardware class, and app version are transmitted - never audio, transcripts, notes, titles, or persistent identifiers.

Audio never leaves the machine under any configuration.
Deleting a meeting deletes its rows, its audio file if kept, and its Spotlight entries in one action.

## 12. Consent & Legal Considerations

Recording laws differ by jurisdiction.
Some regions require only one party's consent to record a conversation (which the user provides by starting the recording), while others require the consent of all participants.
Because Meetingly captures audio at the system level via a CoreAudio process tap, the meeting platform (Zoom, Google Meet, Teams, etc.) does not display its native "this call is being recorded" indicator to other participants.
This is a deliberate consequence of the local-first architecture, and it places the responsibility for consent squarely on the user.

Meetingly's position is practical: it is a personal note-taking tool, and the user - not the app - is responsible for complying with the recording and consent laws that apply to them.
The product mitigates the risk of accidental or uninformed non-consensual recording through the following measures:

- **Explicit per-meeting opt-in.**
  Recording never starts silently.
  Every session begins with the user affirmatively clicking Record in the record prompt (or starting manually).
  There is no "always auto-record" mode in v1.
- **Always-visible recording indicator.**
  While recording, the menu bar icon changes to an unmistakable active-recording state and remains visible for the entire session (FR-13).
  The user can never be recording without a persistent on-screen signal.
- **First-run disclosure.**
  During onboarding, before the first recording is possible, the app presents a plain-language disclosure: recording consent requirements vary by location, other participants will not see a platform-level recording notice, and obtaining any required consent is the user's responsibility.
  The user must acknowledge this once before the Record action is enabled.
- **Optional courtesy notice.**
  A setting (off by default) prepares a short, editable notice such as "Heads up - I'm using a local note-taking tool to record and transcribe this call."
  When enabled, starting a recording copies the notice to the clipboard and prompts the user to paste it into the meeting chat, so announcing the recording takes one keystroke.

The in-app language stays practical and avoids giving legal advice.
Where the app references consent, it links to the disclosure text rather than attempting to summarize any specific jurisdiction's law.

## 13. Milestones & Phasing

The build is phased to retire the largest unknowns first.
Audio capture is the highest-risk, least-documented piece, so it is proven before any product code is written on top of it.
No calendar-time estimates are attached; each phase is defined by scope and an exit criterion.

### Phase 0 - Audio Capture Spike

Prove the core capture mechanism in a throwaway harness: a CoreAudio process tap capturing system audio from the meeting app, plus microphone input, mixed to a stereo file (system audio on one channel, mic on the other).
Exercise the hard cases: headphones vs. speakers, mid-call output-device switching, multiple simultaneous audio apps, and TCC permission flows on each supported macOS version.

**Exit criterion:** a stereo recording of a real Zoom/Meet/Teams call, with clean channel separation and no dropouts, reproducible across the supported macOS versions, with permission prompts understood and documented.

### Phase 1 - Record + Transcribe End-to-End

Wrap the spike in a minimal app: manual start/stop recording, persist the audio file locally, and run Parakeet transcription to produce a stored transcript.
No detection, no polish - the goal is a working spine from audio in to transcript out, including the model-download flow.

**Exit criterion:** a user can manually start a recording, stop it, and read the stored transcript entirely offline, with WER at or below 15 percent on the internal English test-recording set using the default model, including the model-download flow.

### Phase 2 - Detection, Notification, Menu Bar UX, Notes Panel

Add meeting detection and the surrounding experience: the record prompt notification when a meeting starts, the menu bar item with its recording indicator and controls, the notes panel for typing notes alongside a live meeting, and recording robustness (pause, discard, and sleep/wake recovery per FR-14, FR-15, and FR-16).

**Exit criterion:** with the app running in the background, joining a real meeting produces the record prompt; accepting it records, transcribes, and captures typed notes - all without opening anything but the menu bar - and pausing, discarding, and sleeping mid-meeting behave per FR-14 through FR-16.

### Phase 3 - Summarization Layer + Settings

Add the summarization pipeline on top of finished transcripts, including chunked map-reduce handling for long meetings, plus the settings surface (model management, summarization provider selection including any OpenAI-compatible endpoint, and the consent-notice setting).

**Exit criterion:** a completed meeting yields a summary with all five FR-33 sections populated and at least one typed note and one highlight reflected in the output, verified on five test meetings including one over two hours summarized against a 4K-context local model with no silent truncation; all shipped settings function.

### Phase 4 - Library, Spotlight, Polish, Sparkle, Onboarding

Build the meeting library (browse, search, export past meetings), Spotlight indexing, first-run onboarding including the consent disclosure, Sparkle-based updates, and the visual and stability polish pass for a notarized release build.

**Exit criterion:** a release-candidate build: notarized, self-updating via Sparkle, onboarding complete, library and Spotlight search working, and no known P0/P1 defects.

## 14. Risks & Mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| CoreAudio process-tap API instability, entitlement requirements, or TCC permission surprises across macOS versions | Medium-High | High | Phase 0 spike dedicated to this before any product investment; maintain a test matrix across all supported macOS versions; document exact permission flows; degrade gracefully to mic-only recording with a clear user-facing explanation if the tap fails. |
| parakeet-mlx lives in the Python/MLX ecosystem; bridging it into a native Swift app carries integration and packaging cost | Medium | High | Hide transcription behind an engine-agnostic Swift protocol from day one; evaluate WhisperKit as a native fallback and assess an MLX Swift port of Parakeet; decide by end of Phase 1 based on measured accuracy, speed, and packaging complexity. |
| Local LLMs silently truncate context on long transcripts, producing confident but incomplete summaries | High | Medium | Count tokens explicitly before every summarization call; chunk long transcripts through a map-reduce pipeline instead of single-shot prompting; surface a visible notice if any content could not be processed. |
| Meeting-detection false positives (voice memos, dictation, media apps using the mic) and false negatives (unrecognized meeting clients) | Medium | Medium | Trigger on any sustained mic use, filtered against a denylist of known non-meeting processes (dictation, Siri, Voice Memos, media apps) plus mic-activity heuristics - never an allowlist that misses unrecognized meeting clients; make the record prompt trivially dismissible and non-nagging; always offer manual start so a missed detection never blocks recording; allow users to add or exclude apps (FR-5). |
| Process-tap usage may be unacceptable to App Store review, forcing a distribution decision | Medium | Medium | Plan v1 for notarized direct distribution with Sparkle updates so the product does not depend on App Store approval; treat App Store availability as a later, optional channel and validate entitlement feasibility before pursuing it. |
| Model download size and bandwidth burden at first run (STT + summarization models) | High | Low-Medium | Download models on demand rather than bundling; show sizes up front; support resume on interrupted downloads; default to the smallest model that meets the quality bar and let users opt into larger ones. |
| 8 GB Macs as the practical hardware floor: memory pressure from STT + LLM + meeting app running simultaneously | Medium | Medium | Choose default models sized for 8 GB; within a single meeting's pipeline, summarize only after the meeting ends rather than concurrently with its transcription, and deprioritize a running summarization job below live transcription when a new recording starts (FR-7); test on an 8 GB machine as a release gate; document requirements honestly. |
| Apple changes SpeechAnalyzer or process-tap behavior in a future macOS release | Medium | High | Keep both capture and transcription behind abstraction layers with at least one alternative implementation identified; test against macOS betas every beta season; maintain Sparkle so fixes ship fast without store review latency. |

## 15. Open Questions

These are genuinely undecided and need owners and decision dates:

1. **App name.**
   Is "Meetingly" final?
   Trademark and domain checks have not been completed, and a rename is cheap now but expensive after launch.
2. **Distribution.**
   App Store, notarized direct-only, or both?
   FR-53 specifies a notarized direct-download DMG for v1; the open question is whether to add the App Store as a channel.
   The process-tap entitlement question (see Section 14) may decide this for us; if it does not, we still need a deliberate choice.
3. **Monetization.**
   One-time purchase, subscription, or free while in beta with pricing decided later?
   This affects Sparkle vs. StoreKit plumbing and should be settled before Phase 4.
4. **Minimum hardware floor.**
   Do we officially support 8 GB Apple Silicon Macs, or set the floor at 16 GB and merely tolerate 8 GB?
   NFR-5 currently sets the performance floor at M1 with 8 GB; the answer gates default model selection and marketing claims.
5. **Diarization roadmap.**
   The L/R channel split gives a coarse You/Others separation in v1.
   Do we commit to real speaker diarization in a specific future version, or leave it as an unscheduled aspiration?
6. **Telemetry stance.**
   FR-49 and NFR-3 permit a strictly opt-in, content-free diagnostics channel while forbidding any default telemetry.
   The remaining question is whether to ship that opt-in channel in v1 at all, defer it, or ship opt-in crash reporting only.
   Without it, M1 through M7 rely on local-only Insights, server-side proxies, and qualitative channels.
   Whatever we choose must be stated plainly in onboarding.

## 16. Out of Scope for v1

The following are explicitly excluded from v1 to protect focus and the local-first architecture:

- **Real speaker diarization** beyond the stereo L/R channel split (You vs. Others collectively).
- **Non-English language support** beyond whatever the chosen transcription engine happens to provide (FR-26; the multilingual engine option is described in Section 10.3).
- **Live mid-call summarization.** Summaries are generated after the meeting ends.
- **Sharing and collaboration** features of any kind (shared notes, team workspaces, links).
- **iOS companion app.**
- **CRM and third-party integrations** (Salesforce, HubSpot, Notion, etc.).
- **Windows and Linux** versions.
- **Calendar write-back** (attaching notes or summaries to calendar events).
- **Anthropic-native API adapter.** v1 ships the OpenAI-compatible adapter only; an Anthropic-style endpoint is a candidate later addition.
- **Apple's on-device Foundation Model for summarization.** Its context window is too small for full transcripts; it is a candidate for the map-reduce reduce step in a future version.

Exclusion from v1 is not a judgment on future value; several of these (diarization, languages) are natural v2 candidates.

## 17. Glossary

- **Process tap.** A CoreAudio mechanism for capturing the audio output of another running process (e.g., Zoom), enabling system-audio recording without a virtual audio driver.
- **Engine.** The on-device speech-to-text runtime (e.g., Parakeet, WhisperKit, Apple SpeechAnalyzer) that turns captured audio into transcript segments; most engines are backed by a downloadable model.
- **Provider.** The user-configured LLM service (a local OpenAI-compatible server or a remote API used with the user's own key) that performs summarization.
- **TCC.** Transparency, Consent, and Control - the macOS privacy framework behind permission prompts for microphone, screen/audio capture, and similar protected resources.
- **WER.** Word Error Rate - the standard accuracy metric for speech-to-text; the percentage of words transcribed incorrectly (lower is better).
- **RTF (real-time factor).** Processing time divided by audio duration for transcription; RTF below 1.0 means faster than real time (lower is better).
- **Diarization.** Determining who spoke when in an audio recording and attributing transcript segments to individual speakers.
- **Map-reduce summarization.** Summarizing a long transcript by splitting it into chunks, summarizing each chunk independently (map), then combining those partial summaries into one final summary (reduce), so the text never exceeds the model's context window.
- **OpenAI-compatible endpoint.** Any HTTP API that implements the OpenAI chat-completions request/response format, allowing local servers (Ollama, LM Studio) or remote providers to be used interchangeably as a summarization backend.
- **MoSCoW.** A requirement-prioritization scheme: Must have, Should have, Could have, Won't have (this time).