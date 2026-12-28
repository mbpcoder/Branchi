//! Git operations, built on `git2` (libgit2 bindings) — the same library
//! Cargo itself uses. This wraps the subset of git a client UI needs:
//! opening/cloning repos, status, history, diffs, branches, staging and
//! committing.

use crate::credentials::Login;
use crate::merge::MergeKind;
use crate::socks::{is_socks_scheme, SocksBridge, SocksProxy};
use anyhow::{Context, Result};
use chrono::{DateTime, Utc};
use git2::{Diff, DiffOptions, Repository, StatusOptions};
use serde::Serialize;
use std::collections::HashMap;
use std::path::Path;
use std::sync::{LazyLock, Mutex};

/// See [`GitRepo::unmerged_commits`].
#[derive(Debug, Clone, Serialize)]
pub struct UnmergedCommits {
    pub commits: usize,
    /// The branch they were compared with, e.g. `origin/master`.
    pub base: Option<String>,
}

pub struct GitRepo {
    pub(crate) repo: Repository,
    /// See [`GitRepo::without_hooks`].
    pub(crate) skip_hooks: bool,
    /// See [`GitRepo::without_prompts`].
    pub(crate) quiet: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FileStatus {
    New,
    Modified,
    Deleted,
    Renamed,
    Typechange,
    Conflicted,
}

#[derive(Debug, Clone, Serialize)]
pub struct StatusEntry {
    pub path: String,
    pub staged: Option<FileStatus>,
    pub unstaged: Option<FileStatus>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CommitInfo {
    pub id: String,
    pub summary: String,
    pub author: String,
    pub email: String,
    pub time: DateTime<Utc>,
    pub parent_ids: Vec<String>,
    /// Only that there is a signature, not that it is good.
    pub signed: bool,
}

impl CommitInfo {
    pub(crate) fn of(commit: &git2::Commit<'_>) -> Self {
        let author = commit.author();
        Self {
            id: commit.id().to_string(),
            summary: commit.summary().unwrap_or("").to_string(),
            author: author.name().unwrap_or("").to_string(),
            email: author.email().unwrap_or("").to_string(),
            time: DateTime::<Utc>::from_timestamp(commit.time().seconds(), 0)
                .unwrap_or_else(Utc::now),
            parent_ids: commit.parent_ids().map(|id| id.to_string()).collect(),
            signed: crate::verify::is_signed(commit),
        }
    }
}

static PRUNE_ON_FETCH: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(true);

/// Whether fetches remove remote-tracking branches that were deleted on the
/// remote (`git fetch --prune`). On by default; the app sets it from its
/// settings.
pub fn set_prune_on_fetch(enabled: bool) {
    PRUNE_ON_FETCH.store(enabled, std::sync::atomic::Ordering::Relaxed);
}

pub fn prune_on_fetch() -> bool {
    PRUNE_ON_FETCH.load(std::sync::atomic::Ordering::Relaxed)
}

/// A run of lines last changed by the same commit, from [`GitRepo::blame`].
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct BlameHunk {
    /// 1-based first line in the blamed text.
    pub start_line: usize,
    pub lines: usize,
    /// None for lines that aren't committed yet.
    pub commit_id: Option<String>,
    /// Author with `.mailmap` applied; empty when uncommitted.
    pub author: String,
    pub email: String,
    pub time: Option<DateTime<Utc>>,
    pub summary: String,
}

/// Fills in what `commit` changed; nothing for a merge.
fn count_commit_lines(repo: &Repository, commit: &mut CommitStat) -> Result<()> {
    if commit.is_merge {
        return Ok(());
    }
    let found = repo.find_commit(git2::Oid::from_str(&commit.id)?)?;
    let parent_tree = found.parents().next().map(|p| p.tree()).transpose()?;
    let diff = repo.diff_tree_to_tree(parent_tree.as_ref(), Some(&found.tree()?), None)?;
    for (index, delta) in diff.deltas().enumerate() {
        let path = delta
            .new_file()
            .path()
            .or_else(|| delta.old_file().path())
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        // Binary files have no patch, so no line counts.
        let (additions, deletions) = match git2::Patch::from_diff(&diff, index)? {
            Some(patch) => {
                let (_, additions, deletions) = patch.line_stats()?;
                (additions, deletions)
            }
            None => (0, 0),
        };
        commit.additions += additions;
        commit.deletions += deletions;
        commit.files.push(FileChangeStat {
            path,
            additions,
            deletions,
        });
    }
    Ok(())
}

/// Lines last changed by commit `id`, all zeros when uncommitted.
#[derive(Debug, PartialEq)]
struct BlameRange {
    id: git2::Oid,
    /// 1-based.
    start_line: usize,
    lines: usize,
}

/// Reads the output of `git blame --porcelain`. Each range starts with
/// `<commit> <original line> <line> <number of lines>`; its other lines
/// have no fourth number, a keyword in front, or a tab before file text.
fn parse_blame(output: &[u8]) -> Result<Vec<BlameRange>> {
    let mut ranges = Vec::new();
    for line in output.split(|&byte| byte == b'\n') {
        let Ok(line) = std::str::from_utf8(line) else {
            continue;
        };
        let fields: Vec<&str> = line.split(' ').collect();
        let [id, _, start_line, lines] = fields[..] else {
            continue;
        };
        // Not a line like "summary Fix the build".
        if id.len() < 40 || !id.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            continue;
        }
        ranges.push(BlameRange {
            id: git2::Oid::from_str(id)?,
            start_line: start_line.parse()?,
            lines: lines.parse()?,
        });
    }
    Ok(ranges)
}

#[derive(Debug, Clone, Serialize)]
pub struct BranchInfo {
    pub name: String,
    pub is_head: bool,
    pub is_remote: bool,
    /// The default branch this branch is already fully merged into (e.g.
    /// `origin/main`), or `None` when it isn't merged or is the default
    /// branch itself. See [`GitRepo::default_branch`].
    pub merged_into: Option<String>,
    /// When the branch's tip commit was made (committer time), for sorting
    /// by recent activity. Git doesn't record when a branch was created.
    pub last_commit_time: Option<DateTime<Utc>>,
    /// For a local branch: the remote branch it corresponds to - its
    /// upstream, else a same-named branch on a remote (`origin` first).
    pub remote_counterpart: Option<String>,
    /// For a local branch: whether it tracks a remote branch. Pushing one
    /// that doesn't publishes it.
    pub has_upstream: bool,
    /// The name of that branch on its remote. Usually the same; pushing
    /// goes to the branch's own name (see [`GitRepo::push`]).
    pub upstream_branch: Option<String>,
    /// Commits on this local branch that its counterpart doesn't have (to
    /// push), and the reverse (to pull). 0 without a counterpart.
    pub ahead: usize,
    pub behind: usize,
    /// For a local branch other than the base itself: the branch it is
    /// compared with (e.g. `origin/main`), and how many commits it has that
    /// the base doesn't (`base_ahead`) and the reverse (`base_behind`).
    pub base: Option<String>,
    pub base_ahead: usize,
    pub base_behind: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct RemoteInfo {
    pub name: String,
    pub url: String,
}

const PROXY_KEY: &str = "http.proxy";

/// How a repository reaches its HTTP(S) remotes; see [`GitRepo::proxy`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ProxyMode {
    /// No `http.proxy` of its own: the global one applies.
    Inherit,
    /// Its own `http.proxy`.
    Custom,
    /// An empty `http.proxy`, which turns the global one off.
    None,
}

/// A repository's own proxy setting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RepoProxy {
    pub mode: ProxyMode,
    /// Set when `mode` is [`ProxyMode::Custom`].
    pub url: Option<String>,
}

/// The `user.name`/`user.email` identity read from git's global config
/// (`~/.gitconfig` or equivalent), independent of any specific repository.
#[derive(Debug, Clone, Default, Serialize)]
pub struct GlobalIdentity {
    pub name: Option<String>,
    pub email: Option<String>,
}

/// A single file's change within a commit's diff against its first parent
/// (or against the empty tree, for a root commit).
#[derive(Debug, Clone, Serialize)]
pub struct DiffFileEntry {
    pub path: String,
    pub status: FileStatus,
    pub additions: usize,
    pub deletions: usize,
    /// The hunks of this file, in git's standard patch format; None
    /// if it was left out for size, see [`GitRepo::commit_file_patch`].
    pub patch: Option<String>,
}

/// How much patch text the diff of a commit comes with. Most have far less;
/// the files of larger ones are read as they're opened.
const MAX_PATCHES: usize = 1024 * 1024;

/// Lines added/removed in one file by one commit.
#[derive(Debug, Clone, Serialize)]
pub struct FileChangeStat {
    pub path: String,
    pub additions: usize,
    pub deletions: usize,
}

/// One commit with its line counts, for reports. Merge commits carry no
/// line counts or files (like `git log --numstat`), since diffing them
/// against one parent would count the merged work twice.
#[derive(Debug, Clone, Serialize)]
pub struct CommitStat {
    pub id: String,
    pub summary: String,
    pub author: String,
    pub email: String,
    /// Author date.
    pub time: DateTime<Utc>,
    /// The author's UTC offset when they committed, in minutes, so reports
    /// can show the author's own local time.
    pub offset_minutes: i32,
    pub is_merge: bool,
    pub additions: usize,
    pub deletions: usize,
    pub files: Vec<FileChangeStat>,
}

/// An author's whole-history span, keyed by email (case-insensitive),
/// after applying the repository's `.mailmap`.
#[derive(Debug, Clone, Serialize)]
pub struct AuthorSpan {
    /// The name on the author's most recent commit.
    pub name: String,
    pub email: String,
    pub first: DateTime<Utc>,
    pub last: DateTime<Utc>,
    pub commits: usize,
}

/// Data behind the Report section: the commits in a period (with line
/// counts), how many commits the period before it had, and every author's
/// first/last commit over all of history.
#[derive(Debug, Clone, Serialize)]
pub struct CommitStatsReport {
    pub commits: Vec<CommitStat>,
    pub previous_count: usize,
    pub authors: Vec<AuthorSpan>,
}

/// A local branch compared with the base branch (`main`, else `master`,
/// else the current branch).
#[derive(Debug, Clone, Serialize)]
pub struct BranchStat {
    pub name: String,
    pub is_head: bool,
    pub last_commit_time: DateTime<Utc>,
    pub last_author: String,
    pub last_email: String,
    /// Commits on this branch that the base doesn't have.
    pub ahead: usize,
    /// Commits on the base that this branch doesn't have.
    pub behind: usize,
    /// Fully contained in the base (and not the base itself).
    pub merged: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct BranchReport {
    pub base: Option<String>,
    pub branches: Vec<BranchStat>,
}

/// What a range of commits changed: shown next to commit, pull and push
/// entries in the Activity panel.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct ChangeStats {
    pub commits: usize,
    pub files: usize,
    pub insertions: usize,
    pub deletions: usize,
}

impl From<Repository> for GitRepo {
    fn from(repo: Repository) -> Self {
        Self::new(repo)
    }
}

impl GitRepo {
    fn new(repo: Repository) -> Self {
        crate::lfs::register();
        Self {
            repo,
            skip_hooks: false,
            quiet: false,
        }
    }

