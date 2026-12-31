"""Tests for engine.disfluency. All sentences are made up."""

import pytest

from engine import disfluency
from engine.disfluency import apply, clean, load_lexicon, resolve_mode


@pytest.mark.parametrize("text, expected", [
    ("呃，明天的會議改到三點。", "明天的會議改到三點。"),
    ("我想，呃，先看報表。", "我想，先看報表。"),
    ("我想先呃看報表。", "我想先看報表。"),
    ("報表好了。嗯，接著寄出。", "報表好了。接著寄出。"),
    ("先這樣呃。", "先這樣。"),
    ("嗯嗯，我知道了", "我知道了"),
    ("打開呃 dashboard 看一下", "打開 dashboard 看一下"),
    ("然後，啊，還有一件事", "然後，還有一件事"),
    ("um, 這個 build 會 uh fail", "這個 build 會 fail"),
])
def test_removes_hesitation_sounds(text, expected):
    assert clean(text) == expected


@pytest.mark.parametrize("text, expected", [
    ("這張圖，就是，呃，昨天的版本", "這張圖，昨天的版本"),
    ("這張圖，呃，就是，昨天的版本", "這張圖，昨天的版本"),
    ("重點就是，昨天的數字", "重點就是，昨天的數字"),
    ("對，就是，這個", "對，就是，這個"),
])
def test_drops_jiushi_only_next_to_a_hesitation(text, expected):
    assert clean(text) == expected


@pytest.mark.parametrize("text, expected", [
    ("這份資資料", "這份資料"),
    ("把鏡鏡鏡頭擦乾淨", "把鏡頭擦乾淨"),
    ("我我覺得可可以", "我覺得可以"),
    ("因因為時間不夠", "因為時間不夠"),
    ("而而且很便宜", "而且很便宜"),
    ("昨天說的的那件事", "昨天說的那件事"),
    ("這是昨天說的的。", "這是昨天說的。"),
    ("這這個很好", "這個很好"),
])
def test_collapses_stuttered_character(text, expected):
    assert clean(text) == expected


@pytest.mark.parametrize("text, expected", [
    ("他們應該應該到了", "他們應該到了"),
    ("我覺得我覺得不錯", "我覺得不錯"),
    ("有沒有有沒有空", "有沒有空"),
    ("因為，因為下雨了", "因為下雨了"),
    ("我，我想改期", "我想改期"),
    ("check the the log", "check the log"),
])
def test_collapses_repeated_words(text, expected):
    assert clean(text) == expected


@pytest.mark.parametrize("text", [
    # reduplication
    "謝謝", "媽媽在看看報紙", "慢慢來", "天天運動", "剛剛好", "常常這樣", "試試看",
    "乾乾淨淨", "的的確確", "很多很多人", "研究研究再說", "大家開心開心一下", "讓大家高興高興。", "卿卿我我",
    "一個一個來", "一步一步做", "蹦蹦跳跳", "壓壓驚", "吃涮涮鍋", "好好吃飯",
    # agreement and emphasis
    "對對對", "是是是，沒錯", "好好好", "不要不要", "真的真的很好", "不，不要",
    # same character across a word boundary
    "今天天氣不錯", "網路路由設定", "軟體體驗", "開會會議室", "目的的話", "他現在在家",
    "為了了解狀況", "勞動部部長", "飲料店店員", "垃圾車車速", "因為為期三天",
    "權限限制太多", "部署部署腳本", "兩個版本版本號不同",
    # single-character verb or preposition before a word
    "對對方說", "有有效的方法", "用用戶的角度", "我想問問題", "幫我把把關",
    "他告訴我我有機會", "叫他他就來",
    # same word twice with a reason
    "影響影響力", "管理管理員帳號", "朋友的朋友的朋友", "要不要不要", "好不好不好說",
    # demonstratives are content
    "那個是我的", "我要這個，那個，還有那個", "那個，放這裡", "然後，我們出發",
    # numbers
    "2020", "零零七", "二二八", "三三兩兩", "一一說明", "11 11", "九九乘法",
    # code, identifiers, addresses
    "`呃呃` 是變數", "https://example.com/呃/aa", "npm run test", "5 um 的線寬", "uh-huh",
    # words containing the sounds, questions, quotes
    "呃逆", "一直打呃", "嗯哼", "你說「呃」是什麼意思", "嗯？",
])
def test_leaves_meaningful_text_alone(text):
    assert clean(text) == text


@pytest.mark.parametrize("text", ["嗯。", "呃", "嗯嗯", "", "。"])
def test_never_returns_an_empty_utterance(text):
    assert clean(text) == text


def test_is_idempotent():
    once = clean("呃，我我把這份資資料，呃，已經已經寄出")
    assert once == "我把這份資料，已經寄出"
    assert clean(once) == once


def test_off_mode_changes_nothing():
    assert apply("呃，我我覺得", "off") == "呃，我我覺得"
    assert apply("呃，我我覺得", "rules") == "我覺得"


def test_failure_returns_input(monkeypatch):
    def boom(_):
        raise RuntimeError("broken")
    monkeypatch.setattr(disfluency, "clean", boom)
    assert apply("呃，好", "rules") == "呃，好"


@pytest.mark.parametrize("requested, default, expected", [
    (None, "off", "off"), ("", "rules", "rules"), ("rules", "off", "rules"),
    (" OFF ", "rules", "off"), ("aggressive", "off", "off"),
])
def test_resolve_mode(requested, default, expected):
    assert resolve_mode(requested, default) == expected


def test_lexicon_is_in_taiwan_usage():
    lex = load_lexicon()
    assert {"軟體", "網路", "程式"} <= lex.words
    assert lex.redup <= lex.words
    assert "權限" in lex.words
    assert "語語" not in lex.words  # a rare doubling must not protect stutters
