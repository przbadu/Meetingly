# Changelog

## [0.1.0] - 2026-08-07

First build of Meetingly. Records any meeting on the Mac, transcribes it on-device, and
turns your own rough notes into a structured record using a model you control.

### Capture
- CoreAudio process taps capture the meeting app's audio alongside the microphone, with
  no bot, no virtual audio driver, and no Screen Recording permission.
- Mic goes to the left channel, the meeting app to the right, so "You vs Others"
  attribution is a channel lookup rather than diarization.
- The tap covers every process belonging to the app, so browser and Electron meetings
  that play audio from a helper process are captured correctly.
- Audio is written in finalized chunks throughout, so a crash loses at most one chunk.
  Interrupted recordings are reassembled on the next launch.
- Pause, resume, discard, sleep/wake recovery, and mid-recording device switching.

### Transcription
- Parakeet TDT v3 through Core ML, measured at RTF 0.03 on an M1 Pro.
- Live transcription during the meeting via overlapping rolling windows, stabilized by
  agreement between successive passes.
- Apple SpeechAnalyzer available as an alternative engine on macOS 26 and later.
- Meetings recorded before a model exists transcribe automatically once it lands.

### Summarization
- One OpenAI-compatible adapter covers Ollama, LM Studio, llama.cpp, vLLM, OpenAI,
  OpenRouter, and Groq. Local runtimes are auto-detected during setup.
- Chunked map-reduce for every summary, so a 4K local model and a 200K cloud model
  behave identically. A three-hour meeting against a 4K model is a test case.
- The user's typed notes and flagged moments are injected as high-priority context.
- Remote providers require explicit consent before any meeting content is sent.

### Library
- Full-text search over titles, transcripts, notes, and summaries, with date and app
  filters, plus Core Spotlight indexing.
- Playback synced to the transcript, editable transcripts and summaries, Markdown export.

### Privacy
- No account, no telemetry, no analytics, no crash reporting.
- Audio deleted after transcription by default, with an optional retention policy.
- API keys in the Keychain; everything else in one documented folder.
