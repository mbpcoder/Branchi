//! The commits that changed one file, across renames, like
//! `git log --follow`.

use anyhow::{Context, Result};
use git2::{Commit, DiffFindOptions, DiffOptions, Oid};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::{BinaryHeap, HashSet};
use std::path::Path;

use crate::git::{CommitInfo, DiffFileEntry, GitRepo};

/// Commits looked at for one page, so the app can show what was found and
/// stop when the user closes it: most commits don't touch the file.
const MAX_VISITED: usize = 5_000;

#[derive(Debug, Clone, Default, Deserialize)]
pub struct FileHistoryQuery {
    /// Relative to the repository, with `/`.
    pub file: String,
    /// The previous page's `next`, or empty for the first page.
    #[serde(default)]
    pub from: Vec<Position>,
    pub limit: usize,
}

/// A commit whose history is still to be looked at, and the file's path in
/// it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Position {
    pub commit: String,
    pub file: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct FileCommit {
    #[serde(flatten)]
    pub commit: CommitInfo,
    /// The file's path in this commit.
    pub file: String,
    /// Its path before, if this commit renamed it.
    pub old_file: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct FileHistoryPage {
    /// Newest first. May be empty before the end of history.
    pub commits: Vec<FileCommit>,
    /// Where the next page continues; empty at the end of history.
    pub next: Vec<Position>,
}

/// What a path holds: its content and mode.
type Entry = Option<(Oid, i32)>;

/// A [`Position`] in the walk, which takes the newest commit first.
struct Pending<'repo> {
    commit: Commit<'repo>,
    file: String,
    entry: Entry,
    /// Keeps parents in order when times are equal.
    order: usize,
}

impl Ord for Pending<'_> {
    fn cmp(&self, other: &Self) -> Ordering {
        let time = |pending: &Self| pending.commit.time().seconds();
        time(self)
            .cmp(&time(other))
            .then(other.order.cmp(&self.order))
    }
}

impl PartialOrd for Pending<'_> {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Pending<'_> {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other).is_eq()
    }
}

impl Eq for Pending<'_> {}

/// The commits to look at, each only once.
#[derive(Default)]
struct Walk<'repo> {
    pending: BinaryHeap<Pending<'repo>>,
    seen: HashSet<(Oid, String)>,
}

impl<'repo> Walk<'repo> {
    fn push(&mut self, commit: Commit<'repo>, file: String, entry: Entry) {
        let order = self.seen.len();
        if self.seen.insert((commit.id(), file.clone())) {
            self.pending.push(Pending {
                commit,
                file,
                entry,
                order,
            });
        }
    }
}

impl GitRepo {
    /// The commits of HEAD's history that changed a file.
    pub fn file_history(&self, query: &FileHistoryQuery) -> Result<FileHistoryPage> {
        let mut walk = Walk::default();
        if query.from.is_empty() {
            // Not in an empty repository.
            if let Ok(head) = self.repo.head() {
                let commit = head.peel_to_commit()?;
                let entry = entry_of(&commit, &query.file)?;
                walk.push(commit, query.file.clone(), entry);
            }
        }
        for position in &query.from {
            let commit = self.find_commit(&position.commit)?;
            let entry = entry_of(&commit, &position.file)?;
            walk.push(commit, position.file.clone(), entry);
        }

        let mut commits: Vec<FileCommit> = Vec::new();
        let mut visited = 0;
        while commits.len() < query.limit && visited < MAX_VISITED {
            let Some(current) = walk.pending.pop() else {
                break;
            };
            visited += 1;
            let Some(old_file) = self.visit(&mut walk, &current)? else {
                continue;
            };
            let id = current.commit.id().to_string();
            if commits.iter().all(|c| c.commit.id != id) {
                commits.push(FileCommit {
                    commit: CommitInfo::of(&current.commit),
                    file: current.file,
                    old_file,
                });
            }
        }

        let next = walk.pending.into_sorted_vec().into_iter().rev();
        Ok(FileHistoryPage {
            commits,
            next: next
                .map(|pending| Position {
                    commit: pending.commit.id().to_string(),
                    file: pending.file,
                })
                .collect(),
        })
    }

