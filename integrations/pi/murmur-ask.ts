// Pi extension: when Pi is done, Murmur shows its last message, and your spoken answer becomes the next prompt.
// Copy to ~/.pi/agent/extensions/. Without a Murmur server nothing happens.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const BASE = `${process.env.MURMUR_SERVER_URL ?? "http://127.0.0.1:8765"}/v1/agent/ask`;
const WAIT_SEC = Number(process.env.MURMUR_ASK_WAIT_SEC ?? 300);

async function call(path: string, body?: object, signal?: AbortSignal): Promise<any> {
  const response = await fetch(BASE + path, {
    method: body ? "POST" : "GET",
    headers: { "Content-Type": "application/json" },
    body: body && JSON.stringify(body),
    signal,
  });
  if (!response.ok) throw new Error(`Murmur server: HTTP ${response.status}`);
  return response.json();
}

function lastAssistantText(messages: any[]): string {
  const last = messages.filter((m) => m.role === "assistant").at(-1);
  const parts = Array.isArray(last?.content) ? last.content : [];
  return parts.filter((p: any) => p.type === "text").map((p: any) => p.text).join("\n").trim();
}

export default function (pi: ExtensionAPI) {
  let lastText = "";
  let waiting: AbortController | undefined;
  let asking: Promise<void> | undefined;

  const cancel = () => {
    waiting?.abort();
    waiting = undefined;
  };

  async function ask(message: string, sessionId: string, cwd: string) {
    cancel();
    const controller = new AbortController();
    waiting = controller;
    let id: string | undefined;
    try {
      let question = await call("", {
        agent: "Pi", kind: "stop", message: message.slice(-8000), session_id: sessionId, cwd, timeout_sec: WAIT_SEC,
      });
      id = question.id;
      while (question.status === "pending") {
        if (controller.signal.aborted) break;
        question = await call(`/${id}?wait_sec=20`, undefined, controller.signal);
      }
      if (question.status === "answered" && !controller.signal.aborted) {
        waiting = undefined;
        pi.sendUserMessage(question.reply);
        return;
      }
    } catch {
      // Aborted, or no server: Pi goes on without an answer.
    }
    if (id && controller.signal.aborted) await call(`/${id}/dismiss`, {}).catch(() => {});
  }

  pi.on("agent_end", async (event) => {
    lastText = lastAssistantText(event.messages);
  });
  pi.on("agent_settled", async (event, ctx) => {
    // Only where someone is watching, not in scripts. Not awaited, so you can still type.
    if (event.aborted || !ctx.hasUI || !lastText) return;
    asking = ask(lastText, ctx.sessionManager.getSessionId(), ctx.cwd);
  });
  pi.on("agent_start", async () => cancel());
  pi.on("session_shutdown", async () => {
    cancel();
    await asking;
  });
}
