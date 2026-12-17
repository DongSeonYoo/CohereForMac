# Cohere (macOS 실시간 자막 앱)

Google Chrome에서 재생되는 영상의 오디오를 macOS 네이티브 Core Audio Process Tap으로 직접 캡처해, 로컬 Apple Silicon MLX **Cohere Transcribe 2** 모델로 실시간 자막 팝업을 띄워주는 로컬 전용 macOS 응용프로그램입니다.

## 설치 위치

- **응용프로그램**: `/Applications/Cohere.app` (Spotlight에서 `Cohere` 검색 또는 Finder 응용프로그램 폴더에서 바로 실행)
- **로컬 MLX 백엔드**: `~/Library/Application Support/Cohere/backend` (임시 작업 폴더와 독립적으로 동작)

## 주요 기능

- **가상 오디오 드라이버 / 크롬 확장프로그램 불필요**: Core Audio Process Tap으로 `Google Chrome` 및 `Google Chrome Helper` 오디오만 직접 캡처 (메뉴바에서 전체 시스템 오디오로 전환 가능)
- **로컬 Apple Silicon MLX 모델 전환**:
  - `Transcribe 2 Nano (450M · 초고속)` (기본값, 8-bit MLX)
  - `Transcribe 2.0 (2B · 최고 정확도)` (메뉴바 또는 팝업 상단 배지 클릭으로 즉시 전환)
- **로컬 실시간 번역 모드 (Hy-MT2 7B, MLX 4비트)**
  - 입력 언어를 `Auto` 또는 일본어 등으로 지정하고 번역 언어를 선택합니다. 기본 번역 언어는 한국어입니다.
  - 첫 설치 때 [번역 모델](https://huggingface.co/mlx-community/Hy-MT2-7B-4bit) 약 4GB를 캐시에 받습니다. 이후에는 Mac에서 오프라인으로 번역합니다.
  - 일본어 영상은 입력 언어를 일본어로 고정할 수 있습니다. 재생 속도와 관계없이 Cohere가 인식한 원문을 번역하고, 단어별 시각은 오디오를 자를 때만 사용합니다.
  - 원문 함께 보기 ON/OFF 전환 가능, 타겟 언어와 동일한 한국어 음성은 중복 번역 자동 생략
- **플로팅 자막 HUD**: 전체화면 크롬 영상 위에도 표시, 드래그 이동/크기 조절/위치 저장, 마우스 클릭 통과 모드, 배경 투명도·글자 크기 조절, 자막 복사, 14개 언어 + 자동 감지, `Clean`/`Verbatim` 전환

## 실행 및 권한 안내

Spotlight(`⌘ Space`)에서 **`Cohere`** 를 실행하거나 터미널에서:

```bash
open -a Cohere
```

최초 실행 시 macOS의 **"시스템 오디오 녹음"** 권한 팝업에서 **허용**을 선택하세요. (거부한 경우 `시스템 설정 → 개인정보 보호 및 보안 → 화면 및 시스템 오디오 녹음`에서 `Cohere`를 켠 뒤 앱을 다시 실행하면 됩니다.)

## 코드 수정 후 재설치

```bash
./build_app.sh
```
