<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/hero-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/hero-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/hero.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/hero-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/hero-m.svg">
  <img align="top" src="docs/images/readme/hero.svg" alt="모든 에이전트를 빠르게. 일곱 가지 색의 선이 페이지를 따라 내려오며 Diri 아이콘의 d를 그리고 아래로 이어집니다.">
</picture>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/start-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/start.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/start-s.svg">
  <img align="left" src="docs/images/readme/start.svg" alt="">
</picture>

# Diri

실제 Claude Code, Codex, Gemini를 포함한 21개 코딩 에이전트를 본인 계정 그대로 한곳에서 실행하는 네이티브 앱입니다. **macOS, Linux, Windows**를 지원하며 무료 오픈소스입니다.

[Website](https://diri.sh) · [Docs](https://diri.sh/docs/) · [Guides](https://diri.sh/guides/) · [What's new](https://diri.sh/whats-new/)

[English](README.md) · [日本語](README.ja.md) · [中文](README.zh-CN.md) · **한국어**

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/install-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/install.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/install-s.svg">
  <img align="left" src="docs/images/readme/install.svg" alt="">
</picture>
<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/install-out.svg#still">
  <img align="right" src="docs/images/readme/install-out.svg" alt="">
</picture>

## 설치

[Mac](https://diri.sh) (macOS 14 이상)

`brew install --cask diri`

[Linux](https://github.com/cristicretu/diri/releases/latest) (AppImage 또는 `.deb`)

[NixOS](#build-it) (x86_64): `nix run github:cristicretu/diri`

[Windows](https://github.com/cristicretu/diri/releases/latest) (SignPath 서명 설치 파일)

[iPhone 베타](https://testflight.apple.com/join/82BeaW5c) (TestFlight, iOS 17 이상)

[빠른 시작](https://diri.sh/docs/quickstart/)

[직접 빌드하기](#build-it)

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/page-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/page-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/page.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/page-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/page-m.svg">
  <img align="right" src="docs/images/readme/page.svg" alt="">
</picture>

Mac 빌드는 Apple Silicon과 Intel을 모두 지원합니다. Linux는 glibc 2.35 이상(x86_64, arm64), Windows는 x86_64 환경에서 실행됩니다.

## 실제 터미널과 네이티브 채팅을 나란히

채팅 응답은 파일 읽기, 수정, 테스트 실행 같은 각 단계를 한 자리에서 차례대로 보여 주고 마지막 페이지에 최종 답변을 정리합니다. 같은 채팅에서 `@Codex`를 입력해 Claude가 수정한 내용을 다른 모델로 바로 교차 검토할 수 있습니다.

터미널이 편하다면 Claude Code나 Codex를 원래 쓰던 방식 그대로 실제 PTY 터미널에서 띄워 채팅과 나란히 분할해 사용할 수 있습니다. 기존 **T3 Code** 채팅과 **herdr**, **Rex**의 창도 읽기 전용으로 가져올 수 있어 원래 앱의 데이터를 건드리지 않고 이어서 작업할 수 있습니다.

<br clear="all">

<a href="https://diri.sh/docs/chats/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/pages-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/pages.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/pages-s.avif">
    <source type="image/avif" srcset="docs/images/readme/pages.avif">
    <img align="top" width="100%" src="docs/images/readme/pages.webp" alt="Mac에서 실행 중인 Diri. 내보내기 타임아웃 원인을 묻자 Claude가 파일 두 개를 읽고 하나를 수정한 뒤 테스트 42개를 실행해 같은 위치에서 답변합니다.">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/team-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/team.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/team-s.svg">
  <img align="right" src="docs/images/readme/team.svg" alt="">
</picture>

## 에이전트가 에이전트를 실행

하나의 채팅이 큰 작업을 나눠 하위 에이전트들을 띄우고, 완료를 기다린 뒤 [결과를 검토](https://diri.sh/docs/mcp/)합니다(MCP 연동). 하위 에이전트가 판단이 필요한 질문을 던지면 현재 보고 있는 상위 채팅으로 바로 올라옵니다.

<br clear="all">

<a href="https://diri.sh/guides/agent-teams/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/family-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/family.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/family-s.avif">
    <source type="image/avif" srcset="docs/images/readme/family.avif">
    <img align="top" width="100%" src="docs/images/readme/family.webp" alt="하나의 상위 채팅이 검색, 동기화, 설정, 가져오기용 하위 채팅 네 개를 실행했고, 설정 에이전트의 질문이 상위 채팅에 표시되어 답변을 받고 있습니다.">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/speed-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/speed.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/speed-s.svg">
  <img align="right" src="docs/images/readme/speed.svg" alt="">
</picture>

## 80 ms 실행, 가벼운 상주 메모리

앱 실행부터 첫 화면까지 80 ms, 채팅 열기 32 ms, 키 입력 후 화면 표시까지 25 ms가 걸리며 스크롤은 120 fps를 유지합니다. Apple M4 Max(120 Hz 디스플레이)에서 [측정한 결과](diri-odin/docs/bench.md)입니다.

<br clear="all">

<a href="diri-odin/docs/bench.md">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/fast-s.svg">
    <img align="top" width="100%" src="docs/images/readme/fast.svg" alt="앱 실행 80 ms, 채팅 열기 32 ms, 키 입력 표시 25 ms, 스크롤 프레임당 8.3 ms.">
  </picture>
</a>

| 항목 | 실측값 (M4 Max, 120 Hz) |
| --- | --- |
| 실행 후 첫 프레임 표시 | 80 ms (70–85 ms) |
| 채팅 열기 (첫 프레임) | 32 ms (20–32 ms) |
| 키 입력에서 화면 표시까지 (p95) | 25 ms |
| 2,000개 메시지 / 5개 스트리밍 중 스크롤 | 120 fps (프레임당 8.33 ms) |
| 유휴 메모리 (1600×1000) | GUI 114 MB / 앱+데몬 138 MB |
| 스레드 추가당 메모리 | 0.73 MB |
| 유휴 CPU 사용률 | 0.14% (1코어 기준) |
| 크래시 / 연결 끊김 복구 | 자동 재개 (`kill -9` 후 약 2초 뒤 재시작, 네트워크 복구 시 이어서 실행) |

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/away-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/away.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/away-s.svg">
  <img align="right" src="docs/images/readme/away.svg" alt="">
</picture>

## 자리를 비워도 작업은 계속

데스크톱이 작업을 이어 가는 동안 본인 [Tailscale](https://tailscale.com) 네트워크를 통해 [iPhone에서](https://diri.sh/docs/iphone/) 명령을 승인하거나 답장을 보내고 새 세션을 시작할 수 있습니다. 중간 중계 서버는 거치지 않습니다.

<br clear="all">

<a href="https://diri.sh/guides/iphone/">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/phone-s.webp">
    <img align="top" width="100%" src="docs/images/readme/phone.webp" alt="다크 모드에서 어떤 사진을 어둡게 처리할지 묻는 Codex의 질문이 iPhone 화면에 표시되어 있습니다.">
  </picture>
</a>

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/more.svg#still">
  <img align="right" src="docs/images/readme/more.svg" alt="">
</picture>

## 그 밖의 기능

- **[종료·업데이트 중에도 에이전트 유지](https://diri.sh/docs/sessions/):** 상주 백그라운드 데몬이 세션을 유지하므로 앱을 닫거나 핫스왑 업데이트로 재시작해도 실행 중인 에이전트가 멈추지 않습니다.
- **[예약 실행과 이벤트 트리거](https://diri.sh/docs/scheduled-tasks/):** `every weekday at 9, check CI`처럼 입력하면 바로 스케줄이 만들어집니다. Slack, GitHub, Linear, Sentry, Vercel 이벤트로 에이전트를 실행할 수 있으며, 잠든 Mac을 깨워 제시간에 실행하는 것도 지원합니다.
- **[Git worktree와 인라인 Diff 리뷰](https://diri.sh/docs/worktrees/):** 세션마다 독립된 Git worktree를 만들고 채팅 옆에서 바로 Diff를 확인합니다. 병합이 끝나면 worktree를 자동으로 정리합니다.
- **[Computer Use (Mac)](https://diri.sh/docs/computer-use/):** 에이전트가 백그라운드에서 다른 Mac 앱을 클릭하고 입력합니다. 모든 단계를 지켜보거나 타임라인으로 되돌려 확인할 수 있습니다.
- **[캔버스 보기](https://diri.sh/docs/sessions/):** 트랙패드 핀치 아웃 또는 `⌥⌘-`로 프로젝트별 전체 세션을 한눈에 봅니다. 확대하면 타일 안에서 실시간 채팅과 터미널이 그대로 보입니다.
- **[공유 노트](https://diri.sh/docs/notes/):** 작업 계획을 한 번 적어 두면 에이전트가 이를 읽고 마친 항목에 체크 표시를 남깁니다.
- **[원격 SSH 호스트](https://diri.sh/docs/remote-hosts/):** SSH로 원격 서버에서 에이전트를 실행하거나, 로컬에서 돌던 세션을 브랜치·미커밋 변경 사항·대화 기록째로 옮길 수 있습니다.
- **[플러그인](https://diri.sh/docs/plugins/):** 샌드박스 처리된 QuickJS-NG 프로세스로 커스텀 탭, 스킬, MCP 서버를 추가할 수 있습니다([구현 문서](diri-odin/docs/plugins.md)).
- **[빠른 전체 검색](https://diri.sh/docs/sessions/):** `⌘F`로 채팅과 터미널의 전체 이력을 검색하고, `⌘Y`로 지난 대화를 날짜순으로 찾습니다.

Cursor, GitHub Copilot, OpenCode, Pi, Amp를 포함해 [21개 에이전트](https://diri.sh/agents/)를 지원하며, 그 밖의 CLI 도구는 터미널에서 바로 실행할 수 있습니다.

<a id="build-it"></a>

## 직접 빌드하기

- **데스크톱 앱:** [`diri-odin/`](diri-odin/)에서 Odin으로 작성되었습니다(macOS는 Metal, Linux는 OpenGL ES, Windows는 Direct3D 11). 해당 디렉터리에서 `./build.sh`(macOS), `./build_linux.sh`(Linux), `./build_windows.ps1`(Windows)를 실행합니다.
- **Nix:** x86_64 Linux에서는 `nix build`로 빌드하고, `nix develop`으로 `./build_linux.sh`에 필요한 도구를 준비할 수 있습니다. NixOS 외 배포판에서는 그래픽 드라이버 인식을 위해 [nixGL](https://github.com/nix-community/nixGL)이 필요합니다.
- **iPhone 앱:** [`ios/`](ios/)에서 Swift로 작성되었습니다. [빌드 방법](ios/README.md#build)을 참고하세요.
- **웹사이트:** [`website/`](website/)에서 `npm run dev`를 실행합니다.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/sponsors.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg">
  <img align="right" src="docs/images/readme/sponsors.svg" alt="">
</picture>

## 스폰서

<a href="https://browser302.com/?ref=diri" rel="sponsored"><img align="absmiddle" width="40" height="40" src="docs/images/readme/sponsors/browser302.svg" alt=""></a>&nbsp; <a href="https://browser302.com/?ref=diri" rel="sponsored"><b>Browser302</b></a>

AI 에이전트를 위한 클라우드 브라우저.

<br clear="all">

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/solo.svg#still">
  <img align="right" src="docs/images/readme/solo.svg" alt="">
</picture>

Diri는 1인 프로젝트입니다. 제가 직접 만들고 관리하며, 기여자들의 도움을 받고 있습니다. 무료로 쓸 수 있고, 후원은 개발을 계속하는 데 큰 힘이 됩니다. 본인이나 회사에서 Diri를 사용한다면 [후원](https://github.com/sponsors/cristicretu)하실 수 있습니다.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/end-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/end.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/end-s.svg">
  <img align="right" src="docs/images/readme/end.svg" alt="">
</picture>

## 참여하기

[기여 안내](CONTRIBUTING.md)

[버그 제보](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml)

[아이디어 토론](https://github.com/cristicretu/diri/discussions)

[로드맵](ROADMAP.md)

[개인정보 처리방침](PRIVACY.md)

[보안 정책](SECURITY.md)

[라이선스](LICENSE)

<br clear="all">

## Code signing policy

Free code signing provided by [SignPath.io](https://signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** [@cristicretu](https://github.com/cristicretu)
- **Approvers:** [@cristicretu](https://github.com/cristicretu)
- **Privacy policy:** See [PRIVACY.md](PRIVACY.md).

버그 수정, 문서 개선, 새로운 에이전트 지원 PR을 환영합니다.

Copyright 2026 Cristian Crețu and the Diri contributors. Licensed under [AGPL-3.0](LICENSE), with [notices](NOTICE).
