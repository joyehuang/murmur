"""Learning and recall of misheard names, against a real SQLite store."""

import os

import pytest

import adaptive_lexicon as A
import peer_sync as P


@pytest.fixture
def lexicon(tmp_path):
    return A.AdaptiveLexicon(tmp_path / "lexicon.sqlite", seed_provider=dict)


def hints(lexicon, text):
    return [(h["span"], h["right"]) for h in lexicon.recall(text)["hints"]]


@pytest.mark.parametrize(
    "wrong, right",
    [("Cooper Netes", "Kubernetes"), ("Merman", "Murmur"), ("minimax codd", "MiniMax Code"), ("陈鱼", "冗余"), ("Muse Amber", "Muse Ember"), ("Quinn", "Qwen")],
)
def test_sound_alike_fix_is_active_at_once(lexicon, wrong, right):
    result = lexicon.learn(wrong, right)
    assert result["entry"]["status"] == "active"
    assert result["recall_check"]["recalled"] is True


@pytest.mark.parametrize(
    "wrong, right",
    [("the", "The"), ("今天的", "今天得"), ("12", "十二"), ("昨天", "今天"), ("Vercel", "Cloudflare"), ("Postgres", "MySQL"),
     ("删除", "保留"), ("GitHub", "GitLab CI pipeline"), ("x" * 60, "y"), ("Card D", "Card D"), ("", "x")],
)
def test_rewrites_and_synonyms_are_rejected(lexicon, wrong, right):
    with pytest.raises(ValueError):
        lexicon.learn(wrong, right)


def test_recall_finds_variants_without_hijacking_plain_words(lexicon):
    lexicon.learn("Muse Amber", "Muse Ember")
    lexicon.learn("Card B", "Card D")
    lexicon.learn("Quinn", "Qwen")
    assert hints(lexicon, "我刚用 Muse Amber 测了一下")[:1] == [("Muse Amber", "Muse Ember")]
    assert ("Card B", "Card D") in hints(lexicon, "比 Card B. 快多了")
    assert ("Muse Umber", "Muse Ember") in hints(lexicon, "Muse Umber 好像更快")
    assert ("千问", "Qwen") in hints(lexicon, "千问 3.5 发布了")
    assert hints(lexicon, "the amber light is on") == []
    assert hints(lexicon, "今天看你干嘛，不太行") == []


def test_agent_fixes_never_become_blind_replacements(lexicon):
    for _ in range(5):
        lexicon.learn("Card B", "Card D")
    entry = next(e for e in lexicon.list_entries() if e["wrong"] == "Card B" and e["kind"] == "fix")
    assert (entry["auto_apply"], entry["user_votes"]) == (0, 0)
    assert lexicon.apply_auto_fixes("Card B") == ("Card B", [])


def test_entry_disabled_by_the_owner_stays_disabled(lexicon):
    entry_id = lexicon.learn("Card B", "Card D")["entry"]["id"]
    lexicon.set_status(entry_id, "disabled")
    assert lexicon.learn("Card B", "Card D")["disabled_by_owner"] is True


def test_owner_switches_on_a_replacement_and_later_votes_keep_it(lexicon):
    entry_id = lexicon.learn("rep", "repo")["entry"]["id"]
    assert lexicon.update_entry(entry_id, auto_apply=True)["auto_apply"] == 1
    lexicon.learn("rep", "repo")
    lexicon.add_vote("fix", "rep", "repo", "polish_diff")
    lexicon.rebuild_index()
    assert lexicon.apply_auto_fixes("这个 rep 里的 report 和 reps") == ("这个 repo 里的 report 和 reps", ["rep->repo"])


def test_an_activated_candidate_stays_active_after_a_weak_vote(lexicon):
    entry_id = lexicon.add_vote("fix", "repple", "repo", "polish_diff")["id"]
    lexicon.update_entry(entry_id, status="active")
    assert lexicon.add_vote("fix", "repple", "repo", "polish_diff", weight=0.1)["status"] == "active"


def test_editing_a_replacement_back_switches_it_off(lexicon):
    entry_id = lexicon.learn("rep", "repo")["entry"]["id"]
    lexicon.update_entry(entry_id, auto_apply=True)
    lexicon.add_vote("fix", "repo", "rep", "user_edit")
    lexicon.rebuild_index()
    assert lexicon.apply_auto_fixes("sales rep") == ("sales rep", [])


