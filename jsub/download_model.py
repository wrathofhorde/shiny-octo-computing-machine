"""모델 최초 1회 다운로드 (이 스크립트만 인터넷을 사용).

저장 위치: ~/Library/Application Support/자막 생성기/models  (앱과 명령줄이 함께 사용)
사용: uv run python download_model.py [whisper-large-v3-turbo | Qwen3.5-9B-4bit | Index-Translate-9B-4bit | diarization | ...]
  Index-Translate-9B-4bit : 번역 전용 모델 (원본 약 19GB를 받아 4bit로 변환, 결과 약 4.7GB)
  diarization : 화자 구분(대화 구분)용 모델 2개 (약 34MB, sherpa-onnx 배포본)
"""
import os
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

name = sys.argv[1] if len(sys.argv) > 1 else "whisper-large-v3-turbo"
base = Path(os.environ.get("JSUB_MODELS",
                           Path.home() / "Library/Application Support/자막 생성기/models"))
dst = base / name

if name == "diarization":
    rel = "https://github.com/k2-fsa/sherpa-onnx/releases/download"
    dst.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        tar = Path(tmp) / "seg.tar.bz2"
        urllib.request.urlretrieve(
            f"{rel}/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2", tar)
        with tarfile.open(tar) as t:
            for m in t.getmembers():
                if m.name.endswith("/model.onnx"):
                    (dst / "segmentation.onnx").write_bytes(t.extractfile(m).read())
                elif m.name.endswith("/LICENSE"):
                    (dst / "LICENSE-pyannote-segmentation").write_bytes(t.extractfile(m).read())
    urllib.request.urlretrieve(
        f"{rel}/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
        dst / "embedding.onnx")
    print(f"저장됨: {dst}")
elif name == "Index-Translate-9B-4bit":
    # 번역 전용 모델: mlx 변환본이 없어 제작사 원본(약 19GB)을 받아 4bit로 변환 (약 4.7GB)
    import shutil
    import subprocess
    from huggingface_hub import snapshot_download
    base.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base) as tmp:
        src = snapshot_download("IndexTeam/Index-Translate-9B", local_dir=Path(tmp) / "src",
                                ignore_patterns=["*.pdf"])
        subprocess.run([sys.executable, "-m", "mlx_lm", "convert", "--hf-path", src,
                        "--mlx-path", str(Path(tmp) / "out"), "-q",
                        "--q-bits", "4", "--q-group-size", "64"], check=True)
        if dst.exists():
            shutil.rmtree(dst)
        shutil.move(str(Path(tmp) / "out"), dst)
    print(f"저장됨: {dst}")
else:
    from huggingface_hub import snapshot_download
    p = snapshot_download(f"mlx-community/{name}", local_dir=dst)
    print(f"저장됨: {p}")
