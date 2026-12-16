<h1 align="center">Tsugumi</h1>
<p align="center">A macOS menu bar app that records meetings and transcribes them on your Mac</p>

<p align="center">
  <img src="./Resources/AppIcon.png" alt="Tsugumi icon" width="128" />
</p>

<p align="center">
  <a href="https://github.com/kumabeam/tsugumi/releases/latest"><b>Download for macOS</b></a>
</p>

<p align="center">
  English | <a href="README.ja.md">日本語</a>
</p>

<p align="center">
  <img src="./docs/assets/library.png" alt="Tsugumi window with a transcript" width="900" />
</p>

Audio and transcripts never leave your Mac. The name comes from the dusky thrush, a bird whose Japanese name is said to come from "keeping one's mouth shut": it listens quietly.

> The app's interface is in Japanese. Transcription works in any language whisper supports.

## Features

<table>
<tr>
<td width="40%" valign="middle">
<h3>Both sides of the call</h3>
Records what your Mac plays (the other side) and your microphone (you) at the same time, and labels each line of the transcript. No virtual audio device needed.
</td>
<td width="60%">
<img src="./docs/assets/recording.png" alt="Recording screen with a live waveform" width="100%" />
</td>
</tr>
<tr>
<td width="40%" valign="middle">
<h3>Transcripts you can play back</h3>
Click a line to hear it. Find a word with ⌘F, or search across every recording from the sidebar.
</td>
<td width="60%">
<img src="./docs/assets/find.png" alt="Searching inside a transcript" width="100%" />
</td>
</tr>
</table>

- **Local transcription**: whisper.cpp with the large-v3 model, Metal-accelerated. Nothing is uploaded
- **Nothing to save**: audio is written every few seconds. If the app crashes, the recording up to that point is still there
- **Pause and resume**: pauses on its own when the Mac sleeps, locks or switches user, and resumes into the same recording
- **Files too**: drop a voice memo or a screen recording and it is transcribed right away
- **Mute yourself**: silence your own track while the other side keeps recording
- **Plain files**: every meeting is a folder with a Markdown transcript and an audio file, easy to hand to other tools
- **Native macOS app**: Swift, SwiftUI and AppKit. Lives in the menu bar and updates itself with Sparkle

## Install

Requires macOS 15 or later on an Apple Silicon Mac.

1. Download the zip from [Releases](https://github.com/kumabeam/tsugumi/releases), unzip it, and move `Tsugumi.app` to Applications
2. On first launch macOS says the developer cannot be verified. Open System Settings > Privacy & Security and choose **Open Anyway** (first time only)
3. The transcription model (about 3 GB) starts downloading. You can already record while it downloads
4. The first recording asks for **Screen & System Audio Recording** and **Microphone**. Allow both and relaunch

The screen recording permission is how macOS hands over the audio your Mac plays. Tsugumi does not capture the screen.

## Usage

| To | Do this |
|---|---|
| Start or stop recording | Menu bar icon, the red button at the bottom left of the window, or ⌃⌥⌘R |
| Pause | The button to the left of stop on the recording screen, or the menu bar menu |
| Check that audio is coming in | The two meters next to the red button. They move before you record while the window is open |
| Mute yourself | The microphone icon at the bottom left, or the menu bar menu |
| Transcribe a recording | Select a recording that has not been transcribed and press the transcribe button, or let it start automatically after each recording in Settings |
| Transcribe a file | Drop it on the window or the menu bar icon, or use the file button at the bottom left. Files dropped while recording start once the recording ends |
| Play back | Click a line of the transcript or the waveform. Space plays and pauses |
| Search | ⌘F inside a transcript, ⌥⌘F across all recordings |
| Rename | Click the title, or double-click the row in the list |
| Delete | The trash button, right-click, or ⌘⌫. It goes to the Trash, so Finder can bring it back |

After a pause Tsugumi does not resume on its own. Use the notification or the button. The Mac stays awake while recording or transcribing, and sleeps normally when you close the lid.

## Output

Each meeting gets a folder under `~/Documents/Tsugumi/`. Naming a recording in the list renames its folder.

```
2026-11-09_1430_Weekly sync/
├── transcript.md   transcript with timestamps and speaker labels
├── audio.m4a       audio for playback (about 35 MB per hour)
├── session.json    state
└── whisper.log     transcription log (machine, time taken, whisper output)
```

Imported files get the same folder, including their own copy of the audio, so the original can be moved or deleted.

Speaker labels come from which track is louder, the Mac's output or the microphone. In-person meetings recorded with only the Mac's microphone, and imported files, are not labelled.

If transcription is slow or fails, `whisper.log` shows why.

## Minutes, or a copy somewhere else

Everything stays in `~/Documents/Tsugumi/`. To put a transcript in a project folder or turn it into minutes, point an AI that can read and write files (Claude Code, for example) at that folder:

```
Put the latest transcript in Documents/Tsugumi into clients/xxx
Turn the latest recording in Documents/Tsugumi into minutes and save them in clients/xxx
```

## Development

Build, signing, architecture and test commands are in [docs/development.md](docs/development.md) (Japanese).