    /// Open an existing repository at `path`.
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let repo = Repository::open(path.as_ref())
            .with_context(|| format!("failed to open repo at {}", path.as_ref().display()))?;
        Ok(Self::new(repo))
    }

    /// Initialize a new repository at `path`.
    pub fn init(path: impl AsRef<Path>) -> Result<Self> {
        let repo = Repository::init(path.as_ref())
            .with_context(|| format!("failed to init repo at {}", path.as_ref().display()))?;
        Ok(Self::new(repo))
    }

    /// Clone `url` into `path`.
    ///
    /// Authenticates the same way fetch and push do (see
    /// [`Login`]), using the global git config since there is no repository
    /// config yet. Without this a private HTTPS repo fails
    /// with a 401.
    pub fn clone(url: &str, path: impl AsRef<Path>) -> Result<Self> {
        crate::lfs::register();
        let config = git2::Config::open_default().ok();

        let proxy = Proxy::find(config.as_ref(), None, url)?;
        let login = Login::new(&std::env::temp_dir(), config, true, proxy.bridge_url());
        let mut callbacks = git2::RemoteCallbacks::new();
        callbacks.credentials(|url, username, allowed| login.credentials(url, username, allowed));

        let mut fetch_options = git2::FetchOptions::new();
        fetch_options.remote_callbacks(callbacks);
        fetch_options.proxy_options(proxy.options());

        let result = git2::build::RepoBuilder::new()
            .fetch_options(fetch_options)
            .clone(url, path.as_ref())
            .with_context(|| format!("failed to clone {url} into {}", path.as_ref().display()))
            .map_err(|e| proxy.explain(e));
        let repo = login.finish(result)?;
        Ok(Self::new(repo))
    }

    /// Working directory / index status for every changed file.
    pub fn status(&self) -> Result<Vec<StatusEntry>> {
        let mut opts = StatusOptions::new();
        opts.include_untracked(true).recurse_untracked_dirs(true);

        let statuses = self.repo.statuses(Some(&mut opts))?;

        Ok(statuses
            .iter()
            .filter_map(|entry| {
                let path = entry.path()?.to_string();
                let flags = entry.status();

                let staged = if flags.is_index_new() {
                    Some(FileStatus::New)
                } else if flags.is_index_modified() {
                    Some(FileStatus::Modified)
                } else if flags.is_index_deleted() {
                    Some(FileStatus::Deleted)
                } else if flags.is_index_renamed() {
                    Some(FileStatus::Renamed)
                } else if flags.is_index_typechange() {
                    Some(FileStatus::Typechange)
                } else {
                    None
                };

                let unstaged = if flags.is_conflicted() {
                    Some(FileStatus::Conflicted)
                } else if flags.is_wt_new() {
                    Some(FileStatus::New)
                } else if flags.is_wt_modified() {
                    Some(FileStatus::Modified)
                } else if flags.is_wt_deleted() {
                    Some(FileStatus::Deleted)
                } else if flags.is_wt_renamed() {
                    Some(FileStatus::Renamed)
                } else if flags.is_wt_typechange() {
                    Some(FileStatus::Typechange)
                } else {
                    None
                };

                if staged.is_none() && unstaged.is_none() {
                    return None;
                }

                Some(StatusEntry {
                    path,
                    staged,
                    unstaged,
                })
            })
            .collect())
    }

    /// Commit history reachable from HEAD, newest first, limited to `limit` entries.
    pub fn log(&self, limit: usize) -> Result<Vec<CommitInfo>> {
        let mut revwalk = self.repo.revwalk()?;
        revwalk.push_head()?;

        let mut commits = Vec::with_capacity(limit);
        for oid in revwalk.take(limit) {
            commits.push(CommitInfo::of(&self.repo.find_commit(oid?)?));
        }

        Ok(commits)
    }

    /// The file-level diff of `commit_id` against its first parent (or the
    /// empty tree, if it's a root commit), one entry per changed file.
    pub fn commit_diff(&self, commit_id: &str) -> Result<Vec<DiffFileEntry>> {
        self.commit_range_diff(commit_id, commit_id)
    }

    /// The net file-level change of a range of commits, `oldest` through
    /// `newest`: the first parent of `oldest` (or the empty tree, if it's a
    /// root commit) against `newest`, one entry per changed file. A file
    /// changed and changed back within the range doesn't appear.
    pub fn commit_range_diff(&self, oldest: &str, newest: &str) -> Result<Vec<DiffFileEntry>> {
        let diff = self.range_diff(oldest, newest, &mut DiffOptions::new())?;
        Self::diff_to_file_entries(&diff, MAX_PATCHES)
    }

    /// The patch of one file in [`commit_range_diff`](Self::commit_range_diff);
    /// for a single commit, `oldest` and `newest` are the same.
    pub fn commit_file_patch(&self, oldest: &str, newest: &str, file: &str) -> Result<String> {
        let mut opts = DiffOptions::new();
        // A name like `a[1].txt` is no pattern.
        opts.disable_pathspec_match(true).pathspec(file);
        let diff = self.range_diff(oldest, newest, &mut opts)?;
        Self::diff_to_file_entries(&diff, usize::MAX)?
            .into_iter()
            // A folder may have become a file of the same name.
            .find(|entry| entry.path == file)
            .and_then(|entry| entry.patch)
            .with_context(|| format!("{file} is not in the diff"))
    }

    fn range_diff(&self, oldest: &str, newest: &str, opts: &mut DiffOptions) -> Result<Diff<'_>> {
        let find = |id: &str| -> Result<git2::Commit<'_>> {
            let oid =
                git2::Oid::from_str(id).with_context(|| format!("invalid commit id: {id}"))?;
            Ok(self.repo.find_commit(oid)?)
        };
        let oldest = find(oldest)?;
        let newest = find(newest)?;
        let base_tree = oldest.parents().next().map(|p| p.tree()).transpose()?;
        let tree = newest.tree()?;

        Ok(self
            .repo
            .diff_tree_to_tree(base_tree.as_ref(), Some(&tree), Some(opts))?)
    }

    /// Unified-diff patch (git's standard format, including file and hunk
    /// headers) of the uncommitted changes to `path`. With `staged`, this
    /// is the index against HEAD (`git diff --cached -- <path>`); otherwise
    /// the working tree against the index (`git diff -- <path>`), with
    /// untracked files shown as fully added.
    pub fn working_file_diff(&self, path: &str, staged: bool) -> Result<String> {
        if !staged && self.is_ignored_file(path)? {
            return self.ignored_file_diff(path);
        }
        Self::diff_to_patch(&self.working_diff(path, staged)?)
            .with_context(|| format!("failed to diff file: {path}"))
    }

    /// The uncommitted changes to `path`, as shown by
    /// [`working_file_diff`](Self::working_file_diff).
    pub(crate) fn working_diff(&self, path: &str, staged: bool) -> Result<Diff<'_>> {
        let mut opts = DiffOptions::new();
        opts.pathspec(path).disable_pathspec_match(true);
        if staged {
            // An unborn HEAD (no commits yet) diffs against the empty tree.
            let head_tree = match self.repo.head() {
                Ok(head) => Some(head.peel_to_tree()?),
                Err(_) => None,
            };
            return Ok(self
                .repo
                .diff_tree_to_index(head_tree.as_ref(), None, Some(&mut opts))?);
        }
        opts.include_untracked(true)
            .recurse_untracked_dirs(true)
            .show_untracked_content(true);
        Ok(self.repo.diff_index_to_workdir(None, Some(&mut opts))?)
    }

    pub(crate) fn diff_to_patch(diff: &Diff<'_>) -> Result<String> {
        let mut patch = String::new();
        diff.print(git2::DiffFormat::Patch, |_delta, _hunk, line| {
            if matches!(line.origin(), '+' | '-' | ' ') {
                patch.push(line.origin());
            }
            patch.push_str(&String::from_utf8_lossy(line.content()));
            true
        })?;
        Ok(patch)
    }

    fn is_ignored_file(&self, path: &str) -> Result<bool> {
        let tracked = self.repo.index()?.get_path(Path::new(path), 0).is_some();
        Ok(!tracked && self.repo.is_path_ignored(path)?)
    }

    /// An ignored file shown as fully added.
    fn ignored_file_diff(&self, path: &str) -> Result<String> {
        // Ignored files can be huge, e.g. logs and database dumps.
        const MAX_SIZE: u64 = 2 * 1024 * 1024;

        let full = self
            .repo
            .workdir()
            .context("repository has no files")?
            .join(path);
        if std::fs::metadata(&full)?.len() > MAX_SIZE {
            anyhow::bail!("the file is too large to show");
        }
        let content = std::fs::read(&full)?;
        let file = Some(Path::new(path));
        let mut patch = git2::Patch::from_buffers(&[], file, &content, file, None)?;
        Ok(String::from_utf8_lossy(&patch.to_buf()?).into_owned())
    }

    /// The changed files; their patches together have up to `max_patches`
    /// bytes, those of the files beyond that are left out.
    pub(crate) fn diff_to_file_entries(
        diff: &Diff,
        max_patches: usize,
    ) -> Result<Vec<DiffFileEntry>> {
        use std::cell::{Cell, RefCell};
        use std::collections::HashMap;

        struct Entry {
            status: FileStatus,
            additions: usize,
            deletions: usize,
            patch: Option<String>,
        }

        let patches_size = Cell::new(0);
        let entries: RefCell<HashMap<String, Entry>> = RefCell::new(HashMap::new());
        let order: RefCell<Vec<String>> = RefCell::new(Vec::new());
        // Adds to a patch, or leaves it out once there is too much of them.
        let append = |patch: &mut Option<String>, prefix: &str, content: &[u8]| {
            if let Some(so_far) = patch {
                let text = String::from_utf8_lossy(content);
                let size = prefix.len() + text.len();
                if patches_size.get() + size > max_patches {
                    patches_size.set(patches_size.get() - so_far.len());
                    *patch = None;
                } else {
                    patches_size.set(patches_size.get() + size);
                    so_far.push_str(prefix);
                    so_far.push_str(&text);
                }
            }
        };

        diff.foreach(
            &mut |delta, _progress| {
                let path = delta
                    .new_file()
                    .path()
                    .or_else(|| delta.old_file().path())
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();

                let status = match delta.status() {
                    git2::Delta::Added => FileStatus::New,
                    git2::Delta::Deleted => FileStatus::Deleted,
                    git2::Delta::Renamed => FileStatus::Renamed,
                    git2::Delta::Typechange => FileStatus::Typechange,
                    _ => FileStatus::Modified,
                };

                order.borrow_mut().push(path.clone());
                entries.borrow_mut().insert(
                    path,
                    Entry {
                        status,
                        additions: 0,
                        deletions: 0,
                        patch: Some(String::new()),
                    },
                );
                true
            },
            None,
            // The "@@ … @@" line, which the line numbers come from.
            Some(&mut |delta, hunk| {
                let path = delta
                    .new_file()
                    .path()
                    .or_else(|| delta.old_file().path())
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                if let Some(entry) = entries.borrow_mut().get_mut(&path) {
                    append(&mut entry.patch, "", hunk.header());
                }
                true
            }),
            Some(&mut |delta, _hunk, line| {
                let path = delta
                    .new_file()
                    .path()
                    .or_else(|| delta.old_file().path())
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();

                let mut entries = entries.borrow_mut();
                if let Some(entry) = entries.get_mut(&path) {
                    let prefix = match line.origin() {
                        '+' => {
                            entry.additions += 1;
                            "+"
                        }
                        '-' => {
                            entry.deletions += 1;
                            "-"
                        }
                        ' ' => " ",
                        _ => "",
                    };
                    append(&mut entry.patch, prefix, line.content());
                }
                true
            }),
        )?;

        let mut entries = entries.into_inner();
        Ok(order
            .into_inner()
            .into_iter()
            .filter_map(|path| {
                entries.remove(&path).map(|entry| DiffFileEntry {
                    path,
                    status: entry.status,
                    additions: entry.additions,
                    deletions: entry.deletions,
                    patch: entry.patch,
                })
            })
            .collect())
    }

    /// Local and remote-tracking branches, each marked with whether it is
    /// already merged into the default branch.
    pub fn branches(&self) -> Result<Vec<BranchInfo>> {
        self.branches_compared_with(None)
    }

    /// Like [`branches`](Self::branches), with each local branch's
    /// ahead/behind counted against `compare_base` (a local or remote
    /// branch name) instead of the default branch. An unknown name falls
    /// back to the default branch.
    pub fn branches_compared_with(&self, compare_base: Option<&str>) -> Result<Vec<BranchInfo>> {
        let head_name = self
            .repo
            .head()
            .ok()
            .and_then(|h| h.shorthand().map(str::to_string));

        let base = self.default_branch();
        let base_tip = base.as_ref().map(|(_, tip)| *tip);
        // The default branch's name on the other side (local `main` for
        // `origin/main`, and the reverse) is the same line of work, so it
        // isn't marked as merged either.
        let base_names: Vec<String> = match &base {
            Some((name, _)) => match name.split_once('/') {
                Some((_, short)) if self.is_remote_branch(name) => {
                    vec![name.clone(), short.to_string()]
                }
                _ => vec![name.clone()],
            },
            None => Vec::new(),
        };

        // What local branches are counted against: the chosen branch, else
        // the default branch. Its own rows (both sides) show no counts.
        let compare = compare_base
            .and_then(|name| {
                let branch = self
                    .repo
                    .find_branch(name, git2::BranchType::Local)
                    .or_else(|_| self.repo.find_branch(name, git2::BranchType::Remote))
                    .ok()?;
                Some((name.to_string(), branch.get().target()?))
            })
            .or_else(|| base.clone());
        let compare_names: Vec<String> = match &compare {
            Some((name, _)) => match name.split_once('/') {
                Some((_, short)) if self.is_remote_branch(name) => {
                    vec![name.clone(), short.to_string()]
                }
                _ => vec![name.clone()],
            },
            None => Vec::new(),
        };

        let mut result = Vec::new();
        for entry in self.repo.branches(None)? {
            let (branch, branch_type) = entry?;
            let name = match branch.name()? {
                Some(name) => name.to_string(),
                None => continue,
            };
            let is_remote = branch_type == git2::BranchType::Remote;
            let is_head = !is_remote && head_name.as_deref() == Some(name.as_str());

            let is_base =
                base_names.iter().any(|b| b == &name) || (is_remote && name.ends_with("/HEAD"));
            let merged_into = match (base_tip, branch.get().target()) {
                (Some(base_tip), Some(tip))
                    // A branch at the base's own commit, e.g. a new one,
                    // doesn't count as merged. Otherwise it is when it has
                    // nothing the base lacks.
                    if !is_base
                        && tip != base_tip
                        && matches!(self.ahead_behind(tip, base_tip), Some((0, _)))
                        && !(!is_remote && self.never_moved(&name)) =>
                {
                    base.as_ref().map(|(name, _)| name.clone())
                }
                _ => None,
            };

            let last_commit_time = branch
                .get()
                .peel_to_commit()
                .ok()
                .and_then(|c| DateTime::<Utc>::from_timestamp(c.time().seconds(), 0));

            let (remote_counterpart, ahead, behind) = if is_remote {
                (None, 0, 0)
            } else {
                self.remote_counterpart(&branch, &name)
            };

            let (cmp_base, base_ahead, base_behind) = match (&compare, branch.get().target()) {
                (Some((cmp_name, cmp_tip)), Some(tip))
                    if !is_remote && !compare_names.iter().any(|n| n == &name) =>
                {
                    match self.ahead_behind(tip, *cmp_tip) {
                        Some((a, b)) => (Some(cmp_name.clone()), a, b),
                        None => (None, 0, 0),
                    }
                }
                _ => (None, 0, 0),
            };

            result.push(BranchInfo {
                has_upstream: !is_remote && branch.upstream().is_ok(),
                upstream_branch: if is_remote {
                    None
                } else {
                    self.upstream_branch(&name)
                },
                name,
                is_head,
                is_remote,
                merged_into,
                last_commit_time,
                remote_counterpart,
                ahead,
                behind,
                base: cmp_base,
                base_ahead,
                base_behind,
            });
        }

        Ok(result)
    }

    /// How many commits `tip` has that `other` lacks, and the reverse.
    ///
    /// Reading the history for it can take a second in a large repository,
    /// and the branches are listed again after every action. The answer for
    /// two commits never changes, so it's remembered while the app runs;
    /// except in a shallow clone, which can get more history.
    fn ahead_behind(&self, tip: git2::Oid, other: git2::Oid) -> Option<(usize, usize)> {
        type Counts = HashMap<(git2::Oid, git2::Oid), (usize, usize)>;
        static KNOWN: LazyLock<Mutex<Counts>> = LazyLock::new(Default::default);
        const MAX_KNOWN: usize = 50_000;
        // Whole entries are written at once, so a panic leaves no bad ones.
        let known = || KNOWN.lock().unwrap_or_else(|e| e.into_inner());

        if self.repo.is_shallow() {
            return self.repo.graph_ahead_behind(tip, other).ok();
        }
        if let Some(counts) = known().get(&(tip, other)) {
            return Some(*counts);
        }
        // Not while holding the lock: other repositories needn't wait.
        let counts = self.repo.graph_ahead_behind(tip, other).ok()?;
        let mut known = known();
        if known.len() >= MAX_KNOWN {
            known.clear();
        }
        known.insert((tip, other), counts);
        Some(counts)
    }

    /// The remote branch matching local branch `name` and how far apart
    /// they are: its upstream if set, else the branch of that name on the
    /// first remote that has it (`origin` first).
    fn remote_counterpart(
        &self,
        branch: &git2::Branch,
        name: &str,
    ) -> (Option<String>, usize, usize) {
        let upstream = branch
            .upstream()
            .ok()
            .and_then(|u| u.name().ok().flatten().map(str::to_string));
        let counterpart = upstream.or_else(|| {
            let mut remotes: Vec<String> = self
                .repo
                .remotes()
                .ok()?
                .iter()
                .flatten()
                .map(str::to_string)
                .collect();
            remotes.sort_by_key(|r| r != "origin");
            remotes
                .into_iter()
                .filter_map(|r| self.tracking_branch(&r, name))
                .find(|candidate| {
                    self.repo
                        .find_branch(candidate, git2::BranchType::Remote)
                        .is_ok()
                })
        });
        let Some(counterpart) = counterpart else {
            return (None, 0, 0);
        };
        let tips = branch.get().target().zip(
            self.repo
                .find_branch(&counterpart, git2::BranchType::Remote)
                .ok()
                .and_then(|b| b.get().target()),
        );
        let (ahead, behind) = tips
            .and_then(|(local, remote)| self.ahead_behind(local, remote))
            .unwrap_or((0, 0));
        (Some(counterpart), ahead, behind)
    }

    /// Where `remote`'s branch `name` is stored here, e.g. `origin/main`.
    pub(crate) fn tracking_branch(&self, remote: &str, name: &str) -> Option<String> {
        let source = format!("refs/heads/{name}");
        let remote = self.repo.find_remote(remote).ok()?;
        let tracking = fetch_refspecs(&remote)
            .filter(|spec| spec.src_matches(&source))
            .find_map(|spec| {
                let target = spec.transform(&source).ok()?;
                Some(target.as_str()?.strip_prefix("refs/remotes/")?.to_string())
            });
        tracking
    }

    /// The branch other branches are checked against for "already merged":
    /// the remote's default branch (`origin/HEAD`, e.g. `origin/main`), else
    /// local `main`, else local `master`. Returns its name and tip commit.
    pub fn default_branch(&self) -> Option<(String, git2::Oid)> {
        let remote_default = self
            .repo
            .find_reference("refs/remotes/origin/HEAD")
            .ok()
            .and_then(|r| r.symbolic_target().map(str::to_string))
            .and_then(|target| {
                let name = target.strip_prefix("refs/remotes/")?.to_string();
                let tip = self.repo.refname_to_id(&target).ok()?;
                Some((name, tip))
            });
        remote_default.or_else(|| {
            ["main", "master"].into_iter().find_map(|name| {
                let branch = self.repo.find_branch(name, git2::BranchType::Local).ok()?;
                Some((name.to_string(), branch.get().target()?))
            })
        })
    }

    fn is_remote_branch(&self, name: &str) -> bool {
        self.repo
            .find_branch(name, git2::BranchType::Remote)
            .is_ok()
    }

    /// Whether a local branch still points where it was created (its reflog
    /// holds only the "branch: Created from ..." entry), i.e. nothing was
    /// ever committed or pulled on it.
    fn never_moved(&self, name: &str) -> bool {
        match self.repo.reflog(&format!("refs/heads/{name}")) {
            Ok(log) => {
                log.len() == 1
                    && log
                        .get(0)
                        .and_then(|e| e.message().map(|m| m.starts_with("branch: Created")))
                        .unwrap_or(false)
            }
            Err(_) => false,
        }
    }

    /// Stage a file (equivalent to `git add <path>`).
    pub fn stage(&self, path: impl AsRef<Path>) -> Result<()> {
        let path = path.as_ref().to_str().context("path is not valid UTF-8")?;
        let mut index = self.repo.index()?;
        self.add_to_index(&mut index, path)?;
        index.write()?;
        Ok(())
    }

    /// Records the working-tree state of `path` in `index`: its content, or
    /// its removal when it was deleted. A folder (`path` ending in `/`) adds
    /// every file inside. Ignored files are added too. Returns the index
    /// paths that were touched.
    pub(crate) fn add_to_index(&self, index: &mut git2::Index, path: &str) -> Result<Vec<String>> {
        use std::io::ErrorKind;

        let _storing = crate::lfs::storing();
        let workdir = self.repo.workdir().context("repository has no files")?;
        let name = path.trim_end_matches('/');
        let full = workdir.join(name);
        let is_dir = match std::fs::symlink_metadata(&full) {
            Ok(metadata) => metadata.is_dir(),
            Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => {
                // Deleted (or, with only stages 1-3, a deleted conflict).
                if (0..=3).all(|stage| index.get_path(Path::new(name), stage).is_none()) {
                    anyhow::bail!("file not found: {name}");
                }
                index.remove_path(Path::new(name))?;
                return Ok(vec![name.to_string()]);
            }
            Err(e) => return Err(e).with_context(|| format!("cannot read: {name}")),
        };
        // A folder with its own `.git` is added as a submodule, like git does.
        if !is_dir || full.join(".git").exists() {
            index
                .add_path(Path::new(name))
                .with_context(|| format!("failed to add {name}"))?;
            return Ok(vec![name.to_string()]);
        }
        if !path.ends_with('/') {
            // A tracked file that a folder has taken the place of.
            index.remove_path(Path::new(name))?;
            return Ok(vec![name.to_string()]);
        }
        let mut touched = Vec::new();
        for child in self.list_folder(path)? {
            touched.extend(self.add_to_index(index, &child)?);
        }
        Ok(touched)
    }

    /// Files and folders directly in `folder` (repository-relative, ending
    /// in `/`): folders first, with a trailing `/`, each sorted by name.
    fn list_folder(&self, folder: &str) -> Result<Vec<String>> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        let mut folders = Vec::new();
        let mut files = Vec::new();
        for entry in std::fs::read_dir(workdir.join(folder))
            .with_context(|| format!("cannot read folder: {folder}"))?
        {
            let entry = entry?;
            let name = entry.file_name();
            let name = name
                .to_str()
                .with_context(|| format!("file name is not valid UTF-8 in {folder}"))?;
            if name == ".git" {
                continue;
            }
            if entry.file_type()?.is_dir() {
                folders.push(format!("{folder}{name}/"));
            } else {
                files.push(format!("{folder}{name}"));
            }
        }
        folders.sort();
        files.sort();
        folders.extend(files);
        Ok(folders)
    }

    /// Files left out by `.gitignore`. With an empty `folder`, all of them,
    /// a fully ignored folder being one entry ending in `/`; otherwise what
    /// is directly inside that ignored folder.
    pub fn ignored(&self, folder: &str) -> Result<Vec<String>> {
        if !folder.is_empty() {
            return self.list_folder(folder);
        }
        let mut opts = StatusOptions::new();
        opts.include_untracked(true)
            .recurse_untracked_dirs(true)
            .include_ignored(true)
            .recurse_ignored_dirs(false);
        let mut paths: Vec<String> = self
            .repo
            .statuses(Some(&mut opts))?
            .iter()
            .filter(|entry| entry.status().is_ignored())
            .filter_map(|entry| entry.path().map(str::to_string))
            .collect();
        paths.sort();
        Ok(paths)
    }

    /// Unstage a file (equivalent to `git reset <path>`), leaving the
    /// working tree unchanged.
    pub fn unstage(&self, path: impl AsRef<Path>) -> Result<()> {
        // Without any commit yet, unstaging removes the file from the index.
        let head = self.repo.head().ok().and_then(|h| h.peel_to_commit().ok());
        self.repo
            .reset_default(head.as_ref().map(|h| h.as_object()), [path.as_ref()])?;
        Ok(())
    }

    /// Checks out an existing local branch: updates the working tree to
    /// match it and moves HEAD to point at it.
    pub fn checkout_branch(&self, name: &str) -> Result<()> {
        let branch = self
            .repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("local branch not found: {name}"))?;
        let refname = branch
            .get()
            .name()
            .context("branch reference has no name")?
            .to_string();
        // Before any file changes: moving HEAD would fail afterwards.
        self.ensure_not_in_other_worktree(name)?;

        let obj = self.repo.revparse_single(&refname)?;
        self.repo
            .checkout_tree(&obj, Some(git2::build::CheckoutBuilder::new().safe()))
            .with_context(|| format!("failed to checkout branch: {name}"))?;
        self.repo.set_head(&refname)?;
        Ok(())
    }

    /// Creates a new local branch named `name`. If `from` is `Some`, it
    /// names the branch to start from: a remote-tracking branch (e.g.
    /// `origin/feature`), which the new branch then tracks, or a local
    /// branch (e.g. `develop`), which it doesn't. Otherwise the new branch
    /// starts at HEAD. Never overwrites an existing branch. Does not check
    /// out the new branch.
    pub fn create_branch(&self, name: &str, from: Option<&str>) -> Result<()> {
        let (target, upstream) = match from {
            Some(start) => {
                if let Ok(remote) = self.repo.find_branch(start, git2::BranchType::Remote) {
                    (remote.get().peel_to_commit()?, Some(start.to_string()))
                } else {
                    let local = self
                        .repo
                        .find_branch(start, git2::BranchType::Local)
                        .with_context(|| format!("branch not found: {start}"))?;
                    (local.get().peel_to_commit()?, None)
                }
            }
            None => {
                let commit = self.repo.head()?.peel_to_commit()?;
                (commit, None)
            }
        };

        let mut branch = self
            .repo
            .branch(name, &target, false)
            .with_context(|| format!("failed to create branch: {name}"))?;
        if let Some(upstream) = upstream {
            branch
                .set_upstream(Some(&upstream))
                .with_context(|| format!("failed to track {upstream} from {name}"))?;
        }
        Ok(())
    }

    /// Deletes a branch. A local branch is deleted here only (git refuses
    /// to delete the checked-out one). A remote branch (e.g.
    /// `origin/feature`) is deleted on the server, like
    /// `git push origin --delete feature`, and then its tracking ref here.
    /// Fails, deleting nothing here, if the server refuses (e.g. a
    /// protected branch).
    pub fn delete_branch(&self, name: &str, is_remote: bool) -> Result<()> {
        if is_remote {
            return self.delete_remote_branch(name);
        }
        let mut branch = self
            .repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("branch not found: {name}"))?;
        branch
            .delete()
            .with_context(|| format!("failed to delete branch: {name}"))?;
        Ok(())
    }

    /// Splits `origin/feature/x` into the remote (`origin`) and the branch
    /// on it (`feature/x`). The remotes' fetch refspecs decide, since they
    /// can store a remote's branches under another name than its own; a
    /// branch no refspec covers is matched by the longest remote name.
    fn split_remote_branch(&self, remote_branch: &str) -> Result<(String, String)> {
        let tracking_ref = format!("refs/remotes/{remote_branch}");
        let is_under = |remote: &str| {
            remote_branch
                .strip_prefix(remote)
                .and_then(|rest| rest.strip_prefix('/'))
                .is_some_and(|branch| !branch.is_empty())
        };
        let remotes = self.repo.remotes()?;

        let mut fetched = Vec::new();
        for name in remotes.iter().flatten() {
            let remote = self.repo.find_remote(name)?;
            let source = fetch_refspecs(&remote)
                .filter(|spec| spec.dst_matches(&tracking_ref))
                .find_map(|spec| {
                    let source = spec.rtransform(&tracking_ref).ok()?;
                    Some(source.as_str()?.strip_prefix("refs/heads/")?.to_string())
                });
            if let Some(branch) = source {
                fetched.push((name.to_string(), branch));
            }
        }
        // Several remotes can store their branches in the same place.
        if let Some(found) = fetched
            .into_iter()
            .max_by_key(|(name, _)| is_under(name).then_some(name.len()))
        {
            return Ok(found);
        }

        remotes
            .iter()
            .flatten()
            .filter(|remote| is_under(remote))
            .max_by_key(|remote| remote.len())
            .map(|remote| {
                (
                    remote.to_string(),
                    remote_branch[remote.len() + 1..].to_string(),
                )
            })
            .with_context(|| format!("no remote for branch: {remote_branch}"))
    }

    fn delete_remote_branch(&self, remote_branch: &str) -> Result<()> {
        // Must be a branch we know of, so a typo can't delete something else.
        self.repo
            .find_branch(remote_branch, git2::BranchType::Remote)
            .with_context(|| format!("remote branch not found: {remote_branch}"))?;
        let (remote_name, branch_name) = self.split_remote_branch(remote_branch)?;
        self.push_refspec(
            &remote_name,
            &format!(":refs/heads/{branch_name}"),
            &format!("delete {branch_name}"),
        )?;

        // The push usually drops the tracking ref already.
        if let Ok(mut tracking) = self
            .repo
            .find_branch(remote_branch, git2::BranchType::Remote)
        {
            tracking.delete()?;
        }
        Ok(())
    }

    /// Commits on local branch `name` that aren't in `base` (a local or
    /// remote branch; the default branch when `None`), so deleting `name`
    /// would lose them. With no base to compare with, counts the commits
    /// on no other branch at all.
    pub fn unmerged_commits(&self, name: &str, base: Option<&str>) -> Result<UnmergedCommits> {
        let branch = self
            .repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("branch not found: {name}"))?;
        let tip = branch.get().target().context("branch has no commit")?;

        let base = match base {
            Some(base) => self
                .repo
                .find_branch(base, git2::BranchType::Local)
                .or_else(|_| self.repo.find_branch(base, git2::BranchType::Remote))
                .ok()
                .and_then(|b| Some((base.to_string(), b.get().target()?))),
            None => self.default_branch(),
        };

        let mut walk = self.repo.revwalk()?;
        walk.push(tip)?;
        match &base {
            Some((_, base_tip)) => walk.hide(*base_tip)?,
            None => {
                for other in self.repo.branches(None)? {
                    let (other, _) = other?;
                    if other.get().name() == branch.get().name() {
                        continue;
                    }
                    if let Some(id) = other.get().target() {
                        walk.hide(id)?;
                    }
                }
            }
        }
        Ok(UnmergedCommits {
            commits: walk.count(),
            base: base.map(|(name, _)| name),
        })
    }

    /// Fetches the remote that owns `remote_branch` (e.g. `origin` for
    /// `origin/feature`), refreshing its remote-tracking branches.
    /// `<remote>/HEAD` always means the remote of that name.
    pub fn fetch_remote_for_branch(&self, remote_branch: &str) -> Result<()> {
        if let Some(name) = remote_branch.strip_suffix("/HEAD") {
            if self.repo.find_remote(name).is_ok() {
                return self.fetch_remote(name);
            }
        }
        self.fetch_remote(&self.split_remote_branch(remote_branch)?.0)
    }

    fn fetch_remote(&self, remote_name: &str) -> Result<()> {
        let mut remote = self
            .repo
            .find_remote(remote_name)
            .with_context(|| format!("remote not found: {remote_name}"))?;

        let proxy = self.proxy_for(&remote, false)?;
        let login = self.login(&proxy);
        let mut callbacks = git2::RemoteCallbacks::new();
        callbacks.credentials(|url, username, allowed| login.credentials(url, username, allowed));

        let mut fetch_options = git2::FetchOptions::new();
        fetch_options.remote_callbacks(callbacks);
        fetch_options.proxy_options(proxy.options());
        if prune_on_fetch() {
            // Drop remote-tracking branches deleted on the server.
            fetch_options.prune(git2::FetchPrune::On);
        }

        let result = remote
            .fetch(&[] as &[&str], Some(&mut fetch_options), None)
            .with_context(|| format!("failed to fetch remote: {remote_name}"))
            .map_err(|e| proxy.explain(e));
        login.finish(result)
    }

    /// Updates local branch `name` to its upstream: fetches the upstream's
    /// remote, then fast-forwards the branch (and, if it's the checked-out
    /// branch, the working tree) to match. Fails rather than merging if the
    /// branch has diverged from its upstream.
    pub fn update_branch(&self, name: &str) -> Result<()> {
        self.ensure_not_in_other_worktree(name)?;
        self.repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("local branch not found: {name}"))?
            .upstream()
            .with_context(|| format!("branch '{name}' has no upstream to update from"))?;
        self.fetch_remote(&self.upstream_remote(name)?)?;

        let mut branch = self.repo.find_branch(name, git2::BranchType::Local)?;
        let upstream = branch.upstream()?;
        let upstream_commit = upstream.get().peel_to_commit()?;

        let branch_refname = branch
            .get()
            .name()
            .context("branch has no name")?
            .to_string();
        let branch_oid = branch
            .get()
            .target()
            .context("branch has no direct target")?;

        if branch_oid != upstream_commit.id()
            && !self
                .repo
                .graph_descendant_of(upstream_commit.id(), branch_oid)?
        {
            anyhow::bail!(
                "branch '{name}' has diverged from its upstream; update requires a fast-forward"
            );
        }

        if self.repo.head()?.name() == Some(branch_refname.as_str()) {
            // Bring the working tree along first, *safely*: only files that
            // changed upstream are touched, uncommitted work elsewhere
            // (staged or not) is kept, and if an upstream change would
            // overwrite a local edit the checkout fails, before the branch
            // has moved, so nothing changes at all. (A forced checkout here
            // used to throw local changes away.)
            let obj = self.repo.find_object(upstream_commit.id(), None)?;
            self.repo
                .checkout_tree(&obj, Some(git2::build::CheckoutBuilder::new().safe()))
                .with_context(|| {
                    format!(
                        "can't update '{name}': incoming changes would overwrite your \
                         uncommitted changes. Commit or discard them first."
                    )
                })?;
        }

        branch
            .get_mut()
            .set_target(upstream_commit.id(), "branchi: fast-forward update")?;

        Ok(())
    }

    /// What [`discard_files`](Self::discard_files) does, without saving
    /// anything first.
    pub(crate) fn drop_changes(&self, paths: &[impl AsRef<Path>]) -> Result<()> {
        // Without any path, git would check out everything.
        if paths.is_empty() {
            return Ok(());
        }
        // libgit2 would write through a link that took a file's place, into
        // whatever it points to.
        let index = self.repo.index()?;
        for path in paths {
            let is_file = index
                .get_path(path.as_ref(), 0)
                .is_some_and(|entry| entry.mode & 0o170000 == 0o100000);
            let file = self.repo.workdir().unwrap_or(Path::new("")).join(path);
            if is_file && file.is_symlink() {
                std::fs::remove_file(file)?;
            }
        }
        let mut builder = git2::build::CheckoutBuilder::new();
        builder.force();
        builder.remove_untracked(true);
        // Take names like `[id].tsx` or `*.txt` literally.
        builder.disable_pathspec_match(true);
        for path in paths {
            builder.path(path.as_ref());
        }
        self.repo
            .checkout_index(None, Some(&mut builder))
            .context("failed to discard changes")?;
        Ok(())
    }

    /// Pushes local branch `name` under its own name to `remote`, or to its
    /// upstream's remote when that is `None`. A branch without an upstream is
    /// published: it tracks the remote it's pushed to (by default
    /// [`publish_remote`](Self::publish_remote)) from then on.
    ///
    /// An upstream of another name (after a rename, or for a branch started
    /// from `origin/main`) is never pushed to. Without a `remote` the branch
    /// then tracks what was pushed instead, or it would still count as ahead
    /// of the old one; the UI says so first. With a `remote` the upstream is
    /// kept.
    pub fn push(&self, name: &str, remote: Option<&str>) -> Result<()> {
        let branch = self
            .repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("local branch not found: {name}"))?;
        let refname = branch
            .get()
            .name()
            .context("branch reference has no name")?
            .to_string();
        let upstream = match self.upstream_name(name) {
            Some(_) => Some(self.upstream_remote(name)?),
            None => None,
        };
        let publish = upstream.is_none()
            || (remote.is_none() && self.upstream_branch(name).as_deref() != Some(name));
        let remote = match (remote, upstream) {
            (Some(remote), _) => remote.to_string(),
            (None, Some(remote)) => remote,
            (None, None) => self.publish_remote()?,
        };

        self.before_push(&remote, &refname)?;
        self.push_branch(&remote, &refname, name)?;

        if publish {
            // Written directly: `set_upstream` needs a tracking ref, which a
            // remote that fetches only some branches doesn't create.
            let mut config = self.local_config()?;
            config.set_str(&format!("branch.{name}.remote"), &remote)?;
            config.set_str(&format!("branch.{name}.merge"), &refname)?;
        }
        Ok(())
    }

    /// The remote branch local branch `name` tracks, e.g. `origin/main`.
    pub(crate) fn upstream_name(&self, name: &str) -> Option<String> {
        let branch = self.repo.find_branch(name, git2::BranchType::Local).ok()?;
        let upstream = branch.upstream().ok()?;
        upstream.name().ok().flatten().map(str::to_string)
    }

    /// The branch local branch `name` tracks, as its remote calls it
    /// (`branch.<name>.merge`).
    fn upstream_branch(&self, name: &str) -> Option<String> {
        let merge = self
            .repo
            .branch_upstream_merge(&format!("refs/heads/{name}"))
            .ok()?;
        Some(merge.as_str()?.strip_prefix("refs/heads/")?.to_string())
    }

    /// The remote local branch `name` tracks a branch of
    /// (`branch.<name>.remote`).
    pub(crate) fn upstream_remote(&self, name: &str) -> Result<String> {
        let remote = self
            .repo
            .branch_upstream_remote(&format!("refs/heads/{name}"))
            .with_context(|| format!("branch '{name}' has no remote"))?;
        let remote = remote.as_str().context("remote name is not valid UTF-8")?;
        if remote == "." {
            anyhow::bail!("branch '{name}' tracks a local branch, not one on a remote");
        }
        Ok(remote.to_string())
    }

    /// Where a new branch is published by default: `origin`, else the only
    /// remote there is.
    fn publish_remote(&self) -> Result<String> {
        let remotes = self.repo.remotes()?;
        let names: Vec<&str> = remotes.iter().flatten().collect();
        match names.as_slice() {
            [] => anyhow::bail!("There is no remote to push to. Add one first."),
            [only] => Ok(only.to_string()),
            _ if names.contains(&"origin") => Ok("origin".to_string()),
            _ => anyhow::bail!("Choose which remote to push to."),
        }
    }

    /// Pushes one `refspec` to `remote_name`. `what` completes "failed to …"
    /// in errors. Unlike a bare `Remote::push`, a ref the server refuses
    /// (e.g. a protected branch) is an error too.
    pub(crate) fn push_refspec(&self, remote_name: &str, refspec: &str, what: &str) -> Result<()> {
        self.push_refspec_if(remote_name, refspec, what, |_| Ok(()))
    }

    /// [`push_refspec`](Self::push_refspec), if `check` agrees. It gets the
    /// id the ref has on the server (`None` if it isn't there) before
    /// anything is sent; its error stops the push.
    pub(crate) fn push_refspec_if(
        &self,
        remote_name: &str,
        refspec: &str,
        what: &str,
        check: impl Fn(Option<git2::Oid>) -> std::result::Result<(), git2::Error>,
    ) -> Result<()> {
        let mut remote = self
            .repo
            .find_remote(remote_name)
            .with_context(|| format!("remote not found: {remote_name}"))?;

        let proxy = self.proxy_for(&remote, true)?;
        let rejected = std::cell::RefCell::new(None::<String>);
        let login = self.login(&proxy);
        let mut callbacks = git2::RemoteCallbacks::new();
        callbacks.credentials(|url, username, allowed| login.credentials(url, username, allowed));
        callbacks.push_update_reference(|_refname, status| {
            if let Some(message) = status {
                *rejected.borrow_mut() = Some(message.to_string());
            }
            Ok(())
        });
        // `src` is what the server has, `dst` what it gets.
        callbacks.push_negotiation(|updates| {
            let there = updates.first().map(|update| update.src());
            check(there.filter(|id| !id.is_zero()))
        });
        let mut push_options = git2::PushOptions::new();
        push_options.remote_callbacks(callbacks);
        push_options.proxy_options(proxy.options());

        let result = remote
            .push(&[refspec], Some(&mut push_options))
            .with_context(|| format!("failed to {what}"))
            .map_err(|e| proxy.explain(e));
        drop(push_options);
        login.finish(result)?;
        if let Some(message) = rejected.into_inner() {
            anyhow::bail!("{remote_name} refused to {what}: {message}");
        }
        Ok(())
    }

    /// The id `refname` has on `remote_name` right now, if it is there:
    /// starts pushing it and stops before anything is sent.
    ///
    /// Not with `git2`'s `RemoteConnection::list`, which crashes on a
    /// remote without branches.
    pub(crate) fn remote_ref(&self, remote_name: &str, refname: &str) -> Result<Option<git2::Oid>> {
        let mut remote = self
            .repo
            .find_remote(remote_name)
            .with_context(|| format!("remote not found: {remote_name}"))?;
        let proxy = self.proxy_for(&remote, true)?;
        let found = std::cell::Cell::new(None);
        let login = self.login(&proxy);
        let mut callbacks = git2::RemoteCallbacks::new();
        callbacks.credentials(|url, username, allowed| login.credentials(url, username, allowed));
        callbacks.push_negotiation(|updates| {
            found.set(updates.first().map(|update| update.src()));
            Err(git2::Error::from_str("only looking"))
        });
        let mut options = git2::PushOptions::new();
        options.remote_callbacks(callbacks);
        options.proxy_options(proxy.options());
        let result = remote.push(&[format!("{refname}:{refname}")], Some(&mut options));
        drop(options);
        let result = match (found.get(), result) {
            (Some(id), _) => Ok(Some(id).filter(|id| !id.is_zero())),
            (None, Err(e)) => {
                Err(anyhow::Error::from(e).context(format!("failed to connect to {remote_name}")))
                    .map_err(|e| proxy.explain(e))
            }
            (None, Ok(())) => Ok(None),
        };
        login.finish(result)
    }

    /// Runs `fetch` with options that sign in to `url` and use its proxy.
    pub(crate) fn with_fetch_options<T>(
        &self,
        url: &str,
        fetch: impl for<'a> FnOnce(git2::FetchOptions<'a>) -> Result<T>,
    ) -> Result<T> {
        let config = self.repo.config().ok();
        let proxy = Proxy::find(config.as_ref(), None, url)?;
        let login = self.login(&proxy);
        let mut callbacks = git2::RemoteCallbacks::new();
        callbacks.credentials(|url, username, allowed| login.credentials(url, username, allowed));
        let mut options = git2::FetchOptions::new();
        options.remote_callbacks(callbacks);
        options.proxy_options(proxy.options());
        let result = fetch(options).map_err(|e| proxy.explain(e));
        login.finish(result)
    }

    /// The commit id `rev` resolves to, or `None` if it doesn't resolve
    /// (e.g. an unborn HEAD or a branch without an upstream).
    pub fn resolve_commit(&self, rev: &str) -> Option<String> {
        self.repo
            .revparse_single(rev)
            .and_then(|obj| obj.peel_to_commit())
            .ok()
            .map(|commit| commit.id().to_string())
    }

    /// What `to` adds on top of `from`: the commits reachable from `to`
    /// but not `from`, and the files and lines changed between their merge
    /// base and `to`. With no `from`, everything reachable from `to`
    /// counts (diffed against the empty tree).
    pub fn change_stats(&self, from: Option<&str>, to: &str) -> Result<ChangeStats> {
        let to_commit = self
            .repo
            .revparse_single(to)
            .and_then(|obj| obj.peel_to_commit())
            .with_context(|| format!("cannot resolve: {to}"))?;
        let from_commit = match from {
            Some(rev) => Some(
                self.repo
                    .revparse_single(rev)
                    .and_then(|obj| obj.peel_to_commit())
                    .with_context(|| format!("cannot resolve: {rev}"))?,
            ),
            None => None,
        };

        let mut walk = self.repo.revwalk()?;
        walk.push(to_commit.id())?;
        if let Some(from_commit) = &from_commit {
            walk.hide(from_commit.id())?;
        }
        let commits = walk.count();
        if commits == 0 {
            return Ok(ChangeStats::default());
        }

        let base_tree = match &from_commit {
            Some(from_commit) => {
                let base = self
                    .repo
                    .merge_base(from_commit.id(), to_commit.id())
                    .unwrap_or(from_commit.id());
                Some(self.repo.find_commit(base)?.tree()?)
            }
            None => None,
        };
        let diff =
            self.repo
                .diff_tree_to_tree(base_tree.as_ref(), Some(&to_commit.tree()?), None)?;
        let stats = diff.stats()?;
        Ok(ChangeStats {
            commits,
            files: stats.files_changed(),
            insertions: stats.insertions(),
            deletions: stats.deletions(),
        })
    }

    /// Commit the current index with the given message, using `name`/`email`
    /// as both author and committer. Returns the new commit's id.
    pub fn commit(&self, message: &str, name: &str, email: &str) -> Result<String> {
        let mut index = self.repo.index()?;
        let tree_id = index.write_tree()?;
        let tree = self.repo.find_tree(tree_id)?;
        let signature = git2::Signature::now(name, email)?;

        let parent = self.repo.head().ok().and_then(|h| h.peel_to_commit().ok());
        let parents: Vec<&git2::Commit> = parent.iter().collect();

        let oid = self.repo.commit(
            Some("HEAD"),
            &signature,
            &signature,
            message,
            &tree,
            &parents,
        )?;

        Ok(oid.to_string())
    }

    /// Commit the current index with the given message, using the
    /// repository's configured `user.name`/`user.email` (from local or
    /// global git config) as both author and committer. Returns the new
    /// commit's id. Runs the commit hooks.
    pub fn commit_with_configured_identity(&self, message: &str) -> Result<String> {
        self.commit_index(message, Some("pre-commit"))
    }

    /// Commits the index, running the commit hooks starting with
    /// `first_hook`, or none.
    pub(crate) fn commit_index(&self, message: &str, first_hook: Option<&str>) -> Result<String> {
        let mut index = self.repo.index()?;
        let signature = self
            .repo
            .signature()
            .context("no user.name/user.email configured for this repository")?;

        if index.has_conflicts() {
            anyhow::bail!("Resolve all conflicts before committing.");
        }
        let mut tree_id = index.write_tree()?;
        let mut hooks_ran = false;
        let mut message = message.to_string();
        if let Some(first_hook) = first_hook {
            let source = match self.merge_state()?.map(|state| state.kind) {
                None | Some(MergeKind::Patch) => "message",
                Some(MergeKind::Squash) => "squash",
                Some(_) => "merge",
            };
            (tree_id, message) =
                self.before_commit(first_hook, &[source], &mut index, tree_id, &message)?;
            hooks_ran = true;
        }
        let tree = self.repo.find_tree(tree_id)?;
        // Finishing a merge: the merged branch becomes the second parent.
        let parent = self.repo.head().ok().and_then(|h| h.peel_to_commit().ok());
        let merged = self.merge_head()?;
        let parents: Vec<&git2::Commit> = parent.iter().chain(merged.iter()).collect();
        // Finishing a cherry-pick: the commit keeps its author.
        let picked = self.cherry_pick_head()?;
        let author = picked.as_ref().map(|c| c.author());

        let oid = self.new_commit(
            author.as_ref().unwrap_or(&signature),
            &signature,
            &message,
            &tree,
            &parents,
        )?;
        if hooks_ran {
            index.write()?;
        }
        self.move_head(
            parent.as_ref().map(|p| p.id()),
            oid,
            commit_action(parents.len()),
        )?;
        self.clear_merge_state()?;
        if hooks_ran {
            self.after_commit();
        }

        Ok(oid.to_string())
    }

    /// Commits only the given files, using the configured identity: the
    /// staged version of `staged`, and the working-tree version of
    /// `worktree` (which gets staged on the way; see
    /// [`GitRepo::add_to_index`]). Anything else that is staged stays
    /// staged. Runs the commit hooks. Returns the new commit's id.
    pub fn commit_selected(
        &self,
        message: &str,
        staged: &[String],
        worktree: &[String],
    ) -> Result<String> {
        let signature = self
            .repo
            .signature()
            .context("no user.name/user.email configured for this repository")?;
        let mut index = self.repo.index()?;
        if index.has_conflicts() {
            anyhow::bail!("Resolve all conflicts before committing.");
        }
        if self.merge_state()?.is_some() {
            anyhow::bail!("Finish the merge or rebase in progress first.");
        }

        let parent = self.repo.head().ok().and_then(|h| h.peel_to_commit().ok());
        let tree = self.selected_tree(&mut index, parent.as_ref(), staged, worktree)?;
        let unchanged = |tree: &git2::Tree| match &parent {
            Some(parent) => parent.tree_id() == tree.id(),
            None => tree.is_empty(),
        };
        if unchanged(&tree) {
            anyhow::bail!("The selected files have nothing to commit.");
        }
        let (tree, message) =
            self.before_commit("pre-commit", &["message"], &mut index, tree.id(), message)?;
        let tree = self.repo.find_tree(tree)?;
        if unchanged(&tree) {
            anyhow::bail!("The commit hooks left nothing to commit.");
        }

        let parents: Vec<&git2::Commit> = parent.iter().collect();
        let oid = self.new_commit(&signature, &signature, &message, &tree, &parents)?;
        index.write()?;
        self.move_head(
            parent.as_ref().map(|p| p.id()),
            oid,
            commit_action(parents.len()),
        )?;
        self.after_commit();
        Ok(oid.to_string())
    }

    /// The tree of `parent` with just the given files taken from `index`,
    /// after recording the working-tree version of `worktree` in it. The
    /// caller writes `index`.
    pub(crate) fn selected_tree(
        &self,
        index: &mut git2::Index,
        parent: Option<&git2::Commit<'_>>,
        staged: &[String],
        worktree: &[String],
    ) -> Result<git2::Tree<'_>> {
        let mut paths = staged.to_vec();
        for path in worktree {
            paths.extend(self.add_to_index(index, path)?);
        }
        let mut selected = git2::Index::new()?;
        if let Some(parent) = parent {
            selected.read_tree(&parent.tree()?)?;
        }
        for path in &paths {
            match index.get_path(Path::new(path), 0) {
                Some(entry) => selected.add(&entry)?,
                None => {
                    optional(selected.remove(Path::new(path), 0))?;
                }
            }
        }
        Ok(self.repo.find_tree(selected.write_tree_to(&self.repo)?)?)
    }

    /// Commits reachable from HEAD whose author date is in
    /// `[since, until]` (Unix seconds), with per-file line counts; plus the
    /// number of commits in `[previous_since, since)` and every author's
    /// span over all of history. An unborn HEAD gives an empty report.
    pub fn commit_stats(
        &self,
        since: i64,
        until: i64,
        previous_since: i64,
    ) -> Result<CommitStatsReport> {
        use std::collections::HashMap;

        let mut report = CommitStatsReport {
            commits: Vec::new(),
            previous_count: 0,
            authors: Vec::new(),
        };
        if self.repo.head().is_err() {
            return Ok(report);
        }

        let mut revwalk = self.repo.revwalk()?;
        revwalk.push_head()?;
        revwalk.set_sorting(git2::Sort::TIME)?;

        let mailmap = self.repo.mailmap().ok();
        let mut authors: HashMap<String, AuthorSpan> = HashMap::new();
        for oid in revwalk {
            let oid = oid?;
            let commit = self.repo.find_commit(oid)?;
            let author = Self::mapped_author(&commit, mailmap.as_ref())?;
            let seconds = author.when().seconds();
            let time = DateTime::<Utc>::from_timestamp(seconds, 0).unwrap_or_else(Utc::now);
            let name = author.name().unwrap_or("").to_string();
            let email = author.email().unwrap_or("").to_string();

            let span = authors
                .entry(email.to_lowercase())
                .or_insert_with(|| AuthorSpan {
                    name: name.clone(),
                    email: email.clone(),
                    first: time,
                    last: time,
                    commits: 0,
                });
            span.commits += 1;
            if time < span.first {
                span.first = time;
            }
            if time > span.last {
                span.last = time;
                span.name = name.clone();
            }

            if seconds >= since && seconds <= until {
                report.commits.push(CommitStat {
                    id: oid.to_string(),
                    summary: commit.summary().unwrap_or("").to_string(),
                    author: name,
                    email,
                    time,
                    offset_minutes: author.when().offset_minutes(),
                    is_merge: commit.parent_count() > 1,
                    additions: 0,
                    deletions: 0,
                    files: Vec::new(),
                });
            } else if seconds >= previous_since && seconds < since {
                report.previous_count += 1;
            }
        }

        self.count_lines(&mut report.commits)?;
        report.authors = authors.into_values().collect();
        report.authors.sort_by(|a, b| b.commits.cmp(&a.commits));
        Ok(report)
    }

    /// Fills in the line counts of `commits`, on all processor cores: a
    /// report over a long period diffs thousands of commits.
    fn count_lines(&self, commits: &mut [CommitStat]) -> Result<()> {
        /// Not worth another thread, which opens the repository anew.
        const MIN_PER_THREAD: usize = 25;

        let cores = std::thread::available_parallelism().map_or(1, |n| n.get());
        let threads = cores.min(commits.len().div_ceil(MIN_PER_THREAD));
        if threads <= 1 {
            return commits
                .iter_mut()
                .try_for_each(|commit| count_commit_lines(&self.repo, commit));
        }
        // One at a time, as some commits take far longer than others.
        let path = self.repo.path().to_path_buf();
        let queue = Mutex::new(commits.iter_mut());
        let next = || queue.lock().unwrap_or_else(|e| e.into_inner()).next();
        std::thread::scope(|scope| {
            let workers: Vec<_> = (0..threads)
                .map(|_| {
                    scope.spawn(|| -> Result<()> {
                        let repo = Repository::open(&path)?;
                        while let Some(commit) = next() {
                            count_commit_lines(&repo, commit)?;
                        }
                        Ok(())
                    })
                })
                .collect();
            workers.into_iter().try_for_each(|worker| {
                worker
                    .join()
                    .unwrap_or_else(|_| Err(anyhow::anyhow!("counting lines failed")))
            })
        })
    }

    /// Who last changed each line of `rel_path` (relative to the repo root,
    /// `/`-separated). With `contents`, blames that text instead of the
    /// committed file, so uncommitted edits show as uncommitted lines and
    /// the line numbers match what the editor shows.
    pub fn blame(&self, rel_path: &str, contents: Option<&str>) -> Result<Vec<BlameHunk>> {
        let line_count = |text: &str| text.lines().count().max(1);
        let uncommitted = |lines: usize| BlameHunk {
            start_line: 1,
            lines,
            commit_id: None,
            author: String::new(),
            email: String::new(),
            time: None,
            summary: String::new(),
        };

        // A new file (or an empty repository) has no history to blame.
        let tracked = self
            .repo
            .head()
            .ok()
            .and_then(|head| head.peel_to_tree().ok())
            .is_some_and(|tree| tree.get_path(Path::new(rel_path)).is_ok());
        if !tracked {
            let lines = match contents {
                Some(text) => line_count(text),
                None => {
                    let workdir = self.repo.workdir().context("bare repository")?;
                    line_count(&std::fs::read_to_string(workdir.join(rel_path))?)
                }
            };
            return Ok(vec![uncommitted(lines)]);
        }

        // libgit2 can take minutes on files with a long history.
        let ranges = match self.blame_with_git(rel_path, contents) {
            Ok(ranges) => ranges,
            Err(err) => {
                log::warn!("git blame can't be used, blaming with libgit2: {err:#}");
                self.blame_with_libgit2(rel_path, contents)?
            }
        };

        // Author and summary come from the commit itself, not the hunk: after
        // `blame_buffer`, split hunks can carry no signature at all (git2
        // then dereferences a null pointer).
        let mailmap = self.repo.mailmap().ok();
        type CommitInfoParts = (String, String, Option<DateTime<Utc>>, String);
        let mut commits = std::collections::HashMap::<git2::Oid, CommitInfoParts>::new();
        let mut hunks = Vec::with_capacity(ranges.len());
        for BlameRange {
            id,
            start_line,
            lines,
        } in ranges
        {
            if id.is_zero() {
                hunks.push(BlameHunk {
                    start_line,
                    lines,
                    ..uncommitted(lines)
                });
                continue;
            }
            let (author, email, time, summary) = commits
                .entry(id)
                .or_insert_with(|| {
                    let Ok(commit) = self.repo.find_commit(id) else {
                        return Default::default();
                    };
                    let summary = commit.summary().unwrap_or_default().to_string();
                    match Self::mapped_author(&commit, mailmap.as_ref()) {
                        Ok(sig) => (
                            sig.name().unwrap_or_default().to_string(),
                            sig.email().unwrap_or_default().to_string(),
                            DateTime::<Utc>::from_timestamp(sig.when().seconds(), 0),
                            summary,
                        ),
                        Err(_) => (String::new(), String::new(), None, summary),
                    }
                })
                .clone();
            hunks.push(BlameHunk {
                start_line,
                lines,
                commit_id: Some(id.to_string()),
                author,
                email,
                time,
                summary,
            });
        }
        Ok(hunks)
    }

    /// Blames with the user's `git`; fails if it isn't installed.
    fn blame_with_git(&self, rel_path: &str, contents: Option<&str>) -> Result<Vec<BlameRange>> {
        use std::io::{ErrorKind, Write};
        use std::process::Stdio;

        if !crate::credentials::git_is_installed() {
            anyhow::bail!("git is not installed");
        }
        let workdir = self.repo.workdir().context("bare repository")?;
        let mut command = crate::credentials::git(workdir);
        // Don't start a program of the repository's for a mere look at it.
        command.args(["-c", "core.fsmonitor=false"]).args([
            "blame",
            "--porcelain",
            "--no-textconv",
        ]);
        match contents {
            Some(_) => command.args(["--contents", "-"]).stdin(Stdio::piped()),
            None => command.arg("HEAD").stdin(Stdio::null()),
        };
        let mut child = command
            .args(["--", rel_path])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        // git reads all of it before it prints anything.
        if let (Some(mut stdin), Some(text)) = (child.stdin.take(), contents) {
            match stdin.write_all(text.as_bytes()) {
                // It gave up early; its exit status and message say why.
                Err(e) if e.kind() != ErrorKind::BrokenPipe => return Err(e.into()),
                _ => {}
            }
        }
        let output = child.wait_with_output()?;
        if !output.status.success() {
            anyhow::bail!("{}", String::from_utf8_lossy(&output.stderr).trim());
        }
        parse_blame(&output.stdout)
    }

    fn blame_with_libgit2(
        &self,
        rel_path: &str,
        contents: Option<&str>,
    ) -> Result<Vec<BlameRange>> {
        let mut options = git2::BlameOptions::new();
        options.use_mailmap(true);
        let blame = self
            .repo
            .blame_file(Path::new(rel_path), Some(&mut options))
            .with_context(|| format!("failed to blame {rel_path}"))?;
        let blame = match contents {
            Some(text) => blame.blame_buffer(text.as_bytes())?,
            None => blame,
        };
        let ranges = blame.iter().map(|hunk| BlameRange {
            id: hunk.final_commit_id(),
            start_line: hunk.final_start_line(),
            lines: hunk.lines_in_hunk(),
        });
        Ok(ranges.collect())
    }

    /// A commit's author with the repository's `.mailmap` applied (so one
    /// person's old names and emails count as one author).
    fn mapped_author(
        commit: &git2::Commit,
        mailmap: Option<&git2::Mailmap>,
    ) -> Result<git2::Signature<'static>> {
        Ok(match mailmap {
            Some(mailmap) => commit.author_with_mailmap(mailmap)?,
            None => commit.author().to_owned(),
        })
    }

    /// Every local branch's last commit and how it compares with the base
    /// branch (`main`, else `master`, else the current branch).
    pub fn branch_report(&self) -> Result<BranchReport> {
        let head_name = self
            .repo
            .head()
            .ok()
            .filter(|h| h.is_branch())
            .and_then(|h| h.shorthand().map(str::to_string));

        let base = ["main", "master"]
            .into_iter()
            .map(str::to_string)
            .find(|name| self.repo.find_branch(name, git2::BranchType::Local).is_ok())
            .or_else(|| head_name.clone());
        let base_tip = match &base {
            Some(name) => self
                .repo
                .find_branch(name, git2::BranchType::Local)?
                .get()
                .target(),
            None => None,
        };

        let mailmap = self.repo.mailmap().ok();
        let mut branches = Vec::new();
        for entry in self.repo.branches(Some(git2::BranchType::Local))? {
            let (branch, _) = entry?;
            let Some(name) = branch.name()?.map(str::to_string) else {
                continue;
            };
            let Some(tip) = branch.get().target() else {
                continue;
            };
            let commit = self.repo.find_commit(tip)?;
            let author = Self::mapped_author(&commit, mailmap.as_ref())?;

            let is_base = base.as_deref() == Some(name.as_str());
            let (ahead, behind, merged) = match base_tip {
                Some(base_tip) if !is_base => {
                    let (ahead, behind) = self.repo.graph_ahead_behind(tip, base_tip)?;
                    (ahead, behind, ahead == 0)
                }
                _ => (0, 0, false),
            };

            branches.push(BranchStat {
                is_head: head_name.as_deref() == Some(name.as_str()),
                name,
                last_commit_time: DateTime::<Utc>::from_timestamp(author.when().seconds(), 0)
                    .unwrap_or_else(Utc::now),
                last_author: author.name().unwrap_or("").to_string(),
                last_email: author.email().unwrap_or("").to_string(),
                ahead,
                behind,
                merged,
            });
        }
        branches.sort_by(|a, b| b.last_commit_time.cmp(&a.last_commit_time));

        Ok(BranchReport { base, branches })
    }

    /// Lists this repository's configured remotes (name and fetch URL).
    pub fn remotes(&self) -> Result<Vec<RemoteInfo>> {
        let names = self.repo.remotes()?;
        let mut remotes = Vec::new();
        for name in names.iter().flatten() {
            let remote = self.repo.find_remote(name)?;
            remotes.push(RemoteInfo {
                name: name.to_string(),
                url: remote.url().unwrap_or_default().to_string(),
            });
        }
        Ok(remotes)
    }

    /// Adds a new remote `name` pointing at `url`.
    pub fn add_remote(&self, name: &str, url: &str) -> Result<()> {
        self.repo.remote(name, url)?;
        Ok(())
    }

    /// Changes the fetch (and push) URL of existing remote `name`.
    pub fn set_remote_url(&self, name: &str, url: &str) -> Result<()> {
        self.repo.remote_set_url(name, url)?;
        self.repo.remote_set_pushurl(name, Some(url))?;
        Ok(())
    }

    /// Renames remote `name` to `new_name`, with its remote-tracking branches
    /// and everything in the repository's config that refers to it, like
    /// `git remote rename`.
    pub fn rename_remote(&self, name: &str, new_name: &str) -> Result<()> {
        self.repo.remote_rename(name, new_name)?;

        // libgit2 leaves the rest to us: fetch refspecs other than the
        // default one (e.g. of a single-branch clone) ...
        let old_refs = format!(":refs/remotes/{name}/");
        let new_refs = format!(":refs/remotes/{new_name}/");
        let remote = self.repo.find_remote(new_name)?;
        let refspecs: Vec<String> = remote
            .fetch_refspecs()?
            .iter()
            .flatten()
            .map(str::to_string)
            .collect();
        let mut config = self.local_config()?;
        if refspecs.iter().any(|spec| spec.contains(&old_refs)) {
            let key = format!("remote.{new_name}.fetch");
            config.remove_multivar(&key, ".*")?;
            for spec in &refspecs {
                // Matches no existing value, so it's added.
                config.set_multivar(&key, "^$", &spec.replace(&old_refs, &new_refs))?;
            }
        }

        // ... and the settings for pushing somewhere else than the upstream.
        let mut push_keys = Vec::new();
        config
            .entries(Some(r"^(branch\..+\.pushremote|remote\.pushdefault)$"))?
            .for_each(|entry| {
                if let (Some(key), Some(value)) = (entry.name(), entry.value()) {
                    if value == name {
                        push_keys.push(key.to_string());
                    }
                }
            })?;
        for key in push_keys {
            config.set_str(&key, new_name)?;
        }
        Ok(())
    }

    /// Removes remote `name`.
    pub fn remove_remote(&self, name: &str) -> Result<()> {
        self.repo.remote_delete(name)?;
        Ok(())
    }

    /// This repository's own proxy setting (`http.proxy` in `.git/config`),
    /// or the one of its `remote` alone (`remote.<name>.proxy`).
    pub fn proxy(&self, remote: Option<&str>) -> Result<RepoProxy> {
        let config = self.local_config()?;
        let (mode, url) = match optional(config.get_string(&self.proxy_key(remote)?))? {
            None => (ProxyMode::Inherit, None),
            Some(url) if url.is_empty() => (ProxyMode::None, None),
            Some(url) => (ProxyMode::Custom, Some(url)),
        };
        Ok(RepoProxy { mode, url })
    }

    /// Changes this repository's own proxy setting, or the one of its
    /// `remote` alone. `url` is only used with [`ProxyMode::Custom`].
    pub fn set_proxy(&self, remote: Option<&str>, mode: ProxyMode, url: &str) -> Result<()> {
        let key = self.proxy_key(remote)?;
        let value = match mode {
            ProxyMode::Inherit => None,
            ProxyMode::None => Some(String::new()),
            ProxyMode::Custom => Some(normalize_proxy_url(url)?),
        };
        write_proxy(&mut self.local_config()?, &key, value.as_deref())
    }

    fn proxy_key(&self, remote: Option<&str>) -> Result<String> {
        let Some(name) = remote else {
            return Ok(PROXY_KEY.to_string());
        };
        self.repo.find_remote(name)?;
        Ok(format!("remote.{name}.proxy"))
    }

    /// The proxy to fetch from or `push` to `remote` with.
    fn proxy_for(&self, remote: &git2::Remote, push: bool) -> Result<Proxy> {
        let url = remote.pushurl().filter(|_| push).or(remote.url());
        let config = self.repo.config().ok();
        Proxy::find(config.as_ref(), remote.name(), url.unwrap_or_default())
    }

    pub(crate) fn local_config(&self) -> Result<git2::Config> {
        Ok(self.repo.config()?.open_level(git2::ConfigLevel::Local)?)
    }
}

