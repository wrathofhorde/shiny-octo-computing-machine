"""모델 최초 1회 다운로드 (이 스크립트만 인터넷을 사용).

저장 위치: ~/Library/Application Support/자막 생성기/models  (앱과 명령줄이 함께 사용)
사용: uv run python download_model.py [whisper-large-v3-turbo | Qwen3.5-9B-4bit | diarization | ...]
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
else:
    from huggingface_hub import snapshot_download
    p = snapshot_download(f"mlx-community/{name}", local_dir=dst)
    print(f"저장됨: {p}")
