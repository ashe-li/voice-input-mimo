"""Tests for engine.zhtw_rules: rule filtering and exception-aware swap."""

import json
from pathlib import Path

import pytest

from engine import zhtw_rules
from engine.zhtw_rules import EMPTY_TABLE, build_table, load_table, swap

RULESET = Path(__file__).resolve().parents[2] / "server" / "zhtw_ruleset.json"


def rule(src, dst, **extra):
    return {"from": src, "to": [dst], "type": "cross_strait", **extra}


def test_keeps_plain_cross_strait_rule():
    table = build_table([rule("賬號", "帳號")])
    assert swap("我的賬號", table) == "我的帳號"


@pytest.mark.parametrize("entry", [
    rule("類", "類別"),                                   # single char
    rule("數字", "數位", context_clues=["技術"]),          # context rule
    {"from": "透過", "to": ["藉由"], "type": "translationese"},
    {"from": "可以看到", "to": [""], "type": "ai_filler"},
    rule("在線", "線上"),                                  # denylisted
    rule("同樣", "同樣"),                                  # no-op
    {"from": "數據", "to": [], "type": "cross_strait"},    # no target
])
def test_filters_out_unsafe_rules(entry):
    assert len(build_table([entry])) == 0


def test_target_may_be_dict():
    table = build_table([{"from": "數據", "to": [{"text": "資料"}], "type": "cross_strait"}])
    assert swap("數據", table) == "資料"


def test_honours_exceptions():
    table = build_table([rule("算法", "演算法", exceptions=["演算法"])])
    assert swap("演算法和算法", table) == "演算法和演算法"


def test_exception_with_source_in_middle():
    table = build_table([rule("終端", "終端機", exceptions=["終端機", "行動終端"])])
    assert swap("行動終端與終端", table) == "行動終端與終端機"


def test_single_pass_does_not_rematch_output():
    table = build_table([rule("算法", "演算法"), rule("演算", "推演")])
    assert swap("算法", table) == "演算法"


def test_longest_match_wins():
    table = build_table([rule("全棧", "全端"), rule("棧幀", "堆疊框")])
    assert swap("全棧工程師", table) == "全端工程師"


def test_empty_inputs():
    assert swap("", build_table([rule("賬號", "帳號")])) == ""
    assert swap("賬號", EMPTY_TABLE) == "賬號"
    assert build_table([None, "x"]) is EMPTY_TABLE


def test_load_missing_and_malformed(tmp_path):
    assert load_table(tmp_path / "missing.json") is EMPTY_TABLE
    bad = tmp_path / "bad.json"
    bad.write_text("{not json", encoding="utf-8")
    assert load_table(bad) is EMPTY_TABLE


def test_load_from_file(tmp_path):
    path = tmp_path / "rules.json"
    path.write_text(json.dumps({"spelling_rules": [rule("賬號", "帳號")]}, ensure_ascii=False), encoding="utf-8")
    assert swap("賬號", load_table(path)) == "帳號"


@pytest.mark.skipif(not RULESET.exists(), reason="vendored ruleset not present")
@pytest.mark.parametrize("text, expected", [
    ("類似的方法", "類似的方法"),
    ("給我一個點頭", "給我一個點頭"),
    ("透過這個工具", "透過這個工具"),
    ("通知負責的工程師", "通知負責的工程師"),
    ("確認數字都是最新的", "確認數字都是最新的"),
    ("可能可以看到血管", "可能可以看到血管"),
    ("其實參與的人", "其實參與的人"),
    ("額外設計", "額外設計"),
    ("當前端工程師", "當前端工程師"),
    ("銀行業", "銀行業"),
    ("最新的演算法推薦", "最新的演算法推薦"),
    ("我們可以在線上繼續", "我們可以在線上繼續"),
    ("給我一些許可權", "給我一些權限"),
    ("一個賬號", "一個帳號"),
    ("更完整的計劃", "更完整的計畫"),
    ("即時反饋", "即時回饋"),
    ("可以自定義", "可以自訂"),
    ("確認閾值設定", "確認門檻值設定"),
])
def test_real_ruleset_regressions(text, expected):
    assert swap(text, load_table(RULESET)) == expected


@pytest.mark.skipif(not RULESET.exists(), reason="vendored ruleset not present")
def test_real_ruleset_size_is_filtered():
    size = len(load_table(RULESET))
    assert 1000 < size < 1400
    assert not (zhtw_rules.DENYLIST & set(load_table(RULESET).rules))