    /// Goes on to the parents of `current`. `None` if it didn't change the
    /// file, otherwise the file's path before, if that was another.
    fn visit<'repo>(
        &'repo self,
        walk: &mut Walk<'repo>,
        current: &Pending<'repo>,
    ) -> Result<Option<Option<String>>> {
        let mut parents = Vec::new();
        for parent in current.commit.parents() {
            let entry = entry_of(&parent, &current.file)?;
            // Like git, a merge that took one side's version only leads
            // there; the other side's changes didn't last.
            if entry == current.entry {
                walk.push(parent, current.file.clone(), entry);
                return Ok(None);
            }
            parents.push((parent, entry));
        }
        if parents.is_empty() {
            return Ok(current.entry.is_some().then_some(None));
        }

        if parents.iter().any(|(_, entry)| entry.is_some()) {
            for (parent, entry) in parents {
                if entry.is_some() {
                    walk.push(parent, current.file.clone(), entry);
                }
            }
            return Ok(Some(None));
        }
        // New here, unless it had another name.
        let mut renamed = None;
        for (parent, _) in parents {
            if let Some(old) = self.name_before(&parent, &current.commit, &current.file)? {
                let entry = entry_of(&parent, &old)?;
                walk.push(parent, old.clone(), entry);
                renamed.get_or_insert(old);
            }
        }
        Ok(Some(renamed))
    }

    /// The name in `parent` of a `file` that is new in `commit`.
    fn name_before(
        &self,
        parent: &Commit<'_>,
        commit: &Commit<'_>,
        file: &str,
    ) -> Result<Option<String>> {
        let (old, new) = (parent.tree()?, commit.tree()?);
        let mut diff = self.repo.diff_tree_to_tree(Some(&old), Some(&new), None)?;
        diff.find_similar(Some(DiffFindOptions::new().renames(true)))?;
        let renamed = diff.deltas().find(|delta| {
            delta.status() == git2::Delta::Renamed
                && delta.new_file().path() == Some(Path::new(file))
        });
        Ok(renamed.and_then(|delta| {
            let path = delta.old_file().path()?;
            path.to_str().map(str::to_string)
        }))
    }

    /// What commit `id` changed in `file` against its first parent;
    /// `old_file` is its path before, if the commit renamed it.
    pub fn file_commit_diff(
        &self,
        id: &str,
        file: &str,
        old_file: Option<&str>,
    ) -> Result<Vec<DiffFileEntry>> {
        let commit = self.find_commit(id)?;
        let parent = commit.parents().next().map(|p| p.tree()).transpose()?;
        let mut options = DiffOptions::new();
        // A name like `a[1].txt` is no pattern.
        options.disable_pathspec_match(true).pathspec(file);
        if let Some(old_file) = old_file {
            options.pathspec(old_file);
        }
        let mut diff = self.repo.diff_tree_to_tree(
            parent.as_ref(),
            Some(&commit.tree()?),
            Some(&mut options),
        )?;
        if old_file.is_some() {
            diff.find_similar(Some(DiffFindOptions::new().renames(true)))?;
        }
        Self::diff_to_file_entries(&diff, usize::MAX)
    }

    fn find_commit(&self, id: &str) -> Result<Commit<'_>> {
        let oid = Oid::from_str(id).with_context(|| format!("invalid commit id: {id}"))?;
        Ok(self.repo.find_commit(oid)?)
    }
}

