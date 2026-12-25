#!/usr/bin/env python3
"""Global Murmurs Intake Gatekeeper (`gatekeeper.py`).

Multi-source semantic gatekeeper designed for zero-blocking async filtering of
incoming personal utterances/messages (Murmur dictation, future Gmail/chat/etc.).

Primary engine: Google Gemini Decision API (`gemini-decision-2`, output_tokens=0, ~200-350ms).
Fallback 1: DeepSeek Flash non-thinking JSON classifier (if Decision API unavailable).
Fallback 2: Deterministic local heuristic rules (if completely offline).
"""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import threading
import time
from pathlib import Path
from typing import Any

import requests

CANONICAL_CATEGORIES = ("想法", "待办", "情绪", "疑问", "日常")

DECISION_API_URL = os.environ.get(
    "GEMINI_DECISION_API_URL",
    "https://generativelanguage.googleapis.com/v1beta/decisions",
)
DECISION_MODEL = os.environ.get("GEMINI_DECISION_MODEL", "gemini-decision-2")
DECISION_KEY_FILE = Path(
    os.environ.get(
        "GEMINI_DECISION_KEY_FILE",
        str(Path.home() / ".config/gemini-decision/api_key"),
    )
)
DECISION_TIMEOUT_SEC = float(os.environ.get("GEMINI_DECISION_TIMEOUT_SEC", "4.0"))

DEEPSEEK_API_URL = os.environ.get(
    "POLISH_API_URL", "https://api.deepseek.com/v1/chat/completions"
)
DEEPSEEK_MODEL = os.environ.get("POLISH_MODEL", "deepseek-flash")
DEEPSEEK_KEY_FILE = Path(
    os.environ.get("POLISH_KEY_FILE", str(Path.home() / ".config/deepseek/key"))
)
DEEPSEEK_TIMEOUT_SEC = float(os.environ.get("GATEKEEPER_DEEPSEEK_TIMEOUT_SEC", "3.5"))

_http_local = threading.local()


def _get_session() -> requests.Session:
    sess = getattr(_http_local, "sess", None)
    if sess is None:
        sess = requests.Session()
        _http_local.sess = sess
    return sess


def load_decision_api_key() -> str:
    for env_name in ("GEMINI_DECISION_API_KEY", "GEMINI_API_KEY"):
        val = os.environ.get(env_name, "").strip()
        if val:
            return val
    if DECISION_KEY_FILE.exists():
        try:
            return DECISION_KEY_FILE.read_text(encoding="utf-8").strip()
        except Exception:
            return ""
    return ""


def load_deepseek_api_key() -> str:
    val = os.environ.get("POLISH_API_KEY", "").strip()
    if val:
        return val
    if DEEPSEEK_KEY_FILE.exists():
        try:
            return DEEPSEEK_KEY_FILE.read_text(encoding="utf-8").strip()
        except Exception:
            return ""
    return ""


# ---------------------------------------------------------------------------
# Focused App Context Classification
# ---------------------------------------------------------------------------

_CODING_TERMINAL_BUNDLES = {
    "com.apple.terminal",
    "com.googlecode.iterm2",
    "com.mitchellh.ghostty",
    "dev.warp.warp-stable",
    "net.kovidgoyal.kitty",
    "org.alacritty",
    "com.github.wez.wezterm",
    "com.todesktop.230313mzl4w4u92",  # Cursor
    "com.microsoft.vscode",
    "com.microsoft.vscodeinsiders",
    "dev.zed.zed",
    "com.exafunction.windsurf",
    "com.google.antigravity",
    "com.anthropic.claudefordesktop",
    "com.openai.codex",
}
_CODING_TERMINAL_NAMES = (
    "terminal",
    "iterm",
    "ghostty",
    "warp",
    "kitty",
    "alacritty",
    "wezterm",
    "cursor",
    "visual studio code",
    "code",
    "zed",
    "windsurf",
    "xcode",
    "antigravity",
    "claude",
    "codex",
    "cmux",
    "tmux",
)

_AGENT_CHAT_BUNDLES = {
    "ru.keepcoder.telegram",
    "org.telegram.desktop",
    "com.electron.lark",
    "com.bytedance.feishu",
    "com.openai.chat",
}
_AGENT_CHAT_NAMES = (
    "telegram",
    "feishu",
    "lark",
    "飞书",
    "chatgpt",
)

_SOCIAL_CHAT_BUNDLES = {
    "com.tencent.xinwechat",
    "com.tencent.qq",
    "com.apple.mobilesms",
    "com.tinyspeck.slackmacgap",
    "com.hnc.discord",
    "net.whatsapp.whatsapp",
}
_SOCIAL_CHAT_NAMES = (
    "wechat",
    "微信",
    "qq",
    "messages",
    "信息",
    "slack",
    "discord",
    "whatsapp",
)

