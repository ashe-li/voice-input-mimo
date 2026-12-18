"""zh-TW vocabulary swap applied after OpenCC s2twp.

Rules come from the vendored zhtw-mcp ruleset. Only a conservative subset is
used, because that ruleset is written for edited prose, not for speech:

- only ``cross_strait`` rules (mainland term -> Taiwan term); style rules
  (ai_filler, translationese, political_coloring, confusable, variant, typo)
  would rewrite what the speaker actually said;
- no rules that carry ``context_clues``: the ruleset intends them only for a
  specific context, which cannot be judged reliably on dictation;
- no single-character sources (they match inside unrelated words);
- no sources in ``DENYLIST`` (misfires measured on real dictation, 2026-12-19);
- each rule's ``exceptions`` are honoured.

Replacement is a single left-to-right pass with longest match first, so the
output of one rule is never re-matched by another.
"""

from __future__ import annotations

import json
import logging
from dataclasses import dataclass
from pathlib import Path
from types import MappingProxyType
from typing import Mapping, Optional, Tuple

log = logging.getLogger(__name__)

ALLOWED_TYPES = frozenset({"cross_strait"})
MIN_SOURCE_LEN = 2

# Sources that misfired on real dictation (substring hits or words that are
# already normal Taiwanese usage). Measured 2026-12-19 on 3,916 transcripts.
DENYLIST = frozenset({
    "一鍵", "行業", "文本", "個核心", "服務員", "在線", "文件", "培訓", "前沿",
    "千克", "回滾", "土豆", "外設", "實參", "拉黑", "握手", "文檔", "演示",
    "聽證會", "通過", "進制", "邏輯核心", "版本號", "鉤子", "選中", "檢測",
    "原始碼", "空閒",
})


@dataclass(frozen=True)
class Rule:
    source: str
    target: str
    exceptions: Tuple[str, ...] = ()


@dataclass(frozen=True)
class RuleTable:
    rules: Mapping[str, Rule]
    max_len: int

    def __len__(self) -> int:
        return len(self.rules)


EMPTY_TABLE = RuleTable(rules=MappingProxyType({}), max_len=0)


def _first_target(raw) -> Optional[str]:
    target = raw[0] if isinstance(raw, list) and raw else raw
    if isinstance(target, dict):
        target = target.get("text") or target.get("term")
    return target if isinstance(target, str) and target else None


def _accept(entry: dict) -> Optional[Rule]:
    source = entry.get("from")
    target = _first_target(entry.get("to"))
    if not isinstance(source, str) or target is None or target == source:
        return None
    if entry.get("type") not in ALLOWED_TYPES or entry.get("context_clues"):
        return None
    if len(source) < MIN_SOURCE_LEN or source in DENYLIST:
        return None
    exceptions = tuple(e for e in entry.get("exceptions") or () if isinstance(e, str) and source in e)
    return Rule(source=source, target=target, exceptions=exceptions)


def build_table(entries) -> RuleTable:
    rules = {}
    for entry in entries:
        rule = _accept(entry) if isinstance(entry, dict) else None
        if rule is not None:
            rules[rule.source] = rule
    if not rules:
        return EMPTY_TABLE
    return RuleTable(rules=MappingProxyType(rules), max_len=max(map(len, rules)))


def load_table(path: Path) -> RuleTable:
    if not path.exists():
        log.info("zhtw ruleset not found at %s; vocabulary swap disabled", path)
        return EMPTY_TABLE
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        table = build_table(data.get("spelling_rules", []))
    except Exception as e:  # malformed file must not break transcription
        log.warning("Failed to load zhtw ruleset (%s); vocabulary swap disabled", e)
        return EMPTY_TABLE
    log.info("zhtw ruleset loaded: %d rules (filtered)", len(table))
    return table


def _is_excepted(text: str, pos: int, rule: Rule) -> bool:
    for exc in rule.exceptions:
        offset = exc.find(rule.source)
        while offset >= 0:
            start = pos - offset
            if start >= 0 and text.startswith(exc, start):
                return True
            offset = exc.find(rule.source, offset + 1)
    return False


def _match_at(text: str, pos: int, table: RuleTable) -> Optional[Rule]:
    longest = min(table.max_len, len(text) - pos)
    for size in range(longest, MIN_SOURCE_LEN - 1, -1):
        rule = table.rules.get(text[pos:pos + size])
        if rule is not None and not _is_excepted(text, pos, rule):
            return rule
    return None


def swap(text: str, table: RuleTable) -> str:
    if not text or not table.rules:
        return text
    out = []
    pos = 0
    while pos < len(text):
        rule = _match_at(text, pos, table)
        if rule is None:
            out.append(text[pos])
            pos += 1
        else:
            out.append(rule.target)
            pos += len(rule.source)
    return "".join(out)
