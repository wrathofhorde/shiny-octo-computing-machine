"""로컬 LLM(mlx-lm)으로 자막을 번역한다. 타이밍은 원본 자막을 그대로 유지."""

from __future__ import annotations

import os

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

import re
import time
from dataclasses import dataclass, field
from difflib import SequenceMatcher
from pathlib import Path

from reading import same_sound, same_sound_edit

LANG_NAMES = {"en": "English", "ko": "Korean (한국어)", "ja": "Japanese", "zh": "Simplified Chinese"}
# 한 줄 최대 표시폭 (전각 1, 반각 0.5 기준) — 영어 약 42자, 한국어 약 20자
LINE_WIDTH = {"en": 21, "ko": 20, "zh": 16, "ja": 20}

STYLE = {
    "en": "Natural, concise spoken English suitable for subtitles.",
    "ko": "자연스럽고 간결한 한국어 구어체 자막. 원문이 정중체(です/ます)면 '~요/~습니다' 체로, "
          "반말이면 반말로. 일본 인명·지명은 국립국어원 외래어 표기법에 맞게 한글로.",
}

# 일본어는 주어를 자주 생략 → 번역 모델이 '저는/제'를 지어 넣어 시점이 바뀌는 오역이 잦음
PERSPECTIVE = {
    "ko": "Japanese often leaves out the subject. Never add a subject or possessive the source "
          "does not imply. Do not write 저/제/나/내 (I, my) unless the source has a first-person "
          "word (私, 僕, 俺, 自分...) or the line is clearly the speaker talking about themself. "
          "こちらは X means 'this is X' (이쪽은 X), introducing someone else. "
          "XさんのY / XのY keeps X (e.g. ケンの国 → 켄의 나라, not 제 나라). "
          "Idioms: 声をかける = 말을 걸다 (not 소리치다), 手を貸す = 도와주다, "
          "気にする = 신경 쓰다, 国へ帰る (said of a foreigner) = 고국으로 돌아가다.",
    "en": "Japanese often leaves out the subject. Never add a subject or possessive the source "
          "does not imply; do not write I/my unless the source has a first-person word or the "
          "line is clearly the speaker talking about themself. こちらは X means 'this is X'.",
}
NARRATOR_RULE = {
    "ko": "Most lines are a narrator talking ABOUT the people in the video. When the subject is "
          "left out, it is usually the person being described, not the narrator: use that "
          "person's name (or leave the subject out), never 저/제.",
    "en": "Most lines are a narrator talking ABOUT the people in the video. When the subject is "
          "left out, it is usually the person being described: use their name or he/she, never I.",
}
TONE_RULE = {
    ("ko", "polite"): "말투 통일: 정중한 줄은 모두 해요체(~요)로 끝낸다. '~습니다'와 섞지 말 것. "
                      "명사로 끝나는 원문(〜に感動, 〜可能)도 '감동했어요', '이해할 수 있어요'처럼 자연스럽게 맺는다.",
    ("ko", "casual"): "말투 통일: 원문이 반말이므로 반말로 맞춘다. 명사로 끝나는 원문은 그대로 짧게 끝내도 된다.",
}
# 원문에 1인칭이 없는데 번역에 1인칭이 생긴 줄을 찾는 데 씀
JA_FIRST_PERSON = re.compile(r"私|僕|ぼく|俺|おれ|わたし|あたし|自分|うち|我|われ|わし")
KO_FIRST_PERSON = re.compile(r"(?:^|[\s,\"'(])(?:저는|저도|저를|저의|저에게|제가|제|나는|나도|내가|내|나의|저희|우리)(?=[\s,.!?]|$)")

BATCH = int(os.environ.get("JSUB_MT_BATCH", "20"))  # 한 번에 번역·검수할 자막 수
CTX_PREV = 6      # 앞 문맥 (원문 → 번역)
CTX_NEXT = 4      # 뒤 문맥 (원문만, 번역하지 않음)
ANALYZE_CHUNK = 150  # 문서 분석 때 한 번에 읽는 자막 수
FIX_BATCH = 15    # 원문 교정 때 한 번에 보는 자막 수
ERRORS_CHUNK = 40  # 분석 답이 끊겨 인식 오류만 따로 물을 때 한 번에 읽는 자막 수


@dataclass
class Item:
    start: float
    end: float
    text: str


@dataclass
class Notes:
    """번역 전에 문서 전체를 읽고 만든 메모: 요약, 고유명사·용어, 인식 오류 후보."""
    summary: str = ""
    terms: list[str] = field(default_factory=list)          # 원문 표기 (교정 후)
    errors: list[tuple[str, str]] = field(default_factory=list)  # (틀린 말, 바른 말)
    rejected: list[tuple[str, str]] = field(default_factory=list)  # 소리가 달라 버린 후보
    voice: str = ""       # 누가 말하는지 (해설자가 켄을 3인칭으로 소개 등)
    narrator: bool = False  # 대부분 해설자가 말함 → 원문에 없는 1인칭(저/제)은 오역
    tone: str = ""        # polite / casual / mixed


class Throttle:
    """GPU 사용 억제: 일한 시간에 비례해 쉰다.
    percent=50이면 일한 만큼 쉬어 GPU를 쓰는 시간이 약 절반이 된다 (100=억제 안 함)."""

    def __init__(self, percent: int = 100):
        p = max(10, min(100, percent))
        self.ratio = (100 - p) / p
        self.t = time.monotonic()

    def reset(self) -> None:
        self.t = time.monotonic()

    def tick(self) -> None:
        if self.ratio > 0:
            busy = time.monotonic() - self.t
            if busy > 0:
                time.sleep(min(busy * self.ratio, 30.0))
        self.t = time.monotonic()