_NOTE_WRITING_BUNDLES = {
    "com.apple.notes",
    "md.obsidian",
    "notion.id",
    "net.shinyfrog.bear",
    "com.lukilabs.lukiapp",  # Craft
    "com.electron.logseq",
    "com.agiletortoise.drafts-osx",
    "dev.joyehuang.murmur",
    "com.apple.textedit",
    "abnerworks.typora",
    "com.ulyssesapp.mac",
}
_NOTE_WRITING_NAMES = (
    "notes",
    "备忘录",
    "obsidian",
    "notion",
    "bear",
    "craft",
    "logseq",
    "drafts",
    "murmur",
    "typora",
    "flomo",
    "ulysses",
)

_BROWSER_BUNDLES = {
    "com.apple.safari",
    "com.google.chrome",
    "company.thebrowser.browser",  # Arc
    "company.thebrowser.dia",
    "org.mozilla.firefox",
    "com.brave.browser",
    "com.microsoft.edgemac",
}
_BROWSER_NAMES = ("safari", "chrome", "arc", "dia", "firefox", "brave", "edge")


def classify_app_context(
    app_name: str | None = None,
    bundle_id: str | None = None,
) -> tuple[str, str]:
    """Return (app_context_tier, prompt_hint) for the currently focused app."""
    name_l = (app_name or "").strip().lower()
    bid_l = (bundle_id or "").strip().lower()

    if bid_l in _CODING_TERMINAL_BUNDLES or any(tok == name_l or (len(tok) >= 4 and tok in name_l) for tok in _CODING_TERMINAL_NAMES):
        return (
            "coding_terminal",
            "User is focused in a coding IDE, terminal, or AI coding client. Operational/debugging/development directives here are typically commands to a coding agent or terminal, NOT personal murmurs.",
        )
    if bid_l in _AGENT_CHAT_BUNDLES or any(tok in name_l for tok in _AGENT_CHAT_NAMES):
        return (
            "agent_chat",
            "User is focused in Telegram/Feishu where they frequently talk directly to their AI assistant. Directives, debugging requests, task approvals, or workflow instructions addressed to the assistant are DROP_COMMAND; genuine self-reflections, personal ideas, or life thoughts are SAVE_MURMUR.",
        )
    if bid_l in _NOTE_WRITING_BUNDLES or any(tok in name_l for tok in _NOTE_WRITING_NAMES):
        return (
            "note_writing",
            "User is focused in a personal note/writing app. Content here is more likely to be personal thoughts, ideas, todos, or reflections unless it is clearly noise/mic-check or an explicit AI agent execution command.",
        )
    if bid_l in _SOCIAL_CHAT_BUNDLES or any(tok in name_l for tok in _SOCIAL_CHAT_NAMES):
        return (
            "chat_social",
            "User is focused in a social messaging app (WeChat/QQ/Slack/Discord). Brief greetings, logistics, or commands to a bot should be dropped; meaningful personal insights, feelings, or ideas worth remembering can be saved.",
        )
    if bid_l in _BROWSER_BUNDLES or any(tok in name_l for tok in _BROWSER_NAMES):
        return (
            "browser_general",
            "User is focused in a web browser (could be chatting with a web AI, reading articles, or writing). Judge strictly by semantics: drop commands directed at an AI/tool or trivial chatter; save genuine personal thoughts, ideas, todos, or reflections.",
        )
    return (
        "unknown",
        "Focused app is unknown or generic. Judge strictly by text semantics.",
    )


# ---------------------------------------------------------------------------
# Stage 1: Ultra-Fast Deterministic Noise Drop (NO auto-admit!)
# ---------------------------------------------------------------------------

_CJK_UNIT_RE = re.compile(r"[\u4e00-\u9fff]")
_EN_UNIT_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*")
_STRIP_PUNCT_RE = re.compile(r"[\s，。！？,.!?;；：:、~～·…\-—_()（）\[\]【】\"'“”‘’`]+")
_ASR_NON_SPEECH_NOISE_RE = re.compile(r"^[\s○●◦◎·…\.\-\u3000-\u303f\u3040-\u30ff]+$")