def test_deleted_entry_leaves_the_list_and_is_not_learned_again(lexicon):
    entry_id = lexicon.add_vote("term", "", "REPL", "pi_context")["id"]
    lexicon.update_entry(entry_id, status="deleted")
    for _ in range(5):
        lexicon.add_vote("term", "", "REPL", "history_term")
    assert [e for e in lexicon.list_entries() if e["right"] == "REPL"] == []
    assert lexicon.vocabulary() == []


def test_screen_text_does_not_bring_back_a_word_the_owner_switched_off(lexicon):
    def screen_hints():
        return [h["right"] for h in lexicon.recall("reply 一下邮件", context_texts=["Python REPL"])["hints"]]

    assert screen_hints() == ["REPL"]
    term_id = lexicon.add_vote("term", "", "REPL", "history_term")["id"]
    lexicon.update_entry(term_id, status="disabled")
    assert screen_hints() == []
    lexicon.update_entry(term_id, status="active")
    fix_id = lexicon.learn("REPL", "repo")["entry"]["id"]
    lexicon.update_entry(fix_id, auto_apply=True)
    assert screen_hints() == []


def test_only_an_active_fix_can_replace_automatically(lexicon):
    term_id = lexicon.add_vote("term", "", "REPL", "pi_context")["id"]
    fix_id = lexicon.learn("rep", "repo")["entry"]["id"]
    with pytest.raises(ValueError):
        lexicon.update_entry(term_id, auto_apply=True)
    with pytest.raises(ValueError):
        lexicon.update_entry(fix_id, status="disabled", auto_apply=True)
    lexicon.update_entry(fix_id, auto_apply=True)
    assert lexicon.update_entry(fix_id, status="disabled")["auto_apply"] == 0
    assert lexicon.update_entry(999, status="active") is None


def test_learned_entries_survive_peer_sync(lexicon):
    lexicon.learn("Muse Amber", "Muse Ember")
    learned = lexicon.export_learned()
    received = P.sanitize_owner_lexicon_payload({"terms": [], "learned": [*learned, {"kind": "evil"}, "junk"]})["learned"]
    assert len(received) == len(learned)
    peer = A.SyncedLearnedRecall(lambda: (1, received))
    assert ("Muse Amber", "Muse Ember") in [(h["span"], h["right"]) for h in peer.recall("I tested Muse Amber")["hints"]]


def test_repeated_reads_do_not_leak_file_descriptors(lexicon):
    lexicon.learn("Muse Amber", "Muse Ember")
    lexicon.stats()
    before = len(os.listdir("/dev/fd"))
    for _ in range(120):
        lexicon.stats()
        lexicon.vocabulary()
        lexicon.list_entries()
    after = len(os.listdir("/dev/fd"))
    assert after - before <= 5


def test_explicit_fix_still_recalls_when_wrong_word_is_an_active_term(lexicon):
    term_id = lexicon.add_vote("term", "", "REPL", "pi_context")["id"]
    lexicon.update_entry(term_id, status="active")
    assert "repl" in lexicon._get_index().known_terms

    res = lexicon.learn("REPL", "repo")
    assert res["recall_check"]["recalled"] is True
    assert ("REPL", "repo") in hints(lexicon, "看一下 REPL 里的代码")
    assert ("repl", "repo") in hints(lexicon, "看一下 repl 里的代码")


def test_exact_alias_bonus_is_case_insensitive(lexicon):
    lexicon.learn("REPL", "repo")
    upper = next(h for h in lexicon.recall("看一下 REPL 里的代码")["hints"] if h["right"] == "repo")
    lower = next(h for h in lexicon.recall("看一下 repl 里的代码")["hints"] if h["right"] == "repo")
    assert upper["score"] == lower["score"]


def test_auto_apply_word_boundaries_allow_sentence_dot_but_protect_identifiers(lexicon):
    entry_id = lexicon.learn("rep", "repo")["entry"]["id"]
    updated = lexicon.update_entry(entry_id, auto_apply=True)
    assert updated is not None and updated["id"] == entry_id and updated["auto_apply"] == 1

    assert lexicon.apply_auto_fixes("看一下 rep.") == ("看一下 repo.", ["rep->repo"])
    assert lexicon.apply_auto_fixes("看一下 rep. 下一句") == ("看一下 repo. 下一句", ["rep->repo"])
    assert lexicon.apply_auto_fixes("看看 rep-1、my-rep、rep.js、foo.rep 和 foo.rep.js") == (
        "看看 rep-1、my-rep、rep.js、foo.rep 和 foo.rep.js",
        [],
    )

    lexicon.executor.submit(lambda: None).result(timeout=5)
    entry = next(e for e in lexicon.list_entries() if e["id"] == entry_id)
    assert entry["hits"] == 2
