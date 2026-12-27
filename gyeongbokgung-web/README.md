# 경복궁 웹 시험판

Windows용 「경복궁 둘러보기」(Unreal Engine 5.9)에서 근정전 모델과 안내 음성을 꺼내 Three.js로 띄웁니다.

## 만들기

`public/`의 모델과 음성은 저장소에 넣지 않습니다. 원본 프로그램 폴더에서 만듭니다. numpy, ffmpeg, Node가 필요합니다.

```bash
npm install --prefix tools
python3 tools/build.py ../Gyeongbokgung
```

## 보기

```bash
python3 -m http.server 8766
```

브라우저에서 http://localhost:8766 을 엽니다.

## 한계

- 근정전 건물 하나만 있습니다. 걷기, 안내 관람, 시간대 전환은 없습니다.
- 재질의 바탕색은 원본에서 셰이더에 묻혀 있어 `tools/build.py`의 `COLOR`에 눈대중으로 정했습니다. 텍스처는 원본입니다.
- 모델은 원본의 LOD0 버퍼를 읽은 것입니다. Nanite의 상세 데이터(`.ubulk`)는 읽지 않습니다.
- 원본의 모델, 음성의 권리는 원작자에게 있습니다. 직접 만든 것이 아니라면 공개 배포 전에 허락을 받아야 합니다.
