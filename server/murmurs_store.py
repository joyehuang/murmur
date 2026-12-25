from __future__ import annotations

import datetime as dt
import json
import re
import sqlite3
import threading
import uuid
from pathlib import Path
from typing import Any, Callable

CANONICAL_TAGS: tuple[str, ...] = ("想法", "待办", "情绪", "疑问", "日常")
CLUSTER_WINDOW_SEC: float = 300.0  # 5 minutes

_TAG_PRIORITY: dict[str, int] = {
    "待办": 5,
    "疑问": 4,
    "情绪": 3,
    "想法": 2,
    "日常": 1,
}

_TAG_RULES: dict[str, tuple[tuple[re.Pattern[str], int], ...]] = {
    "待办": (
        (
            re.compile(
                r"(提醒我|别忘了|别忘|待办|记得(?:要|去|给|把|买|查|发|改|写|看)?|"
                r"回头(?:把|去|再|给|看)?|晚点(?:把|去|再|给|看)?|一会儿(?:要|去|把)|"
                r"明天(?:要|得|去|把)|今天(?:得|要|必须)|下周(?:得|要)|"
                r"得(?:去|把|给|买|修|改|补|写|发|打)|需要(?:去|把|修|改|加|补|做|处理)|"
                r"安排一下|处理一下|跟进一下|复盘一下|买一下|发个邮件|打个电话|预约|"
                r"\b(?:todo|remind\s+me|need\s+to|have\s+to|follow\s+up|don'?t\s+forget)\b)",
                re.I,
            ),
            3,
        ),
        (
            re.compile(r"(要买|要改|要修|要发|要提交|去买|去拿|记得|别漏|上线前|排进本周|不能再拖|学习目标|学习安排)"),
            2,
        ),
    ),
    "疑问": (
        (
            re.compile(
                r"([?？]|为什么|为啥|怎么(?:办|样|搞|改|做|配|用|会|突然)|咋(?:办|搞|改|做)|"
                r"是不是|能不能|有没有|到底(?:是|怎么|要|能)|哪个(?:好|更|合适)|"
                r"什么意思|搞不懂|不知道(?:怎么|为啥|为什么|是不是)|查一下|帮我查|想知道|"
                r"\b(?:why|how\s+to|what\s+is|wonder\s+if|should\s+i)\b)",
                re.I,
            ),
            3,
        ),
        (
            re.compile(r"(行不行|好不好|对不对|吗[。!！]?$|呢[。!！]?$)"),
            2,
        ),
    ),
    "情绪": (
        (
            re.compile(
                r"(好烦|烦死|真烦|好累|累死|太累|好困|困死|崩溃|焦虑|好紧张|难受|郁闷|委屈|"
                r"气死|无语|好爽|太爽|好开心|很开心|好高兴|激动|惊喜|好舒服|治愈|感动|松了口气|"
                r"不想(?:干|碰|写|动|工作)|提不起劲|没精力|心态(?:崩|炸|稳)|好怕|好担心|有点担心|"
                r"头疼|疲惫|糟心|压力(?:好)?大|烦躁|开心死了|太棒了|真不错|"
                r"\b(?:tired|exhausted|stressed|anxious|frustrated|happy|excited|annoyed|overwhelmed)\b)",
                re.I,
            ),
            3,
        ),
        (
            re.compile(
                r"(心烦|太烦|有点烦|烦人|心累|太累|有点累|太困|有点困|好爽|太爽|"
                r"开心|担心|紧张|崩溃|叹气|委屈|生气|吐血|绝望|沮丧|舒坦)"
            ),
            1,
        ),
    ),
    "想法": (
        (
            re.compile(
                r"(突然想到|灵光|有个想法|想法|点子|思路|方案|架构|设计|可以做成|不如把|不如用|"
                r"如果把|说不定可以|本质上|其实可以|启发|灵感|护城河|觉得可以|感觉可以|"
                r"应该(?:可以|用|把)|重构|优化一下|做个|做一个|产品形态|新功能|原型|对比一下|"
                r"复盘|反思|总结一下|洞察|经验教训|"
                r"\b(?:idea|what\s+if|maybe\s+we|architecture|prototype|design|retrospective|insight)\b)",
                re.I,
            ),
            3,
        ),
        (
            re.compile(r"(我觉得|我认为|其实|可以试试|挺好的|很丑|顺手把|做成|有意思|弊端|值得)"),
            1,
        ),
    ),
    "日常": (
        (
            re.compile(
                r"(吃了|午饭|晚饭|早饭|咖啡|奶茶|散步|出门|回家|刚醒|起床|睡觉|天气|下雨|"
                r"太阳|健身|跑步|洗澡|通勤|地铁|打车|快递|外卖|刚刚|今天下午|今天早上)"
            ),
            2,
        ),
    ),
}


def now_local() -> dt.datetime:
    return dt.datetime.now().astimezone()


def parse_timestamp(ts: str | None = None) -> tuple[str, float, str]:
    """Return (iso_str, epoch_float, local_date_YYYY_MM_DD)."""
    local_tz = now_local().tzinfo
    if ts and ts.strip():
        raw = ts.strip()
        if raw.endswith("Z"):
            raw = raw[:-1] + "+00:00"
        parsed = dt.datetime.fromisoformat(raw)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=local_tz)
        else:
            parsed = parsed.astimezone(local_tz)
    else:
        parsed = now_local()
    return (
        parsed.isoformat(timespec="seconds"),
        parsed.timestamp(),
        parsed.strftime("%Y-%m-%d"),
    )


def classify_murmur_scored(
    text: str,
    explicit_tag: str | None = None,
    explicit_tags: list[str] | None = None,
) -> tuple[str, list[str], dict[str, int]]:
    """Fast local bilingual light tagger returning (primary_tag, tags_list, scores)."""
    scores: dict[str, int] = {tag: 0 for tag in CANONICAL_TAGS}
    sample = (text or "").strip()
    if sample:
        for tag, rules in _TAG_RULES.items():
            total = 0
            for pattern, weight in rules:
                hits = len(pattern.findall(sample))
                if hits:
                    total += min(hits, 3) * weight
            scores[tag] = total

    if explicit_tags:
        cleaned = [str(t).strip() for t in explicit_tags if str(t).strip() and str(t).strip().lower() != "auto"]
        if cleaned:
            dedup = list(dict.fromkeys(cleaned))[:3]
            return dedup[0], dedup, scores

    if explicit_tag and explicit_tag.strip() and explicit_tag.strip().lower() != "auto":
        t = explicit_tag.strip()
        return t, [t], scores

    if not sample:
        return "日常", ["日常"], scores

    positive = [(tag, sc) for tag, sc in scores.items() if sc > 0]
    if not positive:
        return "日常", ["日常"], scores

    positive.sort(key=lambda kv: (kv[1], _TAG_PRIORITY.get(kv[0], 0)), reverse=True)
    primary = positive[0][0]
    tags = [primary]
    if len(positive) > 1 and positive[1][1] >= 3 and positive[1][0] != "日常":
        tags.append(positive[1][0])
    return primary, tags, scores


def classify_murmur(
    text: str,
    explicit_tag: str | None = None,
    explicit_tags: list[str] | None = None,
) -> tuple[str, list[str]]:
    """Fast local bilingual light tagger returning (primary_tag, tags_list)."""
    primary, tags, _scores = classify_murmur_scored(
        text, explicit_tag=explicit_tag, explicit_tags=explicit_tags
    )
    return primary, tags


