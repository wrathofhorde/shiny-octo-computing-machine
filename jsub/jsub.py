"""jsub - 로컬(오프라인) 자막 파일 생성기 (일본어 우선).

영상/음성 파일에서 mlx-whisper로 음성을 인식해 SRT/VTT/TXT 자막 파일을 만든다.
모델은 ./models 아래 로컬 경로에서만 읽으며 네트워크 접근을 막는다.
"""

from __future__ import annotations

import os

# 어떤 경우에도 Hugging Face 등 외부 접속을 하지 않도록 import 전에 설정
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

import argparse
import json
import re
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent
# 모델 위치: 앱과 공유하는 사용자 폴더 (JSUB_MODELS 환경변수로 변경 가능)
APP_SUPPORT_MODELS = Path.home() / "Library/Application Support/자막 생성기/models"
MODELS_DIR = Path(os.environ.get("JSUB_MODELS", APP_SUPPORT_MODELS))
MODEL_DIRS = [MODELS_DIR, ROOT / "models"]  # 예전 위치(프로젝트 폴더)도 찾아봄
DEFAULT_MODEL = "whisper-large-v3-turbo"
MEDIA_EXTS = {".mp4", ".mkv", ".mov", ".avi", ".webm", ".m4v", ".ts", ".flv",
              ".mp3", ".wav", ".m4a", ".aac", ".flac", ".ogg", ".opus"}

# 무음/잡음 구간에서 Whisper가 자주 지어내는 문구 (일본어)
HALLUCINATIONS_JA = [
    "ご視聴ありがとうございました", "ご覧いただきありがとうございます",
    "チャンネル登録をお願いします", "チャンネル登録よろしくお願いします",
    "最後までご視聴いただきありがとうございました", "おやすみなさい",
    "字幕", "提供", "お疲れ様でした",
]
SENTENCE_END = "。！？!?"
SOFT_BREAK = "、，,…・ 　"


@dataclass
class Word:
    text: str
    start: float
    end: float
    spk: int = -1   # 화자 번호 (-1: 모름)


@dataclass
class Cue:
    start: float
    end: float
    text: str
    parts: list[str] = field(default_factory=list)  # 두 사람 대사를 한 자막에 넣을 때 화자별 문장


DASH = "- "  # 한 자막에 두 사람 대사가 있을 때 각 줄 앞에 붙이는 표시


# ---------------------------------------------------------------- progress (앱 연동용)

PROGRESS = False
ASR_SPAN = (0.0, 1.0)  # 부분 재인식 때 구간별 진행률을 전체 진행률로 환산
CPU_THREADS = 1  # main()에서 --cpu 비율로 정함
GPU_PERCENT = 100  # main()에서 --gpu 로 정함


