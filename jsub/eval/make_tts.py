"""평가용 TTS 음성 만들기 (macOS say). eval/ref/names_ja.txt → samples/names_ja.wav
사용: uv run python eval/make_tts.py"""
import subprocess, sys, tempfile, wave
from pathlib import Path
import numpy as np
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from jsub import load_audio

def make(ref: Path, out: Path, voice="Kyoko", gap=0.7):
    parts = [np.zeros(8000, np.float32)]
    with tempfile.TemporaryDirectory() as tmp:
        for i, line in enumerate(x for x in ref.read_text().splitlines() if x.strip()):
            f = Path(tmp) / f"{i}.aiff"
            subprocess.run(["say", "-v", voice, "-o", str(f), line], check=True)
            parts += [load_audio(f), np.zeros(int(16000 * gap), np.float32)]
    pcm = (np.clip(np.concatenate(parts), -1, 1) * 32767).astype("<i2")
    with wave.open(str(out), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(pcm.tobytes())
    print("저장:", out)

if __name__ == "__main__":
    make(ROOT / "eval/ref/names_ja.txt", ROOT / "samples/names_ja.wav")