/// The refspecs of `remote` that say where fetched refs are stored, so not
/// excluding ones (`^refs/heads/x`) or ones without a destination.
fn fetch_refspecs<'a>(remote: &'a git2::Remote) -> impl Iterator<Item = git2::Refspec<'a>> {
    remote.refspecs().filter(|spec| {
        spec.direction() == git2::Direction::Fetch
            && spec
                .str()
                .is_some_and(|text| !text.starts_with('^') && text.contains(':'))
    })
}

/// The proxy used by repositories without one of their own (`http.proxy` in
/// git's global config), or `None` when there is none.
pub fn global_proxy() -> Result<Option<String>> {
    let config = git2::Config::open_default()?;
    Ok(optional(config.get_string(PROXY_KEY))?.filter(|url| !url.is_empty()))
}

/// Sets the global proxy; an empty `url` removes it.
pub fn set_global_proxy(url: &str) -> Result<()> {
    let mut config = git2::Config::open_default()?;
    if !url.trim().is_empty() {
        return write_proxy(&mut config, PROXY_KEY, Some(&normalize_proxy_url(url)?));
    }
    write_proxy(&mut config, PROXY_KEY, None)?;
    if global_proxy()?.is_some() {
        // Still set by a lower level, e.g. the system config: override it.
        write_proxy(&mut config, PROXY_KEY, Some(""))?;
    }
    Ok(())
}

