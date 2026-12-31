# Murmur server

A FastAPI server for one person, next to the Mac app. It transcribes with Cohere Transcribe, on MLX or in the cloud, cleans the text up with an LLM, learns from your corrections and stores murmurs.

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
| `ASR_BACKEND` | `local` (default) or `cloud`, see below |
| `OPENROUTER_API_KEY` or `~/.config/openrouter/key` | Cloud recognition through OpenRouter |
| `COHERE_API_KEY` or `~/.config/cohere/key` | Cloud recognition directly from Cohere |
| `ASR_CLOUD_PROVIDER` | `openrouter` or `cohere`. Default: the first one with a key |
| `PUNCTUATION_STYLE` | `casual` (no final full stop, the default) or `formal` |
| `SPECULATIVE_POLISH` | `1` starts the cleanup at a pause, before you stop recording. Off by default, see below |
| `SPECULATIVE_RISKY_TEXT` | `rerun` (default) never uses an early cleanup for text with numbers, negations or self-corrections; `reuse` allows it |

## Recognise speech in the cloud

The same model, Cohere Transcribe 2, is also available as a service. Use it when the Mac has no Apple silicon or no memory to spare. **Your recordings are then sent to the provider, including the parts recognised while you are still speaking.**

```bash
./murmur-asr cloud     # from the next recording on; also: ./murmur-asr cloud cohere
./murmur-asr local     # back to the model on this Mac
./murmur-asr status
```

Words, cleanup and murmurs work the same. If the provider fails, the model on this Mac takes over for a minute, provided it was downloaded before. Without it the request fails with 503 and the app keeps the recording, so you can transcribe it again from History. Add `?asr_backend=cloud` to a request to try it once without switching. `/health` shows the last error as `asr.cloud_last_error`.

OpenRouter charged $0.000025 per second of audio in December 2026. Text while you speak sends some audio more than once.

## Text while you speak

The app streams each recording to `/v1/live`. At every 0.3 s pause the server recognises what was said since the last fixed part and sends the text back for the recorder panel. A part is fixed once it is 12 s long and followed by a 0.5 s pause. When you stop, the app uploads the whole file as before and the server only recognises what is missing. If anything does not match, it recognises the whole file.

With `SPECULATIVE_POLISH=1`, that pause also starts the cleanup. The result is used only if you said nothing more and the text, cleanup level, punctuation style, dictionary hints and context are unchanged. **Text of a recording you cancel may then already have been sent to the cleanup provider.** Unused results are not stored and nothing is learned from them. After an HTTP 429 there are no early requests for 10 minutes. `/health` shows how many were used and what the others cost.

To check the server or transcribe sensitive audio without leaving any trace (no audio archived, no history/murmur/usage/cache written, nothing enters backup), pass `store=false` as a form field (`-F store=false`), query parameter (`?store=false`), or header (`X-Store: false`). Guest requests never store audio or owner records either.

## Personal words

Both files are git-ignored:

- `lexicon.json` holds words and fixes. Start from `lexicon.example.json`. `owner_only` entries are skipped for requests that an auth middleware of yours marks as guest (`request.state.auth_role = "guest"`).
- `owner_profile.json` describes you: a hint for the cleanup prompt, and how your name and domains are misheard, so "Alex Chen 点 dev" becomes `alexchen.dev`. Start from `owner_profile.example.json`.

## Files

