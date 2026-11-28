"""일본어 발음(읽기) 비교 — 음성 인식 오류 교정이 '같은 소리' 안에서만 이루어지는지 검사.

음성 인식 오류는 소리는 맞고 글자만 틀린 것(展示→点字, 県→ケン)이므로,
교정 전후의 읽기가 같지 않으면 교정이 아니라 고쳐 쓰기로 보고 버린다.
한자는 읽기가 여러 개일 수 있어(剣: つるぎ/けん) 가능한 읽기를 모두 모아 비교한다.
"""
from __future__ import annotations

import functools
import re
import unicodedata
from difflib import SequenceMatcher

MAX_READINGS = 256
_KANJI = re.compile(r"[㐀-鿿々〆ヶ]")  # 々〆ヶ 포함


@functools.lru_cache(maxsize=1)
def _kanwa():
    from pykakasi.kanji import Kanwa
    return Kanwa()


def _kata2hira(s: str) -> str:
    return "".join(chr(ord(c) - 0x60) if "ァ" <= c <= "ヶ" else c for c in s)


def _norm(s: str) -> str:
    s = unicodedata.normalize("NFKC", s)
    s = re.sub(r"[\s、。？！?!,.・「」『』…]", "", s)
    return _kata2hira(s)


@functools.lru_cache(maxsize=4096)
def readings(s: str) -> frozenset[str]:
    """s의 가능한 히라가나 읽기 집합 (너무 많으면 일부만)."""
    s = _norm(s)
    # dp[i] = s[:i]까지의 읽기 집합
    dp: list[set[str]] = [set() for _ in range(len(s) + 1)]
    dp[0].add("")
    for i in range(len(s)):
        if not dp[i]:
            continue
        ch = s[i]
        steps: list[tuple[int, str]] = []
        if _KANJI.match(ch):
            for word, reads in (_kanwa().load(ch) or {}).items():
                if s.startswith(word, i):
                    for r, _ in reads:
                        steps.append((len(word), r))
            if not steps:
                steps.append((1, ch))  # 사전에 없으면 글자 그대로
        else:
            steps.append((1, ch))
        for n, r in steps:
            nxt = dp[i + n]
            for prev in dp[i]:
                if len(nxt) >= MAX_READINGS:
                    break
                nxt.add(prev + r)
    return frozenset(dp[len(s)])


def _long_vowel(s: str) -> str:
    """장음 표기 차이 무시 (けーき/けえき, とうきょう/とおきょお)."""
    return re.sub(r"[ーぅう]", "u", re.sub(r"[ぉお]", "o", s))


def same_sound(a: str, b: str) -> bool:
    ra, rb = readings(a), readings(b)
    if ra & rb:
        return True
    la, lb = {_long_vowel(x) for x in ra}, {_long_vowel(x) for x in rb}
    return bool(la & lb)


def same_sound_edit(old: str, new: str) -> bool:
    """한 줄 교정(old → new)에서 바뀐 부분이 모두 같은 소리인지.
    바뀐 구간은 앞뒤로 붙은 한자까지 넓혀 비교 (한자 읽기는 붙은 글자에 따라 달라지므로)."""
    o, n = _norm(old), _norm(new)
    if o == n:
        return True
    for tag, i1, i2, j1, j2 in SequenceMatcher(None, o, n, autojunk=False).get_opcodes():
        if tag == "equal":
            continue
        while i1 > 0 and j1 > 0 and o[i1 - 1] == n[j1 - 1] and _KANJI.match(o[i1 - 1]):
            i1 -= 1; j1 -= 1
        while i2 < len(o) and j2 < len(n) and o[i2] == n[j2] and _KANJI.match(o[i2]):
            i2 += 1; j2 += 1
        if not same_sound(o[i1:i2], n[j1:j2]):
            return False
    return True
