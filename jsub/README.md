# jsub — 로컬 자막 파일 생성기 (일본어 우선)

영상/음성에서 **인터넷 연결 없이** SRT / VTT / TXT 자막 파일을 만듭니다.
Apple Silicon 전용 `mlx-whisper` + `whisper-large-v3-turbo` 사용.
영어·한국어 번역 자막은 로컬 LLM(`mlx-lm`)으로 만듭니다: 인식 결과 분석·교정은 `Qwen3.5-9B-4bit`, 번역은 번역 전용 `Index-Translate-9B-4bit`.

## 설치 (최초 1회만 인터넷 필요)
```bash
uv sync
# 모델은 ~/Library/Application Support/자막 생성기/models 에 저장 (앱과 명령줄 공용)
uv run python download_model.py                       # whisper-large-v3-turbo (~1.5GB)
uv run python download_model.py Qwen3.5-9B-4bit       # 분석·교정용 LLM (~6GB, 번역 전용 모델이 없으면 번역도)
uv run python download_model.py Index-Translate-9B-4bit  # 번역 전용 LLM (원본 ~19GB를 받아 4bit로 변환 → ~4.7GB)
uv run python download_model.py diarization           # 대화 구분(화자 구분)용 (~34MB)
uv run python download_model.py whisper-large-v3-mlx  # (선택) 더 정확하지만 느린 모델
```
이후 실행은 완전히 오프라인입니다 (`HF_HUB_OFFLINE=1`, `uv --offline`).

## Mac 앱: 자막 생성기 (드래그앤드롭)
`/Applications/자막 생성기.app`
- 창에 동영상/폴더를 끌어다 놓으면 바로 처리 → **원본과 같은 폴더**에 `이름.ja.srt / .en.srt / .ko.srt` 저장
- Finder에서 앱 아이콘이나 Dock 아이콘 위로 파일을 끌어다 놓아도 됨
- **대화 구분**: 목소리로 화자를 구분해 화자가 바뀌면 자막을 나누고, 짧게 주고받는 대사는 「- 」로 한 자막에 표시
- **CPU 상한** (기본 50%): 계산 스레드를 전체 코어의 정한 비율 이내로 제한하고, 낮은 우선순위로 실행해 다른 앱에 양보
- 음성 언어, 번역(영어/한국어), 대화 구분, CPU 상한, 형식(SRT / SRT+VTT), "넣으면 바로 시작" 설정은 기억됨
- **엔진 내장** (독립 파이썬 + mlx·PyAV·sherpa-onnx 등, 약 0.7GB): Homebrew·ffmpeg·외장 SSD 없이 동작
- **모델은 분리**: `~/Library/Application Support/자막 생성기/models` (약 11.8GB)
  - `whisper-large-v3-turbo` 필수, `Qwen3.5-9B-4bit` 있으면 번역·정밀 모드, `Index-Translate-9B-4bit` 있으면 번역 품질 향상, `diarization` 있으면 대화 구분 사용 가능
  - 다른 Mac으로 옮길 때: 앱 + 이 models 폴더만 복사

앱 다시 빌드/설치: `app/build.sh install` (엔진은 `app/build/engine`에 캐시, uv.lock 변경 시 재생성)

## 명령줄 사용
```bash
./jsub video.mp4                          # → video.ja.srt
./jsub video.mp4 --format srt,vtt,txt     # 여러 형식
./jsub ~/Movies/folder --outdir subs      # 폴더 일괄 처리
./jsub video.mp4 --prompt "登場人物: ケン、三宅精一"   # 고유명사 힌트
./jsub video.mp4 --dict dict.txt          # 자주 틀리는 말 교정 (틀린말=바른말)
./jsub video.mp4 --speakers 2             # 화자 수를 알면 지정 (기본 0=자동, -1=끄기)

# 번역 자막 (영어·한국어)
./jsub video.mp4 -t en,ko                 # → video.ja.srt, video.en.srt, video.ko.srt
./jsub video.ja.srt -t ko                 # 고친 일본어 자막을 다시 번역만
./jsub video.mp4 -t en,ko --glossary glossary.txt   # 용어집 (원어=번역어)
```

### 자막 선택
`영상이름.ja.srt / .en.srt / .ko.srt` 를 영상과 같은 폴더에 두면
VLC·IINA·mpv·Plex·Infuse 등 대부분의 플레이어가 자동 인식해 **자막 메뉴에서 언어별로 선택**할 수 있습니다.

### 대화 구분 (화자 표시)
목소리 특징으로 화자를 구분합니다 (sherpa-onnx + pyannote 분할 모델 + CAM++ 화자 모델, 오프라인, 실시간 대비 약 17배).
- 화자가 바뀌는 곳에서는 쉼이 짧아도 항상 자막을 나눔
- 1초 안에 주고받는 짧은 대사(각 1줄, 합쳐서 4초 이하)는 한 자막에 넣고 줄마다 「- 」 표시:
  ```
  - 確かに、楽しみだな
  - 僕も
  ```
