<h1 align="center">Tokcat</h1>

<p align="center">
  <strong>AI 토큰을 위한 런캣, Tokcat</strong>
</p>

<p align="center">
  <a href="README.md">English</a> |
  <a href="README.ko-KR.md">한국어</a>
</p>

<p align="center">
  <a href="https://github.com/handlecusion/tokcat/releases/latest"><img src="https://img.shields.io/github/v/release/handlecusion/tokcat?style=flat-square&color=blue" alt="Release"></a>
  <a href="https://github.com/handlecusion/tokcat/stargazers"><img src="https://img.shields.io/github/stars/handlecusion/tokcat?style=flat-square" alt="Stars"></a>
  <a href="https://opensource.org/licenses/MIT"><img src="https://img.shields.io/badge/License-MIT-yellow.svg?style=flat-square" alt="MIT Licence"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-black?style=flat-square&logo=apple" alt="macOS 13+">
  <img src="https://img.shields.io/badge/universal-arm64%20%2B%20x86__64-success?style=flat-square" alt="Universal binary">
  <img src="https://img.shields.io/badge/built%20with-Swift%20%2F%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift / SwiftUI">
</p>

<br>

**Tokcat**은 맥 메뉴바에서 AI 토큰 사용량을 보여 주는 무료 오픈소스 앱입니다. 런캣(RunCat)의 고양이가 CPU 사용량에 따라 달리듯, Tokcat의 고양이는 Claude Code나 Codex가 분당 토큰을 많이 쓸수록 더 빠르게 돕니다. 고양이를 클릭하면 어떤 도구가 토큰을 얼마나 썼는지, 예상 비용은 얼마인지 확인할 수 있습니다.

<p align="center">
  <img src="docs/screenshots/menubar-cat2.gif" alt="메뉴바에서 오늘의 비용 옆에 회전하는 고양이" width="240" />
</p>