_WATER_WORD_EXACT_RE = re.compile(
    r"^(?:"
    r"ok|okay|okey|k|kk|yes|yeah|yep|yup|no|nope|nah|thanks|thankyou|thx|ty|"
    r"hi|hello|hey|yo|bye|goodbye|goodmorning|goodnight|morning|night|"
    r"test|testing|tested|check|miccheck|onetwothree|123|1234|"
    r"sure|gotit|cool|nice|great|good|fine|alright|right|done|lgtm|soundsgood|noproblem|"
    r"wait|holdon|continue|next|previous|back|cancel|stop|start|pause|resume|"
    r"confirm|submit|send|enter|delete|undo|redo|copy|paste|save|refresh|reload|close|open|quit|exit|"
    r"好的?|好吧|好呀|好啊|好嘞|好滴|好哒|行|行吧|行的|可以|可以的|没问题|收到|明白|明白了|"
    r"知道了|知道|了解|懂了|是的|是啊|对|对的|对呀|没错|嗯|嗯嗯|嗯呐|哦|哦哦|噢|啊|啊啊|"
    r"哈哈+|呵呵+|嘿嘿+|嘻嘻+|不是|没有|不要|算了|不用|不用了|罢了|没事|没关系|"
    r"谢谢|谢谢你|多谢|感谢|辛苦了|不好意思|抱歉|对不起|打扰了|"
    r"你好|您好|哈喽|早|早安|早上好|午安|中午好|下午好|晚上好|晚安|拜拜|再见|回头见|明天见|待会见|"
    r"喂|喂喂+|测试|测试一下|测一下|试一下|试试|试音|麦克风测试|一二三|一二三四|喂测试|"
    r"稍等|等一下|等等|等会儿|继续|下一步|上一步|开始|停止|暂停|取消|确认|确定|提交|发送|"
    r"回车|换行|删除|删掉|撤销|复制|粘贴|刷新|保存|打开|关闭|返回|退出|清空|清屏|截屏|截图|"
    r"概览|宣传|买买|菜啦"
    r")$",
    re.I,
)

_CASUAL_SMALL_TALK_RE = re.compile(
    r"^(?:你|你们|大家)?(?:在干嘛|在干啥|干嘛呢|干啥呢|在忙啥|在忙什么|忙什么呢|在吗|在不在|"
    r"吃了吗|吃饭了吗|吃啥呢|睡了吗|醒了吗|忙吗|好吗|行吗|可以吗|对吗|是吗|真的吗|"
    r"听得到吗|能听见吗|能听到吗|听得见吗|有声音吗|卡了吗|好了吗|搞定了吗|到了吗|回来没|在哪呢|去哪了|"
    r"怎么样了|咋样了|怎么了|啥情况|what'?s\s+up|how\s+are\s+you|are\s+you\s+there|can\s+you\s+hear\s+me)$",
    re.I,
)

_SHORT_UI_CMD_RE = re.compile(
    r"^(?:帮我|请|给我|把|直接|顺便)?(?:打开|关闭|复制|粘贴|删除|删掉|保存|刷新|提交|推送|重启|"
    r"运行|执行|切到|切换|放大|缩小|截个?图|清屏|回车|换行|点一下|点击|选一下|关掉|退一下).{0,8}$"
)

# Deterministic fallback regexes (ONLY used when BOTH Decision API and DeepSeek are unreachable)
_FALLBACK_AGENT_CMD_RE = re.compile(
    r"(?:帮我(?:查|看|改|修|写|删|跑|测|重|部|发|整|总|找|搜|配|加|清|拉|推)|"
    r"你(?:去|帮|看|查|改|重|更|把|先|直接|顺便|给)|"
    r"(?:把那个|把这个).{1,16}(?:改掉|删掉|加上|去掉|修了|重构|重启)|"
    r"(?:重启一下|刷新一下|跑一下测试|部署一下|提交一下|看看这个报错|查一下这个报错|"
    r"那你就去开发|先加上|去研究一下))",
    re.I,
)

_FALLBACK_PERSONAL_SIGNAL_RE = re.compile(
    r"(?:我觉得|我认为|突然想到|有个想法|灵感|复盘|反思|总结一下|发现一个|"
    r"明天记得|待会记得|回头记得|别忘了|需要买|要去|好累|好开心|真爽|烦死了|"
    r"乐趣|护城河|产品|思路|为什么会这样)",
    re.I,
)


def count_content_units(text: str) -> int:
    s = (text or "").strip()
    if not s:
        return 0
    return len(_CJK_UNIT_RE.findall(s)) + len(_EN_UNIT_RE.findall(s))


