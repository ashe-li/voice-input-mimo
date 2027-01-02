"""Rule-based cleanup of hesitation sounds and stutters in zh-TW dictation.

Runs after OpenCC and the vocabulary swap, off by default. No model is involved,
so the cost is well under a millisecond for a normal utterance.

The bias is precision: a stutter left in place is a small annoyance, a real word
deleted changes what the speaker said. A repetition is only collapsed when

- the remaining text still forms a known word (``資資料`` -> ``資料``), or the
  repeated character is a function word (``我我覺得`` -> ``我覺得``);
- the repetition is not itself ordinary Chinese: ``媽媽``, ``看看``, ``剛剛好``,
  ``很多很多``, ``研究研究``, ``乾乾淨淨``;
- the two characters do not belong to two neighbouring words, as in
  ``今天|天氣`` or ``網路|路由``.

Never touched: digits and Chinese numerals, Latin text (except um/uh and doubled
function words such as ``the the``), URLs, e-mail addresses, backtick code.
Demonstratives and connectives (那個, 然後, 就是) are only dropped as described in
``_HEDGE``; whether a lone ``那個`` is a filler or a pronoun needs context that
rules do not have.
"""

from __future__ import annotations

import logging
import re
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import FrozenSet, Optional

log = logging.getLogger(__name__)

MODES = ("off", "rules")
LEXICON_PATH = Path(__file__).resolve().parent / "data" / "disfluency_lexicon.txt"

_HAN = r"\u4e00-\u9fff"
_COMMA = "，、,"
_NUMERALS = frozenset("零〇一二三四五六七八九十百千萬億兩幾半第每數")

# Function words that are safe to de-stutter even if the first character could
# stand alone (可可以, 有有沒有 is handled by the A-not-A check).
_FUNCTION_WORDS = frozenset(
    "可以 可能 因為 所以 如果 然後 但是 可是 而且 或者 或是 還是 就是 這個 那個 這樣 "
    "那樣 這些 那些 這邊 那邊 這裡 那裡 我們 你們 他們 她們 自己 大家 已經 應該 覺得 "
    "需要 沒有 現在 目前 其實 不過 雖然 只是 只要 希望 知道 認為 必須 能夠 另外 為什 "
    "什麼 怎麼 非常 比較 一直 直接 基本 關於 除了 以及 甚至 反正 畢竟 "
    "不是 不能 不會 不要 不用 不知 公司".split()
)
# Single characters whose immediate doubling is a stutter whatever follows.
_FUNCTION_CHARS = frozenset("我你他她它這那也就都很還又跟或但而且的在")
# Single characters that commonly stand alone before a word starting with the
# same character: 對|對方, 有|有效, 用|用戶, 問|問題, 把|把關.
_FREE_CHARS = frozenset(
    "對有用會是和與為到從要比將讓當給被把向看說做想學買打開上下去來過回出進加改換按等"
    "找問查讀寫發收放拿帶叫請教管關停了著得能該沒無不非很最更太全各某同以於由自試聽唱"
    "吃喝走跑跳坐住睡玩賣送借還付賺花種養修畫拍錄播刪存傳載選列點拉推搬裝拆接連通測算"
    "講談聊問答幫陪見碰遇受挨靠隨沿照依據經先再才又剛正快多少好大小新老高低長短前後曾"
    "壓練騙投串吹插運釣評考滑蹦鬧叮咕嘻嗚啦哈"
)
# Nouns that close a compound, so the next word may start with the same
# character: 勞動部|部長, 資料表|表格, 垃圾車|車速.
_COMPOUND_ENDS = frozenset(
    "部局國店隊市省縣院館所署司校系社站樓車書歌波員軍黨區地樹病案法學室組團廠村鎮鄉街路港"
    "城州球片機器圖表頁線面層板盤網電水火風氣油酒茶飯菜肉錢幣票卡包箱旗門口手頭腳心眼人男"
    "女狗貓冰血聲音色光詞字句題課班式型度率量價值性力權費稅金銀鐵石木土山海河江湖島洋天月"
    "日年劇艦晶中東西南北塔旅薯蛋體庫檔碼端台版件物品業家師生者長"
)
_PRONOUNS = frozenset("我你他她它")
# Repeating these is agreement, emphasis or politeness, not a stutter.
_EMPHASIS = frozenset(
    "謝謝 拜託 加油 真的 沒錯 沒事 不要 不會 不用 不行 不是 沒有 等等 等下 稍等 好的 "
    "是的 對的 可以 當然 很多 好多 非常 很久 好久 很大 很小 很好 超級 特別 十分 永遠 "
    "許多 彼此 大批 大把 大片 良久 許久 恭喜 救命 快點 趕快 慢點 小心 晚安 早安 你好 "
    "抱歉 哎呀 天啊 天哪 滴答 叮咚".split()
)
_EMPHASIS_PHRASES = frozenset(["對不起", "沒關係", "不好意思", "不客氣", "好不好", "為什麼"])
# Verbs and adjectives whose ABAB form is a stutter; any other may be a real ABAB
# reduplication (研究研究, 開心開心) or verb + object (管理|管理工具).
_STATIVE_WORDS = frozenset(
    "需要 應該 可能 覺得 希望 知道 認為 能夠 必須 以為 相關 屬於 成為 包括 包含".split()
)
# A two-character word followed by one of these is probably a longer word:
# 影響|影響力, 工程|工程師, 資料|資料庫.
_SUFFIX_CHARS = frozenset(
    "力師員者版庫檔性化機器室家圖表區量率費人會學生業品站台端碼式型群組部點面值層鍵號腳頁單"
)
_COMMA_WORDS = frozenset(
    "因為 所以 如果 然後 但是 可是 而且 或者 或是 就是 我們 你們 他們 其實 應該 不過 "
    "雖然 另外 我覺得 我想 就是說".split()
)
_COMMA_CHARS = frozenset("我你他她它就在但或跟")