class Translator:
    def __init__(self, model_path: Path, gpu: int = 100):
        from mlx_lm import load
        from mlx_lm.sample_utils import make_sampler

        self.model, self.tok = load(str(model_path))
        self.sampler = make_sampler(temp=0.0)
        self.throttle = Throttle(gpu)
        self._prefix: dict[str, tuple[list[int], list]] = {}  # 공통 앞부분(시스템 지시) 캐시

    # 같은 시스템 지시로 수백 번 요청하므로, 그 앞부분을 한 번만 계산해 두고 매번 복사해 씀
    PREFIX_MIN = 64       # 이보다 짧은 앞부분은 캐시하지 않음 (토큰)
    PREFIX_KEEP = 3       # 기억해 둘 앞부분 수 (번역·검수·교정 등)

    def _prefix_cache(self, prompt: str, user: str):
        """프롬프트 중 사용자 내용 앞부분의 KV 캐시 복사본과 남은 토큰. 쓸 수 없으면 None."""
        import mlx.core as mx
        from mlx_lm.models.cache import ArraysCache, KVCache, make_prompt_cache

        cut = prompt.rfind(user) if user else -1
        if os.environ.get("JSUB_MT_PREFIX_CACHE", "1") == "0" or cut <= 0:
            return None
        pre_text = prompt[:cut]
        ids = self.tok.encode(prompt, add_special_tokens=False)
        hit = self._prefix.get(pre_text)
        if hit is None:
            pre = self.tok.encode(pre_text, add_special_tokens=False)
            if len(pre) < self.PREFIX_MIN or ids[:len(pre)] != pre:
                return None
            cache = make_prompt_cache(self.model)
            if not all(isinstance(c, (KVCache, ArraysCache)) for c in cache):
                return None
            for s in range(0, len(pre), 256):
                self.model(mx.array(pre[s:s + 256])[None], cache=cache)
                mx.eval([c.state for c in cache])
            snap = []
            for c in cache:
                if isinstance(c, KVCache):
                    k, v, off = c.state
                    snap.append((KVCache, (k[..., :off, :], v[..., :off, :], off)))
                else:
                    snap.append((ArraysCache, c.state))
            mx.eval([st for _, st in snap])
            if len(self._prefix) >= self.PREFIX_KEEP:
                self._prefix.pop(next(iter(self._prefix)))
            hit = self._prefix[pre_text] = (pre, snap)
        pre, snap = hit
        if ids[:len(pre)] != pre or len(ids) <= len(pre):
            return None
        # 복사본: KV는 길이에 딱 맞게 잘라 둬서 다음 토큰이 들어올 때 새 버퍼로 옮겨 감 (원본 불변)
        cache = [cls.from_state(st if cls is KVCache else (list(st[0]), st[1], st[2]))
                 for cls, st in snap]
        return cache, ids[len(pre):]

    def _chat(self, system: str, user: str, max_tokens: int, temp: float | None = None,
              stop_repeat: bool = False) -> str:
        """self.truncated: 방금 답이 글자 수 제한(max_tokens)에 걸려 끊겼는지.
        stop_repeat: 목록형 답에서 같은 줄이 되풀이되기 시작하면(헛돎) 거기서 멈춤."""
        from mlx_lm import stream_generate
        from mlx_lm.sample_utils import make_sampler

        msgs = [{"role": "system", "content": system}, {"role": "user", "content": user}]
        try:
            prompt = self.tok.apply_chat_template(msgs, add_generation_prompt=True,
                                                  enable_thinking=False, tokenize=False)
        except TypeError:
            prompt = self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False)
        sampler = self.sampler if temp is None else make_sampler(temp=temp)
        parts = []
        self.throttle.reset()
        # 토큰마다 쉬어서 GPU를 계속 붙잡지 않게 함 (--gpu)
        # prefill_step_size를 줄여 긴 입력(문서 분석)에서도 GPU 메모리 최고치를 낮춤 (16GB Mac)
        kw = {}
        hit = self._prefix_cache(prompt, user)
        if hit is not None:
            kw["prompt_cache"], prompt = hit
        self.truncated = False
        for r in stream_generate(self.model, self.tok, prompt=prompt, max_tokens=max_tokens,
                                 sampler=sampler, prefill_step_size=256, **kw):
            parts.append(r.text)
            self.truncated = r.finish_reason == "length"
            self.throttle.tick()
            if stop_repeat and "\n" in r.text:
                done = [l.strip() for l in "".join(parts).split("\n")[:-1] if l.strip()]
                if len(done) != len(set(done)):
                    done = list(dict.fromkeys(done))
                    parts = ["\n".join(done) + "\n"]
                    self.truncated = False
                    break
        return re.sub(r"<think>.*?</think>", "", "".join(parts), flags=re.S).strip()

    # ------------------------------------------------------------ 1. 문서 분석 + 원문 교정

    def analyze(self, texts: list[str], src: str, hint: str | None = None,
                log=print, progress=None) -> Notes:
        """문서 전체를 읽고 요약·고유명사·인식 오류 후보(소리가 같은 것만)를 찾는다."""
        texts = [t.replace("\n", "") for t in texts]
        notes = Notes()
        t0 = time.time()
        chunks = list(range(0, len(texts), ANALYZE_CHUNK))
        for k, s in enumerate(chunks):
            self._analyze(texts[s:s + ANALYZE_CHUNK], src, hint, notes)
            if progress:
                progress((k + 1) / len(chunks))
        if src == "ja" and notes.terms:
            self._check_terms(texts, notes)
        if src == "ja":
            notes.tone = ja_tone(texts)
            self._voice(texts, notes)
        log(f"  문서 분석: 용어 {len(notes.terms)}개, 인식 오류 후보 {len(notes.errors)}개 "
            f"({time.time() - t0:.0f}s)")
        if notes.voice:
            log(f"    화자: {notes.voice} (해설={'예' if notes.narrator else '아니오'}, 말투={notes.tone or '?'})")
        if notes.terms:
            log("    용어: " + "、".join(notes.terms))
        for a, b in notes.errors:
            log(f"    {a} → {b}")
        for a, b in notes.rejected:
            log(f"    (버림: 소리가 다름) {a} → {b}")
        return notes

    def _voice(self, texts: list[str], notes: Notes) -> None:
        """누가 말하는지: 해설자가 남 이야기를 하는지, 등장인물끼리 대화하는지.
        (분석 질문에 함께 넣으면 인식 오류를 덜 찾게 돼서 따로 묻는다)"""
        lines = texts[:80]
        out = self._chat(
            "You read Japanese video transcripts and say who is speaking.",
            "Transcript (one subtitle per line):\n" + "\n".join(lines) + "\n\n"
            "Answer in exactly this format:\n"
            "VOICE: <one English sentence: who says these lines and to whom, naming the "
            "people (a narrator explaining something to viewers, a narrator telling a story "
            "about someone, people talking to each other, one person talking about themself...)>\n"
            "NARRATOR: <yes if most lines are a narrator talking ABOUT other people or things, "
            "no if most lines are people speaking for themselves>",
            max_tokens=120)
        for line in out.splitlines():
            m = re.match(r"^\s*(VOICE|NARRATOR)\s*:\s*(.+)$", line, re.I)
            if m and m.group(1).upper() == "VOICE":
                notes.voice = m.group(2).strip()
            elif m:
                notes.narrator = m.group(2).strip().lower().startswith("y")

    def correct(self, texts: list[str], src: str, notes: Notes, log=print,
                progress=None) -> list[str]:
        """찾은 인식 오류를 원문에서 고친다 (소리가 같은 교정만 받아들임)."""
        fixed = [t.replace("\n", "") for t in texts]
        if not notes.errors and not notes.terms:
            return fixed
        t0 = time.time()
        n = 0
        # 고칠 표기가 들어 있는 줄만 (근처 줄끼리 묶어) 모델에 보낸다. 전체를 다 읽히면
        # 2시간 영상에서 6분이 걸리는데 실제로 고쳐지는 곳은 거의 이 줄들뿐이다.
        errs = [(a, b) for a, b in notes.errors if a != b]
        targets = [i for i, t in enumerate(fixed) if any(a in t for a, _ in errs)]
        batches: list[list[int]] = []
        for i in targets:
            if batches and i - batches[-1][-1] <= 3 and i - batches[-1][0] < FIX_BATCH:
                batches[-1] += list(range(batches[-1][-1] + 1, i + 1))
            else:
                batches.append([i])
        for k, idx in enumerate(batches):
            n += self._fix_batch(fixed, idx, src, notes)
            if progress:
                progress((k + 1) / len(batches))
        n += apply_errors(fixed, notes.errors)
        if src == "ja":
            n += apply_errors(fixed, term_variants(fixed, notes.terms))
        log(f"  원문 교정: {n}곳 수정 ({time.time() - t0:.0f}s)")
        return fixed

    def hint_targets(self, notes: Notes, texts: list[str],
                     limit: int = 100) -> list[tuple[str, list[str]]]:
        """2차 인식에 줄 힌트 단어와, 각 단어로 고칠 곳을 찾을 표기(틀리게 받아 적힌 말) 목록.
        - 인식 오류(県→ケン): 바뀐 말이 힌트, 틀린 표기가 들어 있는 줄이 다시 인식할 곳
        - 1차 결과에 없는 용어: 소리가 같은 표기가 있는 줄만 (없으면 영상에 안 나온 말로 보고 뺌)
        - 가나 표기만 다른 것(ジロジロ→じろじろ)은 다시 인식해도 얻을 게 없어 뺌"""
        body = "".join(texts)
        out: list[tuple[str, list[str]]] = []

        def add(word: str, needle: str):
            for w, ns in out:
                if w == word:
                    if needle not in ns:
                        ns.append(needle)
                    return
            if len("、".join([w for w, _ in out] + [word])) <= limit:
                out.append((word, [needle]))

        for a, b in notes.errors:
            if a == b or _kana_fold(a) == _kana_fold(b):
                continue
            w = _changed_word(a, b)
            if w and len(w) >= 2 and _MEANINGFUL.search(w):  # 한 글자(荒)는 힌트로 약하고 헛짚기 쉬움
                add(w, a)
                for v in sound_alikes(texts, w):  # 같은 말이 다른 줄에서 다르게 적힌 곳 (県・件)
                    add(w, v)
        wrong = {a for a, _ in notes.errors}
        for t in notes.terms:
            if t in body or t in wrong or len(t) < 2 or not _MEANINGFUL.search(t):
                continue
            for v in sound_alikes(texts, t):
                add(t, v)
        return out

    def hint_for_asr(self, notes: Notes, texts: list[str], limit: int = 100) -> str:
        """2차 인식에 줄 힌트: 교정된 말 + 1차 인식에 그대로 나오지 않은 이름·용어.
        (1차 결과에 그대로 있는 용어는 힌트가 필요 없고, 잘못 받아 적은 표기일 수도 있음)"""
        body = "".join(texts)
        wrong = {a for a, _ in notes.errors}
        words: list[str] = []
        cands = [_changed_word(a, b) for a, b in notes.errors]
        cands += [t for t in notes.terms if t not in body and t not in wrong]
        for w in cands:
            if w and w not in words and len("、".join(words + [w])) <= limit:
                words.append(w)
        return "、".join(words)

    def _analyze(self, lines: list[str], src: str, hint: str | None, notes: Notes) -> None:
        name = LANG_NAMES.get(src, src)
        system = (f"You are an expert editor of {name} speech-recognition transcripts. "
                  "You know that speech recognition often writes a word with the wrong kanji "
                  "(homophones), and turns people's names into ordinary words.")
        user = []
        if hint:
            user.append(f"Background info from the user: {hint}\n")
        if notes.summary:
            user.append(f"Summary of the earlier part: {notes.summary}\n")
        user.append("Transcript (one subtitle per line):")
        user += lines
        head = "\n".join(user) + "\n"
        rules = (
            "Rules for ERRORS:\n"
            "- Speech recognition mistakes SOUND THE SAME as the real words. The correct text "
            "must be pronounced the same (or almost the same) as the wrong text, e.g. "
            "展示(てんじ) => 点字(てんじ). Never replace a word with a differently sounding one.\n"
            "- A person's name is often written as an ordinary word with the same sound. "
            "If a name appears somewhere in the transcript in katakana, other places where "
            "a same-sounding word does not make sense are probably that name. Also, a kanji "
            "word used as the subject of human actions (歩く, 感動する, 思い出す, 言う...) where "
            "the word itself cannot act (e.g. 県は感動, 雪が教えてくれた) is probably a "
            "person's name: write it in katakana (県 => ケン, 雪 => ユキ).\n"
            "- Keep each entry short (the wrong word plus at most a few characters around it), "
            "copied exactly as it appears.\n"
            "- Only list clear errors. Write '- none' if there are none.")
        out = self._chat(system, head + (
            "\nRead the whole transcript and answer in exactly this format:\n"
            "SUMMARY: <2-3 English sentences: topic, who speaks to whom, polite or casual tone>\n"
            "TERMS:\n- <each person, place, organization, product, technical term, "
            f"written correctly in {name}>\n"
            "ERRORS:\n- <wrong text as it appears> => <correct text> (<reading of both>)\n")
            + rules, max_tokens=900)
        body = "".join(lines)
        m = re.search(r"(?im)^\s*ERRORS\s*:", out)
        # 다시 묻는 경우: ERRORS 칸이 아예 없거나, 답의 절반을 넘겨서야 시작했는데 글자 수 제한에 끊김
        # (짧은 영상도 ERRORS를 장황하게 쓰다 끊기곤 하는데, 그때는 앞에서부터 충분히 본 것이라 그대로 씀)
        if not m or (self.truncated and m.start() > len(out) // 2):
            # 용어가 많은 구간은 용어 목록에서 글자 수가 다 차 ERRORS를 못 쓰거나 쓰다가 끊김
            # → 끊긴 마지막 줄은 버리고, 오류만 작은 구간으로 나눠 따로 물음
            # (한꺼번에 물으면 첫 문장만 되풀이하다 끝나서 하나도 못 찾음)
            if self.truncated:
                out = out[:out.rfind("\n") + 1] if "\n" in out else ""
            m = re.search(r"(?im)^\s*SUMMARY\s*:\s*(.+)$", out)
            topic = f"Topic: {m.group(1).strip()}\n" if m else ""
            out += "\nRETRY:\n"
            for s in range(0, len(lines), ERRORS_CHUNK):
                part = lines[s:s + ERRORS_CHUNK]
                out += self._chat(system, topic + (
                    f"Background info from the user: {hint}\n" if hint else "")
                    + "Transcript (one subtitle per line):\n" + "\n".join(part) + "\n"
                    "\nList only the speech-recognition errors in this transcript, "
                    "one per line, nothing else:\n"
                    "- <wrong text as it appears> => <correct text> (<reading of both>)\n"
                    + rules, max_tokens=400, stop_repeat=True)
                if self.truncated:  # 끊긴 마지막 줄은 버림
                    out = out[:out.rfind("\n") + 1]
                out += "\n"
        sec = ""
        for line in out.splitlines():
            line = line.strip()
            m = re.match(r"^(SUMMARY|TERMS|ERRORS|RETRY)\s*:\s*(.*)$", line, re.I)
            if m:
                sec = m.group(1).upper()
                if sec == "SUMMARY" and m.group(2):
                    notes.summary = (notes.summary + " " + m.group(2)).strip()
                continue
            item = line.lstrip("-*• ").strip()
            if not item or item.lower() == "none":
                continue
            if sec == "TERMS":
                t = re.split(r"\s*[(（:=|]", item)[0].strip()
                if t and t not in notes.terms:
                    notes.terms.append(t)
            elif sec in ("ERRORS", "RETRY") and "=>" in item:
                a, b = (x.strip().strip("「」\"'") for x in item.split("=>", 1))
                b = re.split(r"\s*[(（|]", b)[0].strip()
                # 나눠서 다시 물은 답은 멀쩡한 말을 가타카나로 바꿔 적는 일이 잦음(羽田空港 => ハネダ空港)
                # → 한자를 가타카나로 바꾸는 교정은 그 가타카나 말이 본문에 실제로 나올 때만 (県 => ケン)
                if sec == "RETRY" and _kanji_to_kana(a, b) and _changed_word(a, b) not in body:
                    continue
                if sec == "RETRY" and _kana_fold(a) == _kana_fold(b):  # ドラえもん => ドラエモン
                    continue
                # 실제로 원문에 있는 것만, 너무 긴 것(문장 고쳐 쓰기)·공백만 다른 것은 제외
                if a and b and re.sub(r"\s", "", a) != re.sub(r"\s", "", b) and len(a) <= 15 \
                        and any(a in l for l in lines) and (a, b) not in notes.errors:
                    if src == "ja":
                        b = _reconcile(a, b)
                    if b == a:
                        continue
                    if b and (src != "ja" or same_sound_edit(a, b)):
                        notes.errors.append((a, b))
                    else:  # 소리가 다르면 인식 오류가 아니라 고쳐 쓰기 → 버림
                        notes.rejected.append((a, b or item.split("=>", 1)[1].strip()))
            elif sec == "SUMMARY":
                notes.summary = (notes.summary + " " + item).strip()

    def _check_terms(self, texts: list[str], notes: Notes) -> None:
        """용어 목록 자체가 잘못 받아 적힌 표기일 수 있음(展示ブロック). 용어마다 쓰인 줄을 보여주고
        같은 소리의 다른 말이 맞는지 묻는다. 소리가 같은 교정만 받아들임."""
        lines = []
        for n, t in enumerate(notes.terms, 1):
            ex = next((x for x in texts if t in x), "")
            lines.append(f"[{n}] {t}    (used in: {ex})" if ex else f"[{n}] {t}")
        out = self._chat(
            "You are an expert Japanese proofreader of speech-recognition transcripts.",
            f"Topic: {notes.summary}\n"
            "Speech recognition writes words by sound, so it often picks a different word with "
            "the same reading (e.g. 意外 vs 以外, 機会 vs 機械, 公園 vs 講演). For each term "
            "below, decide from the topic and the example line whether it is the intended word, "
            "and write the correct term (the same term if it is already correct). "
            f"Output exactly {len(lines)} lines as '[n] term', nothing else.\n" + "\n".join(lines),
            max_tokens=30 * len(lines) + 30)
        got = _numbered(out) or _numbered(out, loose=True)
        for n, a in enumerate(list(notes.terms), 1):
            b = re.split(r"\s*[(（|]", got.get(n, ""))[0].strip().strip("「」\"'")
            if b and re.sub(r"\s", "", a) != re.sub(r"\s", "", b) and same_sound_edit(a, b):
                notes.terms[n - 1] = b
                if (a, b) not in notes.errors:
                    notes.errors.append((a, b))

    def _fix_batch(self, texts: list[str], idx: list[int], src: str, notes: Notes) -> int:
        name = LANG_NAMES.get(src, src)
        system = (f"You fix speech-recognition errors in {name} subtitles. "
                  f"Topic: {notes.summary}\n"
                  "Likely recognition errors found in this transcript (wrong => correct):\n"
                  + "\n".join(f"  {a} => {b}" for a, b in notes.errors)
                  + ("\nCorrect spellings of names/terms: " + "、".join(notes.terms)
                     if notes.terms else ""))
        user = []
        prev = range(max(0, idx[0] - 3), idx[0])
        if prev:
            user.append("Previous lines (context only):")
            user += [f"  {texts[i]}" for i in prev]
        user.append("\nFix only clear recognition errors in each numbered line, using the list "
                    "above and the context. Apply a fix only where it fits the meaning "
                    "(e.g. a place name like 岡山県 stays as it is). Keep everything else exactly "
                    "the same: do not paraphrase, add punctuation, merge or split lines. "
                    f"Output exactly {len(idx)} lines as '[n] text'.")
        user += [f"[{n}] {texts[i]}" for n, i in enumerate(idx, 1)]
        nxt = range(idx[-1] + 1, min(len(texts), idx[-1] + 4))
        if nxt:
            user.append("\nFollowing lines (context only, do not output):")
            user += [f"  {texts[i]}" for i in nxt]
        got = _numbered(self._chat(system, "\n".join(user), max_tokens=80 * len(idx) + 50))
        changed = 0
        for n, i in enumerate(idx, 1):
            new = got.get(n, "")
            # 원문과 많이 다르거나 소리가 달라지면 고쳐 쓴 것이므로 버림
            if (new and re.sub(r"\s", "", new) != re.sub(r"\s", "", texts[i])
                    and SequenceMatcher(None, texts[i], new).ratio() >= 0.6
                    and (src != "ja" or same_sound_edit(texts[i], new))):
                texts[i] = new
                changed += 1
        return changed

    # ------------------------------------------------------------ 2. 번역 (넓은 문맥) + 3. 검수

    def translate(self, items: list[Item], src: str, dst: str, hint: str | None = None,
                  glossary: list[tuple[str, str]] | None = None, log=print,
                  progress=None, notes: Notes | None = None, review: bool = True) -> list[str]:
        notes = notes or Notes()
        texts = [i.text.replace("\n", "") for i in items]
        terms = self._term_glossary(notes, src, dst, glossary or [], texts)
        if terms:
            log("  용어 표기: " + ", ".join(f"{a}={b}" for a, b in terms[:12])
                + (" …" if len(terms) > 12 else ""))
        system = self._system(src, dst, hint, terms, notes.summary, notes)
        result: list[str] = [""] * len(texts)
        t0 = time.time()
        # 초안·검수가 0~95%, 남은 줄 재번역이 마지막 5% (100%는 끝났을 때만)
        span = 0.95
        share = (0.55 if review else 1.0) * span
        for s in range(0, len(texts), BATCH):
            idx = list(range(s, min(s + BATCH, len(texts))))
            self._batch(system, texts, result, idx, dst)
            log(f"    {dst} 초안: {idx[-1] + 1}/{len(texts)}  ({time.time() - t0:.0f}s)")
            if progress:
                progress(share * (idx[-1] + 1) / len(texts))
        if review:
            for s in range(0, len(texts), BATCH):
                idx = list(range(s, min(s + BATCH, len(texts))))
                self._review(system, texts, result, idx, dst)
                log(f"    {dst} 검수: {idx[-1] + 1}/{len(texts)}  ({time.time() - t0:.0f}s)")
                if progress:
                    progress(share + (span - share) * (idx[-1] + 1) / len(texts))
        # 원문 문자(가나/한자)나 원문에 없는 로마자가 남은 줄은 한 줄씩 다시 번역
        # 다음 줄 내용을 앞줄에 당겨 써서 같은 말이 두 번 나오는 줄은 그 줄만 다시 번역
        dup = [i for i in range(len(result) - 1) if repeats_next(result[i], result[i + 1])]
        if dup:
            log(f"    {dst} 겹침 확인: {len(dup)}줄")
        for i in dup:
            self._fix_overlap(system, texts, result, i, dst)
        if src == "ja" and notes.narrator and dst in ("ko", "en"):
            pov = [i for i, t in enumerate(result) if added_first_person(t, texts[i], dst)]
            if pov:
                log(f"    {dst} 시점 확인: {len(pov)}줄")
            for i in pov:
                self._fix_pov(system, texts, result, i, dst)
        redo = [i for i, t in enumerate(result) if leftover(t, texts[i], src, dst)]
        if redo:
            log(f"    {dst} 재번역: {len(redo)}줄")
        for k, i in enumerate(redo):
            self._fix_leftover(system, texts, result, i, dst)
            if progress:
                progress(span + (1 - span) * (k + 1) / len(redo))
        return [postfix(t, dst) for t in result]

    def _term_glossary(self, notes: Notes, src: str, dst: str,
                       user: list[tuple[str, str]],
                       texts: list[str] = ()) -> list[tuple[str, str]]:
        """문서에서 찾은 용어를 번역 언어로 한 번에 옮겨 표기를 통일. 사용자 용어집이 우선."""
        fixed = {a: b for a, b in user}
        # 원문 교정에서 나온 이름(県 → ケン)도 표기를 통일할 용어에 포함
        cands = notes.terms + [_changed_word(a, b).strip() for a, b in notes.errors]
        if src == "ja":  # 분석에서 짧은 이름(ケン)이 자주 빠져 줄마다 케인·케로 갈리므로 직접 보충
            cands += [w for w in katakana_names(texts) if not any(w in t for t in cands)]
        todo = list(dict.fromkeys(t for t in cands if t and t not in fixed))
        out = dict(fixed)
        if todo:
            dname = LANG_NAMES.get(dst, dst)
            rule = ("For Japanese names use the 국립국어원 외래어 표기법 "
                    "(e.g. 三宅 → 미야케, ケン → 켄, 岡山 → 오카야마)." if dst == "ko" else
                    "Use standard Hepburn romanization for Japanese names." if dst == "en" else "")
            ans = self._chat(
                f"You are a professional {dname} translator. Topic: {notes.summary}",
                f"Translate each numbered name/term into {dname} as it should appear in "
                f"subtitles. {rule}\n"
                "Output one line per item as '[n] translation', nothing else.\n"
                + "\n".join(f"[{n}] {t}" for n, t in enumerate(todo, 1)),
                max_tokens=40 * len(todo) + 50)
            # 'original = translation' 형식은 모델이 왼쪽 원문까지 번역해 버려 짝을 못 찾으므로 번호로 맞춤
            for n, b in _numbered(ans).items():
                b = b.split("=")[-1].split("→")[-1].strip().strip("'\"")
                if 1 <= n <= len(todo) and b and not LEFTOVER.search(b):
                    out[todo[n - 1]] = b
        return list(out.items())

    def _fix_overlap(self, system, texts, result, i, dst):
        """줄 i의 번역이 다음 줄 번역 내용까지 담고 있을 때: 다음 줄을 보여주고 줄 i만 다시."""
        dname = LANG_NAMES.get(dst, dst)
        ctx = [f"  {texts[k]}  →  {result[k]}" for k in range(max(0, i - 2), i)]
        user = []
        if ctx:
            user += ["Previous lines (context only, do NOT output):", *ctx, ""]
        user += [f"Translate ONLY line [1] into {dname}. The sentence continues on the next "
                 "line, which is already translated as shown below: translate only the part "
                 "in line [1] and do not repeat anything from the next line. "
                 "Output exactly one line as '[1] translation', nothing else.",
                 f"[1] {texts[i]}", "",
                 f"Next line (already translated, do NOT output): {texts[i + 1]}  →  {result[i + 1]}"]
        for temp in (0.0, 0.5):
            got = _numbered(self._chat(system, "\n".join(user), max_tokens=150, temp=temp)).get(1, "")
            if got and not repeats_next(got, result[i + 1]) and not too_long(got, texts[i]) \
                    and not leftover(got, texts[i], "ja", dst):
                result[i] = got
                return

    def _fix_pov(self, system, texts, result, i, dst):
        """해설 영상인데 원문에 없는 '저/제'가 생긴 줄: 문맥을 주고 시점만 바로잡아 다시 번역."""
        dname = LANG_NAMES.get(dst, dst)
        ctx = [f"  {texts[k]}  →  {result[k]}" for k in range(max(0, i - 3), i)]
        user = []
        if ctx:
            user += ["Previous lines (context only, do NOT output):", *ctx, ""]
        user += [f"Line [1] was translated as: {result[i]}",
                 "The source line has no first-person word (私, 僕...), but the translation "
                 "uses I/my (저, 제, 나, 내). The narrator is talking about someone else. "
                 f"Translate ONLY line [1] into {dname} again with the correct subject "
                 "(the person being described, by name, or no subject). If the line really is a "
                 "character speaking about themself, keep the first person. "
                 "Output exactly one line as '[1] translation', nothing else.",
                 f"[1] {texts[i]}"]
        got = _numbered(self._chat(system, "\n".join(user), max_tokens=150)).get(1, "")
        if got and not too_long(got, texts[i]) and not leftover(got, texts[i], "ja", dst):
            result[i] = got

    def _fix_leftover(self, system, texts, result, i, dst):
        """원문 문자가 남은 줄: 초안을 보여주면 그대로 베끼므로, 원문만 주고 새로 번역.
        그래도 남으면 남은 단어만 따로 번역해 치환."""
        dname = LANG_NAMES.get(dst, dst)
        ctx = texts[max(0, i - 2):i]
        for temp in (0.0, 0.4, 0.7):
            user = []
            if ctx:  # 문맥까지 번역해 한 줄에 몰아넣는 일이 있어, 번역할 줄과 확실히 구분
                user += ["Previous lines (context only, do NOT translate or output):",
                         *[f"  {t}" for t in ctx], ""]
            user += [f"Translate ONLY line [1] into {dname}. Use ONLY {dname} script "
                     "(no Japanese/Chinese characters, no romanized words), following the "
                     "glossary. Output exactly one line as '[1] translation', nothing else.",
                     f"[1] {texts[i]}"]
            out = self._chat(system, "\n".join(user), max_tokens=150, temp=temp)
            got = _numbered(out).get(1) or (out.splitlines()[0].strip() if out else "")
            if got and not leftover(got, texts[i], "ja", dst) and not too_long(got, texts[i]):
                result[i] = got
                return
        for word in set(re.findall(r"[぀-ヿ一-鿿]+", result[i])):
            w = self._chat(system, f"Translate the Japanese word '{word}' into "
                           f"{LANG_NAMES.get(dst, dst)}. Output only the word.", max_tokens=20)
            w = w.splitlines()[0].strip() if w else ""
            if w and not LEFTOVER.search(w):
                result[i] = result[i].replace(word, w)

    def _context(self, texts, result, idx, prev=CTX_PREV, nxt=CTX_NEXT) -> tuple[list[str], list[str]]:
        before = [f"  {texts[i]}  →  {result[i]}"
                  for i in range(max(0, idx[0] - prev), idx[0])]
        after = [f"  {texts[i]}" for i in range(idx[-1] + 1, min(len(texts), idx[-1] + 1 + nxt))]
        return before, after

    def _batch(self, system: str, texts: list[str], result: list[str], idx: list[int], dst: str):
        before, after = self._context(texts, result, idx)
        user = []
        if before:
            user += ["Previous lines, already translated (context only, do NOT output):", *before, ""]
        user.append(f"Translate each numbered subtitle line into {LANG_NAMES.get(dst, dst)}. "
                    f"Output exactly {len(idx)} lines in the same format '[n] translation', nothing else.")
        user += [f"[{n}] {texts[i]}" for n, i in enumerate(idx, 1)]
        if after:
            user += ["", "Following lines (context only, do NOT translate or output). "
                     "If the last numbered line continues into these, do not end the sentence there:",
                     *after]
        out = self._chat(system, "\n".join(user), max_tokens=120 * len(idx) + 50)

        got = _numbered(out)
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

    def _review(self, system: str, texts: list[str], result: list[str], idx: list[int], dst: str):
        """초안을 원문과 나란히 보고 오역·어색한 표현·용어 불일치를 고친다."""
        dname = LANG_NAMES.get(dst, dst)
        before, after = self._context(texts, result, idx, prev=4, nxt=3)
        user = []
        if before:
            user += ["Previous lines (final, context only):", *before, ""]
        user.append(
            f"Below are source lines with draft {dname} translations. Review each draft as a "
            f"careful native {dname} subtitle editor and fix:\n"
            "- mistranslations or missing meaning (check every word against the source)\n"
            "- unnatural or awkward phrasing\n"
            "- names/terms that differ from the glossary\n"
            f"- any Japanese characters or romanized words left in a {dname} line\n"
            "- content that belongs to a neighbouring line, or a sentence ended too early "
            "when the source continues on the next line\n"
            "Keep each line's meaning tied to its own source line. If a draft is already good, "
            f"repeat it unchanged. Output exactly {len(idx)} lines as '[n] final translation', "
            "nothing else.")
        for n, i in enumerate(idx, 1):
            user += [f"[{n}] source: {texts[i]}", f"    draft: {result[i]}"]
        if after:
            user += ["", "Following source lines (context only):", *after]
        got = _numbered(self._chat(system, "\n".join(user), max_tokens=120 * len(idx) + 50))
        if not all(n in got for n in range(1, len(idx) + 1)):
            return  # 형식이 깨지면 초안 유지
        for n, i in enumerate(idx, 1):
            new = re.sub(r"^(final translation|final|draft)\s*:\s*", "", got[n], flags=re.I).strip()
            if new and not too_long(new, texts[i]) and not (
                    leftover(new, texts[i], "ja", dst)
                    and not leftover(result[i], texts[i], "ja", dst)):
                result[i] = new

    @staticmethod
    def _system(src: str, dst: str, hint: str | None, glossary, summary: str = "",
                notes: Notes | None = None) -> str:
        notes = notes or Notes()
        s = [f"You are a professional subtitle translator from {LANG_NAMES.get(src, src)} "
             f"to {LANG_NAMES.get(dst, dst)}.",
             STYLE.get(dst, ""),
             f"What this video is about: {summary}" if summary else "",
             f"Who is speaking: {notes.voice}" if notes.voice else "",
             PERSPECTIVE.get(dst, "") if src == "ja" else "",
             NARRATOR_RULE.get(dst, "") if src == "ja" and notes.narrator else "",
             TONE_RULE.get((dst, notes.tone), ""),
             "Lines are speech-recognition output and may split a sentence across lines or "
             "contain recognition errors; use the context to infer the intended meaning. "
             "When a sentence continues across lines, translate so each line covers only its "
             "own part and the lines read naturally in sequence.",
             "Keep each line short. Never add notes, explanations, or quotes."]
        if hint:
            s.append(f"Background info / names: {hint}")
        if glossary:
            s.append("Glossary (always use these translations):")
            s += [f"  {a} → {b}" for a, b in glossary]
        return "\n".join(x for x in s if x)


_KANJI_CH = re.compile(r"[\u3400-\u9fff\u3005]")
_HIRA_TAIL = re.compile(r"[\u3041-\u309f]*$")


def _reconcile(a: str, b: str) -> str:
    """LLM이 바른 말 끝의 조사·어미를 빼거나 덧붙인 경우(県は => ケン, 県は感動 => ケンは感動した)
    끝의 히라가나를 원문(a)에 맞춰 소리 비교가 되게 한다."""
    if same_sound_edit(a, b):
        return b
    ta, tb = _HIRA_TAIL.search(a).group(), _HIRA_TAIL.search(b).group()
    c = b[:len(b) - len(tb)] + ta
    return c if c != b and same_sound_edit(a, c) else b


def _kanji_to_kana(a: str, b: str) -> bool:
    """a → b 가 한자를 가타카나로 바꿔 적는 교정인지 (県 → ケン, 羽田 → ハネダ)."""
    kata = re.compile(r"^[\u30a1-\u30fa\u30fc]+$")
    for tag, i1, i2, j1, j2 in SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if tag == "replace" and _KANJI_CH.search(a[i1:i2]) and kata.match(b[j1:j2]):
            return True
    return False


def _changed_word(a: str, b: str) -> str:
    """(県は思い出しました, ケンは思い出しました) → ケン, (展示ブロック, 点字ブロック) → 点字ブロック:
    바뀐 부분을 한자·가타카나 단어 경계까지 넓혀 돌려줌."""
    ops = [o for o in SequenceMatcher(None, a, b, autojunk=False).get_opcodes() if o[0] != "equal"]
    if not ops:
        return ""
    j1, j2 = ops[0][3], ops[-1][4]
    word = re.compile(r"[\u30a0-\u30ff\u3400-\u9fffA-Za-z0-9\u3005]")
    while j1 > 0 and word.match(b[j1 - 1]):
        j1 -= 1
    while j2 < len(b) and word.match(b[j2]):
        j2 += 1
    return b[j1:j2]


def apply_errors(texts: list[str], errors: list[tuple[str, str]]) -> int:
    """검증된 인식 오류를 단어 경계에서만 직접 치환 (LLM 줄 교정이 놓친 곳).
    한자로 시작/끝나는 오류는 앞/뒤가 한자면 복합어의 일부로 보고 건너뜀 (岡山県, 県立)."""
    n = 0
    for a, b in errors:
        for k, t in enumerate(texts):
            out, i = [], 0
            while (j := t.find(a, i)) >= 0:
                before = t[j - 1] if j > 0 else ""
                after = t[j + len(a)] if j + len(a) < len(t) else ""
                ok = not ((_KANJI_CH.match(a[0]) and _KANJI_CH.match(before or " "))
                          or (_KANJI_CH.match(a[-1]) and _KANJI_CH.match(after or " ")))
                out.append(t[i:j] + (b if ok else a))
                n += ok
                i = j + len(a)
            texts[k] = "".join(out) + t[i:]
    return n


_MEANINGFUL = re.compile(r"[\u3400-\u9fff\u3005\u30a1-\u30fa]")  # 한자·가타카나가 든 말


_NO_PUNCT = re.compile(r"^[^\s。、，,．.！？!?「」『』・…〜~（）()]+$")


def _kana_fold(s: str) -> str:
    return "".join(chr(ord(c) - 0x60) if "\u30a1" <= c <= "\u30f6" else c for c in s)


def sound_alikes(texts: list[str], term: str, max_hits: int = 20) -> list[str]:
    """본문에서 term과 소리가 같은 다른 표기(県 ↔ ケン)를 찾는다. 길이가 같거나 ±1인 조각만 본다."""
    found: list[str] = []
    seen: set[str] = set()
    L = len(term)
    for t in texts:
        for n in {max(1, L - 1), L, L + 1}:
            for i in range(len(t) - n + 1):
                w = t[i:i + n]
                if w in seen or w == term:
                    continue
                seen.add(w)
                if not _NO_PUNCT.match(w):
                    continue
                if same_sound(w, term):
                    found.append(w)
                    if len(found) >= max_hits:
                        return found
    return found


def term_variants(texts: list[str], terms: list[str]) -> list[tuple[str, str]]:
    """같은 영상 안에서 한 번이라도 바르게 인식된 용어(点字ブロック)와 소리가 같은데 표기만 다른 곳
    (展示ブロック)을 찾는다. 용어가 실제로 들린 적이 있어야 하고, 글자 절반 이상이 같아야 한다."""
    body = "".join(texts)
    found: list[tuple[str, str]] = []
    for term in terms:
        others = [o for o in terms if o != term]
        L = len(term)
        if L < 3 or term not in body or not _KANJI_CH.search(term):
            continue
        seen = set()
        for t in texts:
            for i in range(len(t) - L + 1):
                w = t[i:i + L]
                if w == term or w in seen:
                    continue
                if sum(a == b for a, b in zip(w, term)) * 2 < L or not _KANJI_CH.search(w):
                    continue
                # 다른 용어로 이미 올라 있는 표기는 별개의 말 (徳川家康 ≠ 徳川家光: 康·光 둘 다 こう로
                # 읽을 수 있어 소리 비교만으로는 같은 말로 보임)
                if any(w in o for o in others):
                    continue
                seen.add(w)
                if same_sound_edit(w, term):
                    found.append((w, term))
    return found


def _numbered(out: str, loose: bool = False) -> dict[int, str]:
    """'[n] 내용' 줄들을 {n: 내용}으로. loose면 대괄호 없는 'n 내용', 'n. 내용', 'n) 내용'도 읽음
    (줄이 많으면 모델이 대괄호를 빼먹음)."""
    got: dict[int, str] = {}
    pat = r"^\s*\[?(\d+)(?:\]|[.)]\s|\s)\s*(.*)$" if loose else r"^\s*\[(\d+)\]\s*(.*)$"
    for line in out.splitlines():
        m = re.match(pat, line)
        if m and m.group(2).strip():
            got.setdefault(int(m.group(1)), m.group(2).strip())
    return got


def leftover(text: str, source: str, src: str, dst: str) -> bool:
    """번역에 원문 문자가 남았거나(일/중→영/한), 한국어에 원문에 없는 로마자가 섞였는지."""
    if src in ("ja", "zh") and dst in ("en", "ko") and LEFTOVER.search(text):
        return True
    if dst == "ko":
        return any(w not in source for w in re.findall(r"[A-Za-z]{3,}", text))
    return False


_KATA_WORD = re.compile(r"[\u30a1-\u30fa\u30fc][\u30a1-\u30fa\u30fc・]+")


def katakana_names(texts: list[str], min_count: int = 2, limit: int = 20) -> list[str]:
    """두 번 이상 나오는 가타카나 단어 (인물 이름·외래어). 용어집에 넣어 번역 표기를 통일."""
    from collections import Counter
    cnt = Counter(w.strip("・ー") for t in texts for w in _KATA_WORD.findall(t))
    return [w for w, c in cnt.most_common() if c >= min_count and len(w) >= 2][:limit]


_JA_POLITE_END = re.compile(r"(です|ます|ました|ません|ましょう|でしょう|でした|ください|ませんか)(か|ね|よ)?[？?！!。、…]*$")
_JA_PLAIN_END = re.compile(r"(だ|だよ|だね|だった|じゃない|じゃん|る|た|ない|なかった|よ|ね|かな|なの|んだ|ろう)[？?！!。、…]*$")


def ja_tone(texts: list[str]) -> str:
    """문장 끝 말투를 세어 polite / casual / mixed. 명사로 끝나는 줄(〜に感動)은 세지 않는다."""
    pol = sum(1 for t in texts if _JA_POLITE_END.search(t.strip()))
    pl = sum(1 for t in texts if not _JA_POLITE_END.search(t.strip()) and _JA_PLAIN_END.search(t.strip()))
    if pol >= 3 and pol >= 2 * pl:
        return "polite"
    if pl >= 3 and pl >= 2 * pol:
        return "casual"
    return "mixed"


def added_first_person(text: str, source: str, dst: str) -> bool:
    """원문에 1인칭이 없는데 번역에 '저/제/나/내'(또는 I/my)가 들어갔는지."""
    if JA_FIRST_PERSON.search(source):
        return False
    if dst == "ko":
        return bool(KO_FIRST_PERSON.search(text))
    return bool(re.search(r"\b(I|I'm|I've|my|me|we|our)\b", text))


def repeats_next(text: str, nxt: str) -> bool:
    """줄의 번역이 다음 줄 번역의 대부분을 이미 담고 있는지 (옆 줄 내용을 당겨 쓴 것)."""
    a, b = text.replace(" ", ""), nxt.replace(" ", "")
    if len(b) < 6:
        return False
    blocks = SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks()
    return sum(m.size for m in blocks if m.size >= 3) >= 0.6 * len(b)


def too_long(text: str, source: str) -> bool:
    """번역이 원문보다 지나치게 길면 옆 줄 내용까지 끌어온 것 (일→한 길이는 대개 0.7~1.5배)."""
    return len(text.replace(" ", "")) > 2.2 * len(source.replace(" ", "")) + 8


LEFTOVER = re.compile(r"[\u3040-\u30ff\u4e00-\u9fff]")
KO_COUNTERS = "년월일시분초도개명번회층살세원권장편곡위배"


def postfix(text: str, dst: str) -> str:
    text = " ".join(text.split())
    if dst == "ko":
        # 숫자+단위는 붙여 쓴다: '1967 년' → '1967년', '25 도' → '25도'
        text = re.sub(rf"(\d) (?=[{KO_COUNTERS}](?:[^가-힣]|$|[가-힣]))", r"\1", text)
        # 원문 자막처럼 문장 끝 마침표는 뺌 (모델마다·줄마다 붙었다 안 붙었다 해서 들쭉날쭉). '...'은 유지
        text = re.sub(r"(?<!\.)\.$", "", text)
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