def _fast_rule_screen(
    raw_text: str,
    text: str,
    *,
    is_explicit_murmur: bool,
    source: str,
) -> tuple[str | None, str]:
    """Return (decision_or_None, reason). None means proceed to semantic gatekeeper.

    CRITICAL: For ordinary dictation, Stage 1 ONLY drops obvious noise/water-words/
    tiny UI commands; it NEVER auto-admits long text so Agent commands cannot bypass
    semantic judgment.
    """
    if is_explicit_murmur:
        return "SAVE_MURMUR", "explicit_murmur"

    units = count_content_units(text)
    raw_units = count_content_units(raw_text)

    if units == 0:
        return "DROP_NOISE", "empty_or_punct"

    if source == "voice":
        # Guard against polish hallucinating previous context from tiny ASR blip
        if raw_text and raw_units <= 3 and units >= max(12, raw_units * 5):
            return "DROP_NOISE", "asr_noise_hallucination"
        if raw_text and _ASR_NON_SPEECH_NOISE_RE.match(raw_text) and raw_units <= 3:
            return "DROP_NOISE", "asr_noise"

    norm_pol = _STRIP_PUNCT_RE.sub("", text)
    norm_raw = _STRIP_PUNCT_RE.sub("", raw_text)
    if _WATER_WORD_EXACT_RE.match(norm_pol) or (
        norm_raw and _WATER_WORD_EXACT_RE.match(norm_raw) and units <= 6
    ):
        return "DROP_NOISE", "water_word_or_mic_check"

    if units <= 10 and (
        _CASUAL_SMALL_TALK_RE.match(norm_pol)
        or _CASUAL_SMALL_TALK_RE.match(text.strip("？?！!。., "))
    ):
        return "DROP_NOISE", "casual_small_talk"

    if units <= 12 and _SHORT_UI_CMD_RE.match(norm_pol):
        return "DROP_COMMAND", "short_ui_command"

    if units <= 3:
        return "DROP_NOISE", "tiny_fragment"

    return None, "needs_semantic"


# ---------------------------------------------------------------------------
# Stage 2: Gemini Decision API (`gemini-decision-2`) Rubric & Invocation
# ---------------------------------------------------------------------------

GATEKEEPER_QUESTIONS: dict[str, Any] = {
    "action": {
        "type": "choice",
        "instructions": (
            "You are the intake gatekeeper for the owner's personal Murmurs (碎碎念 / 灵感想法日记) stream. "
            "Given the input text, source, and focused application context, decide whether to "
            "DROP_COMMAND, DROP_NOISE, or SAVE_MURMUR."
        ),
        "criteria": {
            "DROP_COMMAND": (
                "An operational instruction, task delegation, coding/debugging request, approval to build/deploy, "
                "or workflow rule directed at an AI assistant/agent (e.g. Claude, Codex, Antigravity/AGY), "
                "IDE, or terminal — such as '帮我查一下…', '把那个按钮改掉', '重启一下', '你看看这个报错', "
                "'那你就去开发吧', '更新一下 AGY 跑测试', '你去研究一下', '以后写报告直接内嵌图片'."
            ),
            "DROP_NOISE": (
                "Meaningless filler, mic test ('测试一下', '一二三'), ASR gibberish, greeting/acknowledgement "
                "('好的', '收到', '谢谢', '在吗'), or trivial ephemeral chat/logistics ('到了叫我', '发你了') "
                "with no lasting personal note value."
            ),
            "SAVE_MURMUR": (
                "A genuine personal thought, product/design/architecture idea, insight, reflection/retrospective, "
                "self-reminder/personal todo for the owner ('明天记得…', '周末去…'), open curiosity/question "
                "worth revisiting, emotional feeling, or authentic daily life murmur worth saving."
            ),
        },
    },
    "is_directed_to_agent": {
        "type": "noul",
        "instructions": (
            "Is the speaker addressing an AI assistant, bot, coding agent, IDE, or computer tool to execute, "
            "investigate, fix, deploy, or change how the agent behaves?"
        ),
        "criteria": {
            "true_description": (
                "Speaker directly addresses an AI/agent/tool (often with '你', '帮我', '去开发', '查一下', "
                "'改掉', '重启', '看看报错', '跑测试', '研究一下', or instructing the assistant on future behavior)."
            ),
            "false_description": (
                "Speaker is voicing their own personal reflection, product/life idea, self-todo, emotion, "
                "curiosity, or life observation rather than giving an operational command to an AI/tool."
            ),
        },
    },
    "personal_note_value": {
        "type": "score",
        "instructions": (
            "Rate how valuable this text is to preserve in the owner's personal Murmurs knowledge/thought journal."
        ),
        "criteria": [
            "Zero personal note value: pure mic check, noise, greeting, or direct operational command to an AI/tool.",
            "Low value: ephemeral chat, trivial logistics, or transient status reply that won't matter tomorrow.",
            "Moderate value: authentic daily life slice, mood/feeling, or simple personal reminder worth keeping.",
            "High value: clear product/tech idea, deep personal reflection, meaningful insight, or concrete personal todo.",
        ],
    },
    "category": {
        "type": "choice",
        "instructions": "Select the best Chinese category tag if this were saved as a personal murmur.",
        "criteria": {
            "想法": "Idea, product/architecture/design insight, inspiration, reflection, or personal opinion.",
            "待办": "Personal todo, self-reminder, errand, or future plan for the owner.",
            "情绪": "Emotion, mood, venting, joy, stress, exhaustion, or heartfelt personal feeling.",
            "疑问": "Open-ended curiosity, puzzle, or question the owner wants to ponder or explore later.",
            "日常": "Casual daily life slice, observation, or general personal murmur.",
        },
    },
}