/// How git calls a commit with that many parents in the reflog.
fn commit_action(parents: usize) -> &'static str {
    match parents {
        0 => "commit (initial)",
        1 => "commit",
        _ => "commit (merge)",
    }
}

/// Turns a missing config key into `None`.
pub(crate) fn optional<T>(result: std::result::Result<T, git2::Error>) -> Result<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(e) if e.code() == git2::ErrorCode::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

/// Replaces the proxy setting `key` in `config`, or removes it when `value`
/// is `None`.
fn write_proxy(config: &mut git2::Config, key: &str, value: Option<&str>) -> Result<()> {
    // The key may be listed more than once, which `remove` and `set_str`
    // refuse.
    optional(config.remove_multivar(key, ".*"))?;
    if let Some(value) = value {
        config.set_str(key, value)?;
    }
    Ok(())
}

/// Checks a proxy address typed by the user, adding `http://` when it has no
/// scheme. Errors never repeat the address, as it may hold a password.
fn normalize_proxy_url(url: &str) -> Result<String> {
    let url = url.trim();
    let (scheme, rest) = url.split_once("://").unwrap_or(("http", url));
    let scheme = scheme.to_ascii_lowercase();
    if !(scheme == "http" || scheme == "https" || is_socks_scheme(&scheme)) {
        anyhow::bail!("only http://, https:// and socks5:// proxies are supported");
    }
    let authority = rest.split('/').next().unwrap_or_default();
    let host = authority.rsplit('@').next().unwrap_or_default();
    if host.is_empty() || host.starts_with(':') || rest.contains(char::is_whitespace) {
        anyhow::bail!("invalid proxy address");
    }
    let url = format!("{scheme}://{rest}");
    if is_socks_scheme(&scheme) && SocksProxy::parse(&url).is_none() {
        anyhow::bail!("invalid proxy address");
    }
    Ok(url)
}