fn entry_of(commit: &Commit<'_>, file: &str) -> Result<Entry> {
    match commit.tree()?.get_path(Path::new(file)) {
        Ok(entry) => Ok(Some((entry.id(), entry.filemode()))),
        Err(e) if e.code() == git2::ErrorCode::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::git::FileStatus;

    struct Fixture {
        dir: tempfile::TempDir,
        repo: GitRepo,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path()).unwrap();
            let mut config = repo.local_config().unwrap();
            config.set_str("user.name", "Sara").unwrap();
            config.set_str("user.email", "sara@example.com").unwrap();
            Self { dir, repo }
        }

        fn git(&self, args: &[&str]) {
            let output = std::process::Command::new("git")
                .arg("-C")
                .arg(self.dir.path())
                .args(args)
                .output()
                .unwrap();
            assert!(output.status.success(), "{args:?}: {output:?}");
        }

        /// Writes `text` to `file` and commits everything.
        fn commit(&self, file: &str, text: &str, message: &str) {
            std::fs::write(self.dir.path().join(file), text).unwrap();
            self.git(&["add", "-A"]);
            self.git(&["commit", "-m", message]);
        }

        fn page(&self, from: Vec<Position>, limit: usize) -> FileHistoryPage {
            self.repo
                .file_history(&FileHistoryQuery {
                    file: "a.txt".into(),
                    from,
                    limit,
                })
                .unwrap()
        }

        fn summaries(&self) -> Vec<String> {
            summaries(&self.page(Vec::new(), 100))
        }
    }

    fn summaries(page: &FileHistoryPage) -> Vec<String> {
        page.commits
            .iter()
            .map(|c| c.commit.summary.clone())
            .collect()
    }

    const TEXT: &str = "one\ntwo\nthree\nfour\nfive\n";

    #[test]
    fn follows_a_file_across_renames() {
        let f = Fixture::new();
        assert!(f.summaries().is_empty());
        f.commit("old.txt", TEXT, "add");
        f.commit("other.txt", "x", "unrelated");
        f.git(&["mv", "old.txt", "a.txt"]);
        f.commit("a.txt", &format!("{TEXT}six\n"), "rename");
        // The old name now belongs to another file.
        f.commit("old.txt", "something else", "reuse");
        f.commit("a.txt", "changed", "change");

        let page = f.page(Vec::new(), 100);
        assert_eq!(summaries(&page), ["change", "rename", "add"]);
        assert!(page.next.is_empty());
        let (rename, add) = (&page.commits[1], &page.commits[2]);
        assert_eq!(rename.old_file.as_deref(), Some("old.txt"));
        assert_eq!((add.file.as_str(), &add.old_file), ("old.txt", &None));

        let diff = f
            .repo
            .file_commit_diff(&rename.commit.id, "a.txt", Some("old.txt"))
            .unwrap();
        assert_eq!(diff.len(), 1);
        assert_eq!((diff[0].additions, diff[0].deletions), (1, 0));
        assert!(matches!(diff[0].status, FileStatus::Renamed));
    }

    #[test]
    fn a_page_continues_where_the_last_one_ended() {
        let f = Fixture::new();
        for i in 1..=5 {
            f.commit("a.txt", &i.to_string(), &format!("a{i}"));
            f.commit("b.txt", &i.to_string(), &format!("b{i}"));
        }
        let mut found = Vec::new();
        let mut page = f.page(Vec::new(), 2);
        loop {
            found.extend(summaries(&page));
            if page.next.is_empty() {
                break;
            }
            page = f.page(page.next, 2);
        }
        assert_eq!(found, ["a5", "a4", "a3", "a2", "a1"]);
    }

    #[test]
    fn a_deleted_file_has_a_history() {
        let f = Fixture::new();
        f.commit("a.txt", TEXT, "add");
        f.git(&["rm", "a.txt"]);
        f.commit("b.txt", "b", "delete");
        assert_eq!(f.summaries(), ["delete", "add"]);
    }

    #[test]
    fn lists_both_sides_of_a_merge_only_if_both_changed_it() {
        let f = Fixture::new();
        f.commit("a.txt", TEXT, "add");
        f.git(&["branch", "-M", "main"]);
        f.git(&["checkout", "-b", "side"]);
        f.commit("a.txt", &format!("{TEXT}six\n"), "side");
        f.git(&["checkout", "main"]);
        f.commit("b.txt", "b", "main 1");
        f.git(&["merge", "side", "-m", "merge 1"]);
        // The merge itself changed nothing.
        assert_eq!(f.summaries(), ["side", "add"]);

        f.git(&["checkout", "side"]);
        f.commit("a.txt", &format!("{TEXT}six\nseven\n"), "side 2");
        f.git(&["checkout", "main"]);
        f.commit("a.txt", &format!("zero\n{TEXT}six\n"), "main 2");
        f.git(&["merge", "side", "-m", "merge 2"]);
        let mut all = f.summaries();
        assert_eq!(all[0], "merge 2");
        all.sort();
        assert_eq!(all, ["add", "main 2", "merge 2", "side", "side 2"]);
    }
}
