# Murmur server

A FastAPI server for one person, next to the Mac app. It transcribes with Cohere Transcribe on MLX, cleans the text up with an LLM, learns from your corrections and stores murmurs.

Setup is in the [main README](../README.en.md#run-the-server-optional). Open http://127.0.0.1:8765 for the status page.

## Run it at login

`./install-service.sh` installs a LaunchAgent that starts the server at login, starts it again if it stops, and allows 8192 open files. `./install-service.sh remove` undoes this. Murmur finds the service by its port, tells you why the server can't be reached, and can start it again.

`/health` shows `open_files` and `open_files_limit`.

## Settings

All settings are environment variables; [.env.example](.env.example) lists the usual ones. Without any API key, transcription and murmurs still work, but text is not cleaned up and murmurs are sorted by simple rules.

| Variable | Use |
| --- | --- |
| `POLISH_API_KEY` or `~/.config/deepseek/key` | Cleanup model, DeepSeek by default |
| `GEMINI_API_KEY` or `~/.config/gemini-decision/api_key` | Optional classifier that tells thoughts from commands |
| `PUNCTUATION_STYLE` | `casual` (no final full stop, the default) or `formal` |
| `SPECULATIVE_POLISH` | `1` starts the cleanup at a pause, before you stop recording. Off by default, see below |
| `SPECULATIVE_RISKY_TEXT` | `rerun` (default) never uses an early cleanup for text with numbers, negations or self-corrections; `reuse` allows it |

## Text while you speak

The app streams each recording to `/v1/live`. At every 0.3 s pause the server recognises what was said since the last fixed part and sends the text back for the recorder panel. A part is fixed once it is 12 s long and followed by a 0.5 s pause. When you stop, the app uploads the whole file as before and the server only recognises what is missing. If anything does not match, it recognises the whole file.

With `SPECULATIVE_POLISH=1`, that pause also starts the cleanup. The result is used only if you said nothing more and the text, cleanup level, punctuation style, dictionary hints and context are unchanged. **Text of a recording you cancel may then already have been sent to the cleanup provider.** Unused results are not stored and nothing is learned from them. After an HTTP 429 there are no early requests for 10 minutes. `/health` shows how many were used and what the others cost.

To check the server without leaving a trace in your history, send `store=false`.

## Personal words

Both files are git-ignored:

- `lexicon.json` holds words and fixes. Start from `lexicon.example.json`. `owner_only` entries are skipped for requests that an auth middleware of yours marks as guest (`request.state.auth_role = "guest"`).
- `owner_profile.json` describes you: a hint for the cleanup prompt, and how your name and domains are misheard, so "Alex Chen 点 dev" becomes `alexchen.dev`. Start from `owner_profile.example.json`.

## Files

| File | Job |
| --- | --- |
| `server.py` | HTTP API, speech model, cleanup, web page |
| `live_asr.py` | Pause detection, text while you speak, early cleanup |
| `polish_router.py` | Cleanup requests and retries |
| `adaptive_lexicon.py` | Learns misheard words and finds the relevant ones for each sentence |
| `inline_guard.py` | Rejects cleanups that swallow a sentence |
| `spoken_domains.py`, `owner_profile.py` | Your name and domains |
| `install-service.sh` | Runs the server at login |
| `murmurs_store.py`, `gatekeeper.py` | Murmurs, tags, and what is worth keeping |
| `murmur_export.py` | Markdown, webhook, SSH and local command |
| `peer_sync.py` | Sync with a second server |

## Murmurs export

The [main README](../README.en.md#take-over-your-murmurs) describes the three ways out. Set them in the app, or with these variables. Settings saved in the app win.

| Variable | Use |
| --- | --- |
| `MURMURS_MARKDOWN_DIR`, `MURMURS_MARKDOWN_FILE_MODE` | Folder, and `daily` (default) or `single` |
| `MURMURS_WEBHOOK_URL`, `MURMURS_WEBHOOK_TOKEN` | Address and optional bearer token |
| `HANDOFF_SSH_HOST`, `HANDOFF_COMMAND`, `HANDOFF_SSH_KEY` | Host, command to run there, and key (`~/.ssh/id_ed25519` by default) |
| `HANDOFF_LOCAL_COMMAND` | Command to run on this Mac |

A handoff command gets one JSON object on standard input (`id`, `text`, `raw_verbatim`, `tag`, `ts`, `target`, `dry_run`…). Over SSH, the last line it prints must be JSON with `"ok": true`. A local command only has to exit with 0. Without a command, sending a murmur to your agent uses the webhook, with the event `murmur.handoff`.

## Second server

An iPhone cannot reach `127.0.0.1`. If you run another copy on an always-on Mac behind an authenticating proxy, set `PEER_SYNC_URL` and `PEER_SYNC_TOKEN_FILE` here. This server then pulls the iPhone captures and pushes your lexicon.