def _build_decision_input_text(
    *,
    text: str,
    raw_text: str,
    source: str,
    focused_app_name: str,
    focused_app_bundle_id: str,
    app_tier: str,
    app_hint: str,
    extra_context: dict[str, Any] | None = None,
) -> str:
    app_desc = focused_app_name or "unknown"
    if focused_app_bundle_id:
        app_desc = f"{app_desc} ({focused_app_bundle_id})"
    lines = [
        f"source: {source}",
        f"focused_app: {app_desc}",
        f"app_context_tier: {app_tier}",
        f"context_note: {app_hint}",
    ]
    if extra_context:
        safe_ctx = {k: str(v)[:160] for k, v in extra_context.items() if v is not None}
        if safe_ctx:
            lines.append(f"extra_context: {json.dumps(safe_ctx, ensure_ascii=False)}")
    lines.append(f"text: {text[:800]}")
    if raw_text and raw_text.strip() != text.strip() and len(raw_text) <= 400:
        lines.append(f"raw_asr: {raw_text[:400]}")
    return "\n".join(lines)


def _calibrate_decision_answers(
    answers: dict[str, Any],
    *,
    app_tier: str,
    explicit_tag: str | None = None,
) -> dict[str, Any]:
    """Turn raw gemini-decision-2 answers into a calibrated structured decision."""
    act_ans = answers.get("action") or {}
    action_choice = str(act_ans.get("choice") or "DROP_NOISE")
    action_probs = act_ans.get("probabilities") or {}
    p_cmd = float(action_probs.get("DROP_COMMAND", 0.0))
    p_noise = float(action_probs.get("DROP_NOISE", 0.0))
    p_save = float(action_probs.get("SAVE_MURMUR", 0.0))

    agent_ans = answers.get("is_directed_to_agent") or {}
    p_agent = float(agent_ans.get("noul", 0.0))

    val_ans = answers.get("personal_note_value") or {}
    note_val = float(val_ans.get("score", 0.0))
    note_val_conf = float(val_ans.get("confidence", 0.0))

    cat_ans = answers.get("category") or {}
    cat_choice = str(cat_ans.get("choice") or "日常")
    if cat_choice not in CANONICAL_CATEGORIES:
        cat_choice = "日常"
    if explicit_tag and explicit_tag in CANONICAL_CATEGORIES:
        cat_choice = explicit_tag

    # App-context aware calibration
    is_agent_env = app_tier in ("agent_chat", "coding_terminal")
    is_note_env = app_tier == "note_writing"

    if is_agent_env:
        # In Telegram / Terminal / IDE, guard firmly against leaked commands,
        # while still letting unmistakable personal thoughts/ideas through.
        if action_choice == "DROP_COMMAND" or (p_agent >= 0.62 and p_save < 0.72) or (p_cmd >= 0.48 and p_agent >= 0.50):
            final_decision = "DROP_COMMAND"
            reason = f"agent_command_in_{app_tier}"
        elif action_choice == "DROP_NOISE" or (p_noise >= 0.50 and note_val < 1.35):
            final_decision = "DROP_NOISE"
            reason = "low_value_noise"
        elif action_choice == "SAVE_MURMUR" and note_val >= 1.30:
            final_decision = "SAVE_MURMUR"
            reason = f"personal_{cat_choice}"
        else:
            final_decision = "DROP_COMMAND" if p_cmd >= p_noise else "DROP_NOISE"
            reason = "borderline_dropped_in_agent_env"
    elif is_note_env:
        # In Notes/Obsidian/Murmur, only drop clear commands or clear noise.
        if (action_choice == "DROP_COMMAND" and p_cmd >= 0.65) or (p_agent >= 0.78 and p_save < 0.50):
            final_decision = "DROP_COMMAND"
            reason = "explicit_agent_command"
        elif action_choice == "DROP_NOISE" and p_noise >= 0.60 and note_val < 1.15:
            final_decision = "DROP_NOISE"
            reason = "noise_in_note_app"
        elif p_save >= 0.35 or note_val >= 1.20:
            final_decision = "SAVE_MURMUR"
            reason = f"note_{cat_choice}"
        else:
            final_decision = "DROP_NOISE"
            reason = "low_value_in_note_app"
    else:
        # General apps (browser, WeChat, unknown, email, etc.)
        if action_choice == "DROP_COMMAND" or (p_agent >= 0.70 and p_save < 0.65):
            final_decision = "DROP_COMMAND"
            reason = "agent_or_tool_command"
        elif action_choice == "DROP_NOISE" or (p_noise >= 0.55 and note_val < 1.30):
            final_decision = "DROP_NOISE"
            reason = "noise_or_ephemeral_chat"
        elif action_choice == "SAVE_MURMUR" and note_val >= 1.20:
            final_decision = "SAVE_MURMUR"
            reason = f"personal_{cat_choice}"
        else:
            final_decision = "DROP_NOISE"
            reason = "borderline_low_value"

    conf_map = {
        "DROP_COMMAND": max(p_cmd, p_agent),
        "DROP_NOISE": p_noise,
        "SAVE_MURMUR": p_save,
    }
    return {
        "decision": final_decision,
        "admit": final_decision == "SAVE_MURMUR",
        "category": cat_choice if final_decision == "SAVE_MURMUR" else "none",
        "tag": cat_choice,
        "tags": [cat_choice],
        "reason": reason,
        "confidence": round(float(conf_map.get(final_decision, 0.5)), 4),
        "scores": {
            "p_drop_command": round(p_cmd, 4),
            "p_drop_noise": round(p_noise, 4),
            "p_save_murmur": round(p_save, 4),
            "p_directed_to_agent": round(p_agent, 4),
            "personal_note_value": round(note_val, 3),
            "personal_note_value_conf": round(note_val_conf, 3),
            "raw_action": action_choice,
        },
    }


