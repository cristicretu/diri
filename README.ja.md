<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/hero-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/hero-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/hero.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/hero-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/hero-m.svg">
  <img align="top" src="docs/images/readme/hero.svg" alt="すべてのエージェントを、速く。7色の線がページを流れ落ち、Diriのアイコンのdを描いて下へ続いていく。">
</picture>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/start-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/start.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/start-s.svg">
  <img align="left" src="docs/images/readme/start.svg" alt="">
</picture>

# Diri

本物の Claude Code、Codex、Gemini、さらに 18 種類のコーディングエージェントを、手元のアカウントのまま 1 つのネイティブアプリで動かせます。macOS・Linux・Windows 対応、無料のオープンソースです。

[Website](https://diri.sh) · [Docs](https://diri.sh/docs/) · [Guides](https://diri.sh/guides/) · [What's new](https://diri.sh/whats-new/)

[English](README.md) · **日本語** · [中文](README.zh-CN.md) · [한국어](README.ko.md)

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

## インストール

[Mac](https://diri.sh)（macOS 14 以降）

`brew install --cask diri`

[Linux](https://github.com/cristicretu/diri/releases/latest)（AppImage / `.deb`）

[NixOS](#build-it)（x86_64）：`nix run github:cristicretu/diri`

[Windows](https://github.com/cristicretu/diri/releases/latest)（SignPath 署名済みインストーラー）

[iPhone ベータ](https://testflight.apple.com/join/82BeaW5c)（TestFlight・iOS 17 以降）

[クイックスタート](https://diri.sh/docs/quickstart/)

[ソースからビルドする](#build-it)

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/page-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/page-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/page.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/page-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/page-m.svg">
  <img align="right" src="docs/images/readme/page.svg" alt="">
</picture>

Mac 版は Apple Silicon と Intel の両方に対応しています。Linux 版は glibc 2.35 以降（x86_64 / arm64）、Windows 版は x86_64 です。

## 本物のターミナルとネイティブチャットを並べて使う

チャットでは、ファイル読み込み・編集・テスト実行といった各ステップを 1 か所にまとめて確認でき、最後のページに回答が表示されます。同じチャット内で `@Codex` のように別のエージェントを呼び出して、Claude の変更に対するセカンドオピニオンを求めることもできます。

ターミナル派なら、これまで通り Claude Code や Codex をそのまま PTY 上で起動してチャットと並べて作業できます。既存の **T3 Code** のチャットや **herdr**・**Rex** のペインも読み取り専用で取り込めるため、元のアプリや履歴を壊さずに移行できます。

<br clear="all">

<a href="https://diri.sh/docs/chats/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/pages-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/pages.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/pages-s.avif">
    <source type="image/avif" srcset="docs/images/readme/pages.avif">
    <img align="top" width="100%" src="docs/images/readme/pages.webp" alt="Mac 上の Diri。エクスポートのタイムアウト原因を尋ねると、Claude が 2 つのファイルを読んで 1 つを編集し、42 件のテストを実行して同じ場所で回答する。">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/team-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/team.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/team-s.svg">
  <img align="right" src="docs/images/readme/team.svg" alt="">
</picture>

## エージェントがエージェントを起動する

1 つのチャットから大きな作業を分割して子エージェントを起動し、完了を待って[結果をレビュー](https://diri.sh/docs/mcp/)できます（MCP 経由）。子エージェントからの確認事項は、いま開いている親チャットに届きます。

<br clear="all">

<a href="https://diri.sh/guides/agent-teams/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/family-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/family.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/family-s.avif">
    <source type="image/avif" srcset="docs/images/readme/family.avif">
    <img align="top" width="100%" src="docs/images/readme/family.webp" alt="1 つのチャットが検索・同期・設定・インポートの 4 つの子チャットを起動し、設定担当からの質問に親チャット上で回答している画面。">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/speed-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/speed.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/speed-s.svg">
  <img align="right" src="docs/images/readme/speed.svg" alt="">
</picture>

## 80 ms で起動、常駐しても軽い

アプリの起動から初回描画まで 80 ms、チャットを開くまで 32 ms、キー入力から画面表示まで 25 ms、スクロールは 120 fps を維持します。Apple M4 Max（120 Hz ディスプレイ）での[実測値](diri-odin/docs/bench.md)です。

<br clear="all">

<a href="diri-odin/docs/bench.md">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/fast-s.svg">
    <img align="top" width="100%" src="docs/images/readme/fast.svg" alt="起動 80 ms、チャット表示 32 ms、キー入力から表示 25 ms、スクロール 1 フレーム 8.3 ms。">
  </picture>
</a>

| 項目 | 実測値（M4 Max・120 Hz） |
| --- | --- |
| 起動から初回フレーム | 80 ms（70–85 ms） |
| チャットを開く（初回フレーム） | 32 ms（20–32 ms） |
| キー入力から画面表示（p95） | 25 ms |
| 2,000 件チャット／5 ストリーム時のスクロール | 120 fps（8.33 ms / フレーム） |
| アイドル時メモリ（1600×1000） | GUI 114 MB / アプリ＋デーモン 138 MB |
| スレッド追加あたりのメモリ | 0.73 MB |
| アイドル時 CPU | 0.14%（1 コアあたり） |
| クラッシュ／切断後の復旧 | 自動再開（`kill -9` 後は約 2 秒で継続、回線復旧後も再開） |

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/away-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/away.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/away-s.svg">
  <img align="right" src="docs/images/readme/away.svg" alt="">
</picture>

## 席を離れても作業は止まらない

デスクトップ側でエージェントを動かしたまま、[iPhone から](https://diri.sh/docs/iphone/)コマンドの承認、返信、新しいセッションの開始ができます。通信は自分の [Tailscale](https://tailscale.com) ネットワーク経由で完結し、外部リレーサーバーを挟みません。

<br clear="all">

<a href="https://diri.sh/guides/iphone/">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/phone-s.webp">
    <img align="top" width="100%" src="docs/images/readme/phone.webp" alt="iPhone に届いた Codex からの質問：ダークモードでどの写真を暗くするか確認している画面。">
  </picture>
</a>

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/more.svg#still">
  <img align="right" src="docs/images/readme/more.svg" alt="">
</picture>

## その他の主な機能

- **[いつでも終了・アップデート可能](https://diri.sh/docs/sessions/)：** エージェントは常駐バックグラウンドデーモン上で動くため、アプリを閉じても、ホットスワップでアップデート再起動しても実行中のセッションは止まりません。
- **[スケジュール実行とイベントトリガー](https://diri.sh/docs/scheduled-tasks/)：** `every weekday at 9, check CI` と書くだけで定期実行を登録できます。Slack、GitHub、Linear、Sentry、Vercel のイベントからの起動や、スリープ中の Mac を起こしての実行にも対応します。
- **[Git worktree とインライン差分レビュー](https://diri.sh/docs/worktrees/)：** セッションごとに専用の Git worktree を切り、チャットの横で差分を確認できます。マージ後の worktree は自動で片付きます。
- **[Computer Use（Mac）](https://diri.sh/docs/computer-use/)：** エージェントがバックグラウンドで Mac アプリを操作できます。操作手順をリアルタイムで見守り、タイムラインで巻き戻して確認できます。
- **[キャンバスビュー](https://diri.sh/docs/sessions/)：** ピンチアウトまたは `⌥⌘-` で、全プロジェクトのセッションを一覧表示します。ズームインすればライブのチャットとターミナルをそのまま見られます。
- **[共有ノート](https://diri.sh/docs/notes/)：** 設計メモや計画を一度書いておけば、エージェントがそれを読んで完了した項目にチェックを入れます。
- **[リモート SSH ホスト](https://diri.sh/docs/remote-hosts/)：** SSH 先のサーバーでエージェントを直接動かすほか、実行中のセッションをブランチ・未コミットの変更・会話履歴ごとリモートへ移せます。
- **[プラグイン](https://diri.sh/docs/plugins/)：** サンドボックス化された QuickJS-NG プロセスで動作する独自タブ、スキル、MCP サーバーを追加できます（[内部仕様](diri-odin/docs/plugins.md)）。
- **[履歴をすぐ探す](https://diri.sh/docs/sessions/)：** `⌘F` でチャットやターミナルの全履歴を検索し、`⌘Y` で過去の会話を日付順に呼び出せます。

Cursor、GitHub Copilot、OpenCode、Pi、Amp を含む [21 種類のエージェント](https://diri.sh/agents/)に対応しています。それ以外のツールもターミナルタブでそのまま使えます。

<a id="build-it"></a>

## ソースからビルドする

- **デスクトップアプリ：** [`diri-odin/`](diri-odin/)（Odin 実装。描画は macOS が Metal、Linux が OpenGL ES、Windows が Direct3D 11）。同ディレクトリで `./build.sh`（macOS）、`./build_linux.sh`（Linux）、`./build_windows.ps1`（Windows）を実行します。
- **Nix：** x86_64 Linux では `nix build` でビルドでき、`nix develop` で `./build_linux.sh` に必要なツールが揃います。NixOS 以外の環境ではグラフィックドライバ認識のため [nixGL](https://github.com/nix-community/nixGL) が必要です。
- **iPhone アプリ：** [`ios/`](ios/)（Swift）。[ビルド手順](ios/README.md#build)を参照してください。
- **Web サイト：** [`website/`](website/) で `npm run dev` を実行します。

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/sponsors.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg">
  <img align="right" src="docs/images/readme/sponsors.svg" alt="">
</picture>

## スポンサー

<a href="https://browser302.com/?ref=diri" rel="sponsored"><img align="absmiddle" width="40" height="40" src="docs/images/readme/sponsors/browser302.svg" alt=""></a>&nbsp; <a href="https://browser302.com/?ref=diri" rel="sponsored"><b>Browser302</b></a>

AI 向けのクラウドブラウザ。

<br clear="all">

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/solo.svg#still">
  <img align="right" src="docs/images/readme/solo.svg" alt="">
</picture>

Diri は個人プロジェクトです。コントリビューターの協力を得ながら、私が開発・保守しています。無料で使え、スポンサーの支援が開発を続ける助けになります。ご自身や会社で Diri をお使いなら、[スポンサーになる](https://github.com/sponsors/cristicretu)ことができます。

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/end-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/end.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/end-s.svg">
  <img align="right" src="docs/images/readme/end.svg" alt="">
</picture>

## コミュニティ・参加する

[コントリビュートガイド](CONTRIBUTING.md)

[バグを報告する](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml)

[アイデアを議論する](https://github.com/cristicretu/diri/discussions)

[ロードマップ](ROADMAP.md)

[プライバシーポリシー](PRIVACY.md)

[セキュリティ](SECURITY.md)

[ライセンス](LICENSE)

<br clear="all">

## Code signing policy

Free code signing provided by [SignPath.io](https://signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** [@cristicretu](https://github.com/cristicretu)
- **Approvers:** [@cristicretu](https://github.com/cristicretu)
- **Privacy policy:** See [PRIVACY.md](PRIVACY.md).

バグ修正、ドキュメントの改善、新しいエージェントへの対応など、コントリビューションを歓迎します。

Copyright 2026 Cristian Crețu and the Diri contributors. Licensed under [AGPL-3.0](LICENSE), with [notices](NOTICE).
