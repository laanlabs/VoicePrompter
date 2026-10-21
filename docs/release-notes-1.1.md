# VoicePrompter 1.1 (Build 3)

## App Store “What’s New”

VoiceTrack is more dependable: it keeps up on older phones, survives phone calls, Siri, and headset changes, and the highlight now sits on the word you just said instead of a line behind. The screen no longer dims while you present. Fixed Speed and Manual scrolling now work, and Settings is reachable from the script list.

## Fixes

- **Tracking looked dead on slower devices.** Each new audio window cancelled the transcription still running, and the service dropped the new window because inference was busy. When inference took longer than one window (about a second), every result was discarded. Windows now queue behind the running transcription, and only the backlog beyond three seconds is dropped.
- **Phone calls, Siri, and headset changes stopped tracking silently.** The audio engine stopped and the UI kept saying "Listening". The capture service now observes session interruptions, route changes, engine configuration changes, media-services resets, and app foregrounding, restarts capture with the new input format, and reports an "Interrupted" state while it cannot run.
- **Switching the microphone mid-session stopped capture.** Covered by the same route-change handling.
- **The screen auto-locked during a presentation.** The idle timer is disabled while the teleprompter is on screen.
- **Any punctuation-only word broke matching for the whole script.** A standalone "—", "...", or quote mark made the match tokens shorter than the display words, so the matcher fell back to raw lowercased words and never stripped punctuation ("equal." no longer matched "equal"). Tokens now stay aligned, dashes glued to words are split off, and iOS smart apostrophes match Whisper's straight ones.
- **The highlight trailed the speaker.** Matches reported the first word of the heard phrase; they now report the last word heard, and the resume position follows the last word rather than a count of matches.
- **A single fuzzy word could creep the highlight forward during improvisation.** Multi-word windows now need at least two matched words.
- **Repeated transcription failures left the error overlay stuck.** Three failures in a row now end the session so Try Again performs a real restart; a single failure is ignored.
- **"Fixed Speed" and "Manual" scroll modes did nothing.** Fixed Speed scrolls at the configured lines per second with drag to reposition; Manual hides the voice controls.
- **"Highlight Current Line" did nothing.** Turning it off now removes the highlight while past words still dim.
- **Microphone permission denied offered a useless retry.** The overlay now offers Open Settings.
- **Tracking mode changes needed a reopen.** Settings changes apply when the sheet closes.
- **Demo script edits were lost and Delete acted on an unsaved object.** The demo is treated as a new script and saved on first edit or Present.
- **Settings was not reachable from the script list**, contrary to the README. Added a gear button.
- Word counts ignored line breaks; blank titles are saved as "Untitled Script"; the About screen read a hardcoded "1.0".
- The sample-rate converter is created once per capture instead of per buffer, removing a discontinuity at every buffer edge.
- Flow layout measures each word once per layout pass, and the script is parsed once per presentation instead of on every render.

## Second round

- **Lost tracking never recovered.** The matcher only searched 20 words ahead, so skipping a paragraph or a long improvisation left the highlight stuck until the script was reopened. After two consecutive misses it now searches the whole script, anchored on an exact word hit and accepting only three or more matched words at 75% confidence. Tapping any word re-syncs tracking there; tapping the first word also restarts the clock.
- **Whisper's stock phrases on near-silence counted as speech.** Windows that are only "Thank you.", "Thanks for watching", "you", and similar are ignored, so they neither move the highlight nor flip the status to off-script.
- **The loaded speech model was never released.** On a memory warning the Core ML models are now unloaded while no session is capturing, and reloaded from the verified cache on the next start. This targets the memory-pressure hypothesis from the 1.0.2 investigation.
- **The model readiness check parsed the tokenizer on the main thread** on every Play tap. It now runs off the main thread, as does the same check during setup.
- **Editor changes could be lost** if the app was suspended inside the two-second save debounce. The editor saves when the scene leaves the active state.
- The elapsed clock now counts only while playing, across pause and resume, in both VoiceTrack and Fixed Speed modes.
- The script's paragraphs are built once per presentation and the word view is Equatable, so mic-level updates no longer re-diff every word.
- Added `PrivacyInfo.xcprivacy` declaring UserDefaults use (reason CA92.1); the app had no privacy manifest.
- **New app icon.** A prompter screen with the spoken line lit in the app's highlight yellow and turning into a voice waveform, replacing the stock mic-and-speech-bubble art. The previous 1024 px marketing icon carried an alpha channel, which App Store Connect rejects; the new set is flat RGB. Build number bumped to 3.

## Validation

- Deterministic test suite: 35 tests, 0 failures, 1 skipped (opt-in live download).
- Debug simulator build and Release device build (unsigned): passed.

## Known constraint for tests

With Xcode 26.6 and the iOS 17 deployment target, releasing a main-actor class from a synchronous XCTest method crashes inside the Swift runtime's isolated-deinit path (XCTest binds a task-local around synchronous test invocations). Tests that create engine, matcher, or settings objects must be `async`. The app's own SwiftUI teardown is unaffected and is covered by a hosting-controller smoke test.