/// The proxy for one git operation. libgit2 uses none by default.
///
/// Outside Windows, libgit2 connects to plain `http://` remotes directly
/// whatever the proxy; only `https://` ones go through it.
pub(crate) struct Proxy {
    /// Set for a SOCKS proxy; libgit2 finds and uses other ones by itself.
    bridge: Option<SocksBridge>,
}

impl Proxy {
    /// The proxy to reach `url`, the address of `remote` (`None` for a
    /// clone).
    pub(crate) fn find(
        config: Option<&git2::Config>,
        remote: Option<&str>,
        url: &str,
    ) -> Result<Self> {
        let bridge = match configured_proxy(config, remote, url) {
            Some(proxy) if is_socks_url(&proxy) => {
                let proxy = SocksProxy::parse(&proxy).context("invalid SOCKS proxy address")?;
                Some(SocksBridge::start(proxy).context("failed to use the SOCKS proxy")?)
            }
            _ => None,
        };
        Ok(Self { bridge })
    }

    /// The HTTP address of a SOCKS proxy, for programs that only know HTTP
    /// ones. It works until this is dropped.
    pub(crate) fn bridge_url(&self) -> Option<String> {
        self.bridge.as_ref().map(SocksBridge::url)
    }

    fn options<'a>(&self) -> git2::ProxyOptions<'a> {
        let mut options = git2::ProxyOptions::new();
        match &self.bridge {
            Some(bridge) => options.url(&bridge.url()),
            None => options.auto(),
        };
        options
    }

    /// Puts the SOCKS proxy's own error, if any, in front of `error`.
    pub(crate) fn explain(&self, error: anyhow::Error) -> anyhow::Error {
        match self.bridge.as_ref().and_then(SocksBridge::error) {
            Some(message) => error.context(message),
            None => error,
        }
    }
}

fn is_socks_url(url: &str) -> bool {
    url.split_once("://")
        .is_some_and(|(scheme, _)| is_socks_scheme(scheme))
}