def limit_cpu(percent: int) -> int:
    """CPU 계산 스레드 수를 전체 코어의 percent% 이내로 제한 (무거운 라이브러리 import 전에 호출)."""
    n = max(1, (os.cpu_count() or 4) * max(1, min(100, percent)) // 100)
    for k in ("OMP_NUM_THREADS", "NUMBA_NUM_THREADS", "VECLIB_MAXIMUM_THREADS",
              "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
        os.environ[k] = str(n)
    return n


def emit(**kw) -> None:
    """--progress 모드에서 앱이 읽는 한 줄 JSON: '@@ {...}'"""
    if PROGRESS:
        print("@@ " + json.dumps(kw, ensure_ascii=False), flush=True)


class _ProgressBar:
    """mlx_whisper 내부 tqdm 대체: 인식 진행률을 emit."""
    def __init__(self, total=0, **_):
        from translate import Throttle
        self.total, self.n, self._last = total or 1, 0, -1.0
        self.throttle = Throttle(GPU_PERCENT)  # 구간마다 쉬어 GPU 사용 억제

    def update(self, k):
        self.n += k
        self.throttle.tick()
        a, b = ASR_SPAN
        p = round(a + (b - a) * min(1.0, self.n / self.total), 3)
        if p - self._last >= 0.01:
            self._last = p
            emit(stage="asr", p=p)

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


# ---------------------------------------------------------------- audio

SAMPLE_RATE = 16000


def load_audio(src: Path):
    """PyAV(ffmpeg 라이브러리 내장)로 첫 오디오 트랙을 16kHz 모노 float32로 디코딩.
    외부 ffmpeg 프로그램이 필요 없다."""
    import av
    import numpy as np

    chunks = []
    with av.open(str(src)) as c:
        if not c.streams.audio:
            raise RuntimeError("오디오 트랙이 없습니다")
        stream = c.streams.audio[0]
        rs = av.AudioResampler(format="flt", layout="mono", rate=SAMPLE_RATE)
        for frame in c.decode(stream):
            for f in rs.resample(frame):
                chunks.append(f.to_ndarray().reshape(-1))
        for f in rs.resample(None):  # 남은 샘플 flush
            chunks.append(f.to_ndarray().reshape(-1))
    if not chunks:
        raise RuntimeError("오디오를 읽을 수 없습니다")
    return np.concatenate(chunks).astype(np.float32)


def media_duration(src: Path) -> float:
    try:
        import av
        with av.open(str(src)) as c:
            return (c.duration or 0) / 1_000_000
    except Exception:
        return 0.0


# ---------------------------------------------------------------- recognition

def resolve_model(name: str) -> Path:
    cands = [Path(name)] + [d / name for d in MODEL_DIRS]
    for p in cands:
        if (p / "config.json").exists():
            return p
    avail = sorted({x.name for d in MODEL_DIRS if d.exists() for x in d.iterdir() if x.is_dir()})
    raise RuntimeError(f"모델을 찾을 수 없습니다: {name} (모델 폴더: {MODELS_DIR}, "
                       f"있는 모델: {', '.join(avail) or '없음'})")


# 구두점이 들어간 예문을 힌트로 주면 Whisper가 같은 문체(、。？)로 받아 적는다
PUNCT_PROMPT = {
    "ja": os.environ.get("JSUB_PUNCT_PROMPT", "日本語の会話。読点と句点、疑問符を使う。"),
}


def whisper_prompt(lang: str, prompt: str | None) -> str | None:
    # 이름·용어 힌트를 앞에, 구두점 예문을 뒤에 (Whisper는 프롬프트 끝의 문체를 따라 씀)
    parts = [f"{prompt}。" if prompt and not prompt.endswith("。") else (prompt or ""),
             PUNCT_PROMPT.get(lang, "")]
    return "".join(x for x in parts if x) or None


# 실패 구간 재시도 온도. 기본값(0~1.0, 6단계)은 말 없는 소리(신음·음악)에서 재시도가 많아
# 힌트를 넣으면 인식이 2배 넘게 느려진다. 재시도를 2번으로 줄인다.
ASR_TEMPS = tuple(float(x) for x in os.environ.get("JSUB_ASR_TEMPS", "0,0.4,0.8").split(","))


# 인식 중 MLX가 다 쓴 GPU 메모리를 재사용하려고 쌓아 두는 캐시 상한. 제한이 없으면 2시간 영상에서
# 11~13GB까지 불어나 16GB 맥이 스왑을 쓰며 느려졌다 (20분 구간: 5.3GB → 3.5GB).
ASR_CACHE_GB = float(os.environ.get("JSUB_ASR_CACHE_GB", "1"))


def transcribe(audio, model: Path, lang: str, prompt: str | None, verbose: bool,
               temps: tuple[float, ...] | None = None) -> dict:
    import types

    import mlx.core as mx
    import mlx_whisper  # 무거운 import는 필요할 때만

    mx.set_cache_limit(int(ASR_CACHE_GB * 2**30))

    tm = sys.modules["mlx_whisper.transcribe"]
    if PROGRESS:
        tm.tqdm = types.SimpleNamespace(tqdm=_ProgressBar)
    # condition_on_previous_text=False면 mlx_whisper는 initial_prompt를 첫 30초 구간에만 쓴다.
    # 힌트(구두점 문체·이름)가 영상 끝까지 적용되도록, 앞 문맥이 비어 있는 구간마다 다시 넣는다.
    if prompt and not hasattr(tm, "_jsub_orig_options"):
        tm._jsub_orig_options = tm.DecodingOptions
    if hasattr(tm, "_jsub_orig_options"):
        orig = tm._jsub_orig_options

        def options(**kw):
            if prompt and not kw.get("prompt"):
                kw["prompt"] = prompt
            return orig(**kw)
        tm.DecodingOptions = options
    try:
        return _transcribe(mlx_whisper, audio, model, lang, prompt, verbose, temps or ASR_TEMPS)
    finally:
        mx.clear_cache()


def _transcribe(mlx_whisper, audio, model, lang, prompt, verbose, temps) -> dict:
    return mlx_whisper.transcribe(
        audio,
        path_or_hf_repo=str(model),
        language=lang,
        task="transcribe",
        word_timestamps=True,
        condition_on_previous_text=False,     # 반복 루프 헛자막 억제
        temperature=temps,
        hallucination_silence_threshold=2.0,  # 긴 무음 구간의 헛자막 억제
        no_speech_threshold=0.6,
        initial_prompt=prompt,
        verbose=True if verbose else (False if PROGRESS else None),
    )


def is_hallucination(text: str, lang: str) -> bool:
    t = re.sub(r"[\s。、！？!?.,「」『』]", "", text)
    if not t:
        return True
    if lang == "ja":
        for h in HALLUCINATIONS_JA:
            if t == h or (len(h) > 4 and h in t and len(t) <= len(h) + 4):
                return True
    return False


_PUNCT_RE = re.compile(r"[\s。、，,．.！？!?「」『』・…ー〜~]")


def prompt_leak(text: str, lang: str, prompt: str | None) -> bool:
    """말이 없는 구간에서 Whisper가 힌트 문장을 그대로 받아 적은 것 (日本語の会話。読点と句点…)."""
    t = _PUNCT_RE.sub("", text)
    if not t:
        return False
    style = PUNCT_PROMPT.get(lang, "")
    pieces = [_PUNCT_RE.sub("", x) for x in re.split(r"[。、]", style)]
    if any(len(x) >= 3 and x in t for x in pieces):
        return True
    # 힌트에만 나오는 낱말(読点・句点・疑問符)은 실제 대화에서 거의 쓰지 않으므로 조각만 나와도 버림
    if lang == "ja" and re.search(r"読点|句点|疑問符", t):
        return True
    if len(t) >= 4 and t in _PUNCT_RE.sub("", style):
        return True
    # 이름 힌트 목록을 그대로 읽은 것 (ケン、ユキ、点字)
    hints = [_PUNCT_RE.sub("", x) for x in re.split(r"[、,\s]", prompt or "") if x.strip()]
    return any(a and b and a + b in t for a, b in zip(hints, hints[1:]))


def collect_words(result: dict, lang: str, prompt: str | None = None,
                  offset: float = 0.0, min_logprob: float | None = None) -> list[Word]:
    """min_logprob: 이보다 신뢰도가 낮은 구간은 버림 (빈 구간 채우기: 말이 아닌 소리의 헛자막)."""
    words: list[Word] = []
    for seg in result.get("segments", []):
        if prompt_leak(seg.get("text", ""), lang, prompt):
            continue
        if min_logprob is not None and seg.get("avg_logprob", 0) < min_logprob:
            continue
        # 무음 확률이 높고 신뢰도가 낮은 구간은 버림
        if seg.get("no_speech_prob", 0) > 0.6 and seg.get("avg_logprob", 0) < -1.0:
            continue
        if seg.get("compression_ratio", 0) > 2.4:  # 같은 말 반복
            continue
        if is_hallucination(seg.get("text", ""), lang):
            continue
        for w in seg.get("words", []):
            if w["word"].strip():
                words.append(Word(w["word"], float(w["start"]) + offset,
                                  float(w["end"]) + offset))
    return words


# ---------------------------------------------------------------- 화자 구분

DIAR_DIR = "diarization"   # 모델 폴더 아래: segmentation.onnx, embedding.onnx


def diarization_models() -> tuple[Path, Path] | None:
    for d in MODEL_DIRS:
        seg, emb = d / DIAR_DIR / "segmentation.onnx", d / DIAR_DIR / "embedding.onnx"
        if seg.exists() and emb.exists():
            return seg, emb
    return None


def diarize(audio, num_speakers: int = 0) -> list[tuple[float, float, int]]:
    """누가 언제 말했는지 (시작, 끝, 화자번호) 목록. sherpa-onnx + pyannote 분할 모델."""
    import sherpa_onnx as so

    models = diarization_models()
    if not models:
        raise RuntimeError(f"화자 구분 모델이 없습니다: {MODELS_DIR / DIAR_DIR}")
    seg, emb = models
    threads = CPU_THREADS
    cfg = so.OfflineSpeakerDiarizationConfig(
        segmentation=so.OfflineSpeakerSegmentationModelConfig(
            pyannote=so.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(seg)),
            num_threads=threads),
        embedding=so.SpeakerEmbeddingExtractorConfig(model=str(emb), num_threads=threads),
        clustering=so.FastClusteringConfig(num_clusters=num_speakers or -1, threshold=DIAR_THRESHOLD),
        min_duration_on=0.2, min_duration_off=0.3)
    sd = so.OfflineSpeakerDiarization(cfg)
    total = len(audio)

    def cb(done, n, arg=None):
        emit(stage="speakers", p=round(done / max(n, 1), 3))
        return 0

    r = sd.process(audio, callback=cb).sort_by_start_time()
    segs = [(s.start, s.end, s.speaker) for s in r]
    if num_speakers <= 0:
        segs = merge_minor_speakers(audio, segs, emb, threads)
    return segs


# 군집 거리 기준. 0.5에서는 한 사람의 목소리가 감정·속삭임·신음에 따라 여러 명으로 쪼개졌다
# (20분 구간에서 35명). 0.85는 TTS 남녀 대화는 여전히 둘로 나누고 한 명 나레이션은 한 명으로 둔다.
DIAR_THRESHOLD = 0.85
# 전체 말소리 중 이 비율보다 적게 말한 화자는 진짜 화자가 아니라 쪼개진 조각으로 보고
# 목소리가 가장 비슷한 주요 화자에 합친다.
DIAR_MINOR_SHARE = 0.15


def merge_minor_speakers(audio, segs, emb_model, threads):
    import numpy as np
    import sherpa_onnx as so

    dur: dict[int, float] = {}
    for a, b, k in segs:
        dur[k] = dur.get(k, 0.0) + b - a
    total = sum(dur.values()) or 1.0
    major = {k for k, d in dur.items() if d / total >= DIAR_MINOR_SHARE}
    if not major:
        major = {max(dur, key=dur.get)}
    if len(major) == len(dur):
        return segs
    ext = so.SpeakerEmbeddingExtractor(
        so.SpeakerEmbeddingExtractorConfig(model=str(emb_model), num_threads=threads))

    def embed(a, b):
        x = audio[int(a * SAMPLE_RATE):int(b * SAMPLE_RATE)]
        if len(x) < SAMPLE_RATE // 2:
            return None
        st = ext.create_stream()
        st.accept_waveform(SAMPLE_RATE, x)
        st.input_finished()
        v = np.array(ext.compute(st))
        return v / (np.linalg.norm(v) or 1.0)

    sums: dict[int, "np.ndarray"] = {}
    for a, b, k in segs:
        v = embed(a, b)
        if v is not None:
            sums[k] = sums.get(k, 0) + v * (b - a)
    cent = {k: v / (np.linalg.norm(v) or 1.0) for k, v in sums.items()}
    majors = [k for k in major if k in cent] or sorted(major)
    remap = {}
    for k in dur:
        if k in major:
            continue
        if k in cent and all(m in cent for m in majors):
            remap[k] = max(majors, key=lambda m: float(cent[k] @ cent[m]))
        else:
            remap[k] = max(majors, key=dur.get)
    return [(a, b, remap.get(k, k)) for a, b, k in segs]


def assign_speakers(words: list[Word], segs: list[tuple[float, float, int]]) -> int:
    """단어마다 가장 많이 겹치는 화자를 붙이고, 앞뒤와 다른 외톨이 단어는 보정.
    화자 수를 반환."""
    if not segs:
        return 0
    for w in words:
        best, best_ov = -1, 0.0
        for a, b, k in segs:
            if a > w.end:
                break
            ov = min(b, w.end) - max(a, w.start)
            if ov > best_ov:
                best, best_ov = k, ov
        if best < 0:  # 겹치는 구간이 없으면 가장 가까운 구간
            mid = (w.start + w.end) / 2
            best = min(segs, key=lambda s: min(abs(s[0] - mid), abs(s[1] - mid)))[2]
        w.spk = best
    # 같은 화자 사이에 끼어 있고 쉼 없이 이어진 한두 단어는 앞뒤 화자로
    for i in range(1, len(words) - 1):
        p, w, n = words[i - 1], words[i], words[i + 1]
        if p.spk == n.spk != w.spk and w.start - p.end < 0.3 and n.start - w.end < 0.3:
            w.spk = p.spk
    return len({w.spk for w in words})


# ---------------------------------------------------------------- segmentation

def disp_len(s: str) -> int:
    """표시 길이: 전각은 1, 반각(ASCII)은 0.5로 계산."""
    n = 0.0
    for ch in s:
        n += 0.5 if ord(ch) < 0x2E80 else 1.0
    return int(n + 0.5)


def build_cues(words: list[Word], max_chars: int, max_lines: int,
               max_dur: float, gap_split: float, min_chars: int = 6) -> list[Cue]:
    groups: list[list[Word]] = []
    limit = max_chars * max_lines
    cur: list[Word] = []

    def flush():
        if cur and _text(cur):
            groups.append(cur.copy())
        cur.clear()

    for w in words:
        if cur and w.spk != cur[-1].spk:
            flush()  # 화자가 바뀌면 무조건 자막을 나눔
        if cur:
            gap = w.start - cur[-1].end
            too_long = disp_len(_text(cur) + w.text) > limit
            too_slow = w.end - cur[0].start > max_dur
            if gap >= gap_split:
                flush()
            elif too_long or too_slow:
                # 지금 위치가 아니라 cur 안에서 가장 자연스러운 경계를 골라 자름
                cut = _best_cut(cur, w)
                rest = cur[cut:]
                del cur[cut:]
                flush()
                cur.extend(rest)
        cur.append(w)
        if w.text.strip() and w.text.strip()[-1] in SENTENCE_END:
            flush()
    flush()

    groups = merge_short(groups, limit, max_dur, gap_split, min_chars)
    return pair_dialogue(groups, max_chars)


def pair_dialogue(groups: list[list[Word]], max_chars: int,
                  max_gap: float = 1.0, max_dur: float = 4.0) -> list[Cue]:
    """짧게 주고받는 두 사람의 대사는 한 자막에 줄을 나눠 넣고 앞에 「- 」를 붙임:
        - 明日行く？
        - うん、行くよ"""
    cues: list[Cue] = []
    i = 0
    while i < len(groups):
        g = groups[i]
        if i + 1 < len(groups):
            h = groups[i + 1]
            a, b = _text(g), _text(h)
            if (g[-1].spk != h[0].spk and g[-1].spk >= 0 and h[0].spk >= 0
                    and h[0].start - g[-1].end < max_gap
                    and h[-1].end - g[0].start <= max_dur
                    and disp_len(a) <= max_chars - 1 and disp_len(b) <= max_chars - 1):
                cues.append(Cue(g[0].start, h[-1].end, a + "\n" + b, parts=[a, b]))
                i += 2
                continue
        cues.append(Cue(g[0].start, g[-1].end, _text(g)))
        i += 1
    return cues


def _text(ws: list[Word]) -> str:
    return "".join(w.text for w in ws).strip()


def merge_short(groups: list[list[Word]], limit: int, max_dur: float,
                gap_split: float, min_chars: int) -> list[list[Word]]:
    """앞 자막에서 잘려 나온 짧은 말꼬리(예: 「可能です」)를 처리.
    앞 자막과 합쳐서 한도 안에 들어가면 병합하고, 넘치면 둘 사이 경계를 다시 잡는다."""
    out: list[list[Word]] = []
    for g in groups:
        if out and disp_len(_text(g)) < min_chars:
            prev = out[-1]
            tail = prev[-1].text.strip()
            joined = (g[0].start - prev[-1].end) < min(0.5, gap_split)
            if joined and prev[-1].spk == g[0].spk and tail and tail[-1] not in SENTENCE_END:
                both = prev + g
                if (disp_len(_text(both)) <= limit + 2
                        and both[-1].end - both[0].start <= max_dur * 1.5):
                    out[-1] = both
                    continue
                cut = _rebalance_cut(both, limit, min_chars)
                if cut is not None:
                    out[-1] = both[:cut]
                    out.append(both[cut:])
                    continue
        out.append(g)
    return out


def _rebalance_cut(ws: list[Word], limit: int, min_chars: int) -> int | None:
    """두 쪽 모두 한도 안이고 뒤쪽이 min_chars 이상이 되는 가장 자연스러운 경계."""
    best, best_score = None, 1e9
    for i in range(1, len(ws)):
        left, right = _text(ws[:i]), _text(ws[i:])
        if disp_len(left) > limit or disp_len(right) > limit or disp_len(right) < min_chars:
            continue
        score = _pair_score(ws[i - 1], ws[i], 1.0) + abs(disp_len(left) - disp_len(right)) * 0.2
        if score < best_score:
            best, best_score = i, score
    return best


def _best_cut(ws: list[Word], nxt: Word) -> int:
    """ws[:i] | ws[i:] 로 나눌 최적 위치. 구두점·쉼(pause)·단어 경계를 선호하고
    너무 앞쪽에서 자르는 것은 피한다. 적절한 곳이 없으면 전체(len)를 반환."""
    seq = ws + [nxt]
    total = len("".join(w.text for w in ws).strip()) or 1
    best, best_score = len(ws), _pair_score(ws[-1], nxt, 1.0)
    pos = 0
    for i in range(1, len(ws)):
        pos += len(ws[i - 1].text.strip())
        frac = pos / total
        if frac < 0.3:
            continue
        score = _pair_score(seq[i - 1], seq[i], frac)
        if score < best_score:
            best, best_score = i, score
    return best


def _pair_score(a: Word, b: Word, frac: float) -> float:
    ta, tb = a.text.strip(), b.text.strip()
    if not ta or not tb:
        return 0.0
    pause = max(0.0, b.start - a.end)
    return _break_penalty(ta[-1], tb[0]) - min(pause, 1.0) * 15 + (1 - frac) * 6


def wrap_lines(text: str, max_chars: int, max_lines: int) -> str:
    if disp_len(text) <= max_chars or max_lines < 2:
        return text
    # 가운데에 가까운 자연스러운 분할점(구두점 뒤, 공백) 우선
    total = disp_len(text)
    best, best_score = None, 1e9
    for i in range(1, len(text)):
        left, right = text[:i], text[i:]
        if disp_len(left) > max_chars + 1 or disp_len(right) > max_chars + 2:
            continue
        score = abs(disp_len(left) - total / 2) + _break_penalty(text[i - 1], text[i])
        if score < best_score:
            best, best_score = i, score
    if best is None:
        best = len(text) // 2
    return text[:best].rstrip() + "\n" + text[best:].lstrip()


NO_LINE_START = "ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮーｰ、。，．！？!?」』）)・…ゝゞヽヾ々"
PARTICLES = "はがをにでともへやのねよ"


def _break_penalty(a: str, b: str) -> float:
    """a|b 사이에서 줄을 나눌 때의 감점 (낮을수록 자연스러움)."""
    if a in SOFT_BREAK + SENTENCE_END:
        return -8           # 구두점 뒤가 최우선
    if b in NO_LINE_START:
        return 20           # 줄 머리 금지 문자(금칙)
    sa, sb = _script(a), _script(b)
    if sa == "digit":
        return 15           # 숫자/조수사 분리 금지 (25|度, 2|5)
    if sb == "digit":
        return -2           # 숫자 앞은 새 단어 시작
    if sa == "kanji" and sb == "hira":
        return 10           # 오쿠리가나 분리 금지 (忘|れ)
    if sa == sb == "kata" or sa == sb == "latin":
        return 12           # 가타카나어/영단어 중간
    if sa == "hira" and sb in ("kanji", "kata", "latin"):
        return -4 if a in PARTICLES or a in "てたしくいらばど" else -2  # 새 단어 시작
    if sa == sb == "kanji":
        return 6            # 한자 숙어 중간
    if sa == sb == "hira":
        return 2 if a in PARTICLES else 4
    return 0


def _script(ch: str) -> str:
    o = ord(ch)
    if ch.isdigit():
        return "digit"
    if ch.isascii() and ch.isalpha():
        return "latin"
    if 0x3040 <= o <= 0x309F:
        return "hira"
    if 0x30A0 <= o <= 0x30FF:
        return "kata"
    if 0x4E00 <= o <= 0x9FFF:
        return "kanji"
    return "other"


def load_dict(path: str | None) -> list[tuple[str, str]]:
    """'틀린말=바른말' 형식의 교정 사전. #은 주석."""
    if not path:
        return []
    pairs = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if "=" in line:
            a, b = line.split("=", 1)
            if a.strip():
                pairs.append((a.strip(), b.strip()))
    return pairs


def finalize(cues: list[Cue], args) -> list[Cue]:
    out: list[Cue] = []
    fixes = load_dict(args.dict)
    def clean(text: str) -> str:
        for a, b in fixes:
            text = text.replace(a, b)
        if args.lang == "ja":
            text = text.replace("?", "？").replace("!", "！")
        if not args.keep_period:
            text = text.rstrip("。").strip()
            text = text.replace("。", "　")
        return "" if not text or is_hallucination(text, args.lang) else text

    for c in cues:
        if c.parts:
            parts = [t for t in map(clean, c.parts) if t]
            if len(parts) >= 2:
                out.append(Cue(c.start, c.end, dash_text(parts), parts=parts))
                continue
            text = parts[0] if parts else ""
        else:
            text = clean(c.text)
        if not text:
            continue
        # 같은 문장이 연속 반복되면 합침
        if out and out[-1].text.replace("\n", "") == text and c.start - out[-1].end < 1.0:
            out[-1].end = c.end
            continue
        out.append(Cue(c.start, c.end, text))

    # 최소 표시 시간 확보 & 겹침 방지
    for i, c in enumerate(out):
        nxt = out[i + 1].start if i + 1 < len(out) else c.end + 10
        if c.end - c.start < args.min_dur:
            c.end = min(c.start + args.min_dur, nxt - 0.05)
        # 말이 끝난 뒤 조금 더 보여줌
        c.end = max(c.end, min(c.end + args.linger, nxt - 0.05))
        c.end = max(c.end, c.start + 0.3)
        if not c.parts:
            c.text = wrap_lines(c.text, args.max_chars, args.max_lines)
    return out


def dash_text(parts: list[str]) -> str:
    return "\n".join(DASH + p.replace("\n", " " if p.isascii() else "") for p in parts)


def split_dash(text: str) -> list[str]:
    """「- A\n- B」 형식이면 화자별 문장 목록, 아니면 빈 목록."""
    lines = [x.strip() for x in text.splitlines() if x.strip()]
    if len(lines) >= 2 and all(x[:1] in "-－‐" for x in lines):
        return [x.lstrip("-－‐ ").strip() for x in lines]
    return []


# ---------------------------------------------------------------- writers

def _ts(t: float, sep: str) -> str:
    ms = int(round(t * 1000))
    h, ms = divmod(ms, 3600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d}{sep}{ms:03d}"


def write_srt(cues: list[Cue], path: Path) -> None:
    lines = []
    for i, c in enumerate(cues, 1):
        lines += [str(i), f"{_ts(c.start, ',')} --> {_ts(c.end, ',')}", c.text, ""]
    path.write_text("\n".join(lines), encoding="utf-8")


def write_vtt(cues: list[Cue], path: Path) -> None:
    lines = ["WEBVTT", ""]
    for c in cues:
        lines += [f"{_ts(c.start, '.')} --> {_ts(c.end, '.')}", c.text, ""]
    path.write_text("\n".join(lines), encoding="utf-8")


def write_txt(cues: list[Cue], path: Path) -> None:
    path.write_text("\n".join(c.text if c.parts else c.text.replace("\n", "")
                              for c in cues) + "\n", encoding="utf-8")


WRITERS = {"srt": write_srt, "vtt": write_vtt, "txt": write_txt}


# ---------------------------------------------------------------- main

# 원문 분석·교정은 일본어를 잘 다루는 범용 모델, 번역은 번역 전용 모델 (없으면 범용 모델로)
DEFAULT_FIX_MODEL = "Qwen3.5-9B-4bit"
DEFAULT_MT_MODEL = "Index-Translate-9B-4bit"
_llm = None          # 지금 올라와 있는 LLM (메모리 때문에 한 번에 하나만)
_llm_path: Path | None = None


def write_all(cues: list[Cue], outdir: Path, stem: str, lang: str, formats: str) -> None:
    for fmt in formats.split(","):
        fmt = fmt.strip()
        out = outdir / f"{stem}.{lang}.{fmt}"
        WRITERS[fmt](cues, out)
        print(f"  ✓ {out}")
        emit(out=str(out), lang=lang)


def base_stem(src: Path, lang: str) -> str:
    """'video.ja.srt' → 'video'"""
    stem = src.stem
    return stem[: -len(lang) - 1] if stem.endswith("." + lang) else stem


def process(src: Path, args, model: Path | None) -> None:
    outdir = Path(args.outdir) if args.outdir else src.parent
    outdir.mkdir(parents=True, exist_ok=True)
    stem = base_stem(src, args.lang)
    t0 = time.time()
    notes = None

    if src.suffix.lower() == ".srt":
        # 이미 있는 자막을 번역만 (일본어 자막을 손으로 고친 뒤 재번역할 때)
        from translate import read_srt
        cues = [Cue(i.start, i.end, i.text, parts=split_dash(i.text)) for i in read_srt(src)]
        print(f"▶ {src.name}  (자막 {len(cues)}개, 번역만)")
    else:
        dur = media_duration(src)
        print(f"▶ {src.name}  ({dur/60:.1f}분)")
        emit(stage="extract", p=0, duration=dur)
        audio = load_audio(src)
        segs = None  # 화자 구간 = 말소리가 있는 구간 (빈 구간 재인식·2차 인식 때 재사용)

        def speech() -> list[tuple[float, float, int]] | None:
            nonlocal segs
            if segs is None and diarization_models():
                emit(stage="speakers", p=0)
                t1 = time.time()
                segs = diarize(audio, max(args.speakers, 0))
                print(f"  화자 구분 ({time.time() - t1:.1f}초)")
            return segs

        def to_cues(words: list[Word]) -> list[Cue]:
            if args.speakers >= 0 and words and speech():
                print(f"  화자 {assign_speakers(words, segs)}명")
            return finalize(build_cues(words, args.max_chars, args.max_lines,
                                       args.max_dur, args.gap, args.min_chars), args)

        def recognize(prompt: str | None):
            emit(stage="asr", p=0)
            wp = whisper_prompt(args.lang, prompt)
            result = transcribe(audio, model, args.lang, wp, args.verbose)
            words = collect_words(result, args.lang, wp)
            words = fill_gaps(audio, model, args, words, speech(), dur)
            return result, words, to_cues(words)

        result, words, cues = recognize(args.prompt)
        el = time.time() - t0
        speed = f", 실시간 대비 {dur/el:.1f}배" if el > 0 and dur else ""
        print(f"  자막 {len(cues)}개, 인식 {el:.1f}초{speed}")

        if use_llm(args) and not args.no_analyze and cues:
            # 1차 결과로 문서 분석 → 찾은 이름·용어를 힌트로 2차 인식
            fixer = get_llm(args, "fix")
            notes = fixer.analyze(
                cue_texts(cues), args.lang, args.prompt,
                progress=lambda p: emit(stage="analyze", p=round(p, 3)))
            targets = fixer.hint_targets(notes, cue_texts(cues))
            hint = "、".join(w for w, _ in targets)
            if hint and not args.no_rescan:
                t1 = time.time()
                prompt2 = " ".join(x for x in (args.prompt, hint) if x)
                regions = rescan_regions(cues, targets, dur)
                if regions is None:
                    print(f"  2차 인식 (힌트: {hint}, 전체)")
                    result, words, cues = recognize(prompt2)
                else:
                    span = sum(b - a for a, b in regions)
                    print(f"  2차 인식 (힌트: {hint}, {len(regions)}구간 {span:.0f}초)")
                    words = rescan(audio, model, args, words, regions, prompt2)
                    cues = to_cues(words)
                print(f"  자막 {len(cues)}개, 2차 인식 {time.time() - t1:.1f}초")
        else:
            write_all(cues, outdir, stem, args.lang, args.format)
        if args.json:
            (outdir / f"{stem}.{args.lang}.raw.json").write_text(
                json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")

    if use_llm(args):
        translate_cues(cues, outdir, stem, args, notes)


RESCAN_PAD = 1.5        # 다시 인식할 자막 앞뒤 여유(초)
RESCAN_MAX_SHARE = 0.4  # 다시 인식할 구간이 영상의 이 비율을 넘으면 전체를 다시 인식


def rescan_regions(cues: list[Cue], targets: list[tuple[str, list[str]]],
                   dur: float) -> list[tuple[float, float]] | None:
    """힌트 단어가 고칠 곳(틀리게 받아 적힌 표기)이 들어 있는 자막 구간만 골라 합친다.
    너무 많으면 None (전체 재인식)."""
    needles = [n for _, ns in targets for n in ns]
    spans = sorted((max(0.0, c.start - RESCAN_PAD), c.end + RESCAN_PAD)
                   for c in cues if any(n in "".join(c.parts or [c.text]) for n in needles))
    merged: list[list[float]] = []
    for a, b in spans:
        if merged and a <= merged[-1][1] + 1.0:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    total = sum(b - a for a, b in merged)
    if not merged or (dur and total > dur * RESCAN_MAX_SHARE):
        return None
    return [(a, b) for a, b in merged]


GAP_MIN_SPEECH = 2.0   # 자막이 없는데 말소리가 이만큼(초) 넘게 있으면 다시 인식
# 빈 구간에서 새로 받아 적은 말의 최소 신뢰도. 말이 아닌 소리(신음·웃음·효과음)를 억지로 받아 적은
# 헛자막(笑, あなたが…)은 대개 -0.85 아래, 음악에 묻혔던 진짜 대사는 -0.5 안팎
GAP_MIN_LOGPROB = -0.8
GAP_NO_VAD = 12.0      # 말소리 구간을 모를 때(화자 구분 모델 없음): 이보다 긴 빈 구간을 다시 인식


def speech_gaps(words: list[Word], speech: list[tuple[float, float, int]] | None,
                dur: float) -> list[tuple[float, float]]:
    """말소리는 있는데 인식된 단어가 없는 구간. 앞뒤 여유를 붙여 합친다."""
    covered = sorted((w.start - 0.5, w.end + 0.5) for w in words)
    if speech is None:  # 말소리 구간을 모르면 단어 사이 긴 빈 구간
        edges = [0.0] + [x for c in covered for x in c] + [dur or (covered[-1][1] if covered else 0)]
        cands = [(edges[i], edges[i + 1]) for i in range(0, len(edges) - 1, 2)
                 if edges[i + 1] - edges[i] >= GAP_NO_VAD]
    else:
        cands = []
        for a, b, _ in speech:
            cur = a
            for ca, cb in covered:
                if cb <= cur or ca >= b:
                    continue
                if ca > cur:
                    cands.append((cur, ca))
                cur = max(cur, cb)
            if cur < b:
                cands.append((cur, b))
    merged: list[list[float]] = []
    for a, b in sorted(cands):
        if merged and a <= merged[-1][1] + 1.0:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    return [(max(0.0, a - RESCAN_PAD), b + RESCAN_PAD) for a, b in merged
            if b - a >= GAP_MIN_SPEECH]


def fill_gaps(audio, model: Path, args, words: list[Word],
              speech: list[tuple[float, float, int]] | None, dur: float) -> list[Word]:
    """구두점 예문 힌트를 주면 음악·효과음이 깔린 30초 구간을 Whisper가 통째로 비워 대사가
    사라진다. 말소리가 있는데 자막이 빈 구간만 힌트 없이 다시 인식해 채운다."""
    regions = speech_gaps(words, speech, dur)
    if not regions:
        return words
    t1 = time.time()
    # 구두점 힌트 없이, 재시도 없이(온도 0 한 번) 받아 적고 신뢰도가 낮은 것은 버린다.
    # 말이 아닌 목소리가 많은 영상은 이런 구간이 수백 개인데, 구간마다 힌트 넣고 한 번·빼고 한 번을
    # 재시도까지 하면 구간당 12초가 걸려 2시간 영상의 인식 시간이 30분~1시간 늘었고, 받아 적은 것도
    # 거의 헛자막이었다.
    new = rescan(audio, model, args, words, regions, args.prompt, style=False,
                 temps=(0.0,), min_logprob=GAP_MIN_LOGPROB)
    added = len(new) - len(words)
    span = sum(b - a for a, b in regions)
    print(f"  빈 구간 재인식: {len(regions)}구간 {span:.0f}초 → 단어 {added:+d} ({time.time() - t1:.1f}초)")
    return new


def rescan(audio, model: Path, args, words: list[Word], regions: list[tuple[float, float]],
           prompt: str | None, style: bool = True, temps: tuple[float, ...] | None = None,
           min_logprob: float | None = None) -> list[Word]:
    """골라낸 구간만 힌트를 넣어 다시 인식하고, 그 구간의 단어를 바꿔 끼운다.
    style=False면 구두점 예문 힌트도 넣지 않음 (빈 구간 채우기)."""
    global ASR_SPAN
    emit(stage="asr", p=0)
    wp = whisper_prompt(args.lang, prompt) if style else prompt
    total = sum(b - a for a, b in regions) or 1.0
    done = 0.0
    out = list(words)
    try:
        for a, b in regions:
            ASR_SPAN = (done / total, (done + b - a) / total)
            clip = audio[int(a * SAMPLE_RATE):int(b * SAMPLE_RATE)]
            res = transcribe(clip, model, args.lang, wp, args.verbose, temps)
            # 잘린 가장자리 단어를 피해, 여유의 안쪽 부분만 바꿔 끼운다
            lo, hi = a + RESCAN_PAD / 2, b - RESCAN_PAD / 2
            new = [w for w in collect_words(res, args.lang, wp, offset=a, min_logprob=min_logprob)
                   if lo <= (w.start + w.end) / 2 < hi]
            old = [w for w in out if lo <= (w.start + w.end) / 2 < hi]
            if new or not old:  # 다시 인식했는데 비어 버리면 (힌트 탓에 구간을 건너뜀) 원래 단어 유지
                out = [w for w in out if not (lo <= (w.start + w.end) / 2 < hi)] + new
            done += b - a
    finally:
        ASR_SPAN = (0.0, 1.0)
    out.sort(key=lambda w: w.start)
    return out


def use_llm(args) -> bool:
    """번역하거나 원문 교정을 요청하면 LLM 단계(문서 분석·교정)를 거친다."""
    return bool(args.translate) or (args.fix_source and not args.no_analyze)


def cue_texts(cues: list[Cue]) -> list[str]:
    return [t for c in cues for t in (c.parts or [c.text])]


def llm_path(args, role: str) -> Path:
    """role: 'fix' (문서 분석·원문 교정) 또는 'mt' (번역). 지정 모델이 없으면 다른 쪽 모델로."""
    first, other = ((args.fix_model, args.mt_model) if role == "fix"
                    else (args.mt_model, args.fix_model))
    try:
        return resolve_model(first)
    except RuntimeError:
        return resolve_model(other)


def get_llm(args, role: str):
    """필요한 LLM을 올린다. 다른 모델이 올라와 있으면 먼저 내려 메모리를 비움 (16GB Mac)."""
    global _llm, _llm_path
    from translate import Translator

    path = llm_path(args, role)
    if _llm is not None and _llm_path == path:
        return _llm
    if _llm is not None:
        import gc
        import mlx.core as mx
        # 호출한 쪽 지역 변수(fixer 등)가 Translator를 붙잡고 있어도 가중치·캐시는 풀리게 직접 비움
        _llm.model = _llm.tok = None
        _llm._prefix.clear()
        _llm = None
        gc.collect()
        mx.clear_cache()
    print(f"  {'교정' if role == 'fix' else '번역'} 모델 로드: {path.name} (오프라인)")
    emit(stage="load_mt", p=0)
    _llm, _llm_path = Translator(path, gpu=args.gpu), path
    return _llm


def translate_cues(cues: list[Cue], outdir: Path, stem: str, args, notes=None) -> None:
    from translate import Item, LINE_WIDTH, wrap_spaced

    glossary = load_dict(args.glossary)
    # 두 사람 대사가 든 자막은 화자별 문장을 따로 번역한 뒤 다시 합침
    items, owner = [], []
    for k, c in enumerate(cues):
        for t in (c.parts or [c.text]):
            items.append(Item(c.start, c.end, t))
            owner.append(k)

    def regroup(texts: list[str]) -> list[list[str]]:
        per: list[list[str]] = [[] for _ in cues]
        for k, t in zip(owner, texts):
            per[k].append(t.strip())
        return per

    # 1) 문서 분석(1차 인식 때 했으면 재사용) → 소리가 같은 인식 오류만 원문에서 교정
    if not args.no_analyze:
        fixer = get_llm(args, "fix")
        if notes is None:
            emit(stage="analyze", p=0)
            notes = fixer.analyze([i.text for i in items], args.lang, args.prompt,
                                        progress=lambda p: emit(stage="analyze", p=round(p, 3)))
        emit(stage="correct", p=0)
        fixed = fixer.correct([i.text for i in items], args.lang, notes,
                                    progress=lambda p: emit(stage="correct", p=round(p, 3)))
        for it, t in zip(items, fixed):
            it.text = t
        cues = [Cue(c.start, c.end, dash_text(ts), parts=ts) if c.parts
                else Cue(c.start, c.end, wrap_lines(ts[0], args.max_chars, args.max_lines))
                for c, ts in zip(cues, regroup(fixed))]
    if args.translate or not args.no_analyze:
        write_all(cues, outdir, stem, args.lang, args.format)  # (교정된) 원문 자막

    # 2) 넓은 문맥으로 번역 초안 → 3) 원문과 대조해 검수
    for dst in [x.strip() for x in (args.translate or "").split(",") if x.strip()]:
        if dst == args.lang:
            continue
        t0 = time.time()
        emit(stage=f"translate:{dst}", p=0)
        texts = get_llm(args, "mt").translate(
            items, args.lang, dst, args.prompt, glossary, notes=notes, review=not args.no_review,
            progress=lambda p, dst=dst: emit(stage=f"translate:{dst}", p=round(p, 3)))
        width = LINE_WIDTH.get(dst, 21)
        tcues = [Cue(c.start, c.end, dash_text(ts), parts=ts) if c.parts
                 else Cue(c.start, c.end, wrap_spaced(ts[0], width, disp_len))
                 for c, ts in zip(cues, regroup(texts))]
        write_all(tcues, outdir, stem, dst, args.format)
        print(f"  번역 {dst}: {time.time() - t0:.1f}초")


def main() -> None:
    ap = argparse.ArgumentParser(description="로컬 자막 파일 생성기 (오프라인, mlx-whisper)")
    ap.add_argument("inputs", nargs="+", help="영상/음성 파일, 폴더, 또는 번역할 .srt")
    ap.add_argument("--lang", default="ja", help="음성 언어 (기본 ja)")
    ap.add_argument("--model", default=DEFAULT_MODEL, help="models/ 아래 모델 이름 또는 경로")
    ap.add_argument("--format", default="srt", help="srt,vtt,txt 중 쉼표로 여러 개")
    ap.add_argument("--outdir", help="출력 폴더 (기본: 원본과 같은 폴더)")
    ap.add_argument("--prompt", help="고유명사/용어 힌트 (예: '登場人物: 田中、佐藤')")
    ap.add_argument("--dict", help="교정 사전 파일 (한 줄에 '틀린말=바른말')")
    ap.add_argument("--translate", "-t", help="번역 자막도 생성 (예: en,ko)")
    ap.add_argument("--mt-model", default=DEFAULT_MT_MODEL,
                    help="번역용 LLM (models/ 아래, 없으면 --fix-model 사용)")
    ap.add_argument("--fix-model", default=DEFAULT_FIX_MODEL,
                    help="문서 분석·원문 교정용 LLM (models/ 아래, 없으면 --mt-model 사용)")
    ap.add_argument("--glossary", help="번역 용어집 (한 줄에 '원어=번역어')")
    ap.add_argument("--fix-source", action="store_true",
                    help="번역 없이도 문서 분석·2차 인식·원문 교정을 함 (번역할 때는 항상 함)")
    ap.add_argument("--no-analyze", action="store_true",
                    help="번역 전 문서 분석·원문 교정 단계 건너뛰기 (빠르지만 품질 낮음)")
    ap.add_argument("--no-rescan", action="store_true",
                    help="문서 분석으로 찾은 이름·용어를 힌트로 다시 인식하는 단계 건너뛰기")
    ap.add_argument("--no-review", action="store_true",
                    help="번역 검수 단계 건너뛰기 (약 2배 빠르지만 품질 낮음)")
    ap.add_argument("--max-chars", type=int, default=20, help="한 줄 최대 글자수 (기본 20)")
    ap.add_argument("--max-lines", type=int, default=2, help="자막당 최대 줄 수 (기본 2)")
    ap.add_argument("--max-dur", type=float, default=7.0, help="자막 하나 최대 길이(초)")
    ap.add_argument("--min-chars", type=int, default=6,
                    help="이보다 짧은 말꼬리 자막은 앞 자막과 병합 (기본 6, 0=끄기)")
    ap.add_argument("--min-dur", type=float, default=1.0, help="자막 최소 표시 시간(초)")
    ap.add_argument("--gap", type=float, default=0.8, help="이 이상 끊기면 자막 분리(초)")
    ap.add_argument("--linger", type=float, default=0.3, help="말 끝난 뒤 추가 표시(초)")
    ap.add_argument("--speakers", type=int, default=0,
                    help="화자 수 (0=자동, -1=화자 구분 끄기). 화자가 바뀌면 자막을 나누고 "
                         "짧은 대화는 「- 」로 한 자막에 표시")
    ap.add_argument("--cpu", type=int, default=50,
                    help="CPU 사용 상한 (전체 코어 대비 %%, 기본 50)")
    ap.add_argument("--gpu", type=int, default=100,
                    help="GPU 사용 비율 (%%, 기본 100). 50이면 일한 만큼 쉬어 GPU 점유를 절반으로 "
                         "줄임 → 다른 앱이 부드러워지는 대신 시간이 더 걸림")
    ap.add_argument("--keep-period", action="store_true", help="문장 끝 「。」 유지")
    ap.add_argument("--json", action="store_true", help="원본 인식 결과 JSON도 저장")
    ap.add_argument("--progress", action="store_true", help="앱 연동용 진행률(JSON 줄) 출력")
    ap.add_argument("-v", "--verbose", action="store_true", help="인식 중 텍스트 출력")
    args = ap.parse_args()
    global PROGRESS, CPU_THREADS, GPU_PERCENT
    PROGRESS = args.progress
    GPU_PERCENT = args.gpu
    CPU_THREADS = limit_cpu(args.cpu)

    for f in args.format.split(","):
        if f.strip() not in WRITERS:
            ap.error(f"지원하지 않는 형식: {f}")
    files: list[Path] = []
    for p in map(Path, args.inputs):
        if p.is_dir():
            files += sorted(x for x in p.iterdir() if x.suffix.lower() in MEDIA_EXTS)
        elif p.suffix.lower() == ".srt" and not (args.translate or args.fix_source):
            print(f"! .srt 입력은 --translate 와 함께 사용하세요: {p}", file=sys.stderr)
        elif p.exists():
            files.append(p)
        else:
            print(f"! 파일 없음: {p}", file=sys.stderr)
    if not files:
        sys.exit("처리할 파일이 없습니다")

    need_asr = any(f.suffix.lower() != ".srt" for f in files)
    model = resolve_model(args.model) if need_asr else None
    if model:
        print(f"모델: {model.name} (오프라인)")
    for f in files:
        try:
            process(f, args, model)
        except Exception as e:  # 일괄 처리 중 하나 실패해도 계속
            print(f"  ✗ 실패: {e}", file=sys.stderr)
            emit(error=str(e))
            if len(files) == 1:
                sys.exit(1)


if __name__ == "__main__":
    main()
