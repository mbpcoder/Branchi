# Branchi — бесплатный Git-клиент с открытым исходным кодом для Windows, macOS и Linux

<p align="center">
  <a href="../../README.md">English</a> ·
  <a href="README.fa.md">فارسی</a> ·
  <a href="README.ar.md">العربية</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="README.pt-BR.md">Português (Brasil)</a> ·
  <a href="README.es.md">Español</a> ·
  <a href="README.ja.md">日本語</a> ·
  <b>Русский</b>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="Обзор Git-клиента Branchi" />
</p>

**Branchi** — бесплатный настольный Git-клиент с открытым исходным кодом (MIT) для Windows, macOS и Linux с ядром на **Rust** и интерфейсом на **Flutter**. Он охватывает повседневную работу и добавляет то, чего нет в большинстве графических клиентов Git: **обновление всех репозиториев в папке сразу**, **отчёты об активности по репозиторию и по каждому автору** и **встроенный терминал**.

Если вы ищете графический клиент для Git или альтернативу Fork, Sourcetree, GitHub Desktop, GitKraken или TortoiseGit, попробуйте Branchi.

Интерфейс приложения доступен на русском, английском, персидском, арабском, упрощённом китайском, бразильском португальском, испанском и японском языках.

## Возможности

- История с ветками, поиск коммитов и просмотр изменений по файлам
- Ветки сгруппированы по папкам (`feature/`, `hotfix/`, …); слияние, rebase, создание и удаление — через контекстное меню
- Точный выбор файлов для коммита, а также коммит и push в один шаг
- Stash и worktree для работы с несколькими ветками одновременно
- Fetch, pull и push; pull выполняется только как fast-forward и не перезаписывает незакоммиченные изменения
- Автоматический pull текущей ветки по расписанию
- Безопасное обновление всех репозиториев в папке сразу
- Отчёты об активности по всему репозиторию и по каждому автору за любой период
- Несколько репозиториев во вкладках
- Встроенные редактор кода и терминал
- Прокси HTTP, HTTPS или SOCKS5 для всех репозиториев или для каждого отдельно
- Светлая и тёмная темы
- Для повседневной работы не нужно отдельно устанавливать Git

## Скриншоты

<p>
  <img src="../screenshots/history.png" width="400" alt="История коммитов" />
  <img src="../screenshots/changes.png" width="400" alt="Изменения и коммит" />
</p>
<p>
  <img src="../screenshots/folder-update.png" width="400" alt="Обновление всех Git-репозиториев в папке" />
  <img src="../screenshots/report.png" width="400" alt="Отчёт об активности репозитория" />
</p>
<p>
  <img src="../screenshots/worktrees.png" width="400" alt="Рабочие деревья (worktree) и переключение веток" />
  <img src="../screenshots/stashes.png" width="400" alt="Список stash" />
</p>

## Установка

### Windows (Scoop)

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

Или скачайте `branchi-setup.exe` из [последнего релиза](https://github.com/mbpcoder/Branchi/releases/latest).

### Linux (Snap)

```bash
sudo snap install branchi --classic
```

### macOS (Homebrew)

```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```

Branchi пока не подписан с помощью Apple Developer ID. Чтобы разрешить первый запуск, выполните:

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

Или скачайте `branchi-macos.dmg` из [последнего релиза](https://github.com/mbpcoder/Branchi/releases/latest).

## Подробнее

Полное описание возможностей, сборка из исходного кода, подпись кода и политика конфиденциальности — в [README на английском](../../README.md).

## Лицензия

Branchi распространяется по [лицензии MIT](../../LICENSE).
