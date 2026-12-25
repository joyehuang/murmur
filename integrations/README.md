# Agent hooks

When your coding agent is done or needs a permission, these hooks ask you through the [Murmur server](../server/README.md#agents-that-ask-you) and hand your spoken answer back. The question appears at the top of the screen: hold your recording shortcut and speak. **Allow** and **Deny** are buttons too, and **Paste Instead** turns the recording back into a normal dictation. You can switch the panel off in **Settings → Context & Agents**.

Without the server, without an answer, or if you type instead, the agent goes on as usual.

**Your agent acts on what Murmur understood.** For a permission, only a plain yes allows; anything else denies and passes your words on.

## Claude Code

Copy the parts you want from [settings.example.json](claude-code/settings.example.json) into `hooks` in `~/.claude/settings.json`, and correct the path to `murmur-ask`.

| Event | What happens |
| --- | --- |
| `Stop` | Shows Claude's last message. Claude continues with your answer. Meanwhile the terminal waits; press Esc to type instead |
| `PermissionRequest` | Shows the command. The dialog in the terminal stays usable, and whichever answer comes first counts |
| `Notification` | Only shows the message; Claude Code takes no answer to these |

It waits 120 s. To change that, set `MURMUR_ASK_WAIT_SEC` and keep the hook's `timeout` above it.

## Pi

```bash
cp pi/murmur-ask.ts ~/.pi/agent/extensions/
```

When Pi is done, your answer becomes the next prompt. You can type at any time, which closes the question. It waits 300 s (`MURMUR_ASK_WAIT_SEC`).

## Another agent

One request is enough to try it:

```bash
curl http://127.0.0.1:8765/v1/agent/ask -d '{"agent": "my-script", "message": "Deploy now?", "wait_sec": 25}'
```
