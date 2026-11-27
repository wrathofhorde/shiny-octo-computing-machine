"""로컬 LLM(mlx-lm)으로 자막을 번역한다. 타이밍은 원본 자막을 그대로 유지."""

from __future__ import annotations

import os

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

import re
import time
from dataclasses import dataclass
from pathlib import Path

LANG_NAMES = {"en": "English", "ko": "Korean (한국어)", "ja": "Japanese", "zh": "Simplified Chinese"}
# 한 줄 최대 표시폭 (전각 1, 반각 0.5 기준) — 영어 약 42자, 한국어 약 20자
LINE_WIDTH = {"en": 21, "ko": 20, "zh": 16, "ja": 20}

STYLE = {
    "en": "Natural, concise spoken English suitable for subtitles.",
    "ko": "자연스럽고 간결한 한국어 구어체 자막. 원문이 정중체(です/ます)면 '~요/~습니다' 체로, "
          "반말이면 반말로. 일본 인명·지명은 국립국어원 외래어 표기법에 맞게 한글로.",
}

BATCH = 12      # 한 번에 번역할 자막 수
CONTEXT = 3     # 앞 문맥으로 함께 보여줄 자막 수


@dataclass
class Item:
    start: float
    end: float
    text: str


class Translator:
    def __init__(self, model_path: Path):
        from mlx_lm import load
        from mlx_lm.sample_utils import make_sampler

        self.model, self.tok = load(str(model_path))
        self.sampler = make_sampler(temp=0.0)

    def _chat(self, system: str, user: str, max_tokens: int) -> str:
        from mlx_lm import generate

        msgs = [{"role": "system", "content": system}, {"role": "user", "content": user}]
        try:
            prompt = self.tok.apply_chat_template(msgs, add_generation_prompt=True,
                                                  enable_thinking=False, tokenize=False)
        except TypeError:
            prompt = self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False)
        out = generate(self.model, self.tok, prompt=prompt, max_tokens=max_tokens,
                       sampler=self.sampler)
        return re.sub(r"<think>.*?</think>", "", out, flags=re.S).strip()

    def translate(self, items: list[Item], src: str, dst: str, hint: str | None = None,
                  glossary: list[tuple[str, str]] | None = None, log=print,
                  progress=None) -> list[str]:
        system = self._system(src, dst, hint, glossary)
        texts = [i.text.replace("\n", "") for i in items]
        result: list[str] = [""] * len(texts)
        t0 = time.time()
        for s in range(0, len(texts), BATCH):
            idx = list(range(s, min(s + BATCH, len(texts))))
            self._batch(system, texts, result, idx, dst)
            log(f"    {dst}: {idx[-1] + 1}/{len(texts)}  ({time.time() - t0:.0f}s)")
            if progress:
                progress(idx[-1] + 1, len(texts))
        # 원문 문자(가나/한자)가 남은 줄은 한 줄씩 다시 번역
        if src in ("ja", "zh") and dst in ("en", "ko"):
            for i, t in enumerate(result):
                if LEFTOVER.search(t):
                    self._fix_leftover(system, texts, result, i, dst)
        return [postfix(t, dst) for t in result]

    def _fix_leftover(self, system, texts, result, i, dst):
        """원문 문자가 남은 줄: 초안을 보여주면 그대로 베끼므로, 원문만 주고 새로 번역.
        그래도 남으면 남은 단어만 따로 번역해 치환."""
        from mlx_lm.sample_utils import make_sampler

        ctx = " ".join(texts[max(0, i - 2):i])
        for temp in (0.0, 0.4, 0.7):
            user = (f"Context: {ctx}\n\nTranslate into {LANG_NAMES.get(dst, dst)}. Use ONLY "
                    f"{LANG_NAMES.get(dst, dst)}, no Japanese or Chinese characters at all. "
                    f"Output only the translation.\n\n{texts[i]}")
            prev, self.sampler = self.sampler, make_sampler(temp=temp)
            try:
                out = self._chat(system, user, max_tokens=150).splitlines()
            finally:
                self.sampler = prev
            if out and not LEFTOVER.search(out[0]):
                result[i] = out[0].strip()
                return
        for word in set(re.findall(r"[\u3040-\u30ff\u4e00-\u9fff]+", result[i])):
            w = self._chat(system, f"Translate the Japanese word '{word}' into "
                           f"{LANG_NAMES.get(dst, dst)}. Output only the word.", max_tokens=20)
            w = w.splitlines()[0].strip() if w else ""
            if w and not LEFTOVER.search(w):
                result[i] = result[i].replace(word, w)

    def _batch(self, system: str, texts: list[str], result: list[str], idx: list[int], dst: str):
        ctx = list(range(max(0, idx[0] - CONTEXT), idx[0]))
        user = []
        if ctx:
            user.append("Previous lines (context only, do NOT translate again):")
            for i in ctx:
                user.append(f"  {texts[i]}  →  {result[i]}")
            user.append("")
        user.append(f"Translate each numbered subtitle line into {LANG_NAMES.get(dst, dst)}. "
                    f"Output exactly {len(idx)} lines in the same format '[n] translation', nothing else.")
        for n, i in enumerate(idx, 1):
            user.append(f"[{n}] {texts[i]}")
        out = self._chat(system, "\n".join(user), max_tokens=120 * len(idx) + 50)

        got: dict[int, str] = {}
        for line in out.splitlines():
            m = re.match(r"^\s*\[(\d+)\]\s*(.*)$", line)
            if m and m.group(2).strip():
                got[int(m.group(1))] = m.group(2).strip()
        if all(n in got for n in range(1, len(idx) + 1)):
            for n, i in enumerate(idx, 1):
                result[i] = got[n]
        elif len(idx) > 1:  # 줄 수가 안 맞으면 반으로 나눠 재시도
            h = len(idx) // 2
            self._batch(system, texts, result, idx[:h], dst)
            self._batch(system, texts, result, idx[h:], dst)
        else:
            first = re.sub(r"^\s*\[\d+\]\s*", "", out.splitlines()[0]).strip() if out else ""
            result[idx[0]] = got.get(1) or first or texts[idx[0]]

    @staticmethod
    def _system(src: str, dst: str, hint: str | None, glossary) -> str:
        s = [f"You are a professional subtitle translator from {LANG_NAMES.get(src, src)} "
             f"to {LANG_NAMES.get(dst, dst)}.",
             STYLE.get(dst, ""),
             "Lines are speech-recognition output and may split a sentence across lines or "
             "contain recognition errors; use the context to infer the intended meaning. "
             "When a sentence continues across lines, translate so each line covers only its own part.",
             "Keep each line short. Never add notes, explanations, or quotes."]
        if hint:
            s.append(f"Background info / names: {hint}")
        if glossary:
            s.append("Glossary (always use these translations):")
            s += [f"  {a} → {b}" for a, b in glossary]
        return "\n".join(x for x in s if x)