[런캣처럼 AI 토큰 사용량 보기 · Tokcat과 RunCat Neo 비교](https://handlecusion.github.io/tokcat/runcat-for-ai-tokens/#ko) · [빠른 시작](#빠른-시작)

**Tokcat은 macOS 13 이상**에서 실행되며 Apple Silicon과 Intel Mac을 모두 지원합니다. Claude Code와 Codex CLI 로그를 직접 읽으므로 RunCat Neo나 별도 스크립트가 필요 없습니다. Cursor 사용량은 설정에서 켜면 cursor.com에서 가져옵니다. 총 13개 도구를 지원하며 Tokcat 계정은 필요 없습니다.

<p align="center">
  <img src="docs/screenshots/dashboard-3d.png" alt="Tokcat 3D 컨트리뷰션 그래프" width="640" />
</p>

---

## 빠른 시작

```sh
brew install --cask handlecusion/tokcat/tokcat
```

응용 프로그램 폴더에서 **Tokcat**을 실행하세요. 메뉴바 고양이를 클릭하면 대시보드가 열립니다. 고양이를 우클릭하고 **Settings → Menubar title**에서 **Tokens / min**을 고르면 분당 토큰 수가, **Today's tokens**를 고르면 오늘 사용한 토큰 수가 표시됩니다.

인앱 업데이터(Sparkle 2)는 실행 시 1회 + 1시간마다 새 릴리스를 확인합니다. 내려받은 `.app.tar.gz`는 앱에 내장된 EdDSA 공개키로 검증한 뒤 설치됩니다.

> 일회성 DMG로 받고 싶다면
> [Releases](https://github.com/handlecusion/tokcat/releases) 페이지에서
> `Tokcat_<version>_universal.dmg` 하나만 받으면 됩니다 — Apple Silicon과
> Intel을 모두 포함합니다. 별도의 토큰 사용량 CLI 설치도 필요 없습니다.
>
> macOS 11·12를 쓰고 있다면 마지막 지원 버전은 Tauri 시절의 `v0.1.42`입니다.
> 네이티브 앱은 macOS 13 이상이 필요합니다.

---

## 왜 Tokcat인가

| | |
|---|---|
| **한눈에** | 메뉴바 타이틀에 표시할 항목을 선택할 수 있음 — 오늘의 토큰 / 오늘의 비용 / 전체 토큰 / 전체 비용 / tokens per min / 플랜 사용률 / 아이콘만. |
| **네이티브** | 전부 Swift + SwiftUI. macOS `NSVisualEffectView` 비브런시, 시스템 폰트, 3D 그래프는 SceneKit, 라이트/다크는 시스템 설정을 따름. 웹뷰도 JS 런타임도 없음. |
| **조용함** | 메뉴바에만 상주 — Dock 아이콘 없음, 잡 알림 없음, 다른 앱 클릭 시 자동 hide. |
| **정직함** | 사용량 히스토리는 로컬 세션 로그를 기기 안에서 읽어 산출. Cursor는 Settings → Cursor usage 옵트인 시에만 cursor.com에서 가져온다. 텔레메트리·분석·클라우드 동기화·Tokcat 계정 없음. |
| **다중 클라이언트** | Claude Code, Codex CLI, OpenCode, Gemini CLI, Copilot CLI, Amp, Droid, Hermes, Grok Build, Oh My Pi, Aside, Antigravity 로그와 옵트인 Cursor usage 지원. |
| **고양이** | 최근 1분간 사용한 토큰 수에 따라 고양이의 회전 속도가 달라집니다. |

---

## 동작 방식

Tokcat은 Swift로 작성된 collector 레이어가 앱 프로세스 안에서 로컬 사용량 로그를 직접 읽습니다. 트레이 메뉴의 즉시 새로고침과 30분 주기 백그라운드 갱신 시 지원 클라이언트 저장소를 스캔하고, 스트리밍 재시도 이벤트를 중복 제거하고, 토큰 필드를 정규화하며, 원본 로그에 비용 정보가 없으면 내장 모델 가격표로 비용을 추정한 뒤 그래프 페이로드를 메모리와 디스크에 캐시합니다.

SwiftUI 레이어는 이 페이로드를 받아 Overview 대시보드와 클라이언트별 탭으로 렌더링합니다. 각 탭은 같은 연도 선택, 테마 선택, 2D/3D 사용량 카드, Live session, 스트릭 요약을 공유합니다.

### 2D 누적 토큰 차트

최근 30일 토큰 사용량을 클라이언트별로 누적해 보여줍니다. 탭을 바꾸면 해당 클라이언트의 로컬 토큰 히스토리만 좁혀 볼 수 있습니다.

<p align="center">
  <img src="docs/screenshots/dashboard-2d.png" alt="Tokcat 2D 누적 토큰 차트" width="640" />
</p>

### 3D 컨트리뷰션 그래프

직교 아이소메트릭 투영 + orbit 컨트롤 + 카메라 영속화. 기본 framing은 active 타일 클러스터에 자동 fit되므로 사용 중인 날들이 빈 미래에 묻히지 않고 또렷하게 보입니다.

<p align="center">
  <img src="docs/screenshots/dashboard-3d.png" alt="Tokcat 3D 타일 그래프" width="640" />
</p>

### Settings 패널

macOS System Settings 스타일의 네이티브 패널 — 메뉴바 타이틀 / 플랜 소스 / Cursor usage 옵트인 / 로그인 시 자동 실행 / 트레이 애니메이션 / Live trace 상세 / 에이전트별 표시 / 설치된 버전. 에이전트마다 토큰 차트와 OAuth quota 타일을 따로 켜거나, 둘 다 끄거나, 한쪽만 남길 수 있습니다.

<p align="center">
  <img src="docs/screenshots/settings.png" alt="Tokcat Settings 패널" width="640" />
</p>

<p align="center">
  <img src="docs/screenshots/settings-agents.png" alt="Settings › Agents: 에이전트별 usage / limits 표시" width="400" />
</p>

### 고양이는 언제 빨라지나요?

평소에는 고양이가 천천히 돕니다. 최근 1분간 사용한 토큰이 5만 개를 넘으면 회전 속도가 빨라지고, 100만 개에 이르면 최고 속도로 돕니다. 메뉴바의 분당 토큰 수는 최근 10분 평균이라서 짧은 시간에 사용량이 늘면 숫자보다 고양이의 움직임에서 먼저 체감할 수 있습니다.

Settings → Menubar icon에서 회전하는 고양이와 춤추는 앵무새 중 하나를 선택할 수 있습니다.

<p align="center">
  <img src="docs/screenshots/tray-anim-cat2.gif" alt="회전하는 고양이 트레이 애니메이션" width="128" />
</p>

---

## 기능

| 기능 | 설명 |
|------|------|
| **2D / 3D 사용량 보기** | 최근 30일 누적 토큰 차트 또는 full-year 3D 타일 그래프. orbit 컨트롤, 카메라 상태 저장, active 타일 자동 fit. |
| **Overview + 클라이언트 탭** | 데이터가 있는 Claude Code, Codex CLI, Cursor IDE, OpenCode, Gemini CLI, Copilot CLI, Amp, Droid, Hermes, Grok Build, Oh My Pi, Aside, Antigravity 탭으로 전환. |
| **Agent limits** | 로컬 credential이 있으면 Codex/Claude/Grok/Cursor의 session, weekly, monthly, credits, model, reset, remaining limit window 표시. Cursor는 청구 주기의 모델 풀별(Cursor Models, Other Models)로 한 줄씩 보여주며, Cursor 자체 Plan & Usage 화면과 동일한 수치입니다. 이 네 서비스의 한도는 실행 시, 이후 30분마다, 팝오버를 열었을 때 값이 1분 이상 지났으면, 그리고 Refresh Now를 누를 때 다시 조회합니다. Antigravity 한도는 설정에서 켜면 Agent Limits를 열거나 Refresh Now를 누를 때만 조회하며, 조회 간격은 최소 5분입니다. |
| **라이브 메뉴바 타이틀** | 오늘의 토큰 / 오늘의 비용 / 전체 토큰 / 전체 비용 / tokens per min / 플랜 사용률 / 아이콘만. 라이브 신호는 5초마다 다시 계산됩니다. |
| **메뉴바 플랜 사용률** | Claude, Codex, Grok, Cursor, Antigravity 중 하나의 "% used" 또는 "% left"를 숫자 하나로 표시. Auto로 두면 cap에 가장 가까운 window를 따라갑니다. |
| **트레이 아이콘 애니메이션** | 회전하는 고양이 또는 party parrot 애니메이션 속도가 실시간 토큰 처리량에 따라 변동. |
| **네이티브 비브런시 + 글래스모피즘** | 투명 SwiftUI 패널 + macOS `sidebar` 머티리얼; 라이트/다크는 시스템 외형을 따름. |
| **메뉴바 popover 동작** | chromeless 윈도우, 헤더 드래그 영역, 다른 앱 클릭 시 자동 hide. |
| **테마 선택** | Blue, Purple, Pink, Orange, Green, Graphite palette를 로컬에 저장하고 라이트/다크 모드에 맞춰 적용. |
| **Settings 패널** | macOS System Settings 스타일 — 스위치 토글, 카드 그룹, 에이전트별 usage/limits 표시, 버전 표시. |
| **인앱 자동 업데이트** | Sparkle 2 + EdDSA 서명 appcast. 시작 시 + 1시간마다 silent 체크, 트레이 메뉴의 "Check for Updates…"로 수동 체크. |
| **로그인 시 자동 실행** | macOS `SMAppService` — Settings에서 활성화하며, 시스템 설정 → 로그인 항목의 실제 상태와 자동으로 맞춰집니다. |
| **스트릭 & 요약** | 최장/현재 스트릭, 누적 토큰, 누적 비용, 일평균, 최고 사용일. |
| **텔레메트리 없음** | 사용량 히스토리는 로컬에 머무릅니다. 네트워크 요청은 서명된 업데이트 확인, credential이 있을 때의 Codex/Claude/Grok/Cursor quota 조회, 사용자가 켠 Cursor 사용량 및 Antigravity 한도 조회로 제한됩니다. |

---

## 사용법

설치 후 `/Applications`에서 **Tokcat**을 실행하세요. 메뉴바의 고양이 아이콘 클릭으로 대시보드를 엽니다. 우클릭하면 트레이 메뉴(Open Tokcat, Settings…, Refresh Now, About Tokcat, Check for Updates…, Quit Tokcat)가 표시됩니다.

<details>
<summary><strong>키보드 및 메뉴 단축키</strong></summary>
<br>

| 동작 | 단축키 |
|---|---|
| 어디서나 대시보드 토글 | <kbd>⌃</kbd><kbd>⌘</kbd>T (전역) |
| Settings 열기 | <kbd>⌘</kbd>, (트레이 메뉴) |
| 즉시 새로고침 (캐시 무시) | <kbd>⌘</kbd>R (트레이 메뉴) |
| Tokcat 종료 | <kbd>⌘</kbd>Q (트레이 메뉴) |

</details>

<details>
<summary><strong>Settings 항목</strong></summary>
<br>

| 항목 | 효과 |
|---|---|
| Menubar title | 메뉴바 아이콘 옆에 표시할 텍스트 종류 (tokens per min, 플랜 사용률 포함) |
| Plan source | 타이틀을 플랜 사용률로 뒀을 때 표시 — 어느 provider(Auto, Claude, Codex, Grok, Cursor, Antigravity)의 어느 window를 고정할지, % used인지 % left인지 |
| Cursor usage → Fetch from cursor.com | 기본 꺼짐. 켜면 cursor.com에서 이벤트 단위 히스토리를 채워 넣고 Cursor 탭이 생기며, Live session용 라이브 사용량도 폴링합니다. Cursor IDE와 Cursor CLI가 둘 다 꺼져 있으면 폴링을 멈춥니다. |
| Launch at login | 로그인 시 Tokcat 자동 시작 (`SMAppService`) |
| Menubar icon → Animate based on token usage | 회전하는 고양이 / party parrot 애니메이션 (토큰 처리량에 비례한 속도) |
| Live trace → Split by agent / model | Live trace 카드를 클라이언트 한 줄에서 agent·model별 줄로 확장 |
| About → Version | 현재 설치된 Tokcat 버전. 업데이트 확인은 트레이 메뉴의 "Check for Updates…" |
| Quit Tokcat | 앱 종료 |

</details>

<details>
<summary><strong>문제 해결</strong></summary>
<br>

**대시보드가 비어 있거나 특정 클라이언트가 보이지 않음**

Tokcat은 디스크에 이미 존재하는 로컬 사용량 로그만 읽습니다. 해당 AI 클라이언트에서 최소 한 번 요청을 완료한 뒤 트레이 메뉴의 Refresh Now를 실행하세요. 예전 Tokcat 버전에서 CLI 설치 안내 다이얼로그가 보였다면 트레이 메뉴의 Check for Updates… 또는 `brew upgrade --cask tokcat`으로 업데이트하세요.

Cursor는 예외입니다. Settings → Cursor usage → Fetch from cursor.com을 켜야(또는 예전에 가져온 히스토리가 있어야) Cursor 탭이 나타납니다.

**업데이트 후 앱이 실행되지 않음**

0.2.0부터는 macOS 13(Ventura) 이상이 필요합니다. macOS 11·12에서는 마지막 지원 버전인 `v0.1.42`를 그대로 쓰세요 — Releases에서 계속 받을 수 있습니다.

**다른 곳을 클릭하면 메뉴바 윈도우가 사라짐**

이는 의도된 동작입니다 — 표준 macOS 메뉴바 popover처럼 동작합니다. 다른 앱과 함께 보면서 작업하려면 헤더의 빈 영역(컨트롤이 없는 부분)을 잡아 드래그해 메뉴바에서 떼어 놓으면 됩니다.

**`brew install --cask tokcat` 시 formula not found**

정확한 tap/cask 이름으로 설치하세요: `brew install --cask handlecusion/tokcat/tokcat`. tap이 오래됐다면 `brew update`를 먼저 실행하세요.

</details>

---

## 자주 묻는 질문 (FAQ)

### 런캣처럼 AI 토큰 사용량에 따라 움직이는 고양이 앱이 있나요?

Tokcat을 설치하면 클로드 코드와 코덱스가 최근 1분 동안 사용한 토큰 수에 따라 맥 메뉴바의 고양이가 회전합니다. 이미 RunCat Neo를 쓰고 있고 컨텍스트 사용률이나 한도 초기화 시각을 카드로 보고 싶다면 [RunCat Neo 공식 예제 연결 방법](https://handlecusion.github.io/tokcat/runcat-for-ai-tokens/#custom-metrics)을 참고하세요.

### Tokcat이 뭔가요?

Tokcat은 AI 코딩 도구의 토큰 사용량을 2D 누적 차트와 3D GitHub 스타일 컨트리뷰션 그래프로 시각화해주는 무료 오픈소스 macOS 메뉴바 앱입니다. Swift와 SwiftUI로 작성됐고, Claude Code, Codex CLI, OpenCode, Gemini CLI, Copilot CLI, Amp, Droid, Hermes, Grok Build, Oh My Pi, Aside, Antigravity 세션을 로컬 로그에서 읽고, Cursor는 Settings → Cursor usage가 켜져 있을 때 cursor.com에서 가져와 한 화면에 보여줍니다. 분석 요청을 보내지 않고, Tokcat 계정도 필요 없습니다. MIT 라이선스로 공개되어 있으며, Homebrew(`brew install --cask handlecusion/tokcat/tokcat`) 또는 GitHub Releases의 universal DMG로 배포됩니다. **Apple Silicon 및 Intel Mac, macOS 13 이상** 대상입니다.

### 비용이 얼마인가요?

Tokcat은 MIT 라이선스 무료 오픈소스입니다. 구독, 유료 등급, 텔레메트리가 없습니다. 설치는 `brew install --cask handlecusion/tokcat/tokcat`.

### 어떤 AI 코딩 도구를 추적하나요?

로컬 로그 기준으로 **Claude Code, OpenAI Codex CLI, OpenCode, Google Gemini CLI, GitHub Copilot CLI, Amp, Droid, Hermes, Grok Build, Oh My Pi, Aside, Antigravity**를 추적하고, **Cursor IDE**는 Settings → Cursor usage가 켜져 있을 때 추적합니다. 새 클라이언트 포맷은 Swift `Collector` 모듈에 파서로 추가됩니다.

### Tokcat은 제 데이터를 어디로 보내나요?

Tokcat 서버로 사용량 히스토리를 보내지 않고, 텔레메트리·분석·클라우드 동기화·Tokcat 계정이 없습니다. 네트워크 요청은 Sparkle 업데이트 확인을 위한 `https://github.com/handlecusion/tokcat/releases/latest/download/appcast.xml` 조회, 로컬 credential이 있을 때 Codex/Claude/Grok/Cursor quota를 직접 조회하는 요청, 설정에서 켠 Cursor 사용량 조회와 Antigravity 한도 조회로 제한됩니다. Antigravity 한도 조회는 기본으로 꺼져 있고, 켜면 `agy usage`가 Google에 연결됩니다. 다른 클라이언트의 토큰 사용 히스토리는 디스크의 세션 로그에서 로컬로 읽습니다.

### CLI 토큰 사용량 도구와 어떻게 다른가요?

Tokcat은 네이티브 macOS GUI이자 백그라운드 로컬 로그 리더입니다 — 비용/토큰/live tokens/min을 보여주는 애니메이션 고양이 메뉴바 아이콘, 클릭으로 열리는 frosted-glass 대시보드(Overview/client tabs, 2D 누적 토큰 차트, 인터랙티브 3D 타일 그래프, agent-limit cards, Live session, 스트릭, 테마, System Settings 스타일 설정 패널)를 제공합니다. 런타임에 별도 토큰 사용량 CLI가 필요하지 않습니다.

### Intel Mac이나 Windows에서 돌아가나요?

Tokcat은 하나의 universal 바이너리로 **Apple Silicon(arm64) 및 Intel(x86_64) Mac, macOS 13 이상**을 지원합니다. Windows 지원은 별도 `handlecusion/tokcat-window` 포트 repo에서 진행합니다. Linux는 지원하지 않습니다.

### 어떻게 제거하나요?

Homebrew로 설치한 경우: `brew uninstall --cask tokcat`. DMG로 설치한 경우: `/Applications`에서 `Tokcat.app`을 휴지통으로 옮기세요. Tokcat은 `~/Library/Preferences/com.handlecusion.tokcat.plist`와 `~/Library/Application Support/com.handlecusion.tokcat`에 설정을 저장하므로, 완전 제거를 원하면 두 경로를 수동 삭제하세요.

---

## 소스에서 빌드

Xcode 15 이상(Swift 6 툴체인)과 [XcodeGen](https://github.com/yonaskolb/XcodeGen)이 필요합니다.

```sh
git clone https://github.com/handlecusion/tokcat.git
cd tokcat/native

xcodegen generate                 # project.yml → Tokcat.xcodeproj 생성
open Tokcat.xcodeproj             # 또는 커맨드라인 빌드:
xcodebuild -project Tokcat.xcodeproj -scheme Tokcat \
  -configuration Release -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" build
```

앱 로직은 SwiftPM 패키지(`native/LocalPackage`)에 `UserInterface → Model → DataSource` 단방향 레이어로 들어 있고, 로그 파서·가격표·tailer·quota provider는 `Collector`에 있습니다. 앱 셸 없이 이 패키지만 돌릴 수 있습니다.

```sh
cd native/LocalPackage
swift build
swift test
swift run tokcat-dump graph       # 수집된 usage payload를 JSON으로 출력
```

`Tokcat.xcodeproj`는 생성물이라 커밋하지 않습니다 — 빌드 설정은 `native/project.yml`에서 고치세요.

<details>
<summary><strong>새 버전 릴리스</strong></summary>
<br>

릴리스는 GitHub Actions(`.github/workflows/release-native.yml`)가 처리합니다. `native/project.yml`의 `MARKETING_VERSION`(태그와 일치해야 함)과 `CURRENT_PROJECT_VERSION`(직전 릴리스의 `sparkle:version`보다 커야 함)을 함께 올리고, 커밋 후 `main`과 `v<version>` 태그를 푸시하세요.

```sh
git tag -a v<VERSION> -m "<release notes>"
git push origin main
git push origin v<VERSION>
```

워크플로는 ad-hoc 서명된 universal 앱을 빌드해 `Tokcat_<version>_universal.dmg`로 패키징하고, **다섯 개 필수 에셋**(DMG, `Tokcat_<version>_universal.app.tar.gz`, minisign `.sig`, `latest.json`, `appcast.xml`)을 게시합니다. 업데이트 채널은 두 개를 영구히 유지합니다 — 네이티브 앱용 `appcast.xml`(EdDSA)와, 남아 있는 0.1.x Tauri 설치본을 그대로 Swift 앱으로 끌어올리는 `latest.json`(minisign). 릴리스를 삭제하거나 prerelease로 표시하면 `releases/latest/download/*`가 매니페스트 없는 릴리스를 가리켜 업데이터가 끊기니 절대 하지 마세요. 같은 워크플로가 [`handlecusion/homebrew-tokcat`](https://github.com/handlecusion/homebrew-tokcat)의 `Casks/tokcat.rb`도 다시 씁니다.

`scripts/release-native.sh`는 로컬 Mac에서 동일한 에셋과 검증을 재현하는 폴백이고, `scripts/release.sh`는 0.1.x 브리지용으로만 남겨둔 Tauri 시절 스크립트입니다.

</details>

---

## Claude에게 이슈 위임하기

오너가 이슈에 `claude` 라벨을 붙이면 Claude Code 클라우드 세션이 그 이슈를 맡습니다. 이슈 내용과 저장소 문서를 함께 읽고, 요구사항이 부족하면 이슈에 `claude:needs-info` 라벨을 붙이고 질문을 남기며, 충분하면 `claude/issue-<N>` 브랜치에서 작업해 셀프 리뷰가 달린 PR을 엽니다.

저절로 머지되는 일은 없습니다. Claude가 연 PR은 오너가 `approved` 라벨(또는 리뷰 **Approve**)로 승인해야 auto-merge가 켜지고, 그 뒤 필수 CI 체크가 모두 통과해야 `main`에 들어갑니다.

이슈는 누구나 올릴 수 있지만, 이 흐름을 시작하는 라벨은 오너만 붙일 수 있습니다. 자세한 동작은 [`.claude/harness/README.md`](.claude/harness/README.md)를 참고하세요.

---

## 관련 리포지토리

| Repo | 역할 |
|---|---|
| [`handlecusion/tokcat`](https://github.com/handlecusion/tokcat) | 앱 소스, GitHub Releases, 인앱 업데이터 매니페스트 |
| [`handlecusion/homebrew-tokcat`](https://github.com/handlecusion/homebrew-tokcat) | Homebrew tap (`Casks/tokcat.rb`) — `brew install --cask handlecusion/tokcat/tokcat`이 가리키는 곳 |
| [`junhoyeo/tokscale`](https://github.com/junhoyeo/tokscale) | 지원 로컬 로그 포맷을 참고한 상류 CLI |

---

## 감사의 말

Tokcat은 Takuto Nakamura가 만든 [RunCat Neo](https://github.com/runcat-dev/RunCatNeo)의 메뉴바 애니메이션 기법을 Apache 2.0 라이선스에 따라 가져와 적용했습니다. [RunnerLayer.swift](native/LocalPackage/Sources/Model/AppShell/RunnerLayer.swift)에 변경 사항과 토큰 사용량에 따라 속도를 계산하는 방식을 기록했습니다.

Tokcat의 로컬 사용량 리더는 오픈소스 [`tokscale`](https://github.com/junhoyeo/tokscale) 프로젝트에서 많은 포맷 지식을 참고했습니다. 해당 프로젝트를 만들고 유지보수해 주시는 [@junhoyeo](https://github.com/junhoyeo)님께 감사드립니다.

---

## 라이선스

MIT. [LICENSE](LICENSE) 참고.

<p align="center">
<br>
<code>brew install --cask handlecusion/tokcat/tokcat</code><br>
<sub>macOS 13+ · Universal (Apple Silicon + Intel) · Swift · SwiftUI · MIT</sub>
</p>
