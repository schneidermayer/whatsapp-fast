# <img src="docs/assets/icon.png" width="50" align="center" alt=""> whatsapp-fast

A lightweight, unofficial WhatsApp client for macOS 14+. SwiftUI and AppKit render the interface. A bundled Go helper uses [whatsmeow](https://github.com/tulir/whatsmeow) to link to your phone.

![A group chat in the offline demo with a quoted reply and reactions](docs/assets/demo.png)

## Get started

Build with Xcode 16 or newer and Go 1.26 or newer. The installer quits any running copy, replaces `~/Applications/whatsapp-fast.app` and opens it.

```sh
make install
```

Open **WhatsApp → Settings or Menu → Linked devices → Link a device** on your phone and scan the code. To explore with fictional chats and no connection, run `make demo` instead.

Close the window with **⌘W** to keep receiving messages. Click the Dock icon to reopen it. **⌘Q** quits the app and its helper.

## Daily use

- **Chats** · Press ⌘N for a contact, an international phone number or a new group. Press ⌘F to search the current chat. Return sends and Shift+Return adds a line.
- **Messages** · Double-click to quote, hover to react or right-click to forward, copy or star. You can edit your own text messages and request deletion for everyone.
- **Groups** · Type @ and select a member to mention them. Click the header to view members or leave. Admins can rename the group, add and remove members and manage admin roles.
- **Media** · Drag a file into the composer, use ⌘U or record an audio attachment with the microphone. Click a received file to download it, then click again for Quick Look. Right-click a downloaded file to save a copy.
- **Updates** · View 24-hour statuses, reply privately, or post text, photos and videos. Check your status privacy on your phone before posting. The helper uses your WhatsApp audience and can fall back to all named contacts when WhatsApp returns no list.
- **Calls** · Review recent calls, open call links and decline incoming direct calls. Voice, video, answering and screen sharing require the official WhatsApp app. whatsapp-fast opens a direct chat when the phone number is available. For groups and hidden numbers, select the chat in WhatsApp, then start the call. Use the video call controls to share your screen.

## Local data and limits

The app keeps device keys, cached messages and downloaded media in `~/Library/Application Support/whatsapp-fast/` without a separate database passphrase. Use **Settings → Log out** to unlink and clear the local cache. Original files you attached stay where you saved them.

Stars, pins, mute and archive settings are local. Unsent text is saved locally per chat across restarts. Attachments and reply selections are temporary. View-once media stays on the phone. History depends on what the linked device receives. Poll voting, Channels and subscriptions are outside this build.

The QR handshake and reconnect have been tested against WhatsApp. Messaging, group changes and status delivery have been tested with synthetic data. Live account delivery, calls and microphone capture still need verification.

## Performance

Measured side-by-side on an Apple M3 Max (macOS 27.2.1), full app process tree at idle and during a 10 s UI reflow stress test (120 continuous window resize steps via `./scripts/stress-benchmark.py`):

| Metric | whatsapp-fast | WhatsApp 27.1.19 | Difference |
| --- | --- | --- | --- |
| Memory footprint (idle) | **58.0 MiB** (2 processes) | 193.0 MiB (1 process) | **69.9% less** |
| Memory peak (10 s stress) | **66.0 MiB** | 201.0 MiB | **67.2% less** |
| CPU (idle / 10 s stress) | **0.0% / 17.1%** (peak 23.8%) | 0.0% / 33.9% (peak 43.9%) | **2.0× less stress CPU** |
| Resize latency (median / p95) | **3.77 ms / 6.63 ms** | 20.23 ms / 27.40 ms | **5.4× faster reflow** |
| Direct Metal GPU (idle / stress) | **0 ms / 0 ms** | 0 ms / 0 ms | WindowServer compositing only |
| Startup (launch → window) | **413 ms** | 7,133 ms | **17.3× faster** |
| Disk space (app bundle) | **18.8 MiB** | 927.6 MiB | **98.0% less** |

![whatsapp-fast vs WhatsApp idle and stress footprint, startup, and disk usage](docs/assets/performance.svg)

Local SQLite benchmark (`make benchmark`, 10,000 rows inserted in 78 ms): median **0.39 ms** to load 80 messages and **2.85 ms** to search 50 hits across 100 warm runs.

## Development

AI-authored and AI-assisted pull requests are welcome. Read [AGENTS.md](AGENTS.md) before contributing. Keep each PR focused, include tests and describe what you verified. Use fictional data in screenshots, logs and fixtures. See the [app and helper protocol](docs/bridge.md) for the wire format.

`make test` runs offline Swift, Go and version tests plus Go vet. The following suites are separate. Run them only when requested, when releasing, or by selecting individual cases that cover changed features.

| Command | Coverage |
| --- | --- |
| `make ui-test CASE=navigation` | Calls, Updates, Chats and Settings |
| `make ui-test CASE=lifecycle` | Close, reopen and retain a draft in the same process |
| `make ui-test CASE=multiline` | Shift+Return inserts a line break at the caret and Return sends |
| `make ui-test CASE=statusLines` | Shift+Return in status posts and private replies |
| `make ui-test CASE=group` | Group details and admin role |
| `make e2e-test CASE=chat` | Switch chats with unsent drafts, send a demo message and verify the composer clears |
| `make e2e-test CASE=pairing` | Live QR generation, reconnect and shutdown in an isolated temporary device store |

Omit `CASE` to run a full suite when requested or releasing. Quit whatsapp-fast before running native UI or chat tests. They use macOS Accessibility to control a dedicated demo process. The pairing test needs a network connection and never scans a code.

`make app` builds an ad hoc signed bundle. Its Quit menu shows the latest release tag and commit distance, or `0.0-<commit count>` before the first tag.

Unaffiliated with WhatsApp or Meta. The jade icon uses the WhatsApp mark with the palette from [signal-fast](https://github.com/schneidermayer/signal-fast).
