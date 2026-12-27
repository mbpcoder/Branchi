# Branchi — a free, open-source git client for Windows, macOS and Linux

<p align="center">
  <b>English</b> ·
  <a href="docs/readme/README.fa.md">فارسی</a> ·
  <a href="docs/readme/README.ar.md">العربية</a> ·
  <a href="docs/readme/README.zh-CN.md">简体中文</a> ·
  <a href="docs/readme/README.pt-BR.md">Português (Brasil)</a> ·
  <a href="docs/readme/README.es.md">Español</a> ·
  <a href="docs/readme/README.ja.md">日本語</a> ·
  <a href="docs/readme/README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="docs/branchi-demo.gif" width="820" alt="Branchi git client tour: update all repositories in a folder, history, worktrees, changes, stashes, activity reports, editor, terminal and the light theme" />
</p>

**Branchi** is a free and open-source (MIT) desktop git client for Windows, macOS and Linux with a **Rust** core
and a **Flutter** UI. It covers the everyday work — history, staging,
committing, branches, pull and push — and adds what most git GUIs leave out:
**updating every repository in a folder at once**, **activity reports for a
repository and for each author**, a **built-in terminal**, and full
**Persian/Arabic (RTL) and Jalali calendar** support.

If you are looking for a **git client for Windows or macOS**, a lighter
**GitHub client for Windows or Mac**, or an alternative to Fork, Sourcetree,
GitHub Desktop, GitKraken or TortoiseGit, give Branchi a try.

## Contents