/// The proxy setting that applies to `url`, looked up in the same places
/// and order as libgit2: `remote.<name>.proxy`, `http.<url>.proxy` (the
/// longest match), `http.proxy`, then the environment.
pub(crate) fn configured_proxy(
    config: Option<&git2::Config>,
    remote: Option<&str>,
    url: &str,
) -> Option<String> {
    let get = |key: &str| config.and_then(|config| config.get_string(key).ok());
    if let Some(proxy) = remote.and_then(|name| get(&format!("remote.{name}.proxy"))) {
        return Some(proxy);
    }

    let (scheme, rest) = url.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let (authority, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let address = authority.rsplit('@').next().unwrap_or_default();
    let mut path = path.to_string();
    loop {
        if let Some(proxy) = get(&format!("http.{scheme}://{address}{path}.proxy")) {
            return Some(proxy);
        }
        if path.is_empty() {
            break;
        }
        if path.ends_with('/') {
            path.pop();
        } else {
            path.truncate(path.rfind('/').map_or(0, |slash| slash + 1));
        }
    }
    if let Some(proxy) = get(PROXY_KEY) {
        return Some(proxy);
    }

    let env = |name: &str| {
        std::env::var(name)
            .or_else(|_| std::env::var(name.to_uppercase()))
            .ok()
    };
    let proxy = env(&format!("{scheme}_proxy"))?;
    let host = address.split(':').next().unwrap_or_default();
    let bypassed = env("no_proxy").unwrap_or_default().split(',').any(|entry| {
        let entry = entry.trim().trim_start_matches('.');
        entry == "*"
            || (!entry.is_empty() && (host == entry || host.ends_with(&format!(".{entry}"))))
    });
    (!bypassed).then_some(proxy)
}

/// Reads the `user.name`/`user.email` identity from git's global config
/// (`~/.gitconfig` or equivalent), not tied to any specific repository.
pub fn global_identity() -> Result<GlobalIdentity> {
    let config = git2::Config::open_default()?;
    Ok(GlobalIdentity {
        name: config.get_string("user.name").ok(),
        email: config.get_string("user.email").ok(),
    })
}

/// Writes `name`/`email` into git's global config. Either may be empty to
/// leave that field unset (removed from the global config if present).
pub fn set_global_identity(name: &str, email: &str) -> Result<()> {
    let mut config = git2::Config::open_default()?;
    if name.is_empty() {
        let _ = config.remove("user.name");
    } else {
        config.set_str("user.name", name)?;
    }
    if email.is_empty() {
        let _ = config.remove("user.email");
    } else {
        config.set_str("user.email", email)?;
    }
    Ok(())
}

/// Runs the configured `credential.helper` to obtain a
/// username/password for an HTTPS remote, the same protocol `git` itself
/// uses to talk to a helper (`<cmd> get`, `key=value` lines on stdin,
/// `username=`/`password=` lines read back from stdout). Only for when
/// `git credential` can't be run, see [`crate::credentials`].
///
/// Unlike `git2::Cred::credential_helper`, the helper process is spawned
/// with `CREATE_NO_WINDOW` so it doesn't flash a console window in this
/// GUI app, which has no console of its own.
#[cfg(windows)]
pub(crate) fn windows_credential_helper(
    config: &git2::Config,
    url: &str,
    username_from_url: Option<&str>,
) -> Option<(String, String)> {
    use std::io::Write;
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let helper = config.get_string("credential.helper").ok()?;
    if helper.trim().is_empty() {
        return None;
    }

    let command_line = if let Some(script) = helper.strip_prefix('!') {
        script.to_string()
    } else if helper.contains('/') || helper.contains('\\') {
        helper
    } else {
        format!("git credential-{helper}")
    };

    let mut parts = command_line.split_whitespace();
    let program = parts.next()?;
    let mut child = Command::new(program)
        .args(parts)
        .arg("get")
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .ok()?;

    {
        let stdin = child.stdin.as_mut()?;
        if let Some(rest) = url.split("://").nth(1) {
            let protocol = url.split("://").next().unwrap_or("https");
            let host = rest.split('/').next().unwrap_or_default();
            writeln!(stdin, "protocol={protocol}").ok()?;
            writeln!(stdin, "host={host}").ok()?;
        }
        if let Some(username) = username_from_url {
            writeln!(stdin, "username={username}").ok()?;
        }
        writeln!(stdin).ok()?;
    }

    let output = child.wait_with_output().ok()?;
    if !output.status.success() {
        return None;
    }

    let mut username = username_from_url.map(str::to_string);
    let mut password = None;
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        if let Some(value) = line.strip_prefix("username=") {
            username = Some(value.to_string());
        } else if let Some(value) = line.strip_prefix("password=") {
            password = Some(value.to_string());
        }
    }

    match (username, password) {
        (Some(u), Some(p)) => Some((u, p)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn write_file(dir: &Path, name: &str, contents: &str) {
        fs::write(dir.join(name), contents).unwrap();
    }

    #[test]
    fn blame_reports_commits_and_uncommitted_lines() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one\ntwo\n");
        repo.stage("a.txt").unwrap();
        let first = repo.commit("first", "Alice", "alice@example.com").unwrap();
        write_file(dir.path(), "a.txt", "one\ntwo\nthree\n");
        repo.stage("a.txt").unwrap();
        let second = repo.commit("add three", "Bob", "bob@example.com").unwrap();

        let hunks = repo.blame("a.txt", None).unwrap();
        assert_eq!(hunks.len(), 2);
        assert_eq!(hunks[0].start_line, 1);
        assert_eq!(hunks[0].lines, 2);
        assert_eq!(hunks[0].commit_id.as_deref(), Some(first.as_str()));
        assert_eq!(hunks[0].author, "Alice");
        assert_eq!(hunks[0].summary, "first");
        assert_eq!(hunks[1].start_line, 3);
        assert_eq!(hunks[1].commit_id.as_deref(), Some(second.as_str()));

        // Unsaved/uncommitted edits: a new first line shifts the rest down.
        let hunks = repo
            .blame("a.txt", Some("zero\none\ntwo\nthree\n"))
            .unwrap();
        assert_eq!(hunks[0].start_line, 1);
        assert_eq!(hunks[0].commit_id, None);
        let line3 = hunks
            .iter()
            .find(|h| h.start_line <= 3 && 3 < h.start_line + h.lines)
            .unwrap();
        assert_eq!(line3.author, "Alice");

        // A line inserted in the middle splits a committed hunk; the split
        // parts must still report their commit (this used to crash).
        let hunks = repo
            .blame("a.txt", Some("one\ninserted\ntwo\nthree\n"))
            .unwrap();
        let authors: Vec<_> = hunks.iter().map(|h| h.author.as_str()).collect();
        assert_eq!(authors, vec!["Alice", "", "Alice", "Bob"]);

        // Untracked file: all uncommitted.
        write_file(dir.path(), "new.txt", "x\ny\n");
        let hunks = repo.blame("new.txt", None).unwrap();
        assert_eq!(hunks.len(), 1);
        assert_eq!(hunks[0].lines, 2);
        assert_eq!(hunks[0].commit_id, None);
    }

    #[test]
    fn branch_counts_follow_new_commits() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        repo.repo.set_head("refs/heads/main").unwrap();
        repo.commit("1", "A", "a@example.com").unwrap();
        let first = repo.repo.refname_to_id("HEAD").unwrap();
        let first = repo.repo.find_commit(first).unwrap();
        repo.repo.branch("topic", &first, false).unwrap();
        let topic = || {
            // Opened anew each time, as the app does.
            let branches = GitRepo::open(dir.path()).unwrap().branches().unwrap();
            let topic = branches.into_iter().find(|b| b.name == "topic").unwrap();
            (topic.base_ahead, topic.base_behind, topic.merged_into)
        };
        assert_eq!(topic(), (0, 0, None));
        repo.commit("2", "A", "a@example.com").unwrap();
        assert_eq!((topic().0, topic().1), (0, 1));

        repo.checkout_branch("topic").unwrap();
        repo.commit("3", "A", "a@example.com").unwrap();
        assert_eq!(topic(), (1, 1, None));
        repo.commit("4", "A", "a@example.com").unwrap();
        assert_eq!(topic(), (2, 1, None));

        // The base gets all of it.
        let tip = repo.repo.refname_to_id("refs/heads/topic").unwrap();
        repo.repo
            .reference("refs/heads/main", tip, true, "")
            .unwrap();
        assert_eq!(topic(), (0, 0, None));
        repo.checkout_branch("main").unwrap();
        repo.commit("5", "A", "a@example.com").unwrap();
        assert_eq!(topic(), (0, 1, Some("main".to_string())));
    }

    #[test]
    fn blame_with_git_and_libgit2_agree() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        // The second line looks like the start of a range.
        let fake = format!("{} 1 1 1", "a".repeat(40));
        let versions = [
            format!("one\n{fake}\nthree\n"),
            format!("one\n{fake}\nthree\nfour\n"),
            format!("zero\none\n{fake}\nthree\nfour\n"),
        ];
        fs::create_dir(dir.path().join("sub dir")).unwrap();
        for text in &versions {
            write_file(dir.path(), "sub dir/é.txt", text);
            repo.stage("sub dir/é.txt").unwrap();
            repo.commit(text, "Alice", "alice@example.com").unwrap();
        }
        // Unsaved in the editor, and saved but not committed.
        let edited = format!("zero\none\nnew\n{fake}\nthree\nfour\nlast");
        write_file(dir.path(), "sub dir/é.txt", "something else\n");

        for contents in [None, Some(edited.as_str())] {
            let with_git = repo.blame_with_git("sub dir/é.txt", contents).unwrap();
            let with_libgit2 = repo.blame_with_libgit2("sub dir/é.txt", contents).unwrap();
            assert_eq!(with_git, with_libgit2);
            let lines: usize = with_git.iter().map(|range| range.lines).sum();
            assert_eq!(lines, if contents.is_some() { 7 } else { 5 });
        }
        // Then `blame` turns to libgit2.
        assert!(repo.blame_with_git("missing.txt", None).is_err());
        assert!(repo.blame_with_git("missing.txt", Some("x")).is_err());
    }

    #[test]
    fn init_stage_and_commit() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "hello.txt", "hello world");

        let status = repo.status().unwrap();
        assert_eq!(status.len(), 1);
        assert_eq!(status[0].path, "hello.txt");
        assert_eq!(status[0].unstaged, Some(FileStatus::New));

        repo.stage("hello.txt").unwrap();
        let status = repo.status().unwrap();
        assert_eq!(status[0].staged, Some(FileStatus::New));

        let commit_id = repo
            .commit("initial commit", "Test User", "test@example.com")
            .unwrap();
        assert!(!commit_id.is_empty());

        let log = repo.log(10).unwrap();
        assert_eq!(log.len(), 1);
        assert_eq!(log[0].summary, "initial commit");

        assert!(repo.status().unwrap().is_empty());
    }

    #[test]
    fn unstage_reverts_index_only() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("add a.txt", "Test User", "test@example.com")
            .unwrap();

        write_file(dir.path(), "a.txt", "two");
        repo.stage("a.txt").unwrap();
        repo.unstage("a.txt").unwrap();

        let status = repo.status().unwrap();
        assert_eq!(status[0].staged, None);
        assert_eq!(status[0].unstaged, Some(FileStatus::Modified));
    }

    #[test]
    fn change_stats_counts_commits_files_and_lines() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one\ntwo\n");
        repo.stage("a.txt").unwrap();
        let first = repo
            .commit("init", "Test User", "test@example.com")
            .unwrap();

        let stats = repo.change_stats(None, &first).unwrap();
        assert_eq!(
            stats,
            ChangeStats {
                commits: 1,
                files: 1,
                insertions: 2,
                deletions: 0
            }
        );

        write_file(dir.path(), "a.txt", "one\nthree\n");
        write_file(dir.path(), "b.txt", "new\n");
        repo.stage("a.txt").unwrap();
        repo.stage("b.txt").unwrap();
        repo.commit("second", "Test User", "test@example.com")
            .unwrap();
        write_file(dir.path(), "c.txt", "c\n");
        repo.stage("c.txt").unwrap();
        let third = repo
            .commit("third", "Test User", "test@example.com")
            .unwrap();

        let stats = repo.change_stats(Some(&first), "HEAD").unwrap();
        assert_eq!(
            stats,
            ChangeStats {
                commits: 2,
                files: 3,
                insertions: 3,
                deletions: 1
            }
        );
        assert_eq!(repo.resolve_commit("HEAD"), Some(third.clone()));
        assert_eq!(
            repo.change_stats(Some(&third), &third).unwrap(),
            ChangeStats::default()
        );
    }

    #[test]
    fn resolve_commit_on_unborn_head_is_none() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        assert_eq!(repo.resolve_commit("HEAD"), None);
    }

    #[test]
    fn commit_diff_reports_added_lines() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one\ntwo\n");
        repo.stage("a.txt").unwrap();
        let first = repo
            .commit("init", "Test User", "test@example.com")
            .unwrap();

        let diff = repo.commit_diff(&first).unwrap();
        assert_eq!(diff.len(), 1);
        assert_eq!(diff[0].path, "a.txt");
        assert_eq!(diff[0].status, FileStatus::New);
        assert_eq!(diff[0].additions, 2);
        assert_eq!(diff[0].deletions, 0);

        write_file(dir.path(), "a.txt", "one\ntwo\nthree\n");
        repo.stage("a.txt").unwrap();
        let second = repo
            .commit("add line", "Test User", "test@example.com")
            .unwrap();

        let diff = repo.commit_diff(&second).unwrap();
        assert_eq!(diff.len(), 1);
        assert_eq!(diff[0].status, FileStatus::Modified);
        assert_eq!(diff[0].additions, 1);
        assert_eq!(diff[0].deletions, 0);
    }

    #[test]
    fn large_diffs_leave_out_patches_until_asked() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let large = "a line of text\n".repeat(MAX_PATCHES / 15);
        write_file(dir.path(), "a.txt", "one\n");
        write_file(dir.path(), "b[1].txt", &large);
        write_file(dir.path(), "c.txt", "two\n");
        for file in ["a.txt", "b[1].txt", "c.txt"] {
            repo.stage(file).unwrap();
        }
        let id = repo.commit("add", "A", "a@example.com").unwrap();

        let files = repo.commit_diff(&id).unwrap();
        let shown: Vec<_> = files.iter().map(|f| f.patch.as_deref()).collect();
        assert_eq!(
            shown,
            [
                Some("@@ -0,0 +1 @@\n+one\n"),
                None,
                Some("@@ -0,0 +1 @@\n+two\n")
            ]
        );
        assert_eq!(files[1].additions, MAX_PATCHES / 15);

        let patch = repo.commit_file_patch(&id, &id, "b[1].txt").unwrap();
        assert_eq!(patch.lines().count(), 1 + MAX_PATCHES / 15);
        assert!(patch.starts_with(&format!(
            "@@ -0,0 +1,{} @@\n+a line of text\n+a",
            MAX_PATCHES / 15
        )));
        assert!(repo.commit_file_patch(&id, &id, "missing.txt").is_err());
    }

    #[test]
    fn commit_patches_have_hunk_headers() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let mut lines: Vec<String> = (1..=30).map(|i| i.to_string()).collect();
        write_file(dir.path(), "a.txt", &(lines.join("\n") + "\n"));
        repo.stage("a.txt").unwrap();
        repo.commit("add", "A", "a@example.com").unwrap();
        lines[1] = "two".into();
        lines[27] = "x".into();
        write_file(dir.path(), "a.txt", &(lines.join("\n") + "\n"));
        repo.stage("a.txt").unwrap();
        let id = repo.commit("change", "A", "a@example.com").unwrap();

        let files = repo.commit_diff(&id).unwrap();
        let patch = files[0].patch.as_deref().unwrap();
        let headers: Vec<_> = patch.lines().filter(|l| l.starts_with("@@")).collect();
        assert_eq!(headers.len(), 2);
        assert!(headers[0].starts_with("@@ -1,5 +1,5 @@"));
        assert!(headers[1].starts_with("@@ -25,6 +25,6 @@"));
        assert_eq!((files[0].additions, files[0].deletions), (2, 2));
    }

    #[test]
    fn commit_stats_count_the_same_on_several_threads() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        for i in 1..=120 {
            write_file(dir.path(), "a.txt", &"x\n".repeat(i * i));
            repo.stage("a.txt").unwrap();
            repo.commit(&i.to_string(), "A", "a@example.com").unwrap();
        }
        let report = repo.commit_stats(0, i64::MAX, 0).unwrap();
        assert_eq!(report.commits.len(), 120);
        for commit in &report.commits {
            let i: usize = commit.summary.parse().unwrap();
            assert_eq!(commit.additions, i * i - (i - 1) * (i - 1));
            assert_eq!(commit.files.len(), 1);
        }
    }

    #[test]
    fn commit_range_diff_shows_net_change() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let commit = |message: &str| {
            repo.commit(message, "Test User", "test@example.com")
                .unwrap()
        };

        write_file(dir.path(), "a.txt", "one\n");
        repo.stage("a.txt").unwrap();
        commit("init");

        write_file(dir.path(), "a.txt", "one\ntwo\n");
        write_file(dir.path(), "tmp.txt", "scratch\n");
        repo.stage("a.txt").unwrap();
        repo.stage("tmp.txt").unwrap();
        let second = commit("add line and scratch file");

        fs::remove_file(dir.path().join("tmp.txt")).unwrap();
        write_file(dir.path(), "b.txt", "new\n");
        let mut index = repo.repo.index().unwrap();
        index.remove_path(Path::new("tmp.txt")).unwrap();
        index.write().unwrap();
        repo.stage("b.txt").unwrap();
        let third = commit("drop scratch file, add b");

        let diff = repo.commit_range_diff(&second, &third).unwrap();
        let mut paths: Vec<_> = diff.iter().map(|f| f.path.as_str()).collect();
        paths.sort();
        // tmp.txt was added and removed within the range.
        assert_eq!(paths, ["a.txt", "b.txt"]);
        let a = diff.iter().find(|f| f.path == "a.txt").unwrap();
        assert_eq!(a.status, FileStatus::Modified);
        assert_eq!((a.additions, a.deletions), (1, 0));

        // A single-commit range matches commit_diff.
        let single = repo.commit_range_diff(&third, &third).unwrap();
        assert_eq!(single.len(), repo.commit_diff(&third).unwrap().len());
    }

    #[test]
    fn log_includes_parent_ids() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        let first = repo
            .commit("init", "Test User", "test@example.com")
            .unwrap();

        write_file(dir.path(), "a.txt", "two");
        repo.stage("a.txt").unwrap();
        repo.commit("second", "Test User", "test@example.com")
            .unwrap();

        let log = repo.log(10).unwrap();
        assert_eq!(log.len(), 2);
        assert!(log[0].parent_ids.contains(&first));
        assert!(log[1].parent_ids.is_empty());
    }

    #[test]
    fn branches_lists_head() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        let branches = repo.branches().unwrap();
        assert_eq!(branches.len(), 1);
        assert!(branches[0].is_head);
        assert!(!branches[0].is_remote);
    }

    #[test]
    fn create_and_checkout_local_branch() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        repo.create_branch("feature", None).unwrap();
        repo.checkout_branch("feature").unwrap();

        let branches = repo.branches().unwrap();
        let feature = branches.iter().find(|b| b.name == "feature").unwrap();
        assert!(feature.is_head);
    }

    #[test]
    fn delete_local_branch() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        repo.create_branch("feature", None).unwrap();
        repo.delete_branch("feature", false).unwrap();

        let branches = repo.branches().unwrap();
        assert!(!branches.iter().any(|b| b.name == "feature"));
    }

    #[test]
    fn create_branch_from_local_branch_starts_at_its_tip_without_tracking() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();
        let head = repo.repo.head().unwrap().name().unwrap().to_string();
        let main = head.trim_start_matches("refs/heads/").to_string();

        // "develop" moves ahead of the current branch.
        repo.create_branch("develop", None).unwrap();
        repo.checkout_branch("develop").unwrap();
        write_file(dir.path(), "b.txt", "two");
        repo.stage("b.txt").unwrap();
        repo.commit("on develop", "Test User", "test@example.com")
            .unwrap();
        let develop_tip = repo.repo.head().unwrap().target().unwrap();
        repo.checkout_branch(&main).unwrap();

        repo.create_branch("feature/x", Some("develop")).unwrap();
        let created = repo
            .repo
            .find_branch("feature/x", git2::BranchType::Local)
            .unwrap();
        assert_eq!(created.get().target().unwrap(), develop_tip);
        assert!(
            created.upstream().is_err(),
            "a local start point isn't tracked"
        );
        // Still on the original branch, with its files untouched.
        assert_eq!(repo.repo.head().unwrap().name().unwrap(), head);
        assert!(!dir.path().join("b.txt").exists());
    }

    #[test]
    fn create_branch_refuses_to_overwrite_and_unknown_start() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        repo.create_branch("feature", None).unwrap();
        let before = repo
            .repo
            .find_branch("feature", git2::BranchType::Local)
            .unwrap()
            .get()
            .target();
        write_file(dir.path(), "b.txt", "two");
        repo.stage("b.txt").unwrap();
        repo.commit("second", "Test User", "test@example.com")
            .unwrap();

        assert!(repo.create_branch("feature", None).is_err());
        let after = repo
            .repo
            .find_branch("feature", git2::BranchType::Local)
            .unwrap()
            .get()
            .target();
        assert_eq!(before, after, "an existing branch must not move");
        assert!(repo.create_branch("other", Some("no-such-branch")).is_err());
    }

    #[test]
    fn checkout_keeps_uncommitted_changes_that_would_be_overwritten() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();
        let main = repo.repo.head().unwrap().name().unwrap().to_string();

        repo.create_branch("other", None).unwrap();
        repo.checkout_branch("other").unwrap();
        write_file(dir.path(), "a.txt", "changed on other");
        repo.stage("a.txt").unwrap();
        repo.commit("edit a", "Test User", "test@example.com")
            .unwrap();
        repo.checkout_branch(main.trim_start_matches("refs/heads/"))
            .unwrap();

        // An uncommitted edit to a file the other branch changes.
        write_file(dir.path(), "a.txt", "my unsaved work");
        assert!(repo.checkout_branch("other").is_err());
        assert_eq!(
            std::fs::read_to_string(dir.path().join("a.txt")).unwrap(),
            "my unsaved work"
        );
        assert_eq!(repo.repo.head().unwrap().name().unwrap(), main);
    }

    #[test]
    fn delete_refuses_the_checked_out_branch() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();
        let head = repo.repo.head().unwrap().name().unwrap().to_string();

        assert!(repo
            .delete_branch(head.trim_start_matches("refs/heads/"), false)
            .is_err());
        assert!(repo.repo.find_reference(&head).is_ok());
    }

    /// A bare "server" repo with `master` and `feature`, and a clone of
    /// it. (libgit2 only pushes to bare repos over the local transport.)
    fn remote_with_feature() -> (
        tempfile::TempDir,
        git2::Repository,
        tempfile::TempDir,
        GitRepo,
    ) {
        let seed_dir = tempfile::tempdir().unwrap();
        let seed = GitRepo::init(seed_dir.path()).unwrap();
        write_file(seed_dir.path(), "a.txt", "one");
        seed.stage("a.txt").unwrap();
        seed.commit("init", "Test User", "test@example.com")
            .unwrap();
        {
            let head = seed.repo.head().unwrap().peel_to_commit().unwrap();
            seed.repo.branch("feature", &head, false).unwrap();
        }
        let server_dir = tempfile::tempdir().unwrap();
        let server = git2::Repository::init_bare(server_dir.path()).unwrap();
        {
            let mut push = seed
                .repo
                .remote("server", server_dir.path().to_str().unwrap())
                .unwrap();
            push.push(
                &[
                    "refs/heads/master:refs/heads/master",
                    "refs/heads/feature:refs/heads/feature",
                ],
                None,
            )
            .unwrap();
        }
        server.set_head("refs/heads/master").unwrap();
        let local_dir = tempfile::tempdir().unwrap();
        let local_repo =
            GitRepo::clone(server_dir.path().to_str().unwrap(), local_dir.path()).unwrap();
        (server_dir, server, local_dir, local_repo)
    }

    #[test]
    fn push_publishes_a_branch_without_upstream() {
        let (_sd, server, local_dir, local_repo) = remote_with_feature();
        local_repo.create_branch("topic/new", None).unwrap();
        local_repo.checkout_branch("topic/new").unwrap();
        write_file(local_dir.path(), "b.txt", "b");
        local_repo.stage("b.txt").unwrap();
        commit_all(&local_repo, "b");
        local_repo.push("topic/new", None).unwrap();
        let tip = local_repo.repo.head().unwrap().target();
        let pushed = || server.refname_to_id("refs/heads/topic/new").ok();
        assert_eq!(pushed(), tip);
        assert_eq!(
            local_repo.upstream_name("topic/new").as_deref(),
            Some("origin/topic/new")
        );

        // From now on it's an ordinary push.
        commit_all(&local_repo, "c");
        local_repo.push("topic/new", None).unwrap();
        assert_eq!(pushed(), local_repo.repo.head().unwrap().target());
    }

    #[test]
    fn push_without_upstream_needs_a_clear_remote() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        commit_all(&repo, "init");
        let branch = current_branch(&repo);
        assert!(repo.push(&branch, None).is_err());

        let server_dir = tempfile::tempdir().unwrap();
        let server = git2::Repository::init_bare(server_dir.path()).unwrap();
        repo.add_remote("one", server_dir.path().to_str().unwrap())
            .unwrap();
        repo.add_remote("two", "/nowhere").unwrap();
        assert!(repo.push(&branch, None).is_err());
        repo.push(&branch, Some("one")).unwrap();
        assert!(server
            .find_reference(&format!("refs/heads/{branch}"))
            .is_ok());
    }

    #[test]
    fn push_to_another_remote_keeps_the_upstream() {
        let (_sd, server, _ld, local_repo) = remote_with_feature();
        let other_dir = tempfile::tempdir().unwrap();
        let other = git2::Repository::init_bare(other_dir.path()).unwrap();
        local_repo
            .add_remote("backup", other_dir.path().to_str().unwrap())
            .unwrap();
        let before = server.refname_to_id("refs/heads/master").unwrap();
        commit_all(&local_repo, "b");
        let tip = local_repo.repo.head().unwrap().target().unwrap();

        local_repo.push("master", Some("backup")).unwrap();
        assert_eq!(other.refname_to_id("refs/heads/master").unwrap(), tip);
        assert_eq!(server.refname_to_id("refs/heads/master").unwrap(), before);
        assert_eq!(
            local_repo.upstream_name("master").as_deref(),
            Some("origin/master")
        );

        // An ordinary push still goes to the upstream.
        local_repo.push("master", None).unwrap();
        assert_eq!(server.refname_to_id("refs/heads/master").unwrap(), tip);
    }

    #[test]
    fn unstage_works_before_the_first_commit() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "a");
        repo.stage("a.txt").unwrap();
        repo.unstage("a.txt").unwrap();
        assert!(repo.status().unwrap()[0].staged.is_none());
    }

    /// `remote.origin.fetch` can store the branches under another name than
    /// the remote's, even one with dots or slashes.
    #[test]
    fn remote_branches_can_be_stored_under_another_name() {
        for folder in ["git.example.i", "team/server"] {
            let (_sd, server, _ld, local_repo) = remote_with_feature();
            local_repo.add_remote("other", "/nowhere").unwrap();
            let mut config = local_repo.local_config().unwrap();
            config
                .set_str(
                    "remote.origin.fetch",
                    &format!("+refs/heads/*:refs/remotes/{folder}/*"),
                )
                .unwrap();
            local_repo.fetch_remote_for_branch("origin/HEAD").unwrap();
            let master = format!("{folder}/master");
            assert_eq!(
                local_repo.upstream_name("master").as_deref(),
                Some(master.as_str())
            );

            // Push, then pull the same commit back.
            let before = local_repo.repo.head().unwrap().target().unwrap();
            commit_all(&local_repo, "b");
            let tip = local_repo.repo.head().unwrap().target().unwrap();
            local_repo.push("master", None).unwrap();
            assert_eq!(server.refname_to_id("refs/heads/master").unwrap(), tip);
            let old = local_repo.repo.find_object(before, None).unwrap();
            local_repo
                .repo
                .reset(&old, git2::ResetType::Hard, None)
                .unwrap();
            local_repo.update_branch("master").unwrap();
            assert_eq!(local_repo.repo.head().unwrap().target(), Some(tip));

            local_repo.fetch_remote_for_branch(&master).unwrap();

            // Without an upstream it's still matched to its remote branch.
            local_repo.create_branch("feature", None).unwrap();
            let feature = format!("{folder}/feature");
            let branches = local_repo.branches().unwrap();
            let local = branches.iter().find(|b| b.name == "feature").unwrap();
            assert!(!local.has_upstream);
            assert_eq!(local.remote_counterpart.as_deref(), Some(feature.as_str()));

            local_repo.delete_branch(&feature, true).unwrap();
            assert!(server.refname_to_id("refs/heads/feature").is_err());
            assert!(server.refname_to_id("refs/heads/master").is_ok());
        }
    }

    #[test]
    fn delete_remote_branch_deletes_it_on_the_server() {
        let (_sd, server, _ld, local_repo) = remote_with_feature();
        local_repo.delete_branch("origin/feature", true).unwrap();

        assert!(server
            .find_branch("feature", git2::BranchType::Local)
            .is_err());
        assert!(local_repo
            .repo
            .find_branch("origin/feature", git2::BranchType::Remote)
            .is_err());
        // Other branches are untouched, there and here.
        assert!(server
            .find_branch("master", git2::BranchType::Local)
            .is_ok());
        assert!(local_repo
            .repo
            .find_branch("origin/master", git2::BranchType::Remote)
            .is_ok());
    }

    #[test]
    fn delete_remote_branch_keeps_everything_when_the_server_is_unreachable() {
        let (_sd, _server, _ld, local_repo) = remote_with_feature();
        local_repo
            .repo
            .remote_set_url("origin", "/nonexistent/branchi-test-remote.git")
            .unwrap();
        assert!(local_repo.delete_branch("origin/feature", true).is_err());
        assert!(local_repo
            .repo
            .find_branch("origin/feature", git2::BranchType::Remote)
            .is_ok());
    }

    #[test]
    fn delete_remote_branch_needs_a_known_remote_branch() {
        let (_sd, server, _ld, local_repo) = remote_with_feature();
        assert!(local_repo.delete_branch("origin/nope", true).is_err());
        assert!(local_repo.delete_branch("feature", true).is_err());
        assert!(server
            .find_branch("feature", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn unmerged_commits_counts_what_the_base_lacks() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();
        let main = repo.repo.head().unwrap().shorthand().unwrap().to_string();

        repo.create_branch("feature", None).unwrap();
        let none = repo.unmerged_commits("feature", Some(&main)).unwrap();
        assert_eq!(none.commits, 0);
        assert_eq!(none.base.as_deref(), Some(main.as_str()));

        repo.checkout_branch("feature").unwrap();
        for (i, f) in ["b.txt", "c.txt"].iter().enumerate() {
            write_file(dir.path(), f, "x");
            repo.stage(f).unwrap();
            repo.commit(&format!("work {i}"), "Test User", "test@example.com")
                .unwrap();
        }
        repo.checkout_branch(&main).unwrap();
        assert_eq!(
            repo.unmerged_commits("feature", Some(&main))
                .unwrap()
                .commits,
            2
        );
        // Default base (local main/master here).
        assert_eq!(repo.unmerged_commits("feature", None).unwrap().commits, 2);

        // Once another branch holds them, comparing with that is clean.
        repo.create_branch("keep", Some("feature")).unwrap();
        assert_eq!(
            repo.unmerged_commits("feature", Some("keep"))
                .unwrap()
                .commits,
            0
        );
    }

    #[test]
    fn create_local_branch_from_remote_tracks_it() {
        let remote_dir = tempfile::tempdir().unwrap();
        let remote_repo = GitRepo::init(remote_dir.path()).unwrap();
        write_file(remote_dir.path(), "a.txt", "one");
        remote_repo.stage("a.txt").unwrap();
        remote_repo
            .commit("init", "Test User", "test@example.com")
            .unwrap();

        let local_dir = tempfile::tempdir().unwrap();
        let local_repo =
            GitRepo::clone(remote_dir.path().to_str().unwrap(), local_dir.path()).unwrap();

        local_repo
            .create_branch("feature", Some("origin/master"))
            .unwrap();

        let branches = local_repo.branches().unwrap();
        assert!(branches.iter().any(|b| b.name == "feature" && !b.is_remote));
    }

    #[test]
    fn commit_stats_counts_lines_and_periods() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one\ntwo\n");
        repo.stage("a.txt").unwrap();
        repo.commit("first", "Ann", "ann@example.com").unwrap();

        write_file(dir.path(), "a.txt", "one\nthree\nfour\n");
        write_file(dir.path(), "b.txt", "b\n");
        repo.stage("a.txt").unwrap();
        repo.stage("b.txt").unwrap();
        repo.commit("second", "Bob", "BOB@example.com").unwrap();

        let all = repo.commit_stats(0, i64::MAX, 0).unwrap();
        assert_eq!(all.commits.len(), 2);
        assert_eq!(all.previous_count, 0);
        let second = all.commits.iter().find(|c| c.summary == "second").unwrap();
        assert!(!second.is_merge);
        assert_eq!(second.additions, 3);
        assert_eq!(second.deletions, 1);
        assert_eq!(second.files.len(), 2);
        let first = all.commits.iter().find(|c| c.summary == "first").unwrap();
        assert_eq!(first.additions, 2);
        assert_eq!(all.authors.len(), 2);

        // A period that ends before the commits counts them as "previous".
        let future = Utc::now().timestamp() + 1000;
        let later = repo.commit_stats(future, future + 10, 0).unwrap();
        assert!(later.commits.is_empty());
        assert_eq!(later.previous_count, 2);
    }

    #[test]
    fn commit_stats_applies_mailmap() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("old identity", "annie", "ann@old.example")
            .unwrap();
        write_file(dir.path(), "a.txt", "two");
        repo.stage("a.txt").unwrap();
        repo.commit("new identity", "Ann Lee", "ann@new.example")
            .unwrap();

        write_file(
            dir.path(),
            ".mailmap",
            "Ann Lee <ann@new.example> annie <ann@old.example>\n",
        );

        let report = repo.commit_stats(0, i64::MAX, 0).unwrap();
        assert_eq!(report.authors.len(), 1);
        assert_eq!(report.authors[0].email, "ann@new.example");
        assert_eq!(report.authors[0].commits, 2);
        assert!(report
            .commits
            .iter()
            .all(|c| c.email == "ann@new.example" && c.author == "Ann Lee"));
    }

    #[test]
    fn commit_stats_keeps_author_utc_offset() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();

        // 2026-01-01 09:00 in Tehran (+03:30).
        let when = git2::Time::new(1_767_245_400, 210);
        let sig = git2::Signature::new("Sara", "sara@example.com", &when).unwrap();
        let tree_id = repo.repo.index().unwrap().write_tree().unwrap();
        let tree = repo.repo.find_tree(tree_id).unwrap();
        repo.repo
            .commit(Some("HEAD"), &sig, &sig, "init", &tree, &[])
            .unwrap();

        let report = repo.commit_stats(0, i64::MAX, 0).unwrap();
        assert_eq!(report.commits[0].offset_minutes, 210);
    }

    #[test]
    fn commit_stats_on_empty_repo_is_empty() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let report = repo.commit_stats(0, i64::MAX, 0).unwrap();
        assert!(report.commits.is_empty());
        assert!(report.authors.is_empty());
    }

    #[test]
    fn branch_report_compares_with_base() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Ann", "ann@example.com").unwrap();
        let base = repo.repo.head().unwrap().shorthand().unwrap().to_string();

        repo.create_branch("merged", None).unwrap();
        repo.create_branch("feature", None).unwrap();
        repo.checkout_branch("feature").unwrap();
        write_file(dir.path(), "b.txt", "b");
        repo.stage("b.txt").unwrap();
        repo.commit("feature work", "Bob", "bob@example.com")
            .unwrap();

        let report = repo.branch_report().unwrap();
        assert_eq!(report.base.as_deref(), Some(base.as_str()));
        let feature = report
            .branches
            .iter()
            .find(|b| b.name == "feature")
            .unwrap();
        assert_eq!(
            (feature.ahead, feature.behind, feature.merged),
            (1, 0, false)
        );
        assert!(feature.is_head);
        assert_eq!(feature.last_email, "bob@example.com");
        let merged = report.branches.iter().find(|b| b.name == "merged").unwrap();
        assert!(merged.merged);
        let base_stat = report.branches.iter().find(|b| b.name == base).unwrap();
        assert!(!base_stat.merged);
    }

    #[test]
    fn branches_count_ahead_behind_against_base() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Ann", "ann@example.com").unwrap();
        let base = repo.repo.head().unwrap().shorthand().unwrap().to_string();

        repo.create_branch("develop", None).unwrap();
        repo.create_branch("feature", None).unwrap();
        repo.checkout_branch("feature").unwrap();
        for f in ["b.txt", "c.txt"] {
            write_file(dir.path(), f, f);
            repo.stage(f).unwrap();
            repo.commit(f, "Bob", "bob@example.com").unwrap();
        }
        repo.checkout_branch(&base).unwrap();
        write_file(dir.path(), "m.txt", "m");
        repo.stage("m.txt").unwrap();
        repo.commit("main work", "Ann", "ann@example.com").unwrap();

        let find = |list: &[BranchInfo], name: &str| {
            list.iter().find(|b| b.name == name).cloned().unwrap()
        };
        let list = repo.branches().unwrap();
        let feature = find(&list, "feature");
        assert_eq!(feature.base.as_deref(), Some(base.as_str()));
        assert_eq!((feature.base_ahead, feature.base_behind), (2, 1));
        let main = find(&list, &base);
        assert_eq!(main.base, None);

        // Against "develop" instead: it has none of main's or feature's work.
        let list = repo.branches_compared_with(Some("develop")).unwrap();
        let feature = find(&list, "feature");
        assert_eq!(feature.base.as_deref(), Some("develop"));
        assert_eq!((feature.base_ahead, feature.base_behind), (2, 0));
        assert_eq!(find(&list, "develop").base, None);
        assert_eq!(find(&list, &base).base_ahead, 1);

        // An unknown base falls back to the default branch.
        let list = repo.branches_compared_with(Some("nope")).unwrap();
        assert_eq!(find(&list, "feature").base.as_deref(), Some(base.as_str()));
    }

    #[test]
    fn branches_marks_merged_into_local_default() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Ann", "ann@example.com").unwrap();
        let base = repo.repo.head().unwrap().shorthand().unwrap().to_string();
        assert!(base == "main" || base == "master");

        // "fresh" has no commits of its own yet: not marked as merged.
        repo.create_branch("fresh", None).unwrap();

        // "done" gets a commit that the base then takes in, and the base
        // moves on.
        repo.create_branch("done", None).unwrap();
        repo.checkout_branch("done").unwrap();
        write_file(dir.path(), "d.txt", "d");
        repo.stage("d.txt").unwrap();
        repo.commit("done work", "Bob", "bob@example.com").unwrap();
        let done_tip = repo.repo.head().unwrap().target().unwrap();
        repo.checkout_branch(&base).unwrap();
        repo.repo
            .find_reference(&format!("refs/heads/{base}"))
            .unwrap()
            .set_target(done_tip, "test")
            .unwrap();
        repo.repo
            .checkout_head(Some(git2::build::CheckoutBuilder::new().force()))
            .unwrap();
        write_file(dir.path(), "c.txt", "c");
        repo.stage("c.txt").unwrap();
        repo.commit("more base work", "Ann", "ann@example.com")
            .unwrap();

        repo.create_branch("feature", None).unwrap();
        repo.checkout_branch("feature").unwrap();
        write_file(dir.path(), "b.txt", "b");
        repo.stage("b.txt").unwrap();
        repo.commit("feature work", "Bob", "bob@example.com")
            .unwrap();

        let branches = repo.branches().unwrap();
        let merged_into = |name: &str| {
            branches
                .iter()
                .find(|b| b.name == name)
                .unwrap()
                .merged_into
                .clone()
        };
        assert_eq!(merged_into("done"), Some(base.clone()));
        assert_eq!(merged_into("fresh"), None);
        assert_eq!(merged_into("feature"), None);
        assert_eq!(merged_into(&base), None);
    }

    #[test]
    fn branches_prefers_remote_default_branch() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Ann", "ann@example.com").unwrap();
        let base = repo.repo.head().unwrap().shorthand().unwrap().to_string();

        // A branch with work that only the remote's default branch has
        // merged (local `main`/`master` is behind).
        repo.create_branch("shipped", None).unwrap();
        repo.checkout_branch("shipped").unwrap();
        write_file(dir.path(), "b.txt", "b");
        repo.stage("b.txt").unwrap();
        repo.commit("shipped work", "Bob", "bob@example.com")
            .unwrap();
        // The remote's default branch has the shipped work plus more.
        repo.create_branch("tmp", None).unwrap();
        repo.checkout_branch("tmp").unwrap();
        write_file(dir.path(), "c.txt", "c");
        repo.stage("c.txt").unwrap();
        repo.commit("more work", "Ann", "ann@example.com").unwrap();
        let develop_tip = repo.repo.head().unwrap().target().unwrap();
        repo.checkout_branch("shipped").unwrap();
        repo.delete_branch("tmp", false).unwrap();
        repo.repo
            .reference("refs/remotes/origin/develop", develop_tip, true, "test")
            .unwrap();
        repo.repo
            .reference_symbolic(
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/develop",
                true,
                "test",
            )
            .unwrap();
        repo.checkout_branch(&base).unwrap();

        let branches = repo.branches().unwrap();
        let find = |name: &str| branches.iter().find(|b| b.name == name).unwrap();
        assert_eq!(
            find("shipped").merged_into.as_deref(),
            Some("origin/develop")
        );
        assert_eq!(find(&base).merged_into.as_deref(), Some("origin/develop"));
        assert_eq!(find("origin/develop").merged_into, None);
        assert!(branches
            .iter()
            .filter(|b| b.name.ends_with("/HEAD"))
            .all(|b| b.merged_into.is_none()));
    }

    #[test]
    fn revert_file_discards_working_tree_changes() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        write_file(dir.path(), "a.txt", "two");
        assert_eq!(
            repo.status().unwrap()[0].unstaged,
            Some(FileStatus::Modified)
        );

        repo.discard_files(&["a.txt"]).unwrap();

        assert!(repo.status().unwrap().is_empty());
        assert_eq!(fs::read_to_string(dir.path().join("a.txt")).unwrap(), "one");
    }

    #[test]
    fn discard_files_only_touches_the_listed_files() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let read = |name: &str| fs::read_to_string(dir.path().join(name)).unwrap();

        fs::create_dir_all(dir.path().join("src")).unwrap();
        for name in ["src/a.txt", "src/gone.txt", "[ab].txt", "a.txt", "half.txt"] {
            write_file(dir.path(), name, "one");
            repo.stage(name).unwrap();
        }
        write_file(dir.path(), ".gitignore", ".env\n");
        repo.stage(".gitignore").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        write_file(dir.path(), "half.txt", "staged");
        repo.stage("half.txt").unwrap();
        for name in ["src/a.txt", "[ab].txt", "a.txt", "half.txt"] {
            write_file(dir.path(), name, "two");
        }
        fs::remove_file(dir.path().join("src/gone.txt")).unwrap();
        write_file(dir.path(), "src/new.txt", "new");
        write_file(dir.path(), "src/keep.txt", "keep");
        write_file(dir.path(), ".env", "secret");

        repo.discard_files(&[] as &[&str]).unwrap();
        assert_eq!(read("src/a.txt"), "two");

        repo.discard_files(&[
            "src/a.txt",
            "src/gone.txt",
            "src/new.txt",
            "[ab].txt",
            "half.txt",
        ])
        .unwrap();

        assert_eq!(read("src/a.txt"), "one");
        assert_eq!(read("src/gone.txt"), "one");
        assert_eq!(read("[ab].txt"), "one");
        // Back to what was staged, which stays staged.
        assert_eq!(read("half.txt"), "staged");
        assert!(!dir.path().join("src/new.txt").exists());
        // Not listed.
        assert_eq!(read("a.txt"), "two");
        assert_eq!(read("src/keep.txt"), "keep");
        assert_eq!(read(".env"), "secret");

        let mut left: Vec<_> = repo
            .status()
            .unwrap()
            .into_iter()
            .map(|e| (e.path, e.staged, e.unstaged))
            .collect();
        left.sort_by(|a, b| a.0.cmp(&b.0));
        assert_eq!(
            left,
            [
                ("a.txt".into(), None, Some(FileStatus::Modified)),
                ("half.txt".into(), Some(FileStatus::Modified), None),
                ("src/keep.txt".into(), None, Some(FileStatus::New)),
            ]
        );
    }

    #[test]
    fn working_file_diff_reports_staged_and_unstaged_changes() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one\n");
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();

        write_file(dir.path(), "a.txt", "two\n");
        repo.stage("a.txt").unwrap();
        write_file(dir.path(), "a.txt", "three\n");
        write_file(dir.path(), "new.txt", "fresh\n");

        let staged = repo.working_file_diff("a.txt", true).unwrap();
        assert!(staged.contains("@@ -1 +1 @@"), "{staged}");
        assert!(staged.contains("-one\n") && staged.contains("+two\n"));

        let unstaged = repo.working_file_diff("a.txt", false).unwrap();
        assert!(unstaged.contains("-two\n") && unstaged.contains("+three\n"));

        let untracked = repo.working_file_diff("new.txt", false).unwrap();
        assert!(untracked.contains("+fresh\n"), "{untracked}");
        assert!(!untracked.contains("a.txt"));
    }

    #[test]
    fn working_file_diff_handles_unborn_head() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        write_file(dir.path(), "a.txt", "one\n");
        repo.stage("a.txt").unwrap();

        let staged = repo.working_file_diff("a.txt", true).unwrap();
        assert!(staged.contains("+one\n"), "{staged}");
    }

    #[test]
    fn commit_with_configured_identity_uses_repo_config() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        {
            let mut config = repo.repo.config().unwrap();
            config.set_str("user.name", "Configured User").unwrap();
            config
                .set_str("user.email", "configured@example.com")
                .unwrap();
        }

        write_file(dir.path(), "a.txt", "one");
        repo.stage("a.txt").unwrap();
        let commit_id = repo.commit_with_configured_identity("init").unwrap();
        assert!(!commit_id.is_empty());

        let log = repo.log(10).unwrap();
        assert_eq!(log[0].author, "Configured User");
        assert_eq!(log[0].email, "configured@example.com");
    }

    #[test]
    fn update_branch_fast_forwards_to_upstream() {
        let remote_dir = tempfile::tempdir().unwrap();
        let remote_repo = GitRepo::init(remote_dir.path()).unwrap();
        write_file(remote_dir.path(), "a.txt", "one");
        remote_repo.stage("a.txt").unwrap();
        remote_repo
            .commit("init", "Test User", "test@example.com")
            .unwrap();

        let local_dir = tempfile::tempdir().unwrap();
        let local_repo =
            GitRepo::clone(remote_dir.path().to_str().unwrap(), local_dir.path()).unwrap();
        let local_branch = local_repo.branches().unwrap()[0].name.clone();

        write_file(remote_dir.path(), "a.txt", "two");
        remote_repo.stage("a.txt").unwrap();
        remote_repo
            .commit("second", "Test User", "test@example.com")
            .unwrap();

        local_repo.update_branch(&local_branch).unwrap();

        let log = local_repo.log(10).unwrap();
        assert_eq!(log.len(), 2);
        assert_eq!(log[0].summary, "second");
    }

    /// A clone whose upstream has one new commit (changing `a.txt` and
    /// adding `new.txt`); returns (remote, clone) with their dirs.
    fn clone_behind_upstream() -> (tempfile::TempDir, GitRepo, tempfile::TempDir, GitRepo) {
        let remote_dir = tempfile::tempdir().unwrap();
        let remote = GitRepo::init(remote_dir.path()).unwrap();
        write_file(remote_dir.path(), "a.txt", "one\n");
        write_file(remote_dir.path(), "b.txt", "bee\n");
        remote.stage("a.txt").unwrap();
        remote.stage("b.txt").unwrap();
        remote
            .commit("init", "Test User", "test@example.com")
            .unwrap();
        let local_dir = tempfile::tempdir().unwrap();
        let local = GitRepo::clone(remote_dir.path().to_str().unwrap(), local_dir.path()).unwrap();
        write_file(remote_dir.path(), "a.txt", "one\ntwo\n");
        write_file(remote_dir.path(), "new.txt", "new\n");
        remote.stage("a.txt").unwrap();
        remote.stage("new.txt").unwrap();
        remote
            .commit("upstream", "Test User", "test@example.com")
            .unwrap();
        (remote_dir, remote, local_dir, local)
    }

    fn current_branch(repo: &GitRepo) -> String {
        repo.repo.head().unwrap().shorthand().unwrap().to_string()
    }

    #[test]
    fn update_keeps_uncommitted_changes_to_other_files() {
        let (_rd, remote, local_dir, local) = clone_behind_upstream();
        let dir = local_dir.path();
        // Unstaged edit, staged new file, untracked file.
        write_file(dir, "b.txt", "my edit\n");
        write_file(dir, "notes.md", "staged\n");
        local.stage("notes.md").unwrap();
        write_file(dir, "scratch.txt", "untracked\n");

        local.update_branch(&current_branch(&local)).unwrap();

        let read = |f: &str| std::fs::read_to_string(dir.join(f)).unwrap();
        assert_eq!(read("a.txt"), "one\ntwo\n", "upstream change applied");
        assert_eq!(read("new.txt"), "new\n");
        assert_eq!(read("b.txt"), "my edit\n", "unstaged edit kept");
        assert_eq!(read("notes.md"), "staged\n", "staged file kept");
        assert_eq!(read("scratch.txt"), "untracked\n", "untracked file kept");
        let index = local.repo.index().unwrap();
        assert!(
            index.get_path(Path::new("notes.md"), 0).is_some(),
            "still staged"
        );
        assert_eq!(
            local.repo.head().unwrap().target(),
            remote.repo.head().unwrap().target()
        );
    }

    #[test]
    fn update_refuses_and_changes_nothing_when_it_would_overwrite_an_edit() {
        let (_rd, _remote, local_dir, local) = clone_behind_upstream();
        let dir = local_dir.path();
        let before = local.repo.head().unwrap().target();
        write_file(dir, "a.txt", "my conflicting edit\n");

        assert!(local.update_branch(&current_branch(&local)).is_err());

        assert_eq!(
            std::fs::read_to_string(dir.join("a.txt")).unwrap(),
            "my conflicting edit\n"
        );
        assert!(!dir.join("new.txt").exists());
        assert_eq!(
            local.repo.head().unwrap().target(),
            before,
            "branch not moved"
        );
    }

    #[test]
    fn fetch_prunes_branches_deleted_on_the_remote() {
        let remote_dir = tempfile::tempdir().unwrap();
        let remote_repo = GitRepo::init(remote_dir.path()).unwrap();
        write_file(remote_dir.path(), "a.txt", "one");
        remote_repo.stage("a.txt").unwrap();
        remote_repo
            .commit("init", "Test User", "test@example.com")
            .unwrap();
        let head = remote_repo.repo.head().unwrap().peel_to_commit().unwrap();
        remote_repo.repo.branch("feature", &head, false).unwrap();

        let local_dir = tempfile::tempdir().unwrap();
        let local_repo =
            GitRepo::clone(remote_dir.path().to_str().unwrap(), local_dir.path()).unwrap();
        let remote_names = |repo: &GitRepo| -> Vec<String> {
            repo.branches()
                .unwrap()
                .into_iter()
                .filter(|b| b.is_remote)
                .map(|b| b.name)
                .collect()
        };
        assert!(remote_names(&local_repo).contains(&"origin/feature".to_string()));
        let main = local_repo
            .branches()
            .unwrap()
            .into_iter()
            .find(|b| !b.is_remote)
            .unwrap();
        assert!(main.last_commit_time.is_some());
        assert_eq!(
            main.remote_counterpart.as_deref(),
            Some(format!("origin/{}", main.name).as_str())
        );
        assert_eq!((main.ahead, main.behind), (0, 0));
        write_file(local_dir.path(), "b.txt", "local");
        local_repo.stage("b.txt").unwrap();
        local_repo
            .commit("local", "Test User", "t@example.com")
            .unwrap();
        let main = local_repo
            .branches()
            .unwrap()
            .into_iter()
            .find(|b| !b.is_remote)
            .unwrap();
        assert_eq!((main.ahead, main.behind), (1, 0));

        remote_repo
            .repo
            .find_branch("feature", git2::BranchType::Local)
            .unwrap()
            .delete()
            .unwrap();
        local_repo.fetch_remote_for_branch("origin/HEAD").unwrap();
        assert!(!remote_names(&local_repo).contains(&"origin/feature".to_string()));
    }

    #[test]
    fn add_list_set_and_remove_remote() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();

        assert!(repo.remotes().unwrap().is_empty());

        repo.add_remote("origin", "https://example.com/repo.git")
            .unwrap();
        let remotes = repo.remotes().unwrap();
        assert_eq!(remotes.len(), 1);
        assert_eq!(remotes[0].name, "origin");
        assert_eq!(remotes[0].url, "https://example.com/repo.git");

        repo.set_remote_url("origin", "https://example.com/other.git")
            .unwrap();
        let remotes = repo.remotes().unwrap();
        assert_eq!(remotes[0].url, "https://example.com/other.git");

        repo.remove_remote("origin").unwrap();
        assert!(repo.remotes().unwrap().is_empty());
    }

    #[test]
    fn rename_remote_moves_branches_and_config() {
        let (_sd, server, _ld, local_repo) = remote_with_feature();
        let set = |key: &str, value: &str| {
            let mut config = local_repo.local_config().unwrap();
            config.set_str(key, value).unwrap();
        };
        let get = |key: &str| {
            let config = local_repo.local_config().unwrap();
            config.get_string(key).unwrap()
        };
        set("branch.master.pushRemote", "origin");
        set("branch.other.pushRemote", "elsewhere");
        set("remote.pushDefault", "origin");

        local_repo.rename_remote("origin", "upstream").unwrap();

        let remotes = local_repo.remotes().unwrap();
        assert_eq!(remotes.len(), 1);
        assert_eq!(remotes[0].name, "upstream");
        assert_eq!(
            local_repo.upstream_name("master").as_deref(),
            Some("upstream/master")
        );
        assert!(local_repo
            .repo
            .find_reference("refs/remotes/origin/feature")
            .is_err());
        assert_eq!(get("branch.master.pushRemote"), "upstream");
        assert_eq!(get("branch.other.pushRemote"), "elsewhere");
        assert_eq!(get("remote.pushDefault"), "upstream");

        commit_all(&local_repo, "b");
        local_repo.push("master", None).unwrap();
        assert_eq!(
            server.refname_to_id("refs/heads/master").ok(),
            local_repo.repo.head().unwrap().target()
        );
    }

    #[test]
    fn rename_remote_moves_custom_refspecs() {
        let (_sd, _server, _ld, local_repo) = remote_with_feature();
        let specs = |remote: &str| -> Vec<String> {
            let remote = local_repo.repo.find_remote(remote).unwrap();
            let specs = remote.fetch_refspecs().unwrap();
            specs.iter().flatten().map(str::to_string).collect()
        };
        let mut config = local_repo.local_config().unwrap();
        config
            .set_str(
                "remote.origin.fetch",
                "+refs/heads/master:refs/remotes/origin/master",
            )
            .unwrap();
        local_repo
            .repo
            .remote_add_fetch("origin", "+refs/heads/feature:refs/remotes/origin/feature")
            .unwrap();

        local_repo.rename_remote("origin", "upstream").unwrap();
        assert_eq!(
            specs("upstream"),
            [
                "+refs/heads/master:refs/remotes/upstream/master",
                "+refs/heads/feature:refs/remotes/upstream/feature",
            ]
        );
    }

    #[test]
    fn rename_remote_refuses_a_taken_or_invalid_name() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        repo.add_remote("one", "https://example.com/1.git").unwrap();
        repo.add_remote("two", "https://example.com/2.git").unwrap();
        for bad in ["two", "", "a b", "a..b"] {
            assert!(repo.rename_remote("one", bad).is_err(), "{bad}");
        }
        let names: Vec<_> = repo
            .remotes()
            .unwrap()
            .into_iter()
            .map(|r| r.name)
            .collect();
        assert_eq!(names, ["one", "two"]);
    }

    #[test]
    fn repo_proxy_modes_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        assert_eq!(repo.proxy(None).unwrap().mode, ProxyMode::Inherit);

        repo.set_proxy(None, ProxyMode::Custom, " proxy.example:8080 ")
            .unwrap();
        let proxy = repo.proxy(None).unwrap();
        assert_eq!(proxy.mode, ProxyMode::Custom);
        assert_eq!(proxy.url.as_deref(), Some("http://proxy.example:8080"));

        // An invalid address leaves the current one alone.
        for bad in [
            "",
            "socks4://localhost:1080",
            "socks5://localhost:x",
            "http://",
            ":8080",
            "a b",
        ] {
            assert!(
                repo.set_proxy(None, ProxyMode::Custom, bad).is_err(),
                "{bad}"
            );
        }
        assert_eq!(repo.proxy(None).unwrap(), proxy);

        repo.set_proxy(None, ProxyMode::None, "").unwrap();
        assert_eq!(repo.proxy(None).unwrap().mode, ProxyMode::None);

        repo.set_proxy(None, ProxyMode::Inherit, "").unwrap();
        repo.set_proxy(None, ProxyMode::Inherit, "").unwrap();
        assert_eq!(repo.proxy(None).unwrap().mode, ProxyMode::Inherit);
    }

    #[test]
    fn fetch_goes_through_the_repo_proxy() {
        use std::io::{Read, Write};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buffer = [0; 1024];
            let read = stream.read(&mut buffer).unwrap();
            stream
                .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                .unwrap();
            String::from_utf8_lossy(&buffer[..read]).into_owned()
        });

        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        repo.add_remote("origin", "https://git.invalid/repo.git")
            .unwrap();
        repo.set_proxy(None, ProxyMode::Custom, &address.to_string())
            .unwrap();

        assert!(repo.fetch_remote_for_branch("origin/main").is_err());
        let request = server.join().unwrap();
        assert!(
            request.starts_with("CONNECT git.invalid:443"),
            "unexpected request: {request}"
        );
    }

    #[test]
    fn a_remote_can_have_its_own_proxy() {
        /// The first bytes a client sends to `listener`.
        fn first_bytes(listener: std::net::TcpListener) -> std::thread::JoinHandle<Vec<u8>> {
            std::thread::spawn(move || {
                use std::io::Read;
                let (mut stream, _) = listener.accept().unwrap();
                let mut start = vec![0; 7];
                stream.read_exact(&mut start).unwrap();
                start
            })
        }
        let listen = || {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            (listener, port)
        };
        let (server, server_port) = listen();
        let (proxy, proxy_port) = listen();
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        repo.add_remote("direct", &format!("https://127.0.0.1:{server_port}/a"))
            .unwrap();
        repo.add_remote("proxied", "https://git.invalid/a").unwrap();
        // Nothing listens there, so using it would fail.
        repo.set_proxy(None, ProxyMode::Custom, "http://127.0.0.1:1")
            .unwrap();
        repo.set_proxy(Some("direct"), ProxyMode::None, "").unwrap();
        let address = format!("127.0.0.1:{proxy_port}");
        repo.set_proxy(Some("proxied"), ProxyMode::Custom, &address)
            .unwrap();

        let (server, proxy) = (first_bytes(server), first_bytes(proxy));
        assert!(repo.fetch_remote_for_branch("direct/main").is_err());
        assert!(repo.fetch_remote_for_branch("proxied/main").is_err());
        // The start of a TLS connection.
        assert_eq!(server.join().unwrap()[0], 0x16);
        assert_eq!(proxy.join().unwrap(), b"CONNECT");

        repo.rename_remote("proxied", "renamed").unwrap();
        let own = repo.proxy(Some("renamed")).unwrap();
        assert_eq!(own.url, Some(format!("http://{address}")));
        repo.set_proxy(Some("renamed"), ProxyMode::Inherit, "")
            .unwrap();
        let own = repo.proxy(Some("renamed")).unwrap();
        assert_eq!(own.mode, ProxyMode::Inherit);
        assert_eq!(repo.proxy(None).unwrap().mode, ProxyMode::Custom);
        assert!(repo.set_proxy(Some("x"), ProxyMode::None, "").is_err());
    }

    #[test]
    fn proxy_lookup_follows_libgit2() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let mut config = repo.local_config().unwrap();
        let url = "https://me@git.example/team/app.git";
        let find = |config: &git2::Config| configured_proxy(Some(config), Some("origin"), url);

        for (key, value) in [
            ("http.proxy", "socks5://all"),
            ("http.https://git.example.proxy", "socks5://host"),
            ("http.https://git.example/team/.proxy", ""),
            ("remote.origin.proxy", "socks5://remote"),
        ] {
            config.set_str(key, value).unwrap();
            assert_eq!(find(&config).as_deref(), Some(value));
        }
        let url = "HTTPS://git.example/app.git";
        let proxy = configured_proxy(Some(&config), None, url);
        assert_eq!(proxy.as_deref(), Some("socks5://host"));
    }

    #[test]
    fn socks_proxy_errors_are_reported() {
        // A port nothing listens on.
        let port = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.local_addr().unwrap().port()
        };
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        repo.add_remote("origin", "https://git.invalid/repo.git")
            .unwrap();
        repo.set_proxy(
            None,
            ProxyMode::Custom,
            &format!("socks5://127.0.0.1:{port}"),
        )
        .unwrap();
        let error = repo.fetch_remote_for_branch("origin/main").unwrap_err();
        assert!(
            error.to_string().starts_with("SOCKS proxy: cannot reach"),
            "{error:?}"
        );
    }

    fn commit_all(repo: &GitRepo, message: &str) {
        repo.commit(message, "Test User", "t@example.com").unwrap();
    }

    fn with_identity(repo: &GitRepo) {
        let mut config = repo.repo.config().unwrap();
        config.set_str("user.name", "Test User").unwrap();
        config.set_str("user.email", "t@example.com").unwrap();
    }

    fn head_file(repo: &GitRepo, path: &str) -> Option<String> {
        let tree = repo.repo.head().unwrap().peel_to_tree().unwrap();
        let entry = tree.get_path(Path::new(path)).ok()?;
        let blob = repo.repo.find_blob(entry.id()).unwrap();
        Some(String::from_utf8(blob.content().to_vec()).unwrap())
    }

    fn strings(paths: &[&str]) -> Vec<String> {
        paths.iter().map(|p| p.to_string()).collect()
    }

    #[test]
    fn commit_selected_takes_only_the_given_files() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        with_identity(&repo);
        for name in ["a", "b", "c", "gone", "half"] {
            write_file(dir.path(), name, "old");
            repo.stage(name).unwrap();
        }
        commit_all(&repo, "first");

        // Staged: a, b, half. Not staged: c, gone, new and more of half.
        for name in ["a", "b", "half"] {
            write_file(dir.path(), name, "staged");
            repo.stage(name).unwrap();
        }
        write_file(dir.path(), "half", "later");
        write_file(dir.path(), "c", "changed");
        write_file(dir.path(), "new", "new");
        fs::remove_file(dir.path().join("gone")).unwrap();

        repo.commit_selected(
            "second",
            &strings(&["a", "half"]),
            &strings(&["c", "gone", "new"]),
        )
        .unwrap();

        assert_eq!(head_file(&repo, "a").as_deref(), Some("staged"));
        assert_eq!(head_file(&repo, "half").as_deref(), Some("staged"));
        assert_eq!(head_file(&repo, "c").as_deref(), Some("changed"));
        assert_eq!(head_file(&repo, "new").as_deref(), Some("new"));
        assert_eq!(head_file(&repo, "gone"), None);
        assert_eq!(head_file(&repo, "b").as_deref(), Some("old"));

        // What was left out is still staged / unstaged as before.
        let mut left: Vec<_> = repo
            .status()
            .unwrap()
            .into_iter()
            .map(|e| (e.path, e.staged.is_some(), e.unstaged.is_some()))
            .collect();
        left.sort();
        assert_eq!(
            left,
            [
                ("b".to_string(), true, false),
                ("half".to_string(), false, true)
            ]
        );

        assert!(repo.commit_selected("empty", &[], &[]).is_err());
    }

    #[test]
    fn commit_selected_works_for_the_first_commit() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        with_identity(&repo);
        write_file(dir.path(), "a", "a");
        write_file(dir.path(), "b", "b");
        repo.stage("b").unwrap();
        repo.commit_selected("first", &[], &strings(&["a"]))
            .unwrap();
        assert!(head_file(&repo, "a").is_some());
        assert!(head_file(&repo, "b").is_none());
        assert!(repo.status().unwrap()[0].staged.is_some());
    }

    #[test]
    fn ignored_files_are_listed_and_can_be_committed() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        with_identity(&repo);
        write_file(dir.path(), ".gitignore", "vendor/\n.env\n[x]/\n");
        write_file(dir.path(), ".env", "KEY=1\n");
        fs::create_dir_all(dir.path().join("vendor/lib")).unwrap();
        write_file(dir.path(), "vendor/autoload.php", "auto");
        write_file(dir.path(), "vendor/lib/a.php", "a");
        repo.stage(".gitignore").unwrap();
        commit_all(&repo, "first");

        assert!(repo.status().unwrap().is_empty());
        assert_eq!(repo.ignored("").unwrap(), [".env", "vendor/"]);
        assert_eq!(
            repo.ignored("vendor/").unwrap(),
            ["vendor/lib/", "vendor/autoload.php"]
        );
        let diff = repo.working_file_diff(".env", false).unwrap();
        assert!(diff.contains("+KEY=1"), "{diff}");

        repo.commit_selected("second", &[], &strings(&[".env", "vendor/"]))
            .unwrap();
        assert!(head_file(&repo, ".env").is_some());
        assert!(head_file(&repo, "vendor/autoload.php").is_some());
        assert!(head_file(&repo, "vendor/lib/a.php").is_some());
        assert!(repo.ignored("").unwrap().is_empty());
        assert!(repo.status().unwrap().is_empty());
    }

    #[test]
    fn stage_records_a_deleted_file() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        write_file(dir.path(), "a", "a");
        repo.stage("a").unwrap();
        commit_all(&repo, "first");
        fs::remove_file(dir.path().join("a")).unwrap();
        repo.stage("a").unwrap();
        assert_eq!(repo.status().unwrap()[0].staged, Some(FileStatus::Deleted));
        assert!(repo.stage("missing").is_err());
    }
}