_CJK_UNIT_RE = re.compile(r"[\u4e00-\u9fff]")
_EN_UNIT_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*")
_STRIP_PUNCT_RE = re.compile(r"[\s，。！？,.!?;；：:、~～·…\-—_()（）\[\]【】\"'“”‘’`]+")
_ASR_NON_SPEECH_NOISE_RE = re.compile(r"^[\s○●◦◎·…\.\-\u3000-\u303f\u3040-\u30ff]+$")

_WATER_WORD_EXACT_RE = re.compile(
    r"^(?:"
    # English water words / acks / greetings / mic checks / short commands
    r"ok|okay|okey|k|kk|yes|yeah|yep|yup|no|nope|nah|thanks|thankyou|thx|ty|"
    r"hi|hello|hey|yo|bye|goodbye|goodmorning|goodnight|morning|night|"
    r"test|testing|tested|check|miccheck|onetwothree|123|1234|"
    r"sure|gotit|cool|nice|great|good|fine|alright|right|done|lgtm|soundsgood|noproblem|"
    r"wait|holdon|continue|next|previous|back|cancel|stop|start|pause|resume|"
    r"confirm|submit|send|enter|delete|undo|redo|copy|paste|save|refresh|reload|close|open|quit|exit|"
    # Chinese greetings / acks / fillers / mic checks / short UI commands
    r"好的?|好吧|好呀|好啊|好嘞|好滴|好哒|行|行吧|行的|可以|可以的|没问题|收到|明白|明白了|"
    r"知道了|知道|了解|懂了|是的|是啊|对|对的|对呀|没错|嗯|嗯嗯|嗯呐|哦|哦哦|噢|啊|啊啊|"
    r"哈哈+|呵呵+|嘿嘿+|嘻嘻+|不是|没有|不要|算了|不用|不用了|罢了|没事|没关系|"
    r"谢谢|谢谢你|多谢|感谢|辛苦了|不好意思|抱歉|对不起|打扰了|"
    r"你好|您好|哈喽|早|早安|早上好|午安|中午好|下午好|晚上好|晚安|拜拜|再见|回头见|明天见|待会见|"
    r"喂|喂喂+|测试|测试一下|测一下|试一下|试试|试音|麦克风测试|一二三|一二三四|"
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

_SHORT_TOOL_CMD_RE = re.compile(
    r"^(?:帮我|请|给我|把|直接|顺便)?(?:打开|关闭|复制|粘贴|删除|删掉|保存|刷新|提交|推送|重启|"
    r"运行|执行|切到|切换|放大|缩小|截个?图|清屏|回车|换行|点一下|点击|选一下|关掉|退一下).{0,8}$"
)

_SUBSTANTIVE_THOUGHT_RE = re.compile(
    r"(我觉得|我认为|其实|复盘|反思|总结|发现|对比|方案|架构|设计|问题|需求|目标|计划|学习|"
    r"记录|体验|感觉|启发|灵感|护城河|产品|功能|优化|重构|不能再拖|有意思|有价值|意义|"
    r"\b(?:idea|design|architecture|review|plan|goal|problem|insight|feature)\b)",
    re.I,
)


def count_content_units(text: str) -> int:
    s = (text or "").strip()
    if not s:
        return 0
    return len(_CJK_UNIT_RE.findall(s)) + len(_EN_UNIT_RE.findall(s))


def evaluate_murmur_intake_rules(
    raw_verbatim: str,
    polished_text: str,
    *,
    is_explicit_murmur: bool = False,
    explicit_tag: str | None = None,
    audio_ms: int | None = None,
) -> dict[str, Any]:
    """Stage-1 fast deterministic intake gate for Murmurs.

    - Explicit murmur mode (`mode=murmur`, user lit up 💬) ALWAYS returns `decision="admit"`.
    - Ordinary dictation (`mode != murmur`) filters out empty/noise/hallucination/water-words/
      short casual chatter (<= 15 units without substantive signal), admits clear valuable
      ideas/todos/emotions/questions/reflections, and flags borderline cases as `decision="semantic"`.
    """
    raw = (raw_verbatim or "").strip()
    pol = (polished_text or raw).strip()
    primary_tag, resolved_tags, scores = classify_murmur_scored(pol or raw, explicit_tag=explicit_tag)
    units = count_content_units(pol)
    raw_units = count_content_units(raw)

    non_daily = [(t, sc) for t, sc in scores.items() if t != "日常" and sc > 0]
    non_daily.sort(key=lambda kv: (kv[1], _TAG_PRIORITY.get(kv[0], 0)), reverse=True)
    best_val_tag = non_daily[0][0] if non_daily else "日常"
    val_score = non_daily[0][1] if non_daily else 0

    def _res(decision: str, reason: str, stage: str = "rule") -> dict[str, Any]:
        return {
            "decision": decision,
            "admit": decision == "admit",
            "reason": reason,
            "stage": stage,
            "units": units,
            "raw_units": raw_units,
            "tag": primary_tag,
            "tags": resolved_tags,
            "val_score": val_score,
        }

    if is_explicit_murmur:
        return _res("admit", "explicit_murmur", stage="bypass")

    if units == 0:
        return _res("reject", "empty_or_punct")

    # Guard against polish hallucinating a previous utterance from tiny/noise ASR output
    if raw and raw_units <= 3 and units >= max(12, raw_units * 5):
        return _res("reject", "asr_noise_hallucination")

    # Pure symbol / kana / non-speech ASR blip
    if raw and _ASR_NON_SPEECH_NOISE_RE.match(raw) and raw_units <= 3:
        return _res("reject", "asr_noise")

    norm_pol = _STRIP_PUNCT_RE.sub("", pol)
    norm_raw = _STRIP_PUNCT_RE.sub("", raw)
    if _WATER_WORD_EXACT_RE.match(norm_pol) or (norm_raw and _WATER_WORD_EXACT_RE.match(norm_raw) and units <= 6):
        return _res("reject", "water_word_or_command")

    if units <= 10 and (_CASUAL_SMALL_TALK_RE.match(norm_pol) or _CASUAL_SMALL_TALK_RE.match(pol.strip("？?！!。., "))):
        return _res("reject", "casual_small_talk")

    if units <= 12 and _SHORT_TOOL_CMD_RE.match(norm_pol):
        return _res("reject", "short_tool_command")

    # Very short utterance (<= 5 units): reject unless crystal-clear todo/emotion/idea
    if units <= 5:
        if val_score >= 3 and units >= 4 and best_val_tag in ("待办", "情绪", "想法"):
            return _res("admit", f"strong_micro_signal:{best_val_tag}")
        return _res("reject", "short_fragment")

    # Short utterance (6..15 units): must have substantive signal; pure daily/chatter rejected
    if units <= 15:
        if val_score == 0:
            return _res("reject", "short_casual_no_signal")
        if val_score >= 4:
            return _res("admit", f"strong_short_signal:{best_val_tag}")
        return _res("semantic", f"borderline_short:{best_val_tag}")

    # Medium/long utterance (> 15 units)
    if val_score >= 3:
        return _res("admit", f"clear_valuable:{best_val_tag}")

    if units >= 32 and (val_score >= 1 or _SUBSTANTIVE_THOUGHT_RE.search(pol)):
        return _res("admit", "substantive_long_thought")

    return _res("semantic", f"borderline_medium:{primary_tag}")


_IPHONE_DEVICE_TOKENS = ("iphone", "ipad", "ios", "phone", "mobile")


def source_device_for(value: Any, default: str = "mac") -> str:
    """"iphone" when a device hint names a phone/tablet, else `default` ("mac")."""
    v = str(value or "").strip().lower()
    if v in ("iphone", "mac"):
        return v
    if any(tok in v for tok in _IPHONE_DEVICE_TOKENS):
        return "iphone"
    return default


def _escape_like(s: str) -> str:
    return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def _heatmap_level(count: int) -> int:
    if count <= 0:
        return 0
    if count <= 2:
        return 1
    if count <= 5:
        return 2
    if count <= 9:
        return 3
    return 4


class MurmurStore:
    """Append-only JSONL + SQLite FTS5 store for Murmurs."""

    def __init__(
        self,
        data_dir: Path,
        db_path: Path,
        *,
        on_created: Callable[[dict[str, Any]], None] | None = None,
    ) -> None:
        self.data_dir = Path(data_dir)
        self.db_path = Path(db_path)
        self.jsonl_path = self.data_dir / "murmurs.jsonl"
        self._lock = threading.Lock()
        self._last_updated_at = ""
        self._on_created = on_created
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.init_db()

    def set_on_created(self, callback: Callable[[dict[str, Any]], None] | None) -> None:
        self._on_created = callback

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=10.0)
        conn.execute("PRAGMA busy_timeout=10000")
        conn.row_factory = sqlite3.Row
        return conn

    def _next_updated_at_locked(self, conn: sqlite3.Connection | None = None) -> str:
        now = now_local()
        ts = now.isoformat(timespec="microseconds")
        floor = self._last_updated_at
        if conn is not None:
            row = conn.execute("SELECT COALESCE(MAX(updated_at), '') FROM murmurs").fetchone()
            db_max = str(row[0] or "") if row else ""
            if db_max > floor:
                floor = db_max
        if floor and ts <= floor:
            try:
                prev_dt = dt.datetime.fromisoformat(floor)
                ts = (prev_dt + dt.timedelta(microseconds=1)).isoformat(timespec="microseconds")
            except Exception:
                ts = f"{floor}+"
        self._last_updated_at = ts
        return ts

    def init_db(self) -> None:
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("PRAGMA journal_mode=WAL;")
                conn.executescript(
                    """
                    CREATE TABLE IF NOT EXISTS murmurs (
                        id TEXT PRIMARY KEY,
                        ts TEXT NOT NULL,
                        ts_epoch REAL NOT NULL,
                        date TEXT NOT NULL,
                        device TEXT NOT NULL,
                        source TEXT NOT NULL,
                        active_app TEXT NOT NULL,
                        active_app_bundle TEXT,
                        raw_verbatim TEXT NOT NULL,
                        polished_text TEXT NOT NULL,
                        tag TEXT NOT NULL,
                        tags_json TEXT NOT NULL,
                        cluster_id TEXT NOT NULL,
                        utterance_id TEXT,
                        audio_ms INTEGER,
                        asr_ms REAL,
                        polish_ms REAL,
                        lang_used TEXT,
                        deleted INTEGER NOT NULL DEFAULT 0,
                        deleted_at TEXT,
                        meta_json TEXT
                    );
                    CREATE INDEX IF NOT EXISTS idx_murmurs_ts ON murmurs(ts_epoch DESC);
                    CREATE INDEX IF NOT EXISTS idx_murmurs_date_del ON murmurs(date, deleted);
                    CREATE INDEX IF NOT EXISTS idx_murmurs_tag_del ON murmurs(tag, deleted);
                    CREATE INDEX IF NOT EXISTS idx_murmurs_cluster ON murmurs(cluster_id, deleted);

                    CREATE VIRTUAL TABLE IF NOT EXISTS murmurs_fts USING fts5(
                        id UNINDEXED,
                        raw_verbatim,
                        polished_text,
                        tag,
                        active_app,
                        content='murmurs',
                        content_rowid='rowid',
                        tokenize='trigram'
                    );
                    CREATE TRIGGER IF NOT EXISTS murmurs_ai AFTER INSERT ON murmurs BEGIN
                        INSERT INTO murmurs_fts(rowid, id, raw_verbatim, polished_text, tag, active_app)
                        VALUES (new.rowid, new.id, new.raw_verbatim, new.polished_text, new.tag, new.active_app);
                    END;
                    CREATE TRIGGER IF NOT EXISTS murmurs_ad AFTER DELETE ON murmurs BEGIN
                        INSERT INTO murmurs_fts(murmurs_fts, rowid, id, raw_verbatim, polished_text, tag, active_app)
                        VALUES ('delete', old.rowid, old.id, old.raw_verbatim, old.polished_text, old.tag, old.active_app);
                    END;
                    CREATE TRIGGER IF NOT EXISTS murmurs_au AFTER UPDATE OF raw_verbatim, polished_text, tag, active_app ON murmurs BEGIN
                        INSERT INTO murmurs_fts(murmurs_fts, rowid, id, raw_verbatim, polished_text, tag, active_app)
                        VALUES ('delete', old.rowid, old.id, old.raw_verbatim, old.polished_text, old.tag, old.active_app);
                        INSERT INTO murmurs_fts(rowid, id, raw_verbatim, polished_text, tag, active_app)
                        VALUES (new.rowid, new.id, new.raw_verbatim, new.polished_text, new.tag, new.active_app);
                    END;
                    """
                )
                cols = {r[1] for r in conn.execute("PRAGMA table_info(murmurs)").fetchall()}
                if "source_device" not in cols:
                    conn.execute("ALTER TABLE murmurs ADD COLUMN source_device TEXT NOT NULL DEFAULT 'mac'")
                    conn.execute(
                        "UPDATE murmurs SET source_device = 'iphone' "
                        "WHERE LOWER(device) LIKE '%iphone%' OR LOWER(device) LIKE '%ipad%'"
                    )
                if "updated_at" not in cols:
                    conn.execute("ALTER TABLE murmurs ADD COLUMN updated_at TEXT")
                    conn.execute("UPDATE murmurs SET updated_at = COALESCE(deleted_at, ts) WHERE updated_at IS NULL")
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_murmurs_source_device ON murmurs(source_device, ts_epoch DESC)"
                )
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_murmurs_updated_at ON murmurs(updated_at DESC)"
                )
                try:
                    conn.execute(
                        "CREATE INDEX IF NOT EXISTS idx_murmurs_client_id "
                        "ON murmurs(json_extract(meta_json, '$.client_id')) "
                        "WHERE meta_json IS NOT NULL AND json_valid(meta_json) "
                        "AND json_extract(meta_json, '$.client_id') IS NOT NULL"
                    )
                except sqlite3.OperationalError:
                    pass
                conn.commit()
                cnt = conn.execute("SELECT COUNT(*) FROM murmurs").fetchone()[0]
                if cnt == 0 and self.jsonl_path.exists() and self.jsonl_path.stat().st_size > 0:
                    self._replay_jsonl_locked(conn)
            finally:
                conn.close()

    def _replay_jsonl_locked(self, conn: sqlite3.Connection) -> None:
        with open(self.jsonl_path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except Exception:
                    continue
                if not isinstance(ev, dict):
                    continue
                event_type = ev.get("event", "create")
                if event_type == "delete":
                    mid = ev.get("id")
                    if mid:
                        del_at = ev.get("deleted_at") or now_local().isoformat(timespec="seconds")
                        upd_at = ev.get("updated_at") or del_at
                        conn.execute(
                            "UPDATE murmurs SET deleted = 1, deleted_at = ?, updated_at = ? WHERE id = ?",
                            (del_at, upd_at, mid),
                        )
                    continue
                if event_type == "update_text":
                    mid = ev.get("id")
                    new_text = ev.get("polished_text")
                    if mid and isinstance(new_text, str) and new_text.strip():
                        upd_at = ev.get("updated_at") or self._next_updated_at_locked(conn)
                        conn.execute(
                            "UPDATE murmurs SET polished_text = ?, updated_at = ? WHERE id = ?",
                            (new_text, upd_at, mid),
                        )
                        if isinstance(ev.get("meta"), dict):
                            conn.execute(
                                "UPDATE murmurs SET meta_json = ?, updated_at = ? WHERE id = ?",
                                (json.dumps(ev["meta"], ensure_ascii=False), upd_at, mid),
                            )
                    continue
                if event_type == "update_meta":
                    mid = ev.get("id")
                    new_meta = ev.get("meta")
                    if mid and isinstance(new_meta, dict):
                        upd_at = ev.get("updated_at") or self._next_updated_at_locked(conn)
                        conn.execute(
                            "UPDATE murmurs SET meta_json = ?, updated_at = ? WHERE id = ?",
                            (json.dumps(new_meta, ensure_ascii=False), upd_at, mid),
                        )
                    continue
                mid = ev.get("id")
                if not mid:
                    continue
                ts_iso, ts_epoch, date_str = parse_timestamp(ev.get("ts"))
                tags = ev.get("tags")
                tag = ev.get("tag") or (tags[0] if isinstance(tags, list) and tags else "日常")
                if not isinstance(tags, list) or not tags:
                    tags = [tag]
                cluster_id = ev.get("cluster_id") or f"cl_{date_str.replace('-', '')}_0000_{uuid.uuid4().hex[:4]}"
                meta = ev.get("meta") if isinstance(ev.get("meta"), dict) else {}
                conn.execute(
                    """
                    INSERT OR IGNORE INTO murmurs
                    (id, ts, ts_epoch, date, device, source, active_app, active_app_bundle,
                     raw_verbatim, polished_text, tag, tags_json, cluster_id, utterance_id,
                     audio_ms, asr_ms, polish_ms, lang_used, deleted, deleted_at, meta_json, source_device, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        mid,
                        ts_iso,
                        ts_epoch,
                        ev.get("date") or date_str,
                        ev.get("device") or "unknown",
                        ev.get("source") or "text",
                        ev.get("active_app") or "unknown",
                        ev.get("active_app_bundle"),
                        ev.get("raw_verbatim") or ev.get("polished_text") or "",
                        ev.get("polished_text") or ev.get("raw_verbatim") or "",
                        tag,
                        json.dumps(tags, ensure_ascii=False),
                        cluster_id,
                        ev.get("utterance_id"),
                        ev.get("audio_ms"),
                        ev.get("asr_ms"),
                        ev.get("polish_ms"),
                        ev.get("lang_used"),
                        1 if ev.get("deleted") else 0,
                        ev.get("deleted_at"),
                        json.dumps(meta, ensure_ascii=False),
                        source_device_for(ev.get("source_device") or ev.get("device")),
                        ev.get("updated_at") or ev.get("deleted_at") or ts_iso,
                    ),
                )
        conn.commit()

    def _resolve_cluster_id_locked(self, conn: sqlite3.Connection, ts_epoch: float, parsed_dt: dt.datetime) -> str:
        row = conn.execute(
            """
            SELECT cluster_id, ts_epoch
            FROM murmurs
            WHERE deleted = 0 AND ts_epoch BETWEEN ? AND ?
            ORDER BY ABS(ts_epoch - ?) ASC
            LIMIT 1
            """,
            (ts_epoch - CLUSTER_WINDOW_SEC, ts_epoch + CLUSTER_WINDOW_SEC, ts_epoch),
        ).fetchone()
        if row and row["cluster_id"]:
            return str(row["cluster_id"])
        return f"cl_{parsed_dt.strftime('%Y%m%d_%H%M%S')}_{uuid.uuid4().hex[:4]}"

    def _row_to_item(self, row: sqlite3.Row, cluster_sizes: dict[str, int] | None = None) -> dict[str, Any]:
        try:
            tags = json.loads(row["tags_json"]) if row["tags_json"] else [row["tag"]]
            if not isinstance(tags, list) or not tags:
                tags = [row["tag"]]
        except Exception:
            tags = [row["tag"]]
        try:
            meta = json.loads(row["meta_json"]) if row["meta_json"] else {}
            if not isinstance(meta, dict):
                meta = {}
        except Exception:
            meta = {}
        cid = row["cluster_id"]
        csize = cluster_sizes.get(cid, 1) if cluster_sizes is not None else 1
        capture_mode = meta.get("capture_mode") or ("dictation" if row["source"] == "dictation" else "murmur")
        return {
            "id": row["id"],
            "ts": row["ts"],
            "date": row["date"],
            "device": row["device"],
            "source_device": row["source_device"] if "source_device" in row.keys() else source_device_for(row["device"]),
            "source": row["source"],
            "capture_mode": capture_mode,
            "active_app": row["active_app"],
            "active_app_bundle": row["active_app_bundle"],
            "raw_verbatim": row["raw_verbatim"],
            "polished_text": row["polished_text"],
            "tag": row["tag"],
            "tags": tags,
            "cluster_id": cid,
            "cluster_size": csize,
            "utterance_id": row["utterance_id"],
            "audio_ms": row["audio_ms"],
            "asr_ms": row["asr_ms"],
            "polish_ms": row["polish_ms"],
            "lang_used": row["lang_used"],
            "deleted": bool(row["deleted"]),
            "pa_status": meta.get("pa_status", "pending"),
            "pa_target": meta.get("pa_target"),
            "pa_synced_at": meta.get("pa_synced_at"),
            "pa_handoff": meta.get("pa_handoff"),
            "selection": meta.get("selection"),
            "clipboard": meta.get("clipboard"),
            "meta": meta,
        }

    def create_murmur(
        self,
        *,
        raw_verbatim: str,
        polished_text: str | None = None,
        device: str = "mac",
        source: str = "text",
        active_app: str = "Murmur",
        active_app_bundle: str | None = None,
        tag: str | None = None,
        tags: list[str] | None = None,
        ts: str | None = None,
        utterance_id: str | None = None,
        audio_ms: int | None = None,
        asr_ms: float | None = None,
        polish_ms: float | None = None,
        lang_used: str | None = None,
        meta: dict[str, Any] | None = None,
        dedup_window_sec: float = 0.0,
        source_device: str | None = None,
    ) -> dict[str, Any]:
        raw_clean = (raw_verbatim or "").strip()
        pol_clean = (polished_text if polished_text is not None else raw_clean).strip()
        if not raw_clean and not pol_clean:
            raise ValueError("Empty murmur content")
        if not raw_clean:
            raw_clean = pol_clean
        if not pol_clean:
            pol_clean = raw_clean

        ts_iso, ts_epoch, date_str = parse_timestamp(ts)
        parsed_dt = dt.datetime.fromisoformat(ts_iso)
        murmur_id = f"m_{parsed_dt.strftime('%Y%m%d_%H%M%S')}_{uuid.uuid4().hex[:4]}"
        primary_tag, resolved_tags = classify_murmur(pol_clean or raw_clean, explicit_tag=tag, explicit_tags=tags)
        meta_obj = dict(meta) if isinstance(meta, dict) else {}
        resolved_source_device = source_device_for(source_device or device)

        raw_cid = meta_obj.get("client_id")
        client_id = raw_cid.strip() if isinstance(raw_cid, str) and raw_cid.strip() else None

        with self._lock:
            conn = self._connect()
            try:
                existing = None
                if client_id:
                    existing = conn.execute(
                        """
                        SELECT * FROM murmurs
                        WHERE meta_json IS NOT NULL
                          AND json_valid(meta_json)
                          AND json_extract(meta_json, '$.client_id') = ?
                        ORDER BY deleted ASC, ts_epoch DESC
                        LIMIT 1
                        """,
                        (client_id,),
                    ).fetchone()
                if existing is None and utterance_id:
                    existing = conn.execute(
                        "SELECT * FROM murmurs WHERE utterance_id = ? AND deleted = 0 LIMIT 1",
                        (utterance_id,),
                    ).fetchone()
                if existing is None and dedup_window_sec > 0:
                    existing = conn.execute(
                        """
                        SELECT * FROM murmurs
                        WHERE deleted = 0
                          AND ts_epoch BETWEEN ? AND ?
                          AND polished_text = ?
                        ORDER BY ABS(ts_epoch - ?) ASC
                        LIMIT 1
                        """,
                        (ts_epoch - dedup_window_sec, ts_epoch + dedup_window_sec, pol_clean, ts_epoch),
                    ).fetchone()
                if existing is not None:
                    cid = existing["cluster_id"]
                    if int(existing["deleted"]) != 0:
                        csize = conn.execute(
                            "SELECT COUNT(*) FROM murmurs WHERE cluster_id = ? AND deleted = 0",
                            (cid,),
                        ).fetchone()[0]
                        return self._row_to_item(existing, {cid: int(csize)})
                    try:
                        prev_meta = json.loads(existing["meta_json"]) if existing["meta_json"] else {}
                        if not isinstance(prev_meta, dict):
                            prev_meta = {}
                    except Exception:
                        prev_meta = {}
                    merged_meta = {**prev_meta, **meta_obj}
                    if prev_meta.get("capture_mode") == "murmur" or meta_obj.get("capture_mode") == "murmur":
                        merged_meta["capture_mode"] = "murmur"
                    if prev_meta.get("edited") is True:
                        merged_meta["edited"] = True
                    if merged_meta != prev_meta:
                        upd_at = self._next_updated_at_locked(conn)
                        with open(self.jsonl_path, "a", encoding="utf-8") as f:
                            f.write(
                                json.dumps(
                                    {"event": "update_meta", "id": existing["id"], "meta": merged_meta, "updated_at": upd_at},
                                    ensure_ascii=False,
                                )
                                + "\n"
                            )
                        conn.execute(
                            "UPDATE murmurs SET meta_json = ?, updated_at = ? WHERE id = ?",
                            (json.dumps(merged_meta, ensure_ascii=False), upd_at, existing["id"]),
                        )
                        conn.commit()
                    csize = conn.execute(
                        "SELECT COUNT(*) FROM murmurs WHERE cluster_id = ? AND deleted = 0",
                        (cid,),
                    ).fetchone()[0]
                    row = conn.execute("SELECT * FROM murmurs WHERE id = ?", (existing["id"],)).fetchone()
                    return self._row_to_item(row, {cid: int(csize)})

                cluster_id = self._resolve_cluster_id_locked(conn, ts_epoch, parsed_dt)
                updated_at = self._next_updated_at_locked(conn)
                jsonl_record = {
                    "event": "create",
                    "id": murmur_id,
                    "ts": ts_iso,
                    "date": date_str,
                    "device": device or "unknown",
                    "source_device": resolved_source_device,
                    "source": source or "text",
                    "active_app": active_app or "unknown",
                    "active_app_bundle": active_app_bundle or None,
                    "raw_verbatim": raw_clean,
                    "polished_text": pol_clean,
                    "tag": primary_tag,
                    "tags": resolved_tags,
                    "cluster_id": cluster_id,
                    "utterance_id": utterance_id or None,
                    "audio_ms": audio_ms,
                    "asr_ms": asr_ms,
                    "polish_ms": polish_ms,
                    "lang_used": lang_used,
                    "meta": meta_obj,
                }
                with open(self.jsonl_path, "a", encoding="utf-8") as f:
                    f.write(json.dumps(jsonl_record, ensure_ascii=False) + "\n")

                conn.execute(
                    """
                    INSERT INTO murmurs
                    (id, ts, ts_epoch, date, device, source, active_app, active_app_bundle,
                     raw_verbatim, polished_text, tag, tags_json, cluster_id, utterance_id,
                     audio_ms, asr_ms, polish_ms, lang_used, deleted, deleted_at, meta_json, source_device, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?, ?, ?)
                    """,
                    (
                        murmur_id,
                        ts_iso,
                        ts_epoch,
                        date_str,
                        device or "unknown",
                        source or "text",
                        active_app or "unknown",
                        active_app_bundle or None,
                        raw_clean,
                        pol_clean,
                        primary_tag,
                        json.dumps(resolved_tags, ensure_ascii=False),
                        cluster_id,
                        utterance_id or None,
                        audio_ms,
                        asr_ms,
                        polish_ms,
                        lang_used,
                        json.dumps(meta_obj, ensure_ascii=False),
                        resolved_source_device,
                        updated_at,
                    ),
                )
                conn.commit()
                csize = conn.execute(
                    "SELECT COUNT(*) FROM murmurs WHERE cluster_id = ? AND deleted = 0",
                    (cluster_id,),
                ).fetchone()[0]
                row = conn.execute("SELECT * FROM murmurs WHERE id = ?", (murmur_id,)).fetchone()
                created_item = self._row_to_item(row, {cluster_id: int(csize)})
            finally:
                conn.close()

        cb = self._on_created
        if cb is not None:
            try:
                cb(created_item)
            except Exception as exc:
                print(f"[murmurs_store] on_created hook error id={murmur_id}: {exc}", flush=True)
        return created_item

    def _build_query_clauses(
        self,
        *,
        date: str | None = None,
        date_from: str | None = None,
        date_to: str | None = None,
        q: str | None = None,
        tag: str | None = None,
        device: str | None = None,
        cluster_id: str | None = None,
        include_deleted: bool = False,
        force_like_search: bool = False,
        source_device: str | None = None,
    ) -> tuple[str, list[Any]]:
        clauses: list[str] = []
        params: list[Any] = []

        if not include_deleted:
            clauses.append("m.deleted = 0")
        if date and date.strip():
            clauses.append("m.date = ?")
            params.append(date.strip())
        if date_from and date_from.strip():
            clauses.append("m.date >= ?")
            params.append(date_from.strip())
        if date_to and date_to.strip():
            clauses.append("m.date <= ?")
            params.append(date_to.strip())
        if tag and tag.strip():
            t = tag.strip()
            esc_t = _escape_like(t)
            clauses.append("(m.tag = ? OR m.tags_json LIKE ? ESCAPE '\\')")
            params.extend([t, f'%"{esc_t}"%'])
        if device and device.strip():
            clauses.append("m.device = ?")
            params.append(device.strip())
        if cluster_id and cluster_id.strip():
            clauses.append("m.cluster_id = ?")
            params.append(cluster_id.strip())
        if source_device and source_device.strip():
            clauses.append("m.source_device = ?")
            params.append(source_device_for(source_device))

        if q and q.strip():
            tokens = [tok for tok in q.strip().split() if tok]
            fts_terms: list[str] = []
            like_terms: list[str] = []
            for tok in tokens:
                if not force_like_search and len(tok) >= 3:
                    fts_terms.append('"' + tok.replace('"', '""') + '"')
                else:
                    like_terms.append(tok)

            if fts_terms:
                clauses.append("m.rowid IN (SELECT rowid FROM murmurs_fts WHERE murmurs_fts MATCH ?)")
                params.append(" ".join(fts_terms))
            for tok in like_terms:
                like = f"%{_escape_like(tok)}%"
                clauses.append(
                    "(m.raw_verbatim LIKE ? ESCAPE '\\' OR m.polished_text LIKE ? ESCAPE '\\' "
                    "OR m.tag LIKE ? ESCAPE '\\' OR m.active_app LIKE ? ESCAPE '\\')"
                )
                params.extend([like, like, like, like])

        where_sql = ("WHERE " + " AND ".join(clauses)) if clauses else ""
        return where_sql, params

    def list_murmurs(
        self,
        *,
        date: str | None = None,
        date_from: str | None = None,
        date_to: str | None = None,
        q: str | None = None,
        tag: str | None = None,
        device: str | None = None,
        cluster_id: str | None = None,
        limit: int = 50,
        offset: int = 0,
        include_deleted: bool = False,
        source_device: str | None = None,
    ) -> dict[str, Any]:
        limit = min(max(int(limit), 1), 200)
        offset = max(int(offset), 0)

        conn = self._connect()
        try:
            where_sql, params = self._build_query_clauses(
                date=date,
                date_from=date_from,
                date_to=date_to,
                q=q,
                tag=tag,
                device=device,
                cluster_id=cluster_id,
                include_deleted=include_deleted,
                force_like_search=False,
                source_device=source_device,
            )
            used_like_fallback = False
            try:
                total = int(conn.execute(f"SELECT COUNT(*) FROM murmurs m {where_sql}", params).fetchone()[0])
                rows = conn.execute(
                    f"SELECT m.* FROM murmurs m {where_sql} ORDER BY m.ts_epoch DESC, m.rowid DESC LIMIT ? OFFSET ?",
                    [*params, limit, offset],
                ).fetchall()
            except sqlite3.OperationalError:
                used_like_fallback = True
                where_sql, params = self._build_query_clauses(
                    date=date,
                    date_from=date_from,
                    date_to=date_to,
                    q=q,
                    tag=tag,
                    device=device,
                    cluster_id=cluster_id,
                    include_deleted=include_deleted,
                    force_like_search=True,
                    source_device=source_device,
                )
                total = int(conn.execute(f"SELECT COUNT(*) FROM murmurs m {where_sql}", params).fetchone()[0])
                rows = conn.execute(
                    f"SELECT m.* FROM murmurs m {where_sql} ORDER BY m.ts_epoch DESC, m.rowid DESC LIMIT ? OFFSET ?",
                    [*params, limit, offset],
                ).fetchall()

            sig_where_sql, sig_params = self._build_query_clauses(
                date=date,
                date_from=date_from,
                date_to=date_to,
                q=q,
                tag=tag,
                device=device,
                cluster_id=cluster_id,
                include_deleted=True,
                force_like_search=used_like_fallback,
                source_device=source_device,
            )
            sig_row = conn.execute(
                f"SELECT COALESCE(SUM(CASE WHEN m.deleted = 0 THEN 1 ELSE 0 END), 0), "
                f"COALESCE(SUM(CASE WHEN m.deleted != 0 THEN 1 ELSE 0 END), 0), "
                f"COALESCE(MAX(COALESCE(m.updated_at, m.deleted_at, m.ts)), '') "
                f"FROM murmurs m {sig_where_sql}",
                sig_params,
            ).fetchone()
            sync_signature = f"{int(sig_row[0])}:{int(sig_row[1])}:{sig_row[2] or ''}"

            cluster_ids = list({r["cluster_id"] for r in rows if r["cluster_id"]})
            cluster_sizes: dict[str, int] = {}
            if cluster_ids:
                placeholders = ",".join("?" for _ in cluster_ids)
                del_cond = "" if include_deleted else "AND deleted = 0"
                for crow in conn.execute(
                    f"SELECT cluster_id, COUNT(*) AS cnt FROM murmurs "
                    f"WHERE cluster_id IN ({placeholders}) {del_cond} GROUP BY cluster_id",
                    cluster_ids,
                ):
                    cluster_sizes[str(crow["cluster_id"])] = int(crow["cnt"])

            items = [self._row_to_item(r, cluster_sizes) for r in rows]
            return {
                "items": items,
                "total": total,
                "limit": limit,
                "offset": offset,
                "has_more": (offset + len(items)) < total,
                "sync_signature": sync_signature,
                "filters": {
                    "date": date or None,
                    "date_from": date_from or None,
                    "date_to": date_to or None,
                    "q": q or None,
                    "tag": tag or None,
                    "device": device or None,
                    "cluster_id": cluster_id or None,
                    "source_device": source_device or None,
                },
            }
        finally:
            conn.close()

    def get_stats(self, days: int = 30) -> dict[str, Any]:
        days = min(max(int(days), 1), 365)
        today = now_local().date()
        today_str = today.strftime("%Y-%m-%d")
        week_start = today - dt.timedelta(days=today.weekday())
        week_start_str = week_start.strftime("%Y-%m-%d")
        last_7d_start_str = (today - dt.timedelta(days=6)).strftime("%Y-%m-%d")
        heatmap_start = today - dt.timedelta(days=days - 1)
        heatmap_start_str = heatmap_start.strftime("%Y-%m-%d")

        conn = self._connect()
        try:
            total_count = int(conn.execute("SELECT COUNT(*) FROM murmurs WHERE deleted = 0").fetchone()[0])
            today_count = int(
                conn.execute("SELECT COUNT(*) FROM murmurs WHERE deleted = 0 AND date = ?", (today_str,)).fetchone()[0]
            )
            week_count = int(
                conn.execute(
                    "SELECT COUNT(*) FROM murmurs WHERE deleted = 0 AND date >= ? AND date <= ?",
                    (week_start_str, today_str),
                ).fetchone()[0]
            )
            last_7d_count = int(
                conn.execute(
                    "SELECT COUNT(*) FROM murmurs WHERE deleted = 0 AND date >= ? AND date <= ?",
                    (last_7d_start_str, today_str),
                ).fetchone()[0]
            )

            day_counts: dict[str, int] = {}
            for row in conn.execute(
                "SELECT date, COUNT(*) AS cnt FROM murmurs WHERE deleted = 0 GROUP BY date ORDER BY date ASC"
            ):
                day_counts[str(row["date"])] = int(row["cnt"])

            active_days = len(day_counts)

            # Streak: consecutive days ending today (or yesterday if nothing recorded yet today)
            streak_days = 0
            cursor = today if day_counts.get(today_str, 0) > 0 else (today - dt.timedelta(days=1))
            while day_counts.get(cursor.strftime("%Y-%m-%d"), 0) > 0:
                streak_days += 1
                cursor -= dt.timedelta(days=1)

            heatmap: list[dict[str, Any]] = []
            for offset in range(days):
                d = (heatmap_start + dt.timedelta(days=offset)).strftime("%Y-%m-%d")
                c = day_counts.get(d, 0)
                heatmap.append({"date": d, "count": c, "level": _heatmap_level(c)})

            tag_counts: dict[str, int] = {t: 0 for t in CANONICAL_TAGS}
            for row in conn.execute(
                "SELECT tag, COUNT(*) AS cnt FROM murmurs WHERE deleted = 0 GROUP BY tag"
            ):
                t = str(row["tag"])
                tag_counts[t] = int(row["cnt"])

            tag_distribution = [
                {
                    "tag": t,
                    "count": c,
                    "ratio": round(c / total_count, 3) if total_count > 0 else 0.0,
                }
                for t, c in sorted(
                    tag_counts.items(),
                    key=lambda kv: (-kv[1], CANONICAL_TAGS.index(kv[0]) if kv[0] in CANONICAL_TAGS else 99),
                )
            ]

            devices: dict[str, int] = {}
            for row in conn.execute(
                "SELECT device, COUNT(*) AS cnt FROM murmurs WHERE deleted = 0 GROUP BY device ORDER BY cnt DESC"
            ):
                devices[str(row["device"])] = int(row["cnt"])

            recent_clusters = int(
                conn.execute(
                    "SELECT COUNT(DISTINCT cluster_id) FROM murmurs WHERE deleted = 0 AND date >= ?",
                    (heatmap_start_str,),
                ).fetchone()[0]
            )

            return {
                "today_count": today_count,
                "week_count": week_count,
                "last_7d_count": last_7d_count,
                "total_count": total_count,
                "active_days": active_days,
                "streak_days": streak_days,
                "today_date": today_str,
                "week_start": week_start_str,
                "heatmap_days": days,
                "heatmap": heatmap,
                "tags": tag_counts,
                "tag_distribution": tag_distribution,
                "devices": devices,
                "recent_clusters": recent_clusters,
            }
        finally:
            conn.close()

    def export_murmurs(self, *, source_device: str = "iphone", limit: int = 500) -> list[dict[str, Any]]:
        """Newest murmurs from one source device, deleted ones included so peers can mirror deletes."""
        limit = min(max(int(limit), 1), 1000)
        conn = self._connect()
        try:
            rows = conn.execute(
                "SELECT * FROM murmurs WHERE source_device = ? ORDER BY ts_epoch DESC LIMIT ?",
                (source_device_for(source_device), limit),
            ).fetchall()
            return [self._row_to_item(r) for r in rows]
        finally:
            conn.close()

    def import_murmur(self, item: dict[str, Any], *, origin: str) -> str:
        """Mirror one murmur from a peer under its own id: "inserted" | "deleted" | "updated" | "skip"."""
        mid = str(item.get("id") or "").strip()
        if not mid or not item.get("ts"):
            return "skip"
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT id, deleted, polished_text, meta_json FROM murmurs WHERE id = ?", (mid,)
                ).fetchone()
                if row is None:
                    if item.get("deleted"):
                        return "skip"
                    ts_iso, ts_epoch, date_str = parse_timestamp(item.get("ts"))
                    raw = (item.get("raw_verbatim") or item.get("polished_text") or "").strip()
                    pol = (item.get("polished_text") or raw).strip()
                    if not pol:
                        return "skip"
                    tag = item.get("tag") or "日常"
                    tags = item.get("tags") if isinstance(item.get("tags"), list) and item.get("tags") else [tag]
                    meta = dict(item.get("meta") or {}) if isinstance(item.get("meta"), dict) else {}
                    meta["synced_from"] = origin
                    sd = source_device_for(item.get("source_device") or item.get("device"))
                    cluster_id = item.get("cluster_id") or f"cl_{date_str.replace('-', '')}_peer_{mid[-4:]}"
                    record = {
                        "event": "create",
                        "id": mid,
                        "ts": ts_iso,
                        "date": date_str,
                        "device": item.get("device") or "unknown",
                        "source_device": sd,
                        "source": item.get("source") or "voice",
                        "active_app": item.get("active_app") or "unknown",
                        "active_app_bundle": item.get("active_app_bundle"),
                        "raw_verbatim": raw or pol,
                        "polished_text": pol,
                        "tag": tag,
                        "tags": tags,
                        "cluster_id": cluster_id,
                        "utterance_id": item.get("utterance_id"),
                        "audio_ms": item.get("audio_ms"),
                        "asr_ms": item.get("asr_ms"),
                        "polish_ms": item.get("polish_ms"),
                        "lang_used": item.get("lang_used"),
                        "meta": meta,
                    }
                    with open(self.jsonl_path, "a", encoding="utf-8") as f:
                        f.write(json.dumps(record, ensure_ascii=False) + "\n")
                    upd_at = self._next_updated_at_locked(conn)
                    conn.execute(
                        """
                        INSERT OR IGNORE INTO murmurs
                        (id, ts, ts_epoch, date, device, source, active_app, active_app_bundle,
                         raw_verbatim, polished_text, tag, tags_json, cluster_id, utterance_id,
                         audio_ms, asr_ms, polish_ms, lang_used, deleted, deleted_at, meta_json, source_device, updated_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?, ?, ?)
                        """,
                        (
                            mid, ts_iso, ts_epoch, date_str, record["device"], record["source"],
                            record["active_app"], record["active_app_bundle"], record["raw_verbatim"], pol,
                            tag, json.dumps(tags, ensure_ascii=False), cluster_id, record["utterance_id"],
                            record["audio_ms"], record["asr_ms"], record["polish_ms"], record["lang_used"],
                            json.dumps(meta, ensure_ascii=False), sd, upd_at,
                        ),
                    )
                    conn.commit()
                    return "inserted"
                if item.get("deleted") and not int(row["deleted"]):
                    deleted_at = item.get("deleted_at") or now_local().isoformat(timespec="seconds")
                    upd_at = self._next_updated_at_locked(conn)
                    with open(self.jsonl_path, "a", encoding="utf-8") as f:
                        f.write(
                            json.dumps(
                                {"event": "delete", "id": mid, "deleted_at": deleted_at, "updated_at": upd_at, "reason": f"peer:{origin}"},
                                ensure_ascii=False,
                            )
                            + "\n"
                        )
                    conn.execute(
                        "UPDATE murmurs SET deleted = 1, deleted_at = ?, updated_at = ? WHERE id = ?",
                        (deleted_at, upd_at, mid),
                    )
                    conn.commit()
                    return "deleted"
                new_text = (item.get("polished_text") or "").strip()
                # The peer still has the text from before an edit made here.
                if '"edited": true' in (row["meta_json"] or ""):
                    return "skip"
                if not item.get("deleted") and not int(row["deleted"]) and new_text and new_text != row["polished_text"]:
                    upd_at = self._next_updated_at_locked(conn)
                    with open(self.jsonl_path, "a", encoding="utf-8") as f:
                        f.write(
                            json.dumps(
                                {"event": "update_text", "id": mid, "polished_text": new_text, "updated_at": upd_at},
                                ensure_ascii=False,
                            )
                            + "\n"
                        )
                    conn.execute(
                        "UPDATE murmurs SET polished_text = ?, updated_at = ? WHERE id = ?",
                        (new_text, upd_at, mid),
                    )
                    conn.commit()
                    return "updated"
                return "skip"
            finally:
                conn.close()

    def delete_murmur(self, murmur_id: str, reason: str = "user_delete") -> dict[str, Any] | None:
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT id, deleted, deleted_at FROM murmurs WHERE id = ?",
                    (murmur_id,),
                ).fetchone()
                if not row:
                    return None
                if int(row["deleted"]) == 1:
                    return {
                        "ok": True,
                        "id": murmur_id,
                        "deleted": True,
                        "already_deleted": True,
                        "deleted_at": row["deleted_at"],
                    }
                deleted_at = now_local().isoformat(timespec="seconds")
                upd_at = self._next_updated_at_locked(conn)
                tombstone = {
                    "event": "delete",
                    "id": murmur_id,
                    "deleted_at": deleted_at,
                    "updated_at": upd_at,
                    "reason": reason,
                }
                with open(self.jsonl_path, "a", encoding="utf-8") as f:
                    f.write(json.dumps(tombstone, ensure_ascii=False) + "\n")

                conn.execute(
                    "UPDATE murmurs SET deleted = 1, deleted_at = ?, updated_at = ? WHERE id = ?",
                    (deleted_at, upd_at, murmur_id),
                )
                conn.commit()
                return {
                    "ok": True,
                    "id": murmur_id,
                    "deleted": True,
                    "already_deleted": False,
                    "deleted_at": deleted_at,
                }
            finally:
                conn.close()

    def get_murmur(
        self,
        murmur_id: str,
        *,
        client_id: str | None = None,
        include_deleted: bool = False,
    ) -> dict[str, Any] | None:
        conn = self._connect()
        try:
            del_sql = "" if include_deleted else "AND deleted = 0"
            row = conn.execute(
                f"SELECT * FROM murmurs WHERE id = ? {del_sql} LIMIT 1",
                (murmur_id,),
            ).fetchone()
            if row is None:
                lookup_cid = (client_id or murmur_id or "").strip()
                if lookup_cid:
                    like = f'%"{_escape_like(lookup_cid)}"%'
                    candidates = conn.execute(
                        f"SELECT * FROM murmurs WHERE meta_json LIKE ? ESCAPE '\\' {del_sql} "
                        "ORDER BY ts_epoch DESC LIMIT 20",
                        (like,),
                    ).fetchall()
                    for cand in candidates:
                        try:
                            cmeta = json.loads(cand["meta_json"]) if cand["meta_json"] else {}
                        except Exception:
                            cmeta = {}
                        if isinstance(cmeta, dict) and str(cmeta.get("client_id") or "") == lookup_cid:
                            row = cand
                            break
            if row is None:
                return None
            cid = row["cluster_id"]
            csize = conn.execute(
                "SELECT COUNT(*) FROM murmurs WHERE cluster_id = ? AND deleted = 0",
                (cid,),
            ).fetchone()[0]
            return self._row_to_item(row, {cid: int(csize)})
        finally:
            conn.close()

    def update_murmur_meta(
        self,
        murmur_id: str,
        meta_patch: dict[str, Any],
    ) -> dict[str, Any] | None:
        if not isinstance(meta_patch, dict):
            raise ValueError("meta_patch must be a dict")
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM murmurs WHERE id = ? LIMIT 1",
                    (murmur_id,),
                ).fetchone()
                if row is None:
                    return None
                try:
                    prev_meta = json.loads(row["meta_json"]) if row["meta_json"] else {}
                    if not isinstance(prev_meta, dict):
                        prev_meta = {}
                except Exception:
                    prev_meta = {}
                merged_meta = {**prev_meta, **meta_patch}
                upd_at = self._next_updated_at_locked(conn)
                with open(self.jsonl_path, "a", encoding="utf-8") as f:
                    f.write(
                        json.dumps(
                            {"event": "update_meta", "id": murmur_id, "meta": merged_meta, "updated_at": upd_at},
                            ensure_ascii=False,
                        )
                        + "\n"
                    )
                conn.execute(
                    "UPDATE murmurs SET meta_json = ?, updated_at = ? WHERE id = ?",
                    (json.dumps(merged_meta, ensure_ascii=False), upd_at, murmur_id),
                )
                conn.commit()
                cid = row["cluster_id"]
                csize = conn.execute(
                    "SELECT COUNT(*) FROM murmurs WHERE cluster_id = ? AND deleted = 0",
                    (cid,),
                ).fetchone()[0]
                updated = conn.execute("SELECT * FROM murmurs WHERE id = ?", (murmur_id,)).fetchone()
                return self._row_to_item(updated, {cid: int(csize)})
            finally:
                conn.close()

    def find_by_utterance_id(self, utterance_id: str) -> dict[str, Any] | None:
        """Return the live murmur created from a given utterance, if any."""
        if not utterance_id:
            return None
        conn = self._connect()
        try:
            row = conn.execute(
                "SELECT id FROM murmurs WHERE utterance_id = ? AND deleted = 0 ORDER BY ts_epoch DESC LIMIT 1",
                (utterance_id,),
            ).fetchone()
        finally:
            conn.close()
        return self.get_murmur(row["id"]) if row else None

    def update_murmur_text(
        self,
        murmur_id: str,
        polished_text: str,
        meta_patch: dict[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        """Rewrite a murmur's polished text in place (inline re-dictation merge). Logged to JSONL for replay."""
        new_text = (polished_text or "").strip()
        if not new_text:
            raise ValueError("Empty murmur text")
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM murmurs WHERE id = ? AND deleted = 0 LIMIT 1",
                    (murmur_id,),
                ).fetchone()
                if row is None:
                    return None
                try:
                    prev_meta = json.loads(row["meta_json"]) if row["meta_json"] else {}
                    if not isinstance(prev_meta, dict):
                        prev_meta = {}
                except Exception:
                    prev_meta = {}
                merged_meta = {**prev_meta, **(meta_patch or {})}
                upd_at = self._next_updated_at_locked(conn)
                with open(self.jsonl_path, "a", encoding="utf-8") as f:
                    f.write(
                        json.dumps(
                            {"event": "update_text", "id": murmur_id, "polished_text": new_text, "meta": merged_meta, "updated_at": upd_at},
                            ensure_ascii=False,
                        )
                        + "\n"
                    )
                conn.execute(
                    "UPDATE murmurs SET polished_text = ?, meta_json = ?, updated_at = ? WHERE id = ?",
                    (new_text, json.dumps(merged_meta, ensure_ascii=False), upd_at, murmur_id),
                )
                conn.commit()
                cid = row["cluster_id"]
                csize = conn.execute(
                    "SELECT COUNT(*) FROM murmurs WHERE cluster_id = ? AND deleted = 0",
                    (cid,),
                ).fetchone()[0]
                updated = conn.execute("SELECT * FROM murmurs WHERE id = ?", (murmur_id,)).fetchone()
                return self._row_to_item(updated, {cid: int(csize)})
            finally:
                conn.close()

    def count_active(self) -> int:
        conn = self._connect()
        try:
            return int(conn.execute("SELECT COUNT(*) FROM murmurs WHERE deleted = 0").fetchone()[0])
        finally:
            conn.close()