- 번역 자막도 화자별 문장을 따로 번역해 같은 형식 유지. 「- 」 형식의 .srt를 손으로 고쳐 다시 번역해도 유지됨
- 혼자 말하는 영상은 화자 1명으로 판정되어 아무 표시도 붙지 않음
- 한계: 목소리가 비슷한 두 사람, 아주 짧은 맞장구, 동시에 말하는 구간은 틀릴 수 있음

### 정밀 모드 (인식 품질 개선, 기본 켬)
번역 모델(Qwen)이 있으면 인식 결과를 한 번 더 다듬습니다. 앱의 「정밀」 토글, 명령줄은 번역할 때 자동 (`--fix-source`면 번역 없이도).
1. **구두점 힌트**: 구두점이 들어간 예문을 Whisper 프롬프트로 줘서 、。？가 붙게 함 → 자막 끊는 위치가 자연스러워짐
   - mlx-whisper는 원래 프롬프트를 첫 30초에만 쓰므로, 매 구간 다시 넣도록 고침 (`--prompt` 힌트도 영상 끝까지 적용)
   - 부작용: 음악·효과음이 깔린 30초 구간을 Whisper가 통째로 비워 대사가 사라질 수 있음 → **빈 구간 재인식**: 화자 구분 모델로 찾은 말소리 구간 중 자막이 없는 곳만 잘라 다시 인식 (힌트 넣고, 그래도 비면 힌트 없이). 화자 구분 모델이 없으면 12초 넘게 빈 곳을 다시 인식
2. **문서 분석**: 자막 전체를 읽고 요약·이름·용어·인식 오류 후보를 찾음. 용어 목록 자체도 같은 소리의 다른 말인지 다시 확인 (展示ブロック → 点字ブロック)
3. **2차 인식**: 찾은 이름·용어(ケン, ユキ, 点字ブロック…)를 힌트로 다시 인식
4. **같은 소리 교정만 허용**: 교정 전후 읽기(발음)를 사전(pykakasi, 한자의 여러 읽기 모두)으로 비교해 같을 때만 고침.
   「国へ帰ったら → 日本へ」 같은 고쳐 쓰기는 자동으로 버림. 岡山県·県立 같은 복합어 안은 건드리지 않음
5. 교정된 이름은 번역 용어집에도 들어가 표기 통일 (ケン = 켄)
6. 번역은 앞 6줄·뒤 4줄 문맥으로 초안 → 원문과 대조해 검수

대신 느려짐: Tenji 3분 영상 + 영어·한국어 번역이 약 1분 20초 → 3분 40초. 끄려면 앱에서 「정밀」 해제 (`--no-analyze --no-review`).

### 모델을 나눠 쓰는 이유
번역 전용 `Index-Translate-9B`(Qwen3.5-9B 기반)는 번역이 훨씬 자연스럽지만(「声をかけて」→ 말을 걸어, 지미 웨일스…),
일본어 인식 오류 찾기(県→ケン)는 못 하고 멀쩡한 문장을 지우기도 해서 분석·교정은 Qwen이 맡습니다.
메모리(16GB) 때문에 두 모델을 동시에 올리지 않고, 교정이 끝나면 Qwen을 내리고 번역 모델을 올립니다.

### 품질 측정
```bash
uv run python eval/make_tts.py                          # 평가용 TTS 음성 생성 (samples/names_ja.wav)
uv run python eval/eval.py run /tmp/out [jsub 옵션...]  # 샘플 처리 후 정답(eval/ref)과 비교
```
CER(글자 오류율), 이름·용어 정답률, 구두점 위치 F1, 대화 섞임을 계산합니다.

| 설정 | 전체 CER | Tenji 용어 | names 용어 | Tenji 구두점 F1 |
|---|---|---|---|---|
| 이전 (구두점 힌트·정밀 모드 없음) | 5.5% | 4/23 | 3/13 | 0.10 |
| 구두점 힌트만 | 5.7% | 7/23 | 3/13 | 0.63 |
| 정밀 모드 (`--fix-source`) | **1.5%** | **21/23** | **13/13** | 0.54 |

남은 오류(三宅誠一→精一, 資材→私財)는 소리만으로는 알 수 없고 배경지식이 필요한 경우입니다.

### 번역 방식
- 자막 10개씩 묶어 앞 문맥 6줄·뒤 문맥 4줄과 함께 번역 → 문장 흐름 유지, 타이밍은 원본 그대로
- 출력 줄 수가 안 맞으면 묶음을 반으로 나눠 재시도
- 번역에 일본어(가나/한자)가 남으면 그 줄만 새로 번역
- 한국어: 숫자+단위 붙여쓰기(1967년), 조사 뒤 줄바꿈, 「수 있다」 등 의존명사 분리 방지

