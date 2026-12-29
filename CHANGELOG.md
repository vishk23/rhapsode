# Changelog

All notable changes to Rhapsode are documented here.

This project uses semantic versioning for public releases. Use `MAJOR.MINOR.PATCH`, where:

- `MAJOR` changes include breaking behavior or major compatibility changes.
- `MINOR` changes add user-visible features and improvements.
- `PATCH` changes fix bugs, polish existing behavior, or make small internal improvements.

## [Unreleased]

### Added

- **Meeting notes.** Rhapsode notices calls and offers to record them, keeping your
  microphone and the call audio on separate tracks. You get a live transcript while you
  type, then a final transcript with speaker labels and written notes. Audio is
  transcribed on this Mac; only the transcript and what you typed go to your AI provider
  to write the notes. Requires the Parakeet model.
- **A live assistant for meetings.** A small floating panel answers what you're asked,
  ticks off the questions you wanted answered, suggests what to ask next, and takes your
  own questions. It looks things up in earlier meeting notes and a folder you choose, and
  says so when it doesn't know. While it is open the live transcript goes to your AI
  provider; closed, it sends nothing. Settings has a sample call to try it on.
- **Briefs for calls and interviews.** A brief holds what you need to find out, what you
  want to get across, what they should mention, facts about you and prepared answers. During
  the call the panel shows a prepared answer at once, marks an answer as vague and gives you
  the follow-up, reminds you of what hasn't come up, and lists what is left. When you are the
  one being asked, it only shows facts about you that you confirmed.
- **Your Claude and Codex chats can help with calls.** Turn it on under Settings > Meeting
  Assistant. A chat can prepare a brief with you, practise the call, and read past meetings.
  If you allow it on the panel, it can follow a live call: send it a question or a job with
  the paper plane and the result comes back to the panel.
- **Parakeet Ultra transcribes on-device, first.** When its model is installed, it stays
  loaded and handles dictation without the network. The cloud steps in for languages
  it doesn't know, or if it fails or hears nothing. Without it, the cloud goes first
  and on-device Whisper takes over after 1.2 to 3 seconds instead of 4.
- **Double-tap the hold shortcut (Fn) for hands-free.** It keeps recording after you let
  go; press again to stop, or Esc to cancel.
- **Text goes back to the field where you started talking**, even if you have since
  clicked elsewhere. If that field is gone, the text stays on the clipboard and
  Rhapsode says so. Both can be turned off in Settings.
- **A crash no longer ends a meeting recording.** Rhapsode reopens within seconds, goes on
  recording into the same meeting and tells you. It also keeps trying to get call audio
  back for as long as you record, recovers when macOS restarts its audio service, corrects
  call audio that macOS labels with the wrong speed, and saves to the drive every 10 s.
- The app is now built with compiler optimization.
- Escape now cancels hold-to-talk recordings, not just toggle ones.
- Rhapsode says when the mic delivered nothing, names each word it learns, and plays
  a sound if you press the shortcut while it is still working on the last dictation.

### Changed

- Rhapsode now needs macOS 14.2 or later (call audio capture).
- Screen context can no longer hold up a paste by more than 0.8 seconds, and a stalled
  cleanup request gives up sooner on short dictations.
- Saving a dictation no longer re-reads every stored screenshot before pasting.
- Each dictation logs how long transcription, context and cleanup took.

### Fixed

- Long names from your dictionary are recognized when an extra "r" is heard in them
  ("Superbase" becomes "Supabase").
- The app builds with Swift 6.4, and rebuilds its speech library after an Xcode update.
- **Settings → Run Log no longer freezes the app.** It drew every saved run at once;
  now it draws only the ones on screen.
- **Dictations that used to vanish are kept.** Losing the mic part-way transcribes what
  was captured, a dictation cancelled while processing stays in history for Retry, and
  cleanup can no longer blank out real speech.