| File | Job |
| --- | --- |
| `server.py` | HTTP API, speech model, cleanup, web page |
| `asr_cloud.py`, `murmur-asr` | Recognition by OpenRouter or Cohere, and the switch for it |
| `live_asr.py` | Pause detection, text while you speak, early cleanup |
| `polish_router.py` | Cleanup requests and retries |
| `adaptive_lexicon.py` | Learns misheard words and finds the relevant ones for each sentence |
| `inline_guard.py` | Rejects cleanups that swallow a sentence |
| `spoken_domains.py`, `owner_profile.py` | Your name and domains |
| `install-service.sh` | Runs the server at login |
| `murmurs_store.py`, `gatekeeper.py` | Murmurs, tags, and what is worth keeping |
| `murmur_export.py` | Markdown, webhook, SSH and local command |
| `murmur_mcp.py`, `murmur-mcp` | MCP server for coding agents, and its installer |
| `agent_ask.py` | Questions from agents, answered by voice |
| `post_transcribe.py` | Your script between cleanup and pasting |
| `peer_sync.py` | Sync with a second server |
| `full_backup.py`, `murmur-backup` | Append-only full backup and verified restore (SSH or local folder) |

## Murmurs export

The [main README](../README.en.md#take-over-your-murmurs) describes the three ways out. Set them in the app, or with these variables. Settings saved in the app win.

| Variable | Use |
| --- | --- |
| `MURMURS_MARKDOWN_DIR`, `MURMURS_MARKDOWN_FILE_MODE` | Folder, and `daily` (default) or `single` |
| `MURMURS_WEBHOOK_URL`, `MURMURS_WEBHOOK_TOKEN` | Address and optional bearer token |
| `HANDOFF_SSH_HOST`, `HANDOFF_COMMAND`, `HANDOFF_SSH_KEY` | Host, command to run there, and key (`~/.ssh/id_ed25519` by default) |
| `HANDOFF_LOCAL_COMMAND` | Command to run on this Mac |

A handoff command gets one JSON object on standard input (`id`, `text`, `raw_verbatim`, `tag`, `ts`, `target`, `dry_run`…). Over SSH, the last line it prints must be JSON with `"ok": true`. A local command only has to exit with 0. Without a command, sending a murmur to your agent uses the webhook, with the event `murmur.handoff`.

A murmur can carry the text you had selected or just copied: send `selection` and `clipboard` with `POST /v1/murmurs` or with the recording. The webhook and the handoff command get them as fields of the same name, and only when they are set.

## MCP: let your agent look things up

```bash
./murmur-mcp install --dry-run   # shows which config files would change
./murmur-mcp install             # Claude Code, Codex, Cursor and Pi, if installed
```

`--client claude` (or `codex`, `cursor`, `pi`) picks one. Your other settings stay as they are, and the old file is kept next to the new one as `*.before-murmur`. Restart the agent afterwards. For another client, use the absolute path of `murmur-mcp` as a stdio server without arguments.

| Tool | Does |
| --- | --- |
| `search_murmurs` | Finds murmurs by words, tag and date |
| `list_recent_dictations` | Lists what you dictated lately, or searches it |
| `get_murmur` | One murmur with all details |
| `learn_lexicon` | Teaches a misheard word, like `POST /v1/lexicon/learn` |

**What a tool returns goes to your agent's model provider.** That includes everything you dictated recently, in any app.

## Your own script before pasting

Put an executable at `~/.config/murmur/hooks/post-transcribe`. It runs after each recording this server transcribes, once the text is cleaned up. Without that file nothing runs. It gets one JSON object on standard input:

```json
{
  "text": "cleaned-up text", "raw_text": "recognised speech", "mode": "dictation", "polish_mode": "light",
  "app": "Terminal", "app_bundle": "com.apple.Terminal", "window_title": null,
  "selection": null, "clipboard": null, "language": "zh", "store": true
}
```

`selection` and `clipboard` are what the app attached, if the user turned that on. They also help clean-up to spell names and code. `mode` is `dictation` or `murmur`. `store` is false for test requests that should leave no trace. Print the new text, or JSON with `text`, `route` or both:

| `route` | Effect |
| --- | --- |
| `paste` | As usual (default) |
| `murmur` | Saves it as a murmur; the app should not paste it |
| `none` | Your script took care of it; the app should not paste it |

If the script fails, prints nothing or takes longer than 15 s, the original text is used. The transcription response then has `hook`: `{"route", "changed", "ms", "error"}`. A client that sees `hook` must not run the script again. If the text was changed, the history also keeps `text_before_hook`.

## Agents that ask you

An agent posts a question, the app shows it, and your spoken answer goes back. [integrations](../integrations/README.md) has ready-made hooks for Claude Code and Pi.

| Request | Who | Does |
| --- | --- | --- |
| `POST /v1/agent/ask` | Agent | Asks. `message` is required; `kind` (`question`, `stop`, `permission`, `notification`), `agent`, `title`, `session_id`, `cwd`, `tool_name`, `timeout_sec` (300, at most 3600) and `wait_sec` are optional |
| `GET /v1/agent/ask/{id}?wait_sec=20` | Agent | Waits up to 25 s for the answer. Repeat while `status` is `pending` |
| `GET /v1/agent/ask?after=REVISION&wait_sec=20` | App | Open questions, oldest first, and `revision`. With `after`, returns as soon as something changes |
| `POST /v1/agent/ask/{id}/reply` | App | Answers with `text`, or `decision` (`allow`, `deny`) from a button |
| `POST /v1/agent/ask/{id}/dismiss` | Both | Closes it without an answer |

A question looks like this, and `status` is `pending`, `answered`, `dismissed` or `expired`:

```json
{
  "id": "ask_…", "status": "answered", "kind": "permission", "agent": "Claude Code", "title": "Allow Bash?",
  "message": "make test", "tool_name": "Bash", "session_id": "…", "cwd": "/Users/me/app",
  "created_at": 1798222324.8, "expires_at": 1798222444.8, "closed_at": 1798222330.1, "reply": "可以", "decision": "allow"
}
```

- Times are Unix seconds. Only the first answer counts; later ones get HTTP 409.
- `decision` is set for permissions only. A spoken answer allows only if it is a plain yes, such as “可以” or “go ahead”. Everything else denies, and the agent gets your words.
- Nobody waits for the answer to a `notification`.
- A new `question` or `stop` closes the previous one of the same `session_id`.
- Requests with an `Origin` header get HTTP 403, so no web page can answer for you.
- Questions are stored in the server's database and deleted after 7 days.

## Second server

An iPhone cannot reach `127.0.0.1`. If you run another copy on an always-on Mac behind an authenticating proxy, set `PEER_SYNC_URL` and `PEER_SYNC_TOKEN_FILE` here. This server then pulls the iPhone captures and pushes your lexicon. `PEER_SYNC_URL` can list several servers, separated by spaces: each one keeps its own position, and an offline one does not hold up the others.

## Full backup (opt-in)

Disabled by default. When enabled in **Settings → Backup** or via `./murmur-backup configure`, the server backs up raw recordings, consistent SQLite snapshots (`personal-input.sqlite`, `adaptive_lexicon.sqlite`, and the Mac app's SwiftData stores), personal dictionary/lexicon files, and sanitized settings (API keys, bearer tokens, and auth headers are stripped) to an SSH target or a local/external folder.

- **One-way and append-only**: local deletions or cleanup never delete backed-up audio or past snapshots.
- **Resumable and verified**: audio transfers in verified batches with `rsync --partial`, and every batch and snapshot is checked by file count, SHA-256, and SQLite `PRAGMA integrity_check`.
- **Private permissions**: backup directories use `0700` and backup files use `0600`.

```bash
./murmur-backup inventory              # read-only inventory of local recordings, DBs and cleanup settings
./murmur-backup test                   # test target connectivity, permissions and free space
./murmur-backup run                    # run backfill / incremental backup now
./murmur-backup verify                 # verify remote counts, SHA-256 hashes, SQLite integrity and 0700/0600 perms
./murmur-backup restore --from ~/murmur-backups/<device> --to ~/murmur-restore
./murmur-backup restore --ssh-host user@vps --remote-dir ~/murmur-backups --device-id <device> --to ~/murmur-restore
```