| 옵션 | 기본값 | 설명 |
|---|---|---|
| `--max-chars` | 20 | 한 줄 최대 글자수 (전각 기준) |
| `--max-lines` | 2 | 자막당 최대 줄 수 |
| `--max-dur` | 7.0 | 자막 하나 최대 길이(초) |
| `--min-chars` | 6 | 이보다 짧은 말꼬리 자막은 앞 자막과 병합 (0=끄기) |
| `--min-dur` | 1.0 | 최소 표시 시간(초) |
| `--gap` | 0.8 | 이 이상 말이 끊기면 자막 분리(초) |
| `--cpu` | 50 | CPU 사용 상한 (전체 코어 대비 %) |
| `--speakers` | 0 | 화자 수 (0=자동, -1=대화 구분 끄기) |
| `--keep-period` | off | 문장 끝 「。」 유지 (기본은 제거) |
| `--model` | whisper-large-v3-turbo | `models/` 아래 모델 이름 |
| `-t`, `--translate` | — | 번역 자막 언어 (예: `en,ko`) |
| `--glossary` | — | 번역 용어집 파일 (`원어=번역어`) |
| `--mt-model` | Index-Translate-9B-4bit | 번역용 LLM (`models/` 아래, 없으면 `--fix-model`) |
| `--fix-model` | Qwen3.5-9B-4bit | 문서 분석·원문 교정용 LLM (없으면 `--mt-model`) |
| `--fix-source` | off | 번역 없이도 정밀 모드(문서 분석·2차 인식·원문 교정) |
| `--no-analyze` | off | 정밀 모드 끄기 (빠름) |
| `--no-rescan` | off | 2차 인식만 건너뛰기 |
| `--no-review` | off | 번역 검수 건너뛰기 |
| `--gpu` | 100 | GPU 사용 비율 (50이면 일한 만큼 쉬어 점유 절반, 시간은 늘어남) |
| `--json` | off | 원본 인식 결과(단어 타임스탬프 포함) 저장 |

## 처리 흐름
1. PyAV(ffmpeg 라이브러리 내장)로 16kHz 모노 음성 디코딩 — 외부 ffmpeg 불필요
2. mlx-whisper 인식 (단어 단위 타임스탬프, 구두점 예문 힌트, 반복/무음 헛자막 억제 옵션)
3. 화자 구분 → 단어마다 화자 번호 부여
4. 헛자막 필터 (「ご視聴ありがとうございました」 등, 무음 확률·반복률 기준)
5. 화자 전환·문장 끝·쉼·단어 경계(금칙, 오쿠리가나, 숫자+조수사) 기준으로 자막 분할 및 줄바꿈
6. 짧은 대화는 「- 」 자막으로 묶고, 교정 사전 적용, 최소 표시 시간/겹침 보정
7. (정밀 모드) 문서 분석 → 이름·용어 힌트로 2차 인식 → 같은 소리 오류만 교정 → 저장 → 번역·검수

## CPU 사용량 (M2 Pro 10코어, Tenji 3분10초 + 영어·한국어 번역)
| 단계 | 소요 | CPU (전체 대비) |
|---|---|---|
| 음성 인식 (GPU) | 12초 | 평균 4%, 최대 9% |
| 화자 구분 (CPU) | 11초 | 최대 50% (`--cpu 50`), 제한 전에는 79% |
| 번역 (GPU) | 50초 | 평균 3~4%, 최대 10% |

인식·번역은 Apple GPU(mlx)에서 돌아 CPU를 거의 쓰지 않습니다. CPU를 많이 쓰는 건 화자 구분 단계뿐이며 `--cpu`로 제한됩니다.

## 테스트 결과 (M2 Pro 16GB)
| 샘플 | 길이 | 소요 | 속도 |
|---|---|---|---|
| samples/tts_ja.mp4 (macOS TTS 합성) | 23초 | 5초 | 원문과 일치 |
| samples/dialogue_ja.wav (TTS 남녀 대화, 대본 dialogue_ja.txt) | 37초 | 7초 (화자 구분 2초 포함) | 화자 전환 10곳 모두 정확 |
| samples/Simpleshow_JP_wiki02.webm | 2분16초 | 11초 | 실시간 대비 약 12배 |
| samples/Tenji_JP.webm | 3분10초 | 14초 | 실시간 대비 약 13배 |

번역 포함 (`-t en,ko`): Tenji 3분10초 영상 기준 인식 19초 + 영어 21초 + 한국어 24초 ≈ 1분 20초.

테스트 영상 출처: Wikimedia Commons, CC BY-SA 4.0.
