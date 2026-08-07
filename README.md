# Meetingly

A privacy-first macOS menu bar app that turns any meeting into an accurate, actionable
record — without a bot ever joining the call.

- **Records any app.** CoreAudio process taps capture the meeting app's audio alongside
  your microphone. Zoom, Teams, Meet in a browser, Slack huddles, FaceTime, or something
  nobody has heard of — if it makes sound on your Mac, it works. No virtual audio driver,
  no kernel extension, no Screen Recording permission.
- **Transcribes on-device.** NVIDIA Parakeet TDT runs through Core ML on Apple Silicon,
  faster than real time. Audio never leaves your Mac.
- **Summarizes with your model.** Point it at Ollama, LM Studio, llama.cpp, vLLM, or your
  own OpenAI-compatible endpoint. Your rough in-meeting notes are the spine of the
  summary; the transcript supplies the substance.
- **No account, no telemetry, no subscription.** Everything lives in one folder on your
  Mac in open formats.

Built to the spec in [PRD.md](PRD.md).

## Requirements

macOS 14.4 or later on an Apple Silicon Mac. The floor is set by the CoreAudio
process-tap APIs and their consent flow.

## Build and run

```sh
swift test                      # 140 tests, no network, no model needed
Scripts/build-app.sh release    # produces dist/Meetingly.app
open dist/Meetingly.app
```

Without a Developer ID certificate the bundle is ad-hoc signed, which is enough to run
locally. Ad-hoc signing still gives the bundle a stable identity, so macOS remembers your
permission grants across rebuilds.

### Release build

```sh
export MEETINGLY_SIGN_IDENTITY="Developer ID Application: You (TEAMID)"
export MEETINGLY_NOTARY_PROFILE=meetingly     # see Scripts/release.sh for setup
Scripts/release.sh                            # signs, notarizes, staples, makes the DMG
```

## Verifying it works

The app binary carries a headless harness that runs the real pipeline — real capture
files, the real Parakeet model, the real map-reduce summarizer — against an isolated
data directory:

```sh
# Transcribe a sample and check the whole chain
dist/Meetingly.app/Contents/MacOS/Meetingly --selftest --audio sample.wav

# Capture live for 14 seconds through the process tap, then transcribe what it heard
dist/Meetingly.app/Contents/MacOS/Meetingly --selftest --capture 14

# Exercise summarization without a real model
Scripts/stub-llm-server.py --port 18434 &
dist/Meetingly.app/Contents/MacOS/Meetingly --selftest --audio sample.wav \
    --provider http://127.0.0.1:18434/v1 --model stub-8b-instruct
```

`Scripts/stub-llm-server.py` deliberately imitates the awkward parts of real local
servers — it ignores `response_format`, wraps JSON in a code fence, and can fail the
first N requests — so the parser, the repair retry, and the backoff path all get
exercised. Pass `--flaky 2` to force the retry path.

## How it fits together

```
Meeting detection ──▶ Audio capture ──▶ Rolling transcription ──▶ Storage ──▶ Summarization
mic-in-use listener   mic = L channel   20-30 s windows, per        SQLite     your provider
(no permission        tap = R channel   channel, stabilized by      + Opus     (local or remote)
 needed)              on one timeline   agreement between passes
```

- `Sources/MeetinglyCore` — everything that isn't UI: capture, transcription, storage,
  summarization, detection, export. Fully unit-tested.
- `Sources/Meetingly` — the menu bar app, notes panel, library, settings, onboarding.

A few decisions worth knowing about, each explained where it lives in the code:

- **Channels, not diarization.** Your mic goes to the left channel, the meeting app's
  audio to the right. "You vs Others" is then a channel lookup — zero extra compute,
  deterministic, no attribution errors. (`TimelineMixer`)
- **Opus at 48 kbps, not 16.** 16 kbps hits the PRD's ~7 MB/meeting-hour target, but
  measurement showed Opus collapses the stereo image into a shared mid signal below
  40 kbps, which would silently destroy the channel split everything above depends on.
  48 kbps lands at ~20 MB/hour, well inside the 30 MB/hour requirement. (`OpusEncoder`)
- **Agreement-based live transcript.** Overlapping rolling windows are compared between
  passes; text that repeats is committed, the tail stays provisional and renders lighter.
  (`TranscriptStabilizer`)
- **Map-reduce always.** Every summary goes through 10-minute windows and a merge pass,
  regardless of provider context size, so a 4K local model and a 200K cloud model behave
  identically. A 3-hour meeting against a 4K model is a test case. (`MapReduceSummarizer`)
- **Denylist, never allowlist.** Detection triggers on any sustained mic use, filtered
  against known non-meeting apps. An allowlist would silently miss an unrecognized
  meeting client, which is worse than an occasional dismissible prompt.
  (`DetectionPolicy`)
- **Helper processes are tapped too.** Browsers and Electron apps play meeting audio from
  a different process than the one holding the mic, so the tap covers every process
  sharing the app's bundle prefix — and nothing outside it. (`ProcessTapRecorder`)

## What leaves your Mac

Exactly four flows can exist, all under your control:

1. **Model downloads** from HuggingFace, when you choose a model. Inbound only.
2. **Update checks** against a signed feed. Disable them in Settings and the app makes
   no background network request at all.
3. **Summarization requests** to the provider you configured, and nowhere else. With a
   local provider, nothing leaves the machine. Before the first send to a remote host,
   the app asks you to confirm exactly what will be transmitted.
4. Nothing else. There is no telemetry, no analytics, and no crash reporting.

Audio never leaves your Mac under any configuration.

## Where your data lives

```
~/Library/Application Support/Meetingly/
  meetingly.sqlite    meetings, transcripts, notes, highlights, summaries (+ FTS5 index)
  Recordings/         stereo Opus, only if you turn on "Keep recordings"
  Models/             downloaded speech models
  Chunks/             in-flight capture; anything here on launch is recovered
  Logs/               diagnostic log — records what happened, never what was said
```

API keys go in the macOS Keychain. Deleting a meeting removes its rows, its audio, and
its Spotlight entries in one action.

## Recording and consent

Recording laws differ by location, and because Meetingly captures at the system level,
the meeting platform will not show its usual "this call is being recorded" indicator to
other participants. Obtaining any consent that applies to you is your responsibility.

The app makes its own behavior unmistakable: recording never starts by itself, the menu
bar shows an active indicator with a timer for the entire session, and Settings can
prepare a short notice to paste into the meeting chat.

## License

MIT. See [LICENSE](LICENSE).

Meetingly builds on [FluidAudio](https://github.com/FluidInference/FluidAudio) for
Parakeet inference, [GRDB](https://github.com/groue/GRDB.swift) for storage, and
[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) for the global
hotkey. The speech-to-text approach follows
[OpenSuperWhisper](https://github.com/my-monkeys/OpenSuperWhisper).
