# Branchi — Windows・macOS・Linux 対応の無料オープンソース Git クライアント

<p align="center">
  <a href="../../README.md">English</a> ·
  <a href="README.fa.md">فارسی</a> ·
  <a href="README.ar.md">العربية</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="README.pt-BR.md">Português (Brasil)</a> ·
  <a href="README.es.md">Español</a> ·
  <b>日本語</b> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="Git クライアント Branchi の紹介" />
</p>

**Branchi** は、Windows・macOS・Linux に対応した無料でオープンソース（MIT）のデスクトップ Git クライアントです。コアは **Rust**、UI は **Flutter** で作られています。日々の Git 作業に加えて、多くの Git GUI にはない機能を備えています。**フォルダー内の全リポジトリの一括更新**、**リポジトリ全体と作者ごとのアクティビティレポート**、**内蔵ターミナル**です。

Git の GUI クライアントや、Fork、Sourcetree、GitHub Desktop、GitKraken、TortoiseGit の代替をお探しなら、ぜひ Branchi をお試しください。

アプリの UI は、日本語・英語・ペルシア語・アラビア語・簡体字中国語・ブラジルポルトガル語・スペイン語・ロシア語に対応しています。

## 機能

- ブランチ付きのコミット履歴、コミット検索、ファイルごとの差分表示
- ブランチをフォルダー別に表示（`feature/`、`hotfix/` など）。右クリックでマージ、リベース、作成、削除
- コミットするファイルを正確に選択。コミットとプッシュを一度に実行することも可能
- スタッシュとワークツリーで複数のブランチを並行して作業
- フェッチ、プル、プッシュ。プルは fast-forward のみで、未コミットの変更を上書きしません
- 現在のブランチを定期的に自動プル
- フォルダー内の全リポジトリを安全に一括更新
- リポジトリ全体と作者ごとのアクティビティレポート（期間は自由に指定可能）
- 複数のリポジトリをタブで表示
- コードエディターとターミナルを内蔵
- HTTP・HTTPS・SOCKS5 プロキシに対応（全リポジトリ共通またはリポジトリごと）
- ライトテーマとダークテーマ
- 日常の作業では Git を別途インストールする必要はありません

## スクリーンショット

<p>
  <img src="../screenshots/history.png" width="400" alt="コミット履歴" />
  <img src="../screenshots/changes.png" width="400" alt="変更とコミット" />
</p>
<p>
  <img src="../screenshots/folder-update.png" width="400" alt="フォルダー内の全 Git リポジトリの更新" />
  <img src="../screenshots/report.png" width="400" alt="リポジトリのアクティビティレポート" />
</p>
<p>
  <img src="../screenshots/worktrees.png" width="400" alt="ワークツリーとブランチの切り替え" />
  <img src="../screenshots/stashes.png" width="400" alt="スタッシュ" />
</p>

## インストール

### Windows (Scoop)

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

または、[最新リリース](https://github.com/mbpcoder/Branchi/releases/latest)から `branchi-setup.exe` をダウンロードしてください。

### Linux (Snap)

```bash
sudo snap install branchi --classic
```

### macOS (Homebrew)

```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```

Branchi はまだ Apple Developer ID で署名されていません。初回起動を許可するには、次のコマンドを実行してください。

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

または、[最新リリース](https://github.com/mbpcoder/Branchi/releases/latest)から `branchi-macos.dmg` をダウンロードしてください。

## 詳細情報

機能の詳しい説明、ソースからのビルド、コード署名、プライバシーポリシーについては[英語版 README](../../README.md) をご覧ください。

## ライセンス

Branchi は [MIT ライセンス](../../LICENSE)で公開されています。
