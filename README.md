# listener

A local-only personal action-item capture system. Listens to one channel of an audio interface, transcribes your speech, extracts action items with a local LLM, and routes them to macOS Reminders. A SwiftUI menu bar app shows recent captures and controls the daemon.

Nothing leaves the machine. No cloud APIs are called.

## What it does

You wear a mic (or sit near one) connected to your audio interface. As you go about your day, when you mutter something like "remind me to email Sarah about the Q3 report tomorrow morning," the system catches it, transcribes it, recognizes it as a commitment, and drops a reminder into a "Listener" list in macOS Reminders. Random conversation, observations, or musings get ignored.

The capture daemon runs continuously in the background. The menu bar app shows the most recent captures with confidence scores and lets you start/stop the daemon without dropping to a terminal.

## Architecture

```
Audio interface  ─►  sounddevice  ─►  Silero VAD  ─►  faster-whisper  ─►  Ollama (Qwen 2.5)  ─►  Reminders + SQLite
                    (capture)         (segment)         (transcribe)         (extract)              (route)

                                                                                   │
                                                                                   ▼
                                                                              ~/.listener/items.db
                                                                                   │
                                                                                   ▼
                                                                          ListenerBar.app  (menu bar UI)
```

The daemon and UI are decoupled — they communicate only through SQLite. The daemon writes; the UI reads. Either can run without the other.

## Technology

### Daemon (Python)

- **sounddevice / PortAudio** — audio capture from a specific channel of a specific input device. Runs continuously, pulls 16 kHz mono float32 samples off the configured channel.
- **Silero VAD** — voice activity detection. Splits the continuous stream into speech segments by detecting silence gaps. Trained PyTorch model, runs on CPU, ~1 ms per 32 ms window. Eliminates the cost of running Whisper on silence and avoids hallucinated transcripts from background noise.
- **faster-whisper** — speech-to-text. CTranslate2-optimized port of OpenAI Whisper. Uses the `large-v3` model by default (configurable down to `medium` or `large-v3-turbo`). Metal-accelerated on Apple Silicon. Faster than realtime on M1 Max.
- **Ollama** — local LLM runtime. Hosts Qwen 2.5 14B Instruct (configurable) for action-item extraction. Returns structured JSON via Ollama's `format: json` mode. Quantized at Q4_K_M, ~9 GB resident.
- **AppleScript via osascript** — pushes extracted items into a named Reminders list. Creates the list if it doesn't exist.
- **SQLite** — persistent log of every captured item with task, context, due hint, confidence, original transcript, timestamp, and whether it made it to Reminders.

### Menu bar app (Swift / SwiftUI)

- **MenuBarExtra** — macOS 14+ API for menu-bar-only apps. No dock icon (`LSUIElement = true` in Info.plist).
- **SQLite3 (system library)** — read-only access to the daemon's database, polled every 2 seconds. Skips the query when the file mtime is unchanged.
- **AVFoundation** — requests microphone permission at launch so child processes (the daemon) inherit the TCC bit. Without this, macOS silently delivers null audio buffers to the daemon.
- **Process API** — launches the daemon via `/bin/sh -c "nohup python -u ... &"` so it survives the UI quitting. Liveness checked via `pgrep -f listener.py`.
- **NSWorkspace** — opens log file in Console.app, opens Reminders app from the popover, reveals the data directory in Finder when needed.

### Pipeline behavior

- VAD threshold tunable. Default 0.35 — strict enough to ignore room noise, loose enough to catch normal speech.
- Segments closed on either 1.2 seconds of trailing silence or 45 seconds of continuous speech (whichever comes first).
- Heartbeat log line every 30 seconds reports peak audio level, peak VAD score, and percentage of windows containing speech — useful for confirming the daemon is actually hearing you when no segments have closed recently.
- Extraction prompt errs on the side of precision. "Remind me to..." / "I need to..." / "I have to..." trigger reliably. Hedged or conditional language ("I should probably eventually...", "If we get the budget I'll...") is intentionally rejected.

## Project layout

```
listener/
├── README.md                       (this file)
├── config.toml                     (daemon settings)
├── requirements.txt                (Python deps)
├── setup.sh                        (one-shot install: portaudio, ollama, venv, deps)
├── com.xzi.listener.plist          (launchd template — alternative to running via the UI)
├── prompts/
│   └── extract.txt                 (LLM extraction prompt)
├── src/
│   └── listener.py                 (the daemon — capture, VAD, transcribe, extract, route)
└── ListenerBar/                    (menu bar app)
    ├── README.md                   (app-specific notes)
    ├── build.sh                    (compile via swiftc, no Xcode needed)
    └── ListenerBar/
        ├── Info.plist              (LSUIElement, NSMicrophoneUsageDescription)
        ├── ListenerBarApp.swift    (@main, MenuBarExtra setup, mic permission request)
        ├── ItemStore.swift         (SQLite reader, daemon launch/stop, config persistence)
        └── PopoverView.swift       (UI — header, item list, settings, footer)
```

## Setup

One-time, on a fresh Mac:

```bash
cd listener
chmod +x setup.sh
./setup.sh
```

Installs portaudio and Ollama via Homebrew, pulls Qwen 2.5 14B (~9 GB), creates a Python venv, installs Python dependencies. First daemon run additionally downloads the Whisper `large-v3` model (~3 GB).

Then build the menu bar app:

```bash
cd ListenerBar
./build.sh
open ./ListenerBar.app
```

On first launch, macOS prompts for microphone access. Approve.

## Running

Click **Start** in the popover. The daemon spawns as a background process, output streams to `~/.listener/listener.log`, and the popover indicator turns green when the daemon is detected as running.

