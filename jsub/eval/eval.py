"""자막 품질 측정 (정답 자막과 비교).

  uv run python eval/eval.py run   <출력폴더> [jsub 옵션...]   # 샘플 전부 처리 후 채점
  uv run python eval/eval.py score <출력폴더>                 # 이미 만든 자막만 채점

지표
  CER     글자 오류율 (구두점·공백 제외, 낮을수록 좋음)
  용어    이름·전문용어가 맞게 나온 비율 (eval/ref 의 TERMS)
  구두점  、。？ 위치 F1 (높을수록 좋음)
  섞임    두 화자 대사가 한 줄에 섞인 자막 수 (dialogue만)
"""
import re, subprocess, sys, unicodedata
from difflib import SequenceMatcher
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REF = ROOT / "eval/ref"
SAMPLES = {  # 샘플 파일 → 정답
    "tts_ja": "tts_ja.mp4", "dialogue_ja": "dialogue_ja.wav",
    "names_ja": "names_ja.wav", "Tenji_JP": "Tenji_JP.webm",
}
TERMS = {
    "Tenji_JP": ["ケン", "点字", "三宅精一", "私財", "日本工業規格", "盲学校", "岡山県"],
    "names_ja": ["ケン", "ユキ", "点字", "市役所", "福祉", "日本工業規格", "留学生"],
    "tts_ja": ["東京", "25度", "帽子"],
    "dialogue_ja": ["ラーメン", "11時", "10時半", "待ち合わせ"],
}
PUNCT = "、。？！?!，,."


def norm(s: str) -> str:
    s = unicodedata.normalize("NFKC", s)
    return re.sub(r"[\s、。？！?!,.・「」『』\-]", "", s)


def cer(ref: str, hyp: str) -> float:
    r, h = norm(ref), norm(hyp)
    prev = list(range(len(h) + 1))
    for i, a in enumerate(r, 1):
        cur = [i] + [0] * len(h)
        for j, b in enumerate(h, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a != b))
        prev = cur
    return prev[-1] / max(1, len(r))


def punct_marks(s: str) -> tuple[str, set[int]]:
    """구두점을 뺀 문자열과, 구두점이 붙는 위치(앞 글자 인덱스) 집합. 문장 끝 줄바꿈도 구두점으로 셈."""
    s = unicodedata.normalize("NFKC", s)
    out, marks = [], set()
    for ch in s:
        if ch in PUNCT:
            if out: marks.add(len(out) - 1)
        elif not ch.isspace():
            out.append(ch)
    return "".join(out), marks


def punct_f1(ref: str, hyp: str) -> float:
    r, rm = punct_marks(ref.replace("\n", ""))
    h, hm = punct_marks(hyp.replace("\n", ""))
    # 문장 끝(마지막 글자)은 자막에서 「。」를 지우므로 제외
    rm.discard(len(r) - 1); hm.discard(len(h) - 1)
    m = {}
    for a, b, n in SequenceMatcher(None, r, h, autojunk=False).get_matching_blocks():
        for k in range(n): m[b + k] = a + k
    hm_ref = {m[x] for x in hm if x in m}
    tp = len(hm_ref & rm)
    p = tp / len(hm) if hm else 0.0
    rc = tp / len(rm) if rm else 0.0
    return 2 * p * rc / (p + rc) if p + rc else 0.0


def term_acc(stem: str, ref: str, hyp: str) -> tuple[int, int]:
    ok = tot = 0
    hn = unicodedata.normalize("NFKC", hyp)
    for t in TERMS.get(stem, []):
        n = ref.count(t)
        tot += n; ok += min(n, hn.count(t))
    return ok, tot


def read_srt(p: Path) -> list[tuple[float, float, str]]:
    def ts(x):
        h, m, s = x.replace(",", ".").split(":"); return int(h) * 3600 + int(m) * 60 + float(s)
    cues = []
    for b in re.split(r"\n\s*\n", p.read_text(encoding="utf-8-sig").strip()):
        ls = b.splitlines()
        for k, l in enumerate(ls):
            if "-->" in l:
                a, c = [x.strip().split()[0] for x in l.split("-->")]
                cues.append((ts(a), ts(c), "\n".join(ls[k + 1:])))
                break
    return cues


def mixed(cues) -> int:
    segs = [l.split() for l in (REF / "dialogue_ja.times").read_text().splitlines()]
    n = 0
    for a, b, text in cues:
        if text.lstrip().startswith("-"):
            continue  # 「- 」로 화자를 구분해 둔 자막은 정상
        spk = {s[2] for s in segs if min(b, float(s[1])) - max(a, float(s[0])) > 0.25}
        n += len(spk) > 1
    return n


def score(outdir: Path) -> None:
    print(f"{'샘플':<12}{'CER':>7}{'용어':>9}{'구두점':>8}{'자막':>5}{'섞임':>5}")
    tot_c = tot_n = 0
    for stem in SAMPLES:
        p = outdir / f"{stem}.ja.srt"
        if not p.exists():
            print(f"{stem:<12}  (없음)"); continue
        cues = read_srt(p)
        hyp = "\n".join(t for _, _, t in cues)
        ref = (REF / f"{stem}.txt").read_text()
        c = cer(ref, hyp); ok, tot = term_acc(stem, ref, hyp)
        mx = mixed(cues) if stem == "dialogue_ja" else ""
        print(f"{stem:<12}{c:>7.1%}{f'{ok}/{tot}':>9}{punct_f1(ref, hyp):>8.2f}{len(cues):>5}{mx!s:>5}")
        tot_c += c * len(norm(ref)); tot_n += len(norm(ref))
    if tot_n:
        print(f"{'전체 CER':<12}{tot_c / tot_n:>7.1%}")


def run(outdir: Path, extra: list[str]) -> None:
    outdir.mkdir(parents=True, exist_ok=True)
    files = [str(ROOT / "samples" / f) for f in SAMPLES.values()]
    subprocess.run([str(ROOT / "jsub"), *files, "--outdir", str(outdir), *extra], check=True)
    score(outdir)


if __name__ == "__main__":
    cmd, out = sys.argv[1], Path(sys.argv[2])
    run(out, sys.argv[3:]) if cmd == "run" else score(out)