- [Why Branchi](#why-branchi)
- [Features at a glance](#features-at-a-glance)
- [Screenshots](#screenshots)
- [Install](#install)
- [Features](#features)
  - [History, changes and files](#history-changes-and-files)
  - [Stashes](#stashes)
  - [Recent discards](#recent-discards)
  - [Branches](#branches)
  - [Worktrees](#worktrees)
  - [Submodules](#submodules)
  - [Git hooks](#git-hooks)
  - [Signed commits and tags](#signed-commits-and-tags)
  - [Git LFS](#git-lfs)
  - [Pull, push and auto-pull](#pull-push-and-auto-pull)
  - [Tabs for many repositories](#tabs-for-many-repositories)
  - [Update all repositories in a folder](#update-all-repositories-in-a-folder)
  - [Reports](#reports)
  - [Built-in terminal](#built-in-terminal)
  - [Activity and keyboard shortcuts](#activity-and-keyboard-shortcuts)
  - [Languages, RTL and calendars](#languages-rtl-and-calendars)
- [Branchi and other git clients](#branchi-and-other-git-clients)
- [Building from source](#building-from-source)
- [Code signing policy](#code-signing-policy)
- [License](#license)

## Why Branchi

- **Existing git clients fell short.** Many are heavy, slow to start, paid,
  or missing everyday features.
- **Many repositories, one place.** Real work is spread across many repos.
  Branchi opens them side by side in tabs, updates a whole folder of them in
  one click, and reports on each.
- **Fast and native.** A Rust core (libgit2) does the git work; Flutter draws
  the UI, natively on each platform.
- **Persian and RTL first-class.** The whole UI works right-to-left in Persian
  and Arabic, and dates can use the Jalali (Solar Hijri) calendar.

### Built for how software is made now

The whole development process is changing. With AI coding assistants, code
gets written faster, more branches and commits pile up, and one person keeps
more repositories moving at once. A git client has to change with it: it
should keep many repositories up to date without busywork, and show clearly
what changed, where and by whom, so people stay on top of the work.
That is what Branchi is being built for.

## Features at a glance

- The full history of any branch or tag, searchable by message, author or
  commit id, with file-by-file diffs
- Text diffs in one column or side by side, with the changed words marked and
  long lines wrapped if you like
- Image diffs: the old and new picture side by side, with a swipe divider or
  as an onion skin
- A commit graph that shows where branches split and merge
- Amend, undo, revert or cherry-pick a commit
- Check out any commit or tag, with a warning before commits on no branch
  are lost
- Interactive rebase: squash, reorder, reword, edit or drop commits
- Patches: save commits or uncommitted changes as files that `git am` and
  `git apply` take, and apply such files as commits or as changes
- Tags: create, push and delete them
- Branches grouped into folders (`feature/`, `hotfix/`, …) and a separate
  Remote section with each remote (`origin`, `upstream`, …) on its own
- Pin branches to the top, and sort them by name or by last commit
- Merge, rebase, create, rename and delete branches from a branch's right-click
  menu; deleting a branch with unmerged commits asks a second time
- Stage or unstage files, hunks or single lines
- Revert files and commit — or commit and push in one step
- Optional helpers for the commit message: a type such as `feat(ui):`, and
  co-authors picked from the repository's authors
- Tick exactly the files to commit, staged or not, as a list or grouped by
  directory; ignored files can be shown and committed too
- Discard the changes of a file, a folder, the ticked files or everything;
  new files are only deleted if you say so
- Undo a discard right away, or restore files from the recent discards for
  30 days
- Stashes: save all or only the ticked files, preview, apply, pop, drop, or
  start a branch from one
- Worktrees: work on several branches at once, each in its own folder and tab
- Submodules: clone, update, add, edit and remove them
- Git hooks: add, edit and turn them off; Branchi runs them when you commit,
  merge and push
- Fetch, pull (fast-forward) and push, publish new branches, plus remote management
- Force push with a lease: never over commits someone else pushed meanwhile
- Browser login for GitHub and GitLab, self-hosted servers included, through
  [Git Credential Manager](https://github.com/git-ecosystem/git-credential-manager);
  each repository can use its own account
- SSH through your own `ssh`, so `~/.ssh/config` and hardware keys work: create
  keys, choose one per host or repository, enter a passphrase once per session
- Git LFS: large files are committed, checked out, pushed and pulled as such
- Signed commits and tags, with GPG or SSH keys, using git's own settings; History
  shows which commits are signed and checks the signature of the one you open
- HTTP, HTTPS or SOCKS5 proxy (e.g. `ssh -D`) for git, for all repositories, one repository
  or a single remote
- Auto-pull branch watcher that keeps the current branch up to date
- Tabs for several repositories, restored on the next launch
- Update all repositories in a folder at once, safely
- Activity reports for the whole repository and for each author
- Custom date ranges, Gregorian or Jalali calendar
- Built-in file browser and code editor
- Built-in terminal with multiple terminal tabs
- Activity log of every git action, grouped by day
- Keyboard shortcuts for sections, panels and tabs, which you can change in Settings
- Light and dark themes and accent colors
- Interface zoom from 75 % to 200 %
- Your own font and size for diffs and the code editor
- Eight interface languages, including Persian, Arabic, Chinese and Spanish
- No separate Git install needed for everyday work — the git engine is built in

## Screenshots

<p>
  <img src="docs/screenshots/history.png" width="400" alt="History, dark" />
  <img src="docs/screenshots/history-light.png" width="400" alt="History, light" />
</p>
<p>
  <img src="docs/screenshots/changes.png" width="400" alt="Changes and commit" />
  <img src="docs/screenshots/changes-light.png" width="400" alt="Changes and commit, light" />
</p>
<p>
  <img src="docs/screenshots/worktrees.png" width="400" alt="Worktrees and branch switcher in the branch button" />
  <img src="docs/screenshots/branch-menu.png" width="400" alt="Branch menu: merge, rebase, new branch, push and delete" />
</p>
<p>
  <img src="docs/screenshots/stashes.png" width="400" alt="Stashes" />
  <img src="docs/screenshots/stashes-light.png" width="400" alt="Stashes, light" />
</p>
<p>
  <img src="docs/screenshots/report.png" width="400" alt="Git activity report for a repository" />
  <img src="docs/screenshots/report-light.png" width="400" alt="Git activity report, light" />
</p>
<p>
  <img src="docs/screenshots/report-author.png" width="400" alt="Git activity report for one author" />
  <img src="docs/screenshots/report-date-range.png" width="400" alt="Report with a custom date range" />
</p>
<p>
  <img src="docs/screenshots/folder-update.png" width="400" alt="Update all git repositories in a folder" />
  <img src="docs/screenshots/report-persian.png" width="400" alt="Branchi in Persian with the Jalali calendar" />
</p>
<p>
  <img src="docs/screenshots/editor.png" width="400" alt="File editor" />
  <img src="docs/screenshots/editor-light.png" width="400" alt="File editor, light" />
</p>
<p>
  <img src="docs/screenshots/activity.png" width="400" alt="Activity log of git actions, grouped by day" />
  <img src="docs/screenshots/welcome.png" width="400" alt="Branchi start page" />
</p>
<p>
  <img src="docs/screenshots/settings.png" width="400" alt="Git settings: identity, proxy and branch watcher" />
  <img src="docs/screenshots/settings-shortcuts.png" width="400" alt="Keyboard shortcuts in Settings" />
</p>

## Install

**Windows (Scoop):**
```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

**Windows (installer):** download `branchi-setup.exe` from the
[latest release](https://github.com/mbpcoder/Branchi/releases/latest).

**Linux (Snap):**
```bash
sudo snap install branchi --classic
```

**macOS (Homebrew):**
```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```
Branchi isn't signed with an Apple Developer ID yet, so allow the first
launch with:
```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```
Or download `branchi-macos.dmg` from the
[latest release](https://github.com/mbpcoder/Branchi/releases/latest).

To build it yourself, see [Building from source](#building-from-source).

## Features

### History, changes and files
Browse the commit history next to your local and remote branches, search
all of it by message, author or commit id, and open any commit to see its
diff file by file. The graph beside the commits shows where branches split
and merge. Right-click a commit to revert or tag it, or to amend or
undo it if it's the last one. To cherry-pick, right-click a branch or tag,
choose **Show history**, then right-click the commit there. **Check out this
commit…**, or **Check out tag…** on a tag, shows the files as they were then;
you're on no branch until you create one there, and Branchi asks before
leaving commits that no branch or tag has. The **Changes**
view stages, unstages and reverts files and commits, or commits and pushes
in one step. Right-click a file or folder to discard its changes, or use
**Discard all** for everything unstaged. To stage part of a file, use
**Stage hunk** in its diff, or click line numbers (Shift+click for a range).
The **Files** view is a file tree with a built-in code editor.

Two buttons by the commit message help writing it; both only edit the text, and
Branchi never insists on a format. **Type** puts a
[Conventional Commits](https://www.conventionalcommits.org) prefix such as
`feat(ui)!:` in front of the summary, or changes the one that is there, and
suggests the scopes used in recent commits. **Co-authors** lists the authors of
the last 10,000 commits, with `.mailmap` applied; for someone else, type
`Name <email>`. They are added at the end of the description as `Co-authored-by`
lines, which GitHub and git read. Amending a commit keeps its co-authors.

A diff marks the words that changed within a line. The two buttons above it
put the old and new version **side by side** (where the panel is wide enough)
and **wrap** long lines; both apply to every text diff, in Changes, History and
stashes, and are remembered. Side by side, lines are picked and hunks staged the
same way, and copying takes the text of the side you clicked.

A changed image (PNG, JPEG, GIF, WebP, BMP, ICO) is shown before and after,
**side by side**, with a **swipe** divider or as an **onion skin**, with its
dimensions and file size. An SVG opens as a text diff; choose **Image** above it
to see the pictures.

**Show history** lists the commits that changed one file in History, also from
before it was renamed, with what each one changed in it. It's in the right-click menu
of a file in Files and Changes, in the editor's footer, and next to each file
of a commit.

### TODO
The **TODO** section lists the `TODO`, `FIXME`, `HACK` and `XXX` comments in
the repository's files, also `@todo` as in PHPDoc. Show one kind, or filter by
text, file or the name in `TODO(name)`; a click opens the line in the editor.
Files that git ignores are left out.

### Stashes
**Stash…** in the Changes view puts your changes aside, all of them or only
the ticked files, with or without new files. Switch from **Files** to
**Stashes** to see what each one holds and apply, pop or drop it, or create a
branch from it. A stash never overwrites a file you have changed since:
Branchi stops and names the file.

### Recent discards
After you discard changes, **Undo** brings them back. Later, the clock button
above the files in **Changes** lists what was discarded in the last 30 days:
see each file's diff, and restore all of them or a single one. If a file has
changed since, Branchi asks first and keeps what it replaces as another discard.
Edits you made to files are also kept when you abort a merge, rebase or patch,
skip a commit, or resolve a conflict with **Use mine** or **Use theirs**.

The files are copied, exactly as they were, to `branchi/discards` in the
repository's `.git` folder. They stay on your computer, are never pushed, take as
much room as the files did, and go with the repository or worktree if you
delete that. Delete a large one yourself to free its space sooner.

### Patches
Right-click a commit in **History**, or several selected ones, and choose **Save
as patch…** for a file with a mail for each commit, oldest first, like
`git format-patch --stdout`. Merges and empty commits are left out, as no patch
can hold them. The patches button above the files in **Changes** saves the ticked,
staged or unstaged changes, new and binary files included; right-click a file for
only that one.

**Apply patch…** behind the same button shows what is in a patch file before it
touches anything. Apply it as uncommitted changes or, if it has commits, as
commits with their author, date and message, like `git am`. Where the lines don't
fit but the repository has the versions the patch was made from, Branchi merges,
and you resolve conflicts in **Changes** and go on, skip or abort, there or with
`git am` in a terminal. Otherwise nothing is changed, and you see which files
don't fit. Patches that reach outside the repository, into `.git` or through a
link are refused.

If a saved commit has files with Windows line endings, its file is encoded so that
`git am` keeps them; `git apply` can't read that one.

### Interactive rebase
Right-click a commit in **History** and choose **Interactive rebase from
here…** to pick, reword, squash, fix up, edit, drop or drag to reorder it and
the newer commits of the current branch; select several in a row to get
**Squash commits…**. If it stops on a conflict or at a commit to edit, go on,
skip or abort in **Changes**, also after restarting Branchi. The branch only
moves once everything succeeded, and `ORIG_HEAD` keeps the old state.

### Branches
Local branches are grouped into folders by their prefix (`feature/`,
`hotfix/`, `release/`, …), and a separate **Remote** section lists every
remote (`origin`, `upstream`, …) with its own branches, PhpStorm style. Each
local branch shows how far it is ahead of or behind the base branch (`main`
by default, or any branch you pick). Right-click a branch to check it out,
update it, merge it into the current branch, rebase onto it, merge the base
branch into it, start a new branch from it, push it, rename it or delete it.
**Pin to top** keeps a branch above the folders, under its full name; pins
are saved for each repository on this computer only. The sidebar's `⋯` menu
sorts branches by name or by last commit, newest first, in every repository.
**Push to…** pushes it to another remote without changing the one it tracks.
Renaming a branch doesn't rename it on the server: the next push creates it
there under its new name, after asking, and tracks that one. Deleting a
remote branch deletes it on the server; deleting a local branch with commits
that aren't in the base branch asks a second time and says how many commits
would be lost.

### Worktrees
A worktree is a second folder of the same repository with another branch
checked out. The branch button in the top bar lists them, with how many
files are changed in each; click one to open it in its own tab, or choose
**New worktree…**. The `⋯` menu opens one in the terminal or file manager,
locks it or removes it.

### Submodules
The submodules button in the top bar lists the submodules, with those that
aren't cloned yet, are at another commit or have changes. **Update all**
clones what is missing, nested submodules too, and checks out the commit the
repository wants. You can also add one, change its address or branch, open it
in its own tab, or remove it. Adding and removing are staged for you to
commit. Before anything that exists only in the submodule is deleted, Branchi
says what would be lost.

### Git hooks
The hooks button in the top bar lists the hooks in the folder git uses,
`core.hooksPath` (e.g. with Husky) or `.git/hooks`, to add, edit, turn off or
delete them. Turning one off renames it to `<name>.disabled`.

Branchi runs `pre-commit`, `prepare-commit-msg`, `commit-msg` and
`post-commit` when you commit or amend, `pre-merge-commit` for a merge commit,
and `pre-push` when you push a branch or tag. If a hook refuses, you see what
it printed and can fix it or go on without hooks. Other hooks run only with
`git` in a terminal. On Windows, running hooks needs
[Git for Windows](https://gitforwindows.org).

### Signed commits and tags
Turn it on in **Settings → Git → Commit signing** and choose a GPG or an SSH
key, or keep what `git` already uses: Branchi follows `commit.gpgsign`,
`tag.gpgsign`, `gpg.format` and `user.signingkey`, also when a repository sets
its own. Everything that makes a commit signs it: committing, amending, merging,
reverting, cherry-picking, rebasing and applying patches. Tags are signed if they
have a message.

If signing fails, nothing is committed; you see why, and can go on without a
signature. This needs `gpg` or `ssh-keygen` on your computer, on Windows with
[Git for Windows](https://gitforwindows.org). X.509 signatures aren't supported.

A small pen marks signed commits in **History**. It only says that there is a
signature; open the commit to have it checked and see the key and the signer,
who may not be the commit's author. Like git, Branchi uses `gpg` for GPG
signatures, and for SSH the keys listed in the file set as
`gpg.ssh.allowedSignersFile`, without those in `gpg.ssh.revocationFile`. Unlike
git, it never fetches missing keys, and doesn't run a `gpg.program` or
`gpg.ssh.program` set in the repository's own config to check signatures: set it
in your global config.

### Git LFS
Repositories with [Git LFS](https://git-lfs.com) work as in a terminal: Branchi
commits the pointers, uploads the files with a push, and downloads missing ones
after a clone, pull or checkout. To keep more files in it, right-click one in
**Changes** and choose **Keep in Git LFS…**, or open **Git LFS** in the toolbar.
Commits made before that stay as they are.

This needs `git-lfs`, which comes with [Git for Windows](https://gitforwindows.org).
Without it, changes to files in Git LFS can't be committed, so a large file never
ends up in git by accident. File locks aren't supported.

### Pull, push and auto-pull
Fetch, pull and push from the top bar. Pushing a new branch publishes it: it
is created on the remote and tracked from then on. Pulls are fast-forward only, so your
branch is never rewritten behind your back. Uncommitted changes are kept;
if an incoming change would overwrite one, the pull stops and changes
nothing.

After an amend, undo or rebase, **Force push…** in a branch's right-click menu
replaces it on the server (`git push --force-with-lease`). It first says how
many commits that drops, and refuses if someone has pushed since you last
fetched. A push refused because the server has other commits offers the ways
out: fetch, pull, merge or rebase, and force push last.

The **branch watcher** can pull
the current branch on a schedule, only when the working tree is clean, and
notify you when new commits arrive.

### Tabs for many repositories
Open each repository in its own tab. Tabs, and their terminals, come back
the next time you start Branchi. Middle-click a tab to close it.

### Update all repositories in a folder
Pick a folder and Branchi opens it as a tab listing every git repository
inside it. **Update all** fast-forwards each repository's current branch, a
few at a time. Repositories with uncommitted changes, a diverged branch, no
upstream or a detached HEAD are skipped and never touched, and each row says
why. Click **Open** to jump into any of them.

### Reports
The **Report** section shows a repository's activity for any period: commits
compared with the previous period, contributors, lines changed, active days,
commits per day/week/month, top contributors, most changed files, a
weekday × hour heatmap, and branches compared with `main` (ahead/behind,
merged, stale). Click a contributor to see their own report: share of
commits, files only they changed, typical commit size, the areas of the code
they work in, recent commits, when they commit and their branches. Pick a
preset (7 days, 30 days, 90 days, a year, all history) or any custom date
range. Anyone with access to the repository can see its reports.

Authors are matched by email, and the repository's `.mailmap` is respected,
so one person's old names and addresses count as one author. The heatmap
uses each author's own local time, taken from their commits.

### Built-in terminal
Each repository tab has its own terminal panel with multiple terminal tabs,
opened in the repository folder. Choose which shell to use in Settings.

### Activity and keyboard shortcuts
The **Activity** panel lists every git action Branchi ran, grouped by day,
with what it changed and why anything failed. Keyboard shortcuts (on macOS,
⌘ instead of Ctrl for the sections and zoom, and ⌥ for Alt):

| Action | Keys |
| --- | --- |
| History / Changes / Files / TODO / Report | Ctrl+1 / Ctrl+2 / Ctrl+3 / Ctrl+4 / Ctrl+5 |
| Show or hide the terminal | Alt+F12 |
| Show or hide activity | Alt+F9 |
| Next / previous tab | Ctrl+Tab / Ctrl+Shift+Tab |
| Go to tab 1–9 | Alt+1 … Alt+9 |
| Zoom in / zoom out / reset zoom | Ctrl++ / Ctrl+- / Ctrl+0 |

To change one, click its keys in **Settings → Keyboard shortcuts** and press the
new ones. Branchi says when another action already uses them, and doesn't take
keys that you need for typing, editing text or the system. Each shortcut can also
be removed or reset. They go by the place of the key, so they work in any
keyboard layout.

**Interface zoom** makes everything larger or smaller, from 75 % to 200 %, with
those keys, in the bottom bar (click the percentage to reset it) or in Settings →
Appearance.

**Settings → Appearance → Code** sets the font of diffs, the code editor, commit
hashes and paths, from the monospaced fonts installed on your computer, and the
size of diffs and the editor. The interface zoom enlarges them further. The
terminal keeps its own font.

### Languages, RTL and calendars
English, Persian, Arabic, Simplified Chinese, Brazilian Portuguese, Spanish,
Japanese and Russian, with a full right-to-left layout for Persian and Arabic.
Dates follow the **Calendar** setting: automatic (Jalali for Persian), Gregorian or Jalali.

## Branchi and other git clients

Branchi is a desktop git GUI like Fork, Sourcetree, GitHub Desktop,
GitKraken and TortoiseGit. What it focuses on:

- **Many repositories:** update a whole folder of repos in one click.
- **Insight:** built-in activity reports per repository and per author.
- **Built-in git engine:** everyday git work runs through libgit2 inside the
  app, without shelling out to a `git` command.
- **RTL and Jalali:** made to work well in Persian and Arabic.
- **Any git host:** works with GitHub, GitLab, Bitbucket, Gitea or your own
  server — it's plain git.

## Building from source

Branchi is built the same way as [RustDesk](https://github.com/rustdesk/rustdesk):
a Rust core with a Flutter UI on top.

- `core/` — Rust library (`branchi-core`) with the git logic.
- `flutter/` — Flutter application (the UI).

### Prerequisites (Windows 11)

1. **Rust** — install via [rustup](https://rustup.rs):
   ```powershell
   winget install Rustlang.Rustup
   ```
2. **Flutter SDK** — install via [flutter.dev](https://docs.flutter.dev/get-started/install/windows)
   or with [Scoop](https://scoop.sh):
   ```powershell
   scoop bucket add extras
   scoop install flutter
   ```
   (There is no official `Flutter.Flutter` winget package — Scoop's `extras`
   bucket is the simplest package-manager route on Windows.)

   Then verify your setup:
   ```powershell
   flutter doctor
   ```
   Make sure the **Windows desktop** toolchain requirements are satisfied
   (Visual Studio 2022 with the "Desktop development with C++" workload).
3. Enable Windows desktop support for Flutter (only needed once):
   ```powershell
   flutter config --enable-windows-desktop
   ```

### First-time setup

The `flutter/` folder contains the Dart source (`pubspec.yaml`, `lib/main.dart`)
but not the generated native platform folders (they aren't checked into the
repo). Generate them once with:

```powershell
cd flutter
flutter create --platforms=windows .
```

This will add a `windows/` folder (and others if you ask for them) without
touching the existing `lib/main.dart`.

Then generate the Windows app icon from `assets/icon/branchi_logo.png`:

```powershell
flutter pub get
flutter pub run flutter_launcher_icons
```

This writes `windows/runner/resources/app_icon.ico` and updates
`windows/runner/Runner.rc` to use it.

### Running the app

```powershell
cd flutter
flutter pub get
flutter run -d windows
```

This opens the Branchi window on the start page.

### Running the built app (after `flutter build`)

`flutter run` compiles and launches the app in one step. To instead build a
release binary and run it separately:

```powershell
cd flutter
flutter build windows
```

The compiled executable is placed at:

```
flutter\build\windows\x64\runner\Release\branchi.exe
```

Launch it directly, e.g.:

```powershell
.\build\windows\x64\runner\Release\branchi.exe
```

or double-click it in File Explorer. The `Release` folder also contains the
`.dll` files the app needs, so keep `branchi.exe` in that folder (or copy the
whole folder) rather than moving the `.exe` alone.

### Building the Rust core

The Rust core builds independently of the UI:

```powershell
cargo build
```

Run its tests with:

```powershell
cargo test
```

### Local database

Branchi stores its local state (known repos, app settings) in **SQLite**,
accessed through [`sqlx`](https://github.com/launchbadge/sqlx) — the same
combination RustDesk's server uses for its own persistence. This keeps the
door open to later pointing at Postgres/MySQL for a hosted/sync scenario,
since `sqlx` supports all three with the same query API.

- `core/src/db.rs` — the `Database` type (connect, migrate, CRUD for repos
  and settings).
- `core/migrations/` — SQL migration files, run automatically on connect
  via `sqlx::migrate!`.

No `DATABASE_URL` or `sqlx-cli` setup is required to build: the code uses
runtime `sqlx::query(...)` calls rather than the compile-time-checked
`sqlx::query!` macro, so `cargo build`/`cargo test` work offline.

### Project layout

```
branchi/
├── Cargo.toml          # Rust workspace
├── core/                # Rust core library (branchi-core)
│   ├── migrations/      # sqlx SQL migrations
│   └── src/
│       ├── git.rs       # git operations (libgit2 via git2)
│       ├── ffi.rs       # C ABI the Flutter app calls through dart:ffi
│       └── db.rs        # SQLite storage layer (sqlx)
└── flutter/             # Flutter UI application
    ├── pubspec.yaml
    └── lib/             # screens, report, terminal, settings, …
```

## Code signing policy

Free code signing provided by [SignPath.io](https://about.signpath.io/),
certificate by [SignPath Foundation](https://signpath.org/).

Windows releases (`branchi.exe` and `branchi-setup.exe`) are built and
signed automatically by the [release workflow](.github/workflows/release.yml)
from this repository's source. Only binaries built from this project are
signed; third-party libraries bundled with the app are not.

**Team roles**

- Committers and reviewers: [repository members](https://github.com/mbpcoder/Branchi/graphs/contributors)
- Approvers (each signing request): [repository owner](https://github.com/mbpcoder)

**Privacy policy**

Branchi does not send any information to other networked systems unless
the user asks for it, with one exception: it checks GitHub
(`api.github.com`) for a newer Branchi release. This check can be turned off
in Settings → Updates. Git operations (fetch, pull, push, clone) contact
only the remotes configured in the user's repositories, through the proxy
when one is configured.

## License

Branchi is released under the [MIT License](LICENSE).