Talk to your mic. Real action-y phrasing produces reminders within a few seconds:

> "Remind me to call the dentist tomorrow morning."

Three log lines mark the pipeline:

```
Segment closed: 3.2s of speech (peak -14.7 dBFS).
Transcribed (1.8s): Remind me to call the dentist tomorrow morning.
Extracted 1 item(s) in 1.4s.
  • [→reminders] Call the dentist (conf 0.95)
```

The item appears in macOS Reminders ("Listener" list) and in the menu bar popover.

## Configuration

`config.toml` — daemon settings:

| Key | Purpose |
|-----|---------|
| `device_name` | Substring matched against input device names |
| `channel` | 0-indexed input channel on the device |
| `sample_rate` | Fixed at 16000 (Whisper requirement) |
| `vad_threshold` | 0.0–1.0; raise to ignore quiet noise, lower if VAD never triggers |
| `silence_seconds` | Trailing silence required to close a segment |
| `max_segment_seconds` | Hard cap on continuous speech before forced flush |
| `whisper_model` | `large-v3`, `large-v3-turbo`, `medium`, etc. |
| `ollama_model` | `qwen2.5:14b` default; bump to `qwen2.5:32b` for more nuance |
| `heartbeat_seconds` | How often to log a liveness summary |
| `write_to_reminders` | Toggle Reminders push without losing SQLite logging |
| `reminders_list_name` | Which Reminders list to use (created if missing) |

Daemon paths used by the menu bar app are stored in `~/.listener/ui-config.json` and editable via the gear icon in the popover footer. Defaults assume the project lives at `~/Projects/listener`.

## Storage

`~/.listener/items.db` — SQLite, schema:

```sql
CREATE TABLE items (
    id TEXT PRIMARY KEY,
    task TEXT NOT NULL,
    context TEXT,
    due_hint TEXT,
    confidence REAL,
    transcript TEXT,
    captured_at TEXT,
    routed_to_reminders INTEGER DEFAULT 0
);
```

`~/.listener/listener.log` — daemon output (stdout + stderr). Open via the **Log** button in the popover, which launches Console.app for live tailing.

`~/.listener/ui-config.json` — paths the menu bar app uses to launch the daemon.

## Privacy

- Audio is never written to disk. Segments live only in memory while being processed.
- Transcripts are stored in the SQLite DB (so you can review what was heard) but never transmitted anywhere.
- The only network calls the daemon makes are to `localhost:11434` (Ollama). No cloud LLM, no analytics, no telemetry.
- Initial setup downloads two models (Whisper, Qwen) from Hugging Face and Ollama. After that, the daemon runs entirely offline.

## Hardware notes

Designed against a **Behringer UMC404HD** with a mic on physical input 3 (channel index 2). Any USB audio interface with PortAudio support should work — sounddevice substring-matches the device name.

Tested on **M1 Max MacBook Pro, 32 GB**. Pipeline runs comfortably alongside normal use:

- Whisper `large-v3` — ~3 GB resident, faster than realtime
- Qwen 2.5 14B at Q4 — ~9 GB resident, 1–3 seconds per extraction
- Silero VAD — negligible

On 16 GB machines, drop to `qwen2.5:7b` and `large-v3-turbo` for comfortable headroom.

## Known limitations

- No deduplication. Saying the same thing twice creates two reminders.
- Reminders push is synchronous AppleScript on the worker thread. If extraction returns several items at once, the daemon stalls briefly.
- Whisper occasionally hallucinates on near-silent segments. Raise `vad_threshold` if that happens.
- Daemon liveness check uses `pgrep -f listener.py`. Renaming the script breaks the indicator.
- The extraction prompt is tuned for English. Swap `whisper_language` and rewrite the prompt for other languages.
- Long extractions (>5 seconds) usually mean Ollama evicted the model from memory between calls. Set `OLLAMA_KEEP_ALIVE=24h` in your environment to keep it warm.

## Troubleshooting

**Daemon shows -120 dBFS in heartbeat**
TCC denied mic access. Check System Settings → Privacy & Security → Microphone — ListenerBar should be checked. If ListenerBar isn't in the list, run `tccutil reset Microphone com.xzi.listenerbar` and relaunch.

**Heartbeat shows audio but VAD never trips**
Mic level is too low for Silero. Increase gain on the interface, or lower `vad_threshold` in config.toml.

**Items extracted but `→db only` instead of `→reminders`**
AppleScript permission denied. System Settings → Privacy & Security → Automation → make sure ListenerBar (or the parent process) can control Reminders.

**Wrong device or wrong channel**
Run `python src/listener.py --list-devices` to enumerate. The daemon log on startup shows which device matched and which channel index it opened.

**Log file empty**
The launch command merges stderr into `listener.log`. If you're on an older build where this wasn't the case, rebuild the menu bar app and check `~/.listener/listener.err` for historical output.

## Why local-only

Voice memo apps and meeting transcribers exist; most send audio to cloud services. For continuous capture of a personal mic — including conversations and ambient mutterings — that trade-off doesn't sit right. Whisper and Qwen at 14B on Apple Silicon are good enough that local-only is a real product, not a compromise. The total round-trip from "stop talking" to "reminder created" is typically 5–10 seconds, dominated by Whisper transcription rather than LLM extraction.

## Future directions

- iOS / tvOS companion that mirrors items via iCloud KVS or a small local API
- Notification on new captures (currently menu bar icon is the only signal)
- Fuzzy deduplication of similar tasks captured back-to-back
- Things 3 / Linear / Jira routers as alternatives to Reminders
- Speaker diarization to filter to a single voice when other people are present
- Configurable confidence threshold for routing (low-confidence items stay in DB only)
