# Installing Murmur — Agent Runbook

This guide is written for Coding Agents (Claude Code, Codex, Cursor, Pi, etc.) installing [Murmur](https://github.com/joyehuang/murmur) on a user's Mac.

Murmur consists of two parts:
1. **`Murmur.app`** (required) — native macOS Swift/SwiftUI app built from source with `make local`.
2. **`server/`** (optional, recommended) — local Python/FastAPI service on `127.0.0.1:8765` that adds Cohere Transcribe 2.0 on MLX, `gemini-decision-2` cleanup routing, a self-learning dictionary, automatic murmur capture, and local/SSH agent handoff.

## Operating Rules for the Agent

- **Never fabricate commands, Homebrew casks/formulas, or installer URLs.** There is no prebuilt binary or `brew install murmur` cask yet; Murmur is built from source.
- **Never stop, kill, or overwrite an existing Murmur server (`127.0.0.1:8765`), running `Murmur.app`, or user files** (`server/.env`, `Config/Local.xcconfig`, `server/lexicon.json`, `server/owner_profile.json`) without asking the user first.
- **Stop at Human-in-the-Loop checkpoints.** macOS privacy permissions (Microphone, Accessibility / System & App Protection Override, optional Screen Recording), API keys, and first dictation test require the human user. Never attempt to bypass macOS TCC or UI prompts.
- **Confirm scope upfront** if the user did not specify:
  1. Target clone directory (default: `~/murmur`, or reuse the current directory if already inside a `murmur` clone).
  2. Whether to install **App + Local Server** (recommended) or **App only** (uses built-in Whisper/Parakeet models or cloud APIs).

---

## 1. Pre-flight Checks

Run all checks before cloning or building. If any hard requirement fails, stop and report the exact blocker to the user.

### 1.1 Apple Silicon and macOS 15+ (Hard Requirement)

```bash
uname -s && uname -m && sw_vers -productVersion
```

- **Expected:**
  - `Darwin`
  - `arm64` (Apple Silicon only; Intel Macs, Linux, and Windows are not supported)
  - macOS `15.0` or later
- **If it fails:** Stop and explain that Murmur requires an Apple Silicon Mac running macOS 15 or later.

### 1.2 Build Toolchain (Hard Requirement for `Murmur.app`)

```bash
git --version
xcodebuild -version
swift --version
cmake --version
```

- **Expected:**
  - `git` installed
  - Full Xcode installed (`xcodebuild` reports Xcode version, not a CommandLineTools error)
  - Swift `6.2` or later
  - `cmake` installed (required by `whisper.cpp/build-xcframework.sh` during `make local`)
- **If `cmake` is missing:** Ask the user before installing, or run `brew install cmake` if Homebrew is available and permitted.
- **If `xcodebuild` errors with `requires Xcode`:** Ask the user to install full Xcode from the App Store and run `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` (requires human `sudo`).

### 1.3 Code-Signing Identities (Informational)

```bash
security find-identity -v -p codesigning
```

`make local` automatically selects the first available signing identity in this order:
1. `LOCAL_CODESIGN_IDENTITY="<SHA or name>"` if explicitly passed (`-` forces ad-hoc)
2. A self-signed certificate named `"Murmur Local Signer"` in Keychain Access
3. A single `"Apple Development: ..."` identity (if exactly one exists)
4. Ad-hoc signing (`-`) — works without an Apple Developer account, but macOS privacy permissions will need re-approval after future rebuilds.

No action is required here unless multiple `"Apple Development"` identities exist and the user wants to pin one via `LOCAL_CODESIGN_IDENTITY`.

### 1.4 Python 3.13 & Port `8765` (Only if Installing the Optional Local Server)

```bash
python3.13 --version
lsof -nP -iTCP:8765 -sTCP:LISTEN || true
```

- **Expected:**
  - `Python 3.13.x` (if missing, install via `brew install python@3.13` with user approval, or skip the local server and install the App only).
  - Empty `lsof` output (port `8765` is free).
- **If port `8765` is already listening:** Probe it read-only first:
  ```bash
  curl -sS --max-time 2 http://127.0.0.1:8765/health || true
  ```
  - If it returns JSON containing `"ok": true`, a Murmur server is already running — **do not kill or reinstall it** unless the user explicitly asks to upgrade/restart it.
  - If another process occupies port `8765`, report the process from `lsof` and ask the user how to proceed (the Mac app expects the local server on port `8765`).

---

## 2. Clone and Build `Murmur.app`

### 2.1 Clone Repository (or Reuse Existing Clone)

```bash
git clone https://github.com/joyehuang/murmur.git ~/murmur
cd ~/murmur
```

*(If already inside a local `murmur` clone, stay in that directory instead of cloning again.)*

### 2.2 Verify Prerequisites with `Makefile`

```bash
make check
```

- **Expected output:** `Prerequisites OK`

### 2.3 Build Release `Murmur.app`

```bash
make local
```

- **What this does:**
  1. Clones `ggerganov/whisper.cpp` at the pinned commit into `~/Murmur-Dependencies/whisper.cpp` and builds `whisper.xcframework` once (subsequent builds skip this step).
  2. Builds the `Murmur` Release scheme into `.local-build` using `LocalBuild.xcconfig` and `Murmur/Murmur.local.entitlements`.
  3. Copies the bundle to `~/Downloads/Murmur.app` and clears extended attributes (`xattr -cr ~/Downloads/Murmur.app`).
- **Timeout note:** The first build compiles `whisper.cpp` and can take 5–15 minutes. Use a generous command timeout and do not interrupt it prematurely.
- **Expected output tail:**
  ```text
  Build complete! App saved to: ~/Downloads/Murmur.app
  Run with: open ~/Downloads/Murmur.app
  ```
- **Verify the built bundle:**
  ```bash
  test -d ~/Downloads/Murmur.app && codesign -dv ~/Downloads/Murmur.app 2>&1 | head -n 5
  ```
- **Troubleshooting:**
  - `cmake: command not found` during `whisper.cpp` build → install CMake (`brew install cmake`) and re-run `make local`.
  - Signing failure with an expired/untrusted certificate → retry with ad-hoc signing: `LOCAL_CODESIGN_IDENTITY=- make local`.
  - Note on local builds: API keys entered in the app are stored in a private `0600` file under `~/Library/Application Support/Murmur` (instead of Keychain), and there are no automatic updates.

> **Tip:** If you are also installing the optional local server, complete **Section 3** *before* launching `Murmur.app` so the Setup Guide automatically detects the online server at `127.0.0.1:8765`.

---

## 3. Set Up the Optional Local Server (`server/`)

Skip this section if the user chose **App only**.

### 3.1 Create Virtual Environment and Install Dependencies

```bash
cd server
python3.13 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

- **Expected:** `.venv/bin/uvicorn` exists and `pip install` finishes with exit code `0`.

### 3.2 Initialize `.env` (Non-Destructive)

```bash
test -f .env || cp .env.example .env
```

Every variable in `server/.env` is optional (and `.env` is git-ignored):

| Variable | Purpose |
| --- | --- |
| `POLISH_API_KEY` | Enables LLM text cleanup (DeepSeek by default; set `POLISH_API_URL` for any OpenAI-compatible chat endpoint). |
| `GEMINI_API_KEY` | Enables `gemini-decision-2` cleanup-level routing and murmur gatekeeper. |

- Without either key, local speech recognition and murmurs still work (raw transcript + local rules).
- **Do not write or commit secrets without explicit user instruction.** If the user wants cloud cleanup or Decision Model routing enabled, tell them they can add `POLISH_API_KEY` / `GEMINI_API_KEY` to `server/.env` and restart the service.

### 3.3 Start the Server

**Option A — Run automatically at login via LaunchAgent (recommended):**

```bash
./install-service.sh
```

- **Expected output:**
  ```text
  Started app.murmur.server on http://127.0.0.1:8765 (log: ~/Library/Logs/murmur-server.log)
  ```
- This writes `~/Library/LaunchAgents/app.murmur.server.plist`, raises the open-file limit to `8192` (soft) / `16384` (hard), and binds `127.0.0.1:8765` only.
- To uninstall later: `./install-service.sh remove`.

**Option B — Temporary foreground run (no LaunchAgent):**

```bash
./run.sh
```

### 3.4 Verify Server Health

Give uvicorn a few seconds to start, then check `/health`:

```bash
for i in $(seq 1 15); do
  if curl -fsS http://127.0.0.1:8765/health; then
    echo ""
    break
  fi
  sleep 1
done
```

- **Expected:** HTTP `200` JSON with:
  - `"ok": true`
  - `"open_files_limit": 8192` (when started via `./install-service.sh` or `./run.sh`)
  - `"asr"` status object (the 6-bit Cohere Transcribe 2.0 MLX model downloads from Hugging Face on first use/prewarm)
  - `"polish_key_configured"` and `"gatekeeper_decision_key_configured"` matching `server/.env`
- **If `/health` does not respond after 15 seconds:** Inspect `tail -n 60 ~/Library/Logs/murmur-server.log` and report the exact error.

---

## 4. Launch App & Human-in-the-Loop Checkpoints

Launch the built app:

```bash
open ~/Downloads/Murmur.app
```

### STOP HERE — Hand Over to the Human User

The remaining onboarding steps require macOS privacy prompts, personal preferences, and a real microphone test. **Do not attempt to automate System Settings or click macOS permission dialogs.**

Tell the user Murmur is now open and walk them through the 4-step Setup Guide:

1. **Permissions (Step 1 of Setup Guide)**
   - **Microphone (Required):** Click **Allow** in the Setup Guide and approve the macOS prompt.
   - **Accessibility / System Control (Required):** Needed for the global recording shortcut and pasting text into other apps. The System Settings pane name depends on macOS version:
     - **macOS 15–26:** *System Settings → Privacy & Security → Accessibility* — enable **Murmur**.
     - **macOS 27.0–27.2:** *System Settings → Privacy & Security → Device Control and Data Access* — enable **Murmur**.
     - **macOS 27.3+:** *System Settings → Privacy & Security → System & App Protection Override* — macOS does not show a prompt or auto-add Murmur; click **`+`** to add `Murmur.app` and select **Override System Protections** (full access; "Choose Apps" is not enough).
     - *(Direct pane URL if needed: `open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"`)*
     - **Rebuild note:** If built with ad-hoc signing (`-`) or after changing the signing identity, System Settings may still display the switch as on while macOS rejects access. Toggle Murmur off and on again (or remove it with `-` and add it back).
   - **Screen Recording (Optional):** Lets Murmur read visible window text on-device to improve accuracy on code symbols and names. Enabling it requires clicking **Restart Murmur** in the Setup Guide.
2. **Choose a Speech Model (Step 2)**
   - If the local server is running, select **Murmur server on this Mac** (port `8765`; Cohere Transcribe downloads from Hugging Face on first use).
   - Otherwise pick a built-in local model (Whisper / Parakeet) or a cloud speech provider with your own API key.
3. **Clean Up Your Text (Step 3, Optional)**
   - Configure an LLM cleanup provider in the app, or skip if using `POLISH_API_KEY` on the local server.
4. **Try It (Step 4)**
   - Press **Right Option** (default shortcut: tap to toggle, or hold while speaking) and dictate a sentence into the test field.
   - Click the **bubble** icon during recording to capture a murmur without pasting at the cursor.
   - *(This guide can be reopened anytime under **Settings → Setup Guide**.)*

---

## 5. Post-Install Verification & Optional Agent Integration

Once the user confirms onboarding is complete, verify the running state:

```bash
pgrep -fl Murmur
curl -fsS http://127.0.0.1:8765/health   # if the local server was installed
```

*(Optional test suites from `BUILDING.md`, if the user asks to run tests:)*

```bash
# Server tests (non-destructive; uses pytest in server/.venv)
cd server && .venv/bin/pip install -r requirements-dev.txt && .venv/bin/python -m pytest
```

### Connect Murmur Back to the User's Agent (Optional)

Only configure these if the user asks to wire murmurs into their own Agent. Settings can be configured in the app under **Settings → Murmurs & Integrations** (takes precedence) or via `server/.env` (see [server/README.md](server/README.md#murmurs-export)).

1. **Webhook (no server required — fires on every new murmur)**
   - Configure the Webhook URL (plus optional Bearer Token and custom headers) in **Settings → Murmurs & Integrations**, or set `MURMURS_WEBHOOK_URL` and `MURMURS_WEBHOOK_TOKEN` in `server/.env`.
   - Murmur sends an HTTP `POST` with `application/json`:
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
       "event": "murmur.created",
       "selection": "TypeError: x is undefined",
       "clipboard": "https://example.com/issues/42"
     }
     ```
   - `selection` and `clipboard` are present only if the user turned on **Settings → Context & Agents → Attach Selected and Copied Text** (off by default) and there was something to attach. This sends more text to the cleanup provider and the webhook, so ask before suggesting it.
   - Any `2xx` response counts as delivered. Verify with **Send Test** in Settings.

2. **Markdown Folder (no server required — fires on every new murmur)**
   - Point to any local folder (e.g. an Obsidian vault) in Settings, or set `MURMURS_MARKDOWN_DIR` and `MURMURS_MARKDOWN_FILE_MODE=daily` (or `single`).

3. **Local Command or SSH Handoff (requires local server — fires when user clicks Send to Agent)**
   - Configure in Settings or via `HANDOFF_LOCAL_COMMAND` (local) or `HANDOFF_SSH_HOST`, `HANDOFF_COMMAND`, and `HANDOFF_SSH_KEY` (SSH, key-based passwordless login).
   - The command receives one JSON object on `stdin` (`id`, `text`, `raw_verbatim`, `tag`, `ts`, `target`, `dry_run`, …). Handle `"dry_run": true` cleanly for **Test Connection**. Over SSH, the last line printed to `stdout` must be JSON containing `"ok": true`; local commands only need exit code `0`.

4. **Teach Murmur Back from Your Agent (requires local server)**
   - Whenever your Agent spots a recurring misheard term, feed the correction directly into the local adaptive lexicon:
     ```bash
     curl -fsS http://127.0.0.1:8765/v1/lexicon/learn \
       -H 'Content-Type: application/json' \
       -d '{"wrong": "REPL", "right": "repo"}'
     ```

5. **MCP: Let Your Agent Search Murmurs and Dictations (requires local server)**
   ```bash
   cd ~/murmur/server
   ./murmur-mcp install --dry-run   # shows which config files would change; show this to the user first
   ./murmur-mcp install             # Claude Code, Codex, Cursor and Pi, if installed
   ```
   - The old file is kept next to the new one as `*.before-murmur`. Restart the agent afterwards.
   - Tell the user before installing: what the agent looks up, including recent dictations from any app, goes to its model provider.

6. **Script Before Pasting (requires local server)**
   - Put an executable at `~/.config/murmur/hooks/post-transcribe` and run `chmod +x` on it. It gets one JSON object on `stdin` and prints the new text, or JSON with `text` and `route` (`paste`, `murmur` or `none`). Format: [server/README.md](server/README.md#your-own-script-before-pasting).
   - Verify: `curl -fsS http://127.0.0.1:8765/health` shows `"post_transcribe_hook": true`.
   - It runs on every dictation. Never replace an existing script without asking.

7. **Ask the User by Voice (requires local server and the app)**
   - When the agent is done or needs a permission, Murmur shows its question at the top of the screen. The user holds the recording shortcut and speaks; the agent gets the text.
   - **Claude Code:** merge the hooks the user wants from [integrations/claude-code/settings.example.json](integrations/claude-code/settings.example.json) into `hooks` in `~/.claude/settings.json`, and use the absolute path of `integrations/claude-code/murmur-ask`. With the `Stop` hook the terminal waits up to 120 s for an answer, so ask which events the user wants.
   - **Pi:** `cp integrations/pi/murmur-ask.ts ~/.pi/agent/extensions/`
   - **Any other agent, and a quick test:**
     ```bash
     curl -sS http://127.0.0.1:8765/v1/agent/ask \
       -d '{"agent": "setup", "message": "Can you see this question?", "wait_sec": 25}'
     ```
     The answer is in `reply` once `status` is `answered`. If nothing appears, check **Settings → Context & Agents → Answer Agents by Voice**.

### Security & Privacy Reminders

- The local server has **no built-in authentication** and binds strictly to `127.0.0.1:8765`. Never expose port `8765` externally without an authenticating proxy in front of it.
- Keep `server/.env`, `Config/Local.xcconfig`, `server/lexicon.json`, and `server/owner_profile.json` untracked (all are in `.gitignore`).