def _call_gemini_decision(
    input_text: str,
    *,
    api_key: str,
    app_tier: str,
    explicit_tag: str | None = None,
) -> tuple[dict[str, Any], float, dict[str, Any]]:
    payload = {
        "model": DECISION_MODEL,
        "input": [{"type": "text", "text": input_text}],
        "questions": GATEKEEPER_QUESTIONS,
    }
    t0 = time.perf_counter()
    resp = _get_session().post(
        DECISION_API_URL,
        json=payload,
        headers={
            "Content-Type": "application/json",
            "x-goog-api-key": api_key,
        },
        timeout=DECISION_TIMEOUT_SEC,
    )
    ms = round((time.perf_counter() - t0) * 1000.0, 1)
    if resp.status_code != 200:
        raise RuntimeError(f"Decision API HTTP {resp.status_code}: {resp.text[:200]}")
    body = resp.json()
    answers = body.get("answers")
    if not isinstance(answers, dict) or "action" not in answers:
        raise RuntimeError("Decision API malformed response: missing answers.action")
    calibrated = _calibrate_decision_answers(
        answers, app_tier=app_tier, explicit_tag=explicit_tag
    )
    usage = body.get("usage") if isinstance(body.get("usage"), dict) else {}
    return calibrated, ms, usage


# ---------------------------------------------------------------------------
# Fallback 1: DeepSeek Flash Structured JSON Classifier
# ---------------------------------------------------------------------------

_DEEPSEEK_FALLBACK_PROMPT = (
    "你是个人「碎碎念（Murmurs）」全局入流守门员。根据文本、来源与当前焦点 App，输出严格 JSON 决策：\n"
    "- DROP_COMMAND：对着 AI 助手/Agent（如 Claude、Codex、AGY）、终端或 IDE 下的执行/排查/开发/修改/部署/规则指令"
    "（如「帮我查一下…」「把那个按钮改掉」「重启一下」「你看看这个报错」「那你就去开发吧」「更新一下跑测试」等）。\n"
    "- DROP_NOISE：试麦水词、寒暄客套、无实质信息碎片或一次性琐碎联络。\n"
    "- SAVE_MURMUR：真正的个人想法、产品/技术灵感、个人待办/提醒、深度复盘、情绪表达或值得留存的生活碎碎念。\n"
    "仅输出严格 JSON，不要 markdown：\n"
    '{"decision": "DROP_COMMAND|DROP_NOISE|SAVE_MURMUR", "category": "想法|待办|情绪|疑问|日常|none", "reason": "12字内中文原因"}'
)