_PROTECTED = re.compile(r"`[^`]*`|https?://\S+|\S+@\S+\.\S+")
_LATIN_FILLER = re.compile(r"(?<![\w-])(?<!\d )(?:um+|uh+|uhm+)(?![\w-])[,，]?\s*", re.IGNORECASE)
_LATIN_DOUBLE = re.compile(r"\b(the|an|to|and|of|we|I|in|for|with|is)(?: \1)+\b", re.IGNORECASE)
_QUOTED = r"(?<![「『“\"'])"
# 呃 / 嗯 never carry content; 呃逆 and 打呃 (hiccup) and 嗯哼 are words.
_HESITATION = re.compile(_QUOTED + r"(?<!打)(?:呃(?!逆)|嗯(?!哼))+(?![「」』”\"'？?])")
# Sounds that can also be real words or exclamations: only between two commas.
_ISOLATED = re.compile(rf"(?<=[{_COMMA}])\s*(?:[啊欸誒哎額唔]+)[{_COMMA}]")
# 就是 / 就是說 is a hedge only when it stands next to a hesitation sound.
_HEDGE = re.compile(
    rf"(?:(?<=[{_COMMA}])|^)就是說?[{_COMMA}](?=[呃嗯])|(?<=[呃嗯][{_COMMA}])就是說?[{_COMMA}]"
)
_HAS_CONTENT = re.compile(rf"[{_HAN}A-Za-z0-9]")


@dataclass(frozen=True)
class Lexicon:
    words: FrozenSet[str]  # everything, for word-boundary checks
    common: FrozenSet[str]  # what a stutter may be collapsed to
    redup: FrozenSet[str]  # verbs and adjectives: ABAB can be meaningful


@lru_cache(maxsize=1)
def load_lexicon(path: Path = LEXICON_PATH) -> Lexicon:
    lines = [ln for ln in path.read_text(encoding="utf-8").splitlines() if ln and ln[0] != "#"]
    return Lexicon(
        words=frozenset(ln[:2] for ln in lines),
        common=frozenset(ln[:2] for ln in lines if "?" not in ln),
        redup=frozenset(ln[:2] for ln in lines if "*" in ln),
    )


def _is_han(char: str) -> bool:
    return "\u4e00" <= char <= "\u9fff"


def _drop_fillers(text: str) -> str:
    out = _HEDGE.sub("", text)
    out = _HESITATION.sub("\x00", out)
    # Remove the marker together with one neighbouring comma.
    out = re.sub(rf"(^|[{_COMMA}。！？!?；;：:\n])\s*\x00+\s*[{_COMMA}]?\s*", r"\1", out)
    out = re.sub(rf"\x00+\s*([{_COMMA}。！？!?；;])", r"\1", out)
    out = out.replace("\x00", "")
    out = _ISOLATED.sub("", out)
    return _LATIN_FILLER.sub("", out)