- Retry uses the original app's dictation mode, and an empty retry keeps the old text.
- A stalled realtime server falls back to file upload after 5 seconds.
- A recording started from the menu stops on the first shortcut press.
- A stuck recording start no longer risks freezing the app or holding the mic open.
- When the cloud's rate limit is used up, Rhapsode goes straight on-device without
  sending doomed requests or showing an error each time. Text is now cleaned
  on-device in that case; before, it was pasted raw and logged as cleaned.
- Cancelled recordings no longer leave temporary audio files behind.
- **Screen context works again.** Groq shut down `qwen/qwen3.6-27b` on September
  14, so every dictation silently lost its screen names and activity summary. The
  context model is now `qwen/qwen3.8-27b`, with thinking turned off for speed.
- **Cleanup has a working backup model again.** The previous one was retired in
  July. A retired or missing model now triggers the backup instead of skipping it.
- Saved Groq model choices move to their replacements automatically, retired
  models are gone from Settings, and context failures are now logged.

## [0.5.3] - 2026-07-15

### Fixed

- **Phantom segments past the end of the recording.** Whisper pads its final
  30-second chunk with silence and can hallucinate an entire segment onto that
  padding — a 30.3s dictation produced a segment claiming [30.00, 59.98] whose
  text ("Thank you") pasted into the message. The audio-energy check kept it,
  because the only real audio in that window was a 0.3s sliver of the previous
  word. A segment window holding less recorded audio than a filler phrase takes
  to say (0.45s) while claiming a mostly-imaginary span is now stripped
  outright, whatever its text and however confident the model is. Tight windows
  (a genuinely spoken trailing word) and single-segment clips are untouched.

## [0.5.2] - 2026-07-13

### Fixed

