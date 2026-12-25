"""A long dictation must never be pasted as one word."""

import pytest

import adaptive_lexicon as A
import inline_guard as G

LONG = "每周五下午开例会,那个投影仪要提前半小时预热,会议纪要也得整理进docs里面归档,反正流程挺长的。"


@pytest.mark.parametrize(
    "spoken, polished, collapsed",
    [
        (LONG, "docs", True),
        (LONG, "", True),
        (LONG, LONG.replace("那个", "").replace("反正", ""), False),
        ("Opus 五五", "Opus 5.5", False),
        ("艾力陈点代", "alexchen.dev", False),
    ],
)
def test_collapsed(spoken, polished, collapsed):
    assert G.collapsed(spoken, polished) is collapsed


def test_visible_drops_only_invisible_filler():
    assert (G.visible("\n\u200b") or "").strip() == ""
    assert G.visible("，所以很卡") == "，所以很卡"
    assert G.visible(None) is None


@pytest.mark.parametrize("spoken, want", [("这个编辑器支持多个tabs", []), ("我在用 Tabless 听写", ["Typeless"])])
def test_recall_does_not_turn_plain_words_into_names(spoken, want):
    index = A.PhoneticIndex([A.Entry("t:1", "fix", "Tabless", "Typeless", 0.9, 0, "seed")])
    assert [h["right"] for h in A.recall_with_index(index, spoken)["hints"]] == want