def _call_deepseek_fallback(
    input_text: str,
    *,
    api_key: str,
    explicit_tag: str | None = None,
) -> tuple[dict[str, Any], float, dict[str, Any]]:
    payload = {
        "model": DEEPSEEK_MODEL,
        "messages": [
            {"role": "system", "content": _DEEPSEEK_FALLBACK_PROMPT},
            {"role": "user", "content": input_text[:900]},
        ],
        "thinking": {"type": "disabled"},
        "temperature": 0.0,
        "max_tokens": 96,
        "stream": False,
    }
    t0 = time.perf_counter()
    resp = _get_session().post(
        DEEPSEEK_API_URL,
        json=payload,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
        },
        timeout=DEEPSEEK_TIMEOUT_SEC,
    )
    ms = round((time.perf_counter() - t0) * 1000.0, 1)
    if resp.status_code != 200:
        raise RuntimeError(f"DeepSeek fallback HTTP {resp.status_code}")
    data = resp.json()
    content = (data.get("choices", [{}])[0].get("message", {}).get("content") or "").strip()
    s, e = content.find("{"), content.rfind("}")
    parsed = json.loads(content[s : e + 1]) if s != -1 and e > s else {}
    decision = str(parsed.get("decision") or "DROP_NOISE").strip().upper()
    if decision not in ("DROP_COMMAND", "DROP_NOISE", "SAVE_MURMUR"):
        decision = "DROP_NOISE"
    cat = str(parsed.get("category") or "日常").strip()
    if explicit_tag and explicit_tag in CANONICAL_CATEGORIES:
        cat = explicit_tag
    if cat not in CANONICAL_CATEGORIES:
        cat = "日常"
    reason = str(parsed.get("reason") or decision.lower())[:40]
    usage = data.get("usage") if isinstance(data.get("usage"), dict) else {}
    return (
        {
            "decision": decision,
            "admit": decision == "SAVE_MURMUR",
            "category": cat if decision == "SAVE_MURMUR" else "none",
            "tag": cat,
            "tags": [cat],
            "reason": reason,
            "confidence": 0.75,
            "scores": {},
        },
        ms,
        usage,
    )


# ---------------------------------------------------------------------------
# Fallback 2: Deterministic Local Heuristic (Offline Safety Net)
# ---------------------------------------------------------------------------

def _offline_rule_fallback(
    text: str,
    *,
    app_tier: str,
    explicit_tag: str | None = None,
    error_note: str = "",
) -> dict[str, Any]:
    cat = explicit_tag if explicit_tag in CANONICAL_CATEGORIES else "日常"
    units = count_content_units(text)
    if _FALLBACK_AGENT_CMD_RE.search(text):
        return {
            "decision": "DROP_COMMAND",
            "admit": False,
            "category": "none",
            "tag": cat,
            "tags": [cat],
            "reason": f"offline_cmd_drop:{error_note[:24]}" if error_note else "offline_cmd_drop",
            "confidence": 0.6,
            "scores": {},
        }
    if app_tier in ("agent_chat", "coding_terminal") and not _FALLBACK_PERSONAL_SIGNAL_RE.search(text):
        return {
            "decision": "DROP_COMMAND",
            "admit": False,
            "category": "none",
            "tag": cat,
            "tags": [cat],
            "reason": f"offline_agent_env_drop:{error_note[:20]}" if error_note else "offline_agent_env_drop",
            "confidence": 0.55,
            "scores": {},
        }
    if units >= 14 and _FALLBACK_PERSONAL_SIGNAL_RE.search(text):
        return {
            "decision": "SAVE_MURMUR",
            "admit": True,
            "category": cat,
            "tag": cat,
            "tags": [cat],
            "reason": f"offline_personal_save:{error_note[:20]}" if error_note else "offline_personal_save",
            "confidence": 0.55,
            "scores": {},
        }
    return {
        "decision": "DROP_NOISE",
        "admit": False,
        "category": "none",
        "tag": cat,
        "tags": [cat],
        "reason": f"offline_conservative_drop:{error_note[:20]}" if error_note else "offline_conservative_drop",
        "confidence": 0.5,
        "scores": {},
    }


# ---------------------------------------------------------------------------
# Public Entrypoint & Audit Logger
# ---------------------------------------------------------------------------

