# Kotoba Local · 言录

[简体中文](README.zh-CN.md) · [Changelog](CHANGELOG.md) · [License](LICENSE)

Record a conversation on your Mac, follow the transcript as people speak and export the full text with timestamps. Choose a second language for translations, or keep just the original. Kotoba Local uses Apple's on-device Speech and Translation frameworks. No account or API key is required.

![English interface with Japanese speech and a Simplified Chinese translation](docs/images/kotoba.png)

*Preview of the unreleased 0.3.0 interface with fictional sample text.* [Watch the transcript fill in](docs/images/demo.gif).

## Install

**Apple silicon Mac, macOS 26 or later.** The [v0.2.0-beta.1 download](https://github.com/ShyPRC/kotoba-local/releases/download/v0.2.0-beta.1/KotobaLocal-v0.2.0-beta.1-macOS-arm64.zip) supports Japanese to Simplified Chinese. For the multilingual features described below, build the 0.3.0 source.

1. For the beta, unzip the download and move `言录.app` to Applications.
2. Open the app. It is ad hoc signed and has not been notarized by Apple. If macOS blocks it, review [Apple's guidance](https://support.apple.com/102445) and verify the source before proceeding.
3. Allow microphone access when prompted. Language assets may need an internet connection for the first download. Install them before going offline.

### Build from source

Install Xcode with the macOS 26.4 SDK or newer. Launch Xcode once to complete setup. From a Terminal in the source checkout, run the last two commands below.

```sh
git clone https://github.com/ShyPRC/kotoba-local.git
cd kotoba-local
./scripts/build.sh
open dist/言录.app
```

If the active developer directory points to Command Line Tools, select the full Xcode installation. For the default location, run `sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer`. The script bundles the four interface languages and permission descriptions, then signs the app locally. Start the app bundle to use these resources.

## Record or import

1. Choose the **spoken language**. The available regions come from Speech on your Mac. Turn on **Translate** and pick a target, or turn it off for a transcript only. These choices apply to the next recording, import or transcription pass.
2. Check readiness below the language controls. Prepare the speech model and download the translation pair if prompted. Speech progress appears when macOS supplies a percentage. macOS manages the translation download. If a pair is unavailable, choose a different target or turn translation off.
3. Pick the built-in microphone, connected AirPods, an external microphone or the system default. To listen through AirPods while recording the room, explicitly select the Mac microphone. Check the input meter with a short test.
4. Change or disable **Stop after**. It defaults to 100 minutes and accepts 1–1440 minutes. Select **Record**. The countdown starts when capture begins. Alternatively, choose **Import audio** to transcribe one supported audio file.
5. Speech appears progressively. Translation starts after each segment is finalized. Choose **Stop and save** or let the timer finish. System sleep or loss of the active input can stop capture early. Check the saved audio before leaving.
6. Search by title, transcript or translation. Select **Export** for TXT, Markdown or SRT. Wait for the translated count to match the segment count for a complete bilingual export. Unfinished translations are marked. Transcript-only exports contain just the original language.

During a recording, Kotoba Local keeps the microphone selected at the start, even if the system default changes. Connecting headphones leaves a working microphone alone. If macOS interrupts capture, the app tries to reconnect that same microphone for about five seconds. The recording and timer continue, but speech during the interruption may be missing. If recovery fails, the app stops and saves what it captured.

The interface follows macOS in English, Japanese, Simplified Chinese or Traditional Chinese. To choose a different language for this app, add it in [System Settings → General → Language & Region → Applications](https://support.apple.com/guide/mac-help/intl163/mac) and reopen it. The interface language is independent of the speech and translation choices.

## Audio and privacy

- Each recording has a folder in `~/Library/Application Support/KotobaLocal/Recordings/`. Click the folder button to find it. The app stores microphone input in `audio.caf` and copies imported files with their original extension. `transcript.json` contains text, timings and language settings. These are ordinary local files. Protect them as you would any other private recording.
- **Boost quiet speech** is experimental and enabled by default. It raises soft input by up to 24 dB and limits loud peaks. It can amplify background noise and cannot recover missing speech or remove room echo. Listen to the original and `enhanced.caf` to compare. **Transcribe again** creates a new entry from the original with the current settings.
- The app uses [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer) and [TranslationSession](https://developer.apple.com/documentation/translation/translationsession) locally. It has no upload service or third-party dependencies. Ask participants before recording.
- Each recording keeps its own languages. Older recordings retain Japanese and Simplified Chinese. With translation enabled, the app resumes pending finalized segments using the saved pair. If a resource is missing, select that pair, install it and retry.

## Limits and verification

The app records a microphone or imports audio. System audio capture, speaker identification and batch export are outside this version. Recognition varies with distance, reverberation and vocabulary. Confirm important details against the recording.

Run `swift test` for the standard suite. For an accelerated three-hour audio test, allow about 3 GB of temporary disk space and run the following command.

```sh
KOTOBA_LONG_AUDIO=1 swift test -c release
```

The test checks elapsed audio at 100 and 180 minutes and verifies frame counts for original audio, enhanced audio and the speech input stream. It exercises file writing and resampling. A continuous 100–180 minute microphone session with live transcription and translation remains to be verified, as do AirPods capture and hot-plug behavior.

## License

The source is available under the [MIT License](LICENSE). Apple's frameworks and language assets remain subject to Apple's terms.