def _collapse_comma_repeats(text: str) -> str:
    def repl(match: re.Match) -> str:
        unit = match.group(1)
        known = unit in _COMMA_WORDS or unit in _COMMA_CHARS
        return unit if known else match.group(0)

    return re.sub(rf"(?<![{_HAN}])([{_HAN}]{{1,3}})(?:[{_COMMA}]\s*\1)+", repl, text)


def _keep_phrase(text: str, pos: int, unit: str, end: int, lex: Lexicon) -> bool:
    """True when ``unit`` repeated at ``pos`` is (or may be) meaningful."""
    if unit[0] in _NUMERALS or unit in _EMPHASIS or unit in _EMPHASIS_PHRASES:
        return True
    if any(unit == unit[:n] * (len(unit) // n) for n in range(1, len(unit)) if len(unit) % n == 0):
        return True
    if len(unit) > 2:
        return unit[-1] == "的"  # 朋友的朋友的朋友
    if unit not in lex.common and unit not in _FUNCTION_WORDS:
        return True
    if pos and text[pos - 1] == unit[1]:  # 要|不要不要, 是不是不是
        return True
    if end < len(text) and text[end] in _SUFFIX_CHARS:
        return True
    return unit in lex.redup and unit not in _STATIVE_WORDS


def _collapse_phrases(text: str, lex: Lexicon) -> str:
    def make(size: int):
        def repl(match: re.Match) -> str:
            unit = match.group(1)
            keep = _keep_phrase(text, match.start(), unit, match.end(), lex)
            return match.group(0) if keep else unit
        return repl

    for size in range(8, 1, -1):
        text = re.sub(rf"([{_HAN}]{{{size}}})\1+", make(size), text)
    return text


def _keep_char(text: str, pos: int, end: int, lex: Lexicon) -> bool:
    char = text[pos]
    after = text[end] if end < len(text) else ""
    before = text[pos - 1] if pos else ""
    if char in _NUMERALS:
        return True
    if before and before + char in lex.words:  # 今天|天氣, 軟體|體驗, 目的|的
        return True
    if not after or not _is_han(after):  # 卿卿我我, but 騙人的的。
        return char != "的"
    if text[end:end + 2] == after * 2:  # 乾乾淨淨
        return True
    word = char + after
    if word in _FUNCTION_WORDS:
        return False
    if char in _PRONOUNS and before:  # 告訴我|我有, 叫他|他就
        if before in _FREE_CHARS or text[max(0, pos - 2):pos] in lex.redup:
            return True
    if char in _FUNCTION_CHARS:
        return word in ("的確", "的士", "在場", "在線", "在地", "在職", "都市", "都會", "他人")
    if char * 2 in lex.words or char in _FREE_CHARS or char in _COMPOUND_ENDS:
        return True
    return word not in lex.common


def _collapse_chars(text: str, lex: Lexicon) -> str:
    def repl(match: re.Match) -> str:
        keep = _keep_char(text, match.start(), match.end(), lex)
        return match.group(0) if keep else match.group(1)

    return re.sub(rf"([{_HAN}])\1+", repl, text)


def _clean_segment(text: str, lex: Lexicon) -> str:
    out = _drop_fillers(text)
    out = _LATIN_DOUBLE.sub(r"\1", out)
    out = _collapse_comma_repeats(out)
    out = _collapse_phrases(out, lex)
    return _collapse_chars(out, lex)


def clean(text: str, lexicon: Optional[Lexicon] = None) -> str:
    """Return ``text`` without hesitation sounds and stutters.

    An utterance that would become empty (a lone 嗯。) is returned unchanged.
    """
    if not text:
        return text
    lex = lexicon or load_lexicon()
    out = []
    pos = 0
    for match in _PROTECTED.finditer(text):
        out += [_clean_segment(text[pos:match.start()], lex), match.group(0)]
        pos = match.end()
    out.append(_clean_segment(text[pos:], lex))
    result = "".join(out)
    return result if _HAS_CONTENT.search(result) else text


def resolve_mode(requested: Optional[str], default: str) -> str:
    """Pick the mode for one request; unknown values fall back to ``default``."""
    value = (requested or "").strip().lower()
    if not value:
        return default
    if value not in MODES:
        log.warning("Unknown disfluency mode %r; using %r", requested, default)
        return default
    return value


def apply(text: str, mode: str) -> str:
    """Run the cleanup for ``mode``; any failure returns ``text`` unchanged."""
    if mode != "rules":
        return text
    try:
        return clean(text)
    except Exception as e:  # a cleanup bug must not break transcription
        log.warning("Disfluency cleanup failed (%s); text left as is", e)
        return text