- **Your words always paste now.** The cleanup LLM could refuse a dictation on
  content grounds and its stock refusal ("I'm sorry, but I can't help with
  that.") pasted INSTEAD of your words. A refusal is never valid output from a
  formatting layer: a new detector catches refusal-shaped output on every
  cleanup path (cloud, retry, on-device, Edit Mode) and falls through the
  existing chain — fallback model, then on-device polish, then the raw
  transcript — so the speaker's words land regardless of topic. Genuinely
  dictated refusal-shaped sentences ("I'm sorry, but I can't help with that")
  still paste, because the raw transcript starts the same way.
- The cleanup prompt now states it is a transcription layer that never judges
  content, and formats spoken clock times ("the gap from 313 to 329" ->
  "the gap from 3:13 to 3:29").

## [0.5.1] - 2026-07-10

### Fixed

- Whisper could parrot the vocabulary prompt onto the quiet tail of real
  speech, pasting your dictionary terms at the end of a message. A trailing
  run of two or more vocabulary terms in prompt order (comma-joined — the
  echo's signature) is now stripped; genuine endings like "...coffee at
  Dunkin'" or spoken "Cava and Dunkin'" lists are untouched.
- The vocabulary corrector could rewrite real words that shared a coarse
  phonetic class with a dictionary term ("Java" -> "Cava"). Word-initial
  letters now require an exact match or the C/K/Q hard-sound group.

## [0.5.0] - 2026-07-10

### Changed

- **Renamed to Rhapsode** (from Whispr Free Me): app name, bundle ids
  (`com.vishk23.rhapsode`), log subsystems, repository, docs. Existing data
  (voice bank, history, whisper model, settings file) migrates automatically
  from the old Application Support directory on first launch; macOS treats the
  new bundle id as a new app, so permissions must be granted once.
- The in-app updater now watches this repository's releases instead of
  upstream FreeFlow's.

### Fixed

- A wedged microphone start (no audio ever arriving) now fails loudly after
  10s and recovers on the next dictation, instead of spinning forever.
- Dev-build detection was still comparing against the original "FreeFlow Dev"
  name; it is now name-agnostic.

## [0.4.0] - 2026-07-10

Released as "Whispr Free Me" (renamed Rhapsode in 0.5.0). First release
intended for use beyond the author's machine. Built on FreeFlow (upstream
merged through 2026-07-10) plus the following.

### Added

- **Voice Bank** (opt-in, local-only): each dictation's audio + transcript build
  a voice-training dataset. Browse, play back, delete in Settings; menu-bar
  indicator while banking. Nothing is uploaded.
- **Voice cloning + speak-as-me**: clone your banked voice via ElevenLabs and
  read any selected text aloud in your own voice with ⌥⌘S.
- **Dashboard**: Stats (streaks, WPM, activity chart, top apps), History
  (search, Heard-vs-Cleaned comparison, audio playback, re-transcribe, failure
  badges), Modes editor, Dictionary, Snippets, Clone, and Speak tabs.
- **Editable content-aware modes**: the Formal/Code/Casual/Standard routing is
  now user-editable — custom modes, per-mode prompt snippets and cleanup-model
  overrides, app bundle-id and browser-tab (window-title) matching.
- **Offline resilience**: automatic on-device whisper.cpp fallback when the
  provider is unreachable, erroring, or slower than 4s (hedged race); offline
  cleanup via Apple Intelligence with a deterministic filler/stutter pre-pass;
  "Transcribed on-device" pill notice; Settings → Offline Fallback with
  one-click model download.
- **Vocabulary intelligence**: custom dictionary feeds the Whisper prompt, a
  deterministic phonetic corrector (compact-window merges like "chat g p t" →
  "ChatGPT"; homophone fixes like "kava" → "Cava"), and the cleanup LLM — and
  the dictionary grows itself by learning respellings from your post-paste
  edits (locally, via Accessibility).
- **Hallucination defense**: trailing fillers ("Thank you.") stripped using
  per-segment audio-energy evidence; trailing-silence trimming before upload;
  dictionary-echo guard for silent clips.
- **Latency**: transcription connection prewarms at record start; keep-alive
  upload session (self-healing); cleanup skipped entirely for ≤3-word
  dictations.
- **Paste polish**: smart leading space via Accessibility (no more mid-text
  "wordword" jams).
- Live partial-transcript display in the recording pill when a realtime
  streaming provider is configured.

### Changed

- Rebranded from FreeFlow to Rhapsode (bundle ids, log subsystems,
  docs); `make release` builds a production-named signed DMG.
- Context screenshots migrated from legacy CGWindowList capture to
  ScreenCaptureKit, fixing stuck "Screen Recording Permission Needed" states
  on macOS 14+.
- The calibrated casual-mode register (keep commas/caps, drop only the final
  period) ships as the default Casual snippet.

### Fixed

- Session-level 30s resource timeout no longer caps long transcription
  uploads; menu-bar app opted out of automatic termination so recordings
  can't be killed under memory pressure.

## [1.1.0] - 2026-06-03

### Added

- Model pickers in Settings for post-processing, fallback, context, and transcription models, including Qwen 3 32B and custom model entries.
- A recording overlay display picker for choosing the active window, primary display, or a specific connected monitor.
- In-pill error notifications so transient failures such as network or provider errors are visible without opening logs.
- Advanced timeout overrides for local model and slow network setups.

### Improved

- Retried dictations now place the successful transcript on the clipboard and update Paste Again.
- Paste Again now preserves the latest raw transcript earlier in the dictation flow, so it remains useful if later cleanup or pasting fails.
- Post-processing handles reasoning-oriented model output more cleanly, including Qwen thinking tags and providerless model aliases.

### Fixed

- Fixed cases where transcription could hang indefinitely when a provider accepted a connection but never returned a response.
- Fixed false screen-recording permission alerts from unrelated permission messages.
- Fixed duplicate in-pill error notifications being dismissed by an older timer.

## [1.0.0] - 2026-05-20

FreeFlow is now considered feature-complete and stable enough for a 1.0 release.

### Added

- Paste Again shortcut for re-pasting the most recent dictation.
- Recent transcript history in the menu bar, with copy actions for quickly reusing previous dictations.
- Run Log copy controls for both literal and cleaned transcript output.
- Menu bar actions for opening the Run Log and checking for updates.
- Debug settings for troubleshooting overlays and update prompts.
- A polished drag-to-Applications DMG background for installer builds.

### Improved

- Recording feedback now uses a cleaner minimalist menu-bar overlay, with clearer command-mode state.
- Transcribing and processing feedback appears sooner and more consistently after recording stops.
- Shortcut labels now use friendlier modifier names alongside symbols.
- Setup and recovery flows are more resilient when restoring app state.
- Sentence-ending dictations now paste with trailing spacing that better matches normal writing.
- Development builds and main-branch release automation are easier to identify and validate.

### Fixed

- Fixed shortcut collision checks for edit mode and manual modifier bindings.
- Fixed cases where dictation could terminate automatically while still in progress.
- Fixed clipboard restoration after dictation when the original clipboard content is unchanged.
- Marked transient dictation clipboard contents so clipboard managers can avoid saving them.
- Preserved spoken instructions verbatim during post-processing.
- Simplified transcription submission errors into clearer one-line messages.

## [0.3.3] - 2026-04-25

### Added

- Output Language setting for automatically translating dictated text before it is pasted.
- Transcription Language setting for choosing the language FreeFlow listens for during dictation.
- Recording state flag file for external tools that need to know when FreeFlow is actively recording.
- Distinct FreeFlow Dev app and menu bar icons so development builds are easier to tell apart from release builds.

### Improved

- Permission prompts and setup screens now use the correct app name for the installed build.
- Release notes in update prompts now render changelog formatting more clearly.
- Development builds now have clearer bundle naming and icon handling.

### Fixed

- Fixed audio recording crashes caused by unexpected input formats, resampling, and upload-path conversion.
- Fixed cases where FreeFlow could silently fall back when the selected microphone was unavailable.
- Fixed paste shortcuts on Colemak-DH and other non-QWERTY keyboard layouts.
- Fixed output language handling when custom system prompts are enabled.

## [0.3.2] - 2026-04-23

### Fixed

- Removed the pause-based audio interruption mode that could misfire and resume playback unexpectedly; dictation now only mutes audio.

## [0.3.1] - 2026-04-23

### Added

- Faster live dictation with realtime transcription support.
- A setting for choosing the realtime transcription model.
- Run log exports, so you can save a full dictation run for debugging or sharing.
- A Copy Transcript action in the run log.
- A voice command for submitting text: say "press enter" at the end of a dictation.
- Audio controls that can mute or pause other audio while you dictate, then restore it when recording stops.
- Build details in Settings for easier troubleshooting.
- Direct shortcuts from FreeFlow to the right macOS permission settings.
- A What’s New popup when an update is available.

### Improved

- Recording feedback now feels more responsive.
- The run log is easier to scan and use.
- Exported run logs include more useful context for reproducing issues.
- Realtime transcription is more reliable when recordings are cancelled, retried, or finish with no text.
- Provider settings are easier to edit without accidental whitespace or half-saved values.
- FreeFlow now warns you if alert sounds may be hard to hear because system audio is muted or very low.
- Update prompts now show the version, release date, and release notes more clearly.
- FreeFlow now uses proper version numbers for updates instead of internal build names.

### Fixed

- Fixed cases where arrow or navigation keys could be mistaken for Fn shortcut input.
- Fixed a clipboard timing issue that could paste the wrong content.
- Fixed empty realtime transcriptions getting stuck instead of finishing cleanly.
- Fixed waveform glitches caused by invalid audio levels.
- Filtered out more common transcription artifacts.
- Fixed alert sound hints staying visible after alert sounds are turned off.
- Fixed update checks so users only see real app releases, not internal builds.
- Fixed update checks so the app does not offer an older or already-installed version.
