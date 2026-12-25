"""Speech recognition output for a fictional owner's domains, using the shipped example profile."""

import json
from pathlib import Path

import pytest

from spoken_domains import SpokenDomains, strip_echoed_context

PROFILE = json.loads((Path(__file__).resolve().parent.parent / "owner_profile.example.json").read_text(encoding="utf-8"))
OWNER = SpokenDomains(PROFILE["domains"])


@pytest.mark.parametrize(
    "heard, want",
    [
        ("Alex chen 点 dev", "alexchen.dev"),
        ("alec陈点def打不开了", "alexchen.dev 打不开了"),
        ("艾丽晨点App的那个小游戏", "alexchen.app 的那个小游戏"),
        ("我们把艾力陈点代上线了", "我们把 alexchen.dev 上线了"),
        ("Alex Chan dot dev", "alexchen.dev"),
        ("alexchen 点 dev 和 alexchen点app", "alexchen.dev 和 alexchen.app"),
        ("block 点 Alex chen 点 dev", "blog.alexchen.dev"),
        ("看看 staging.alexchen.dev", "看看 staging.alexchen.dev"),
    ],
)
def test_restores_spoken_domains(heard, want):
    assert OWNER.normalize(heard) == want
    assert OWNER.normalize(want) == want


@pytest.mark.parametrize(
    "text",
    [
        "I'm Alex Chen. App design is my job.",
        "Alex Chen 点菜",
        "打开设置点 dev 模式",
        "早晨点进去看看",
        "alexchen点密码是什么",
    ],
)
def test_leaves_everyday_text_alone(text):
    assert OWNER.normalize(text) == text


def test_polisher_cannot_swap_the_suffix():
    assert OWNER.reconcile("就 alexchen.dev 的小游戏", "alexchen.app 的小游戏") == "就 alexchen.app 的小游戏"


def test_everyday_homophone_of_the_name_is_restored_unless_the_name_was_meant():
    owner = SpokenDomains({**PROFILE["domains"], "display_name": "Joey", "everyday_homophones": ["周一"]})
    assert owner.reconcile("Joey 点零的时候我不在", "周一点零的时候我不在。") == "周一点零的时候我不在"
    assert owner.reconcile("我叫 Joey", "我叫周一") == "我叫 Joey"


def test_without_a_profile_nothing_is_rewritten():
    nobody = SpokenDomains(None)
    assert nobody.normalize("Alex chen 点 dev") == "Alex chen 点 dev"
    assert nobody.reconcile("alexchen.dev", "alexchen.app") == "alexchen.dev"


def test_context_echoed_by_the_polisher_is_dropped_but_spoken_repeats_stay():
    ctx = "先跑一遍这条命令: npm install example-package"
    assert strip_echoed_context(ctx + "\n\n再启动服务", ctx, "然后启动服务") == "再启动服务"
    assert strip_echoed_context(ctx + "\n\n好", ctx, ctx + "好") == ctx + "\n\n好"