LEFTOVER = re.compile(r"[\u3040-\u30ff\u4e00-\u9fff]")
KO_COUNTERS = "년월일시분초도개명번회층살세원권장편곡위배"


def postfix(text: str, dst: str) -> str:
    text = " ".join(text.split())
    if dst == "ko":
        # 숫자+단위는 붙여 쓴다: '1967 년' → '1967년', '25 도' → '25도'
        text = re.sub(rf"(\d) (?=[{KO_COUNTERS}](?:[^가-힣]|$|[가-힣]))", r"\1", text)
    return text


# 한국어: 이 단어로 시작하는 줄은 피함 (의존명사·보조용언 등 앞 단어에 붙어 읽히는 말)
KO_NO_START = ("수 ", "수가", "수도", "것", "때", "줄", "듯", "뿐", "만큼", "적", "중", "데", "있습니다",
               "있어요", "없습니다", "됩니다", "합니다", "드립니다", "주세요", "싶")


KO_PHRASE_END = ("은", "는", "이", "가", "을", "를", "에", "에서", "고", "며", "면", "지만",
                 "는데", "도", "와", "과", "으로", "로", "서")


# ---------------------------------------------------------------- 줄바꿈 (공백 언어)

def wrap_spaced(text: str, width: int, disp_len) -> str:
    """영어/한국어: 공백 위치에서 가운데에 가깝게 2줄로 나눈다."""
    text = " ".join(text.split())
    if disp_len(text) <= width:
        return text
    words = text.split(" ")
    total = disp_len(text)
    best, best_score = None, 1e9
    for i in range(1, len(words)):
        left, right = " ".join(words[:i]), " ".join(words[i:])
        score = abs(disp_len(left) - disp_len(right))
        if disp_len(left) > width + 2 or disp_len(right) > width + 2:
            score += 50  # 한쪽이 넘치면 강한 감점 (그래도 최선은 선택)
        if left[-1] in ",.;:!?…、，":
            score -= 4
        if right.startswith(KO_NO_START):
            score += 8
        if left.endswith(KO_PHRASE_END):
            score -= 3  # 조사·연결어미 뒤는 자연스러운 끊김
        if score < best_score:
            best, best_score = i, score
    if best is None:
        return text
    return " ".join(words[:best]) + "\n" + " ".join(words[best:])


# ---------------------------------------------------------------- SRT 읽기

def read_srt(path: Path) -> list[Item]:
    def ts(s: str) -> float:
        h, m, rest = s.replace(",", ".").split(":")
        return int(h) * 3600 + int(m) * 60 + float(rest)

    items = []
    for block in re.split(r"\n\s*\n", path.read_text(encoding="utf-8-sig").strip()):
        lines = block.strip().splitlines()
        for k, line in enumerate(lines):
            if "-->" in line:
                a, b = [x.strip().split()[0] for x in line.split("-->")]
                items.append(Item(ts(a), ts(b), "\n".join(lines[k + 1:]).strip()))
                break
    return items