class MurmurGatekeeper:
    """Reusable multi-source Murmurs Intake Gatekeeper."""

    def __init__(
        self,
        *,
        audit_log_path: Path | None = None,
        enable_deepseek_fallback: bool = True,
    ) -> None:
        self.audit_log_path = audit_log_path
        self.enable_deepseek_fallback = enable_deepseek_fallback
        self._log_lock = threading.Lock()

    def evaluate(
        self,
        text: str,
        *,
        raw_text: str = "",
        source: str = "voice",
        mode: str = "dictation",
        focused_app_name: str | None = None,
        focused_app_bundle_id: str | None = None,
        explicit_tag: str | None = None,
        audio_ms: int | None = None,
        extra_context: dict[str, Any] | None = None,
        use_semantic: bool = True,
        log_audit: bool = True,
    ) -> dict[str, Any]:
        pol = (text or "").strip()
        raw = (raw_text or pol).strip()
        app_name = (focused_app_name or "").strip()
        app_bundle = (focused_app_bundle_id or "").strip()
        app_tier, app_hint = classify_app_context(app_name, app_bundle)
        units = count_content_units(pol)
        is_explicit = str(mode or "").strip().lower() == "murmur"

        base_meta = {
            "source": source,
            "mode": "murmur" if is_explicit else (mode or "dictation"),
            "focused_app_name": app_name,
            "focused_app_bundle_id": app_bundle,
            "app_context_tier": app_tier,
            "units": units,
        }

        # Stage 0 & Stage 1: explicit bypass or fast deterministic noise drop
        fast_decision, fast_reason = _fast_rule_screen(
            raw, pol, is_explicit_murmur=is_explicit, source=source
        )
        if fast_decision is not None:
            cat = (
                explicit_tag
                if (explicit_tag and explicit_tag in CANONICAL_CATEGORIES)
                else ("日常" if fast_decision == "SAVE_MURMUR" else "none")
            )
            tag_val = cat if cat in CANONICAL_CATEGORIES else "日常"
            result = {
                **base_meta,
                "decision": fast_decision,
                "admit": fast_decision == "SAVE_MURMUR",
                "category": cat,
                "tag": tag_val,
                "tags": [tag_val],
                "reason": fast_reason,
                "engine": "bypass" if is_explicit else "rule_fast_drop",
                "stage": "bypass" if is_explicit else "rule",
                "confidence": 1.0,
                "scores": {},
                "latency_ms": 0.0,
                "semantic_ms": 0.0,
                "usage": {},
            }
            if log_audit:
                self._append_audit(pol, result)
            return result

        if not use_semantic:
            fb = _offline_rule_fallback(pol, app_tier=app_tier, explicit_tag=explicit_tag)
            result = {
                **base_meta,
                **fb,
                "engine": "rule_only",
                "stage": "rule",
                "latency_ms": 0.0,
                "semantic_ms": 0.0,
                "usage": {},
            }
            if log_audit:
                self._append_audit(pol, result)
            return result

        input_text = _build_decision_input_text(
            text=pol,
            raw_text=raw,
            source=source,
            focused_app_name=app_name,
            focused_app_bundle_id=app_bundle,
            app_tier=app_tier,
            app_hint=app_hint,
            extra_context=extra_context,
        )

        # Stage 2 Primary: Gemini Decision API (gemini-decision-2)
        last_err = ""
        decision_key = load_decision_api_key()
        if decision_key:
            try:
                cal, ms, usage = _call_gemini_decision(
                    input_text,
                    api_key=decision_key,
                    app_tier=app_tier,
                    explicit_tag=explicit_tag,
                )
                result = {
                    **base_meta,
                    **cal,
                    "engine": DECISION_MODEL,
                    "stage": "decision_api",
                    "latency_ms": ms,
                    "semantic_ms": ms,
                    "usage": usage,
                }
                if log_audit:
                    self._append_audit(pol, result)
                return result
            except Exception as exc:
                last_err = f"decision_api:{exc}"

        # Stage 2 Fallback 1: DeepSeek Flash JSON classifier
        if self.enable_deepseek_fallback:
            ds_key = load_deepseek_api_key()
            if ds_key:
                try:
                    cal, ms, usage = _call_deepseek_fallback(
                        input_text,
                        api_key=ds_key,
                        explicit_tag=explicit_tag,
                    )
                    result = {
                        **base_meta,
                        **cal,
                        "engine": f"deepseek-fallback({DEEPSEEK_MODEL})",
                        "stage": "deepseek_fallback",
                        "latency_ms": ms,
                        "semantic_ms": ms,
                        "usage": usage,
                        "fallback_from": last_err[:120] if last_err else "no_decision_key",
                    }
                    if log_audit:
                        self._append_audit(pol, result)
                    return result
                except Exception as exc:
                    last_err = f"{last_err}; deepseek:{exc}" if last_err else f"deepseek:{exc}"

        # Stage 2 Fallback 2: Deterministic offline heuristic
        fb = _offline_rule_fallback(
            pol, app_tier=app_tier, explicit_tag=explicit_tag, error_note=last_err
        )
        result = {
            **base_meta,
            **fb,
            "engine": "rule_fallback",
            "stage": "rule_fallback",
            "latency_ms": 0.0,
            "semantic_ms": 0.0,
            "usage": {},
            "fallback_from": last_err[:160],
        }
        if log_audit:
            self._append_audit(pol, result)
        return result

    def _append_audit(self, text: str, result: dict[str, Any]) -> None:
        if not self.audit_log_path:
            return
        entry = {
            "ts": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "text": text[:300],
            "decision": result.get("decision"),
            "category": result.get("category"),
            "reason": result.get("reason"),
            "engine": result.get("engine"),
            "confidence": result.get("confidence"),
            "latency_ms": result.get("latency_ms"),
            "source": result.get("source"),
            "focused_app_name": result.get("focused_app_name"),
            "focused_app_bundle_id": result.get("focused_app_bundle_id"),
            "app_context_tier": result.get("app_context_tier"),
            "scores": result.get("scores"),
        }
        try:
            self.audit_log_path.parent.mkdir(parents=True, exist_ok=True)
            with self._log_lock:
                with open(self.audit_log_path, "a", encoding="utf-8") as f:
                    f.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except Exception:
            pass
