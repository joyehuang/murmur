<div align="center">
  <img src="Murmur/Assets.xcassets/AppIcon.appiconset/256-mac.png" width="140" alt="Murmur icon" />
  <h1>Murmur</h1>
  <p>Hold a key, speak, and get clean text at your cursor. Say something to nobody, and it is kept as a murmur.</p>
  <p><a href="https://murmur.joyehuang.dev">murmur.joyehuang.dev</a> · <a href="AGENT_INSTALL.md">Install with an Agent</a> · <a href="README.md">简体中文</a></p>
</div>

Murmur is a macOS dictation app with an optional local server. It is tuned for people who mix Chinese and English while they speak.

- **Dictate anywhere.** One shortcut starts recording, and the text is pasted into the app you are using.
- **Run speech recognition on your Mac.** Use Whisper, Parakeet and other local models in the app, or Cohere Transcribe on MLX through the bundled server. Cloud providers work with your own API key.
- **Clean up with an LLM.** Filler words, homophones and punctuation are fixed. Casual style leaves out the final full stop.
- **Teach it by editing.** When you correct pasted text, the server learns the misheard word and suggests it next time.
- **Keep your murmurs.** Stray thoughts are saved, tagged and searchable, and can go to Markdown, a webhook or [your own agent](#take-over-your-murmurs).
- **Dictate over speakers.** Echo cancellation removes what your Mac is playing from your voice.

There is no account, licence key, telemetry or update check.

## Requirements

- Apple silicon Mac with macOS 15 or later. There is no Windows version, but [ports are welcome](README.md#windows)
- Xcode with Swift 6.2 or later, Git and CMake, to build
- Python 3.13, for the optional server

## Build and run

### Install with an Agent

Paste this into Claude Code, Codex, Cursor, or Pi. It follows [AGENT_INSTALL.md](AGENT_INSTALL.md) to run pre-flight checks, build the app and optional server, and pause whenever a macOS permission prompt needs your click:

```text
Install and verify Murmur on this Mac by following https://raw.githubusercontent.com/joyehuang/murmur/main/AGENT_INSTALL.md. Pause and tell me whenever a macOS permission prompt, API key, or manual step needs my input.
```

### Build manually

```bash
git clone https://github.com/joyehuang/murmur.git
cd murmur
make local
open ~/Downloads/Murmur.app
```

The first build also compiles whisper.cpp and takes a while. See [BUILDING.md](BUILDING.md) for signing, your own bundle ID and Xcode.

On first launch, a short setup asks for the permissions, helps you choose a speech model on your Mac or in the cloud, and lets you try dictation and murmurs. You can skip it, and open it again under **Settings → Setup Guide**. Screen recording is optional and only adds context.

## Run the server (optional)

The app works without it. The server adds Cohere Transcribe, the self-learning dictionary, murmurs picked out of your dictation and iPhone captures.

```bash
cd server
python3.13 -m venv .venv
.venv/bin/pip install -r requirements.txt
cp .env.example .env    # add POLISH_API_KEY to turn on cleanup
./run.sh                # or ./install-service.sh to start it at every login
```

Then open the setup guide in Murmur and choose **Murmur server on this Mac**. Keep port 8765, because the app looks for the server there. The speech model is downloaded from Hugging Face the first time it is needed.

[server/README.md](server/README.md) covers personal words, murmurs export and a second server for iPhone captures.

## Take over your murmurs

Murmurs are always saved in SQLite on your Mac. Nothing else is needed. To use them elsewhere, open **Settings → Murmurs & Integrations** and turn on any of these:

| Way out | Good for | Needs the server | When it runs |
| --- | --- | --- | --- |
| **Markdown folder** | Obsidian or any notes folder. One file per day (`2026-12-25.md`) or one `murmurs.md` | No | Every new murmur |
| **Webhook** | n8n, Zapier or your own API. HTTP POST with JSON, an optional bearer token and custom headers | No | Every new murmur |
| **SSH or local command** | Your own agent, on this Mac or another machine | Yes | When you send a murmur to your agent |

The webhook receives this body. Any 2xx reply counts as delivered:

```json
{
  "id": "m_20261225_143200_a1b2",
  "text": "Try a weekly digest of my notes",
  "created_at": "2026-12-25T14:32:00+11:00",
  "device": "mac",
  "tag": "想法",
  "tags": ["想法"],
  "source": "voice",
  "active_app": "Notes",
  "event": "murmur.created"
}
```

Tags are `想法` (idea), `待办` (to-do), `疑问` (question), `情绪` (mood) and `日常` (note).

A command gets one JSON object on standard input. This one, saved as `~/bin/murmur-ingest.py`, is enough to start with:

```python
#!/usr/bin/env python3
import json, pathlib, sys

murmur = json.load(sys.stdin)
if not murmur.get("dry_run"):  # "Test Connection" sends dry_run
    with open(pathlib.Path.home() / "murmurs-inbox.txt", "a") as inbox:
        inbox.write(murmur["text"] + "\n")
print(json.dumps({"ok": True}))
```

Enter `python3 ~/bin/murmur-ingest.py` as the command. For SSH, also enter `user@host`; the login must work with a key and no password. Use **Send Test** and **Test Connection** to check your setup. The same options can be set on the server with [environment variables](server/README.md#murmurs-export).

**Your agent can look things up itself.** Run `./murmur-mcp install` in `server`, and Claude Code, Codex, Cursor and Pi can search your murmurs, list recent dictations and teach Murmur words over [MCP](server/README.md#mcp-let-your-agent-look-things-up). `--dry-run` shows which files would change.

You can also [run your own script before pasting](server/README.md#your-own-script-before-pasting), or [let agents ask you](integrations/README.md): when an agent is done or needs a permission, its question appears at the top of the screen, and you hold your recording shortcut and speak the answer. The panel never speaks and never takes the focus.

So that your agent knows what "this" is in "look into this error", turn on **Attach Selected and Copied Text** in **Settings → Context & Agents** (off by default). The text you have selected, and what you copied up to 3 seconds before or while speaking, then helps with spelling and is saved and sent along with murmurs.

## How it fits together

```text
 Murmur.app (Swift)                              server/ (Python, optional, 127.0.0.1:8765)
 ┌──────────────────────────────┐                ┌───────────────────────────────────────┐
 │ shortcut → record → cancel   │   WAV + app    │ Cohere Transcribe (MLX)               │
 │ echo → transcribe ───────────┼───────────────▶│  → dictionary fixes → LLM cleanup     │
 │   ├ local model              │◀───────────────┼─ text                                 │
 │   ├ cloud provider           │                │                                       │
 │   └ server                   │   your edits   │ adaptive lexicon (SQLite)             │
 │ → LLM cleanup → paste ───────┼───────────────▶│                                       │
 │ Murmurs, History, Dictionary │◀──────────────▶│ murmurs store and gatekeeper          │
 └──────────────────────────────┘                └───────────────────────────────────────┘
```

| Path | What is there |
| --- | --- |
| `Murmur/App` | App entry, menu bar, navigation, app defaults |
| `Murmur/Features` | One folder per feature: Recording, Murmurs, Dictionary, Modes, History… |
| `Murmur/Infrastructure` | Audio capture and echo cancellation, providers, storage, Keychain |
| `RefineXPC`, `Shared` | Separate process that runs the on-device cleanup model |
| `Config` | Bundle ID, data folder and team |
| `server` | Speech, cleanup, lexicon and murmurs API, and MCP |
| `integrations` | Sample hooks for Claude Code and Pi |

## Privacy

- Recordings, history and murmurs are saved in `~/Library/Application Support` on your Mac first, with or without the server. The server writes to `~/personal-input`.
- Audio leaves your Mac only if you choose a cloud speech provider in the app, or run `murmur-asr cloud` for the server.
- Text leaves your Mac if you turn on a cloud LLM, in the app or with `POLISH_API_KEY` on the server.
- With `SPECULATIVE_POLISH=1` on the server (off by default), text is sent for cleanup at pauses, so a recording you cancel may already have left your Mac.
- Murmurs leave your Mac if you turn on a webhook or SSH handoff. A webhook token is also saved in `~/personal-input/settings.json` when the server runs.
- If you install the MCP server, the murmurs and dictations your agent looks up go to its model provider.
- Selected and copied text is not attached unless you turn it on. It then goes to the cleanup provider with your dictation, and is stored and sent along with murmurs. Password fields and clipboard contents marked as private are never read.
- API keys are stored in the Keychain. `make local` builds keep them in a file only you can read, because the Keychain needs a paid signing identity.
- The server has no login and listens on `127.0.0.1` only. Put authentication in front of it before you expose it.

## Credits and licence

Murmur is a modified version of [VoiceInk](https://github.com/Beingpax/VoiceInk) by Prakash Joshi Pax, forked at commit `5cf884d` in December 2026. It is an independent project: VoiceInk's author does not endorse or support it, so please report problems here.

Murmur is licensed under the [GNU General Public License v3.0](LICENSE), like VoiceInk. [NOTICE.md](NOTICE.md) lists what was changed and the third-party components.
