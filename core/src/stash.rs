//! Stashes: putting uncommitted changes aside, all of them or only some
//! files, and bringing them back. Uses git's own format, so stashes made
//! here work with `git stash` and the other way around.

use std::collections::HashSet;
use std::path::Path;

use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use serde::Serialize;

use crate::git::{DiffFileEntry, GitRepo};

const STASH_REF: &str = "refs/stash";

#[derive(Debug, Clone, Serialize)]
pub struct StashEntry {
    /// Its position: `stash@{index}`. Shifts when others are dropped, so
    /// everything else refers to a stash by `id`.
    pub index: usize,
    pub id: String,
    /// Without git's "On main: " prefix.
    pub message: String,
    /// The branch it was made on; `None` when HEAD was detached.
    pub branch: Option<String>,
    pub time: DateTime<Utc>,
    pub files: usize,
}

/// What to put into a new stash.
#[derive(Debug, Clone, serde::Deserialize)]
pub struct StashOptions {
    pub message: String,
    /// Only these files; everything when `None`.
    pub paths: Option<Vec<String>>,
    pub include_untracked: bool,
    /// Leaves staged changes staged (they are in the stash as well).
    pub keep_index: bool,
}

/// Splits "On main: message" and "WIP on main: 1234567 summary".
fn split_message(full: &str) -> (Option<String>, String) {
    let rest = full
        .strip_prefix("WIP on ")
        .or_else(|| full.strip_prefix("On "));
    match rest.and_then(|rest| rest.split_once(": ")) {
        Some((branch, message)) => (
            (branch != "(no branch)").then(|| branch.to_string()),
            message.trim_end().to_string(),
        ),
        None => (None, full.trim_end().to_string()),
    }
}

impl GitRepo {
    /// `(id, message)` of every stash, newest first.
    fn stash_log(&self) -> Result<Vec<(git2::Oid, String)>> {
        if self.repo.find_reference(STASH_REF).is_err() {
            return Ok(Vec::new());
        }
        let log = self.repo.reflog(STASH_REF)?;
        Ok(log
            .iter()
            .map(|e| (e.id_new(), e.message().unwrap_or_default().to_string()))
            .collect())
    }

    pub fn stashes(&self) -> Result<Vec<StashEntry>> {
        self.stash_log()?
            .into_iter()
            .enumerate()
            .map(|(index, (id, full))| {
                let (branch, message) = split_message(&full);
                let time = self.repo.find_commit(id)?.time().seconds();
                Ok(StashEntry {
                    index,
                    id: id.to_string(),
                    message,
                    branch,
                    time: DateTime::from_timestamp(time, 0).unwrap_or_default(),
                    files: self
                        .stash_diffs(id)?
                        .iter()
                        .map(|diff| diff.deltas().len())
                        .sum(),
                })
            })
            .collect()
    }

    /// The changes of tracked files, and the new files if it has any.
    fn stash_diffs(&self, id: git2::Oid) -> Result<Vec<git2::Diff<'_>>> {
        let stash = self.repo.find_commit(id)?;
        let mut diffs = vec![self.repo.diff_tree_to_tree(
            Some(&stash.parent(0)?.tree()?),
            Some(&stash.tree()?),
            None,
        )?];
        if let Ok(untracked) = stash.parent(2) {
            diffs.push(
                self.repo
                    .diff_tree_to_tree(None, Some(&untracked.tree()?), None)?,
            );
        }
        Ok(diffs)
    }

    /// The changed files in stash `id`, with their patches.
    pub fn stash_files(&self, id: &str) -> Result<Vec<DiffFileEntry>> {
        let mut files = Vec::new();
        for diff in self.stash_diffs(git2::Oid::from_str(id)?)? {
            files.extend(Self::diff_to_file_entries(&diff, usize::MAX)?);
        }
        Ok(files)
    }

    /// Stashes uncommitted changes and takes them out of the working tree.
    ///
    /// Not done with libgit2's own function: given some files only, that
    /// one throws away the changes of all the others.
    pub fn stash_save(&self, options: &StashOptions) -> Result<()> {
        let signature = self
            .repo
            .signature()
            .context("no user.name/user.email configured for this repository")?;
        let head = self
            .repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .context("Make a first commit before stashing.")?;
        if self.merge_state()?.is_some() {
            bail!("Finish or abort the merge or rebase in progress first.");
        }
        let index = self.repo.index()?;
        if index.has_conflicts() {
            bail!("Resolve all conflicts before stashing.");
        }

        let wanted: Option<HashSet<&str>> = options
            .paths
            .as_ref()
            .map(|paths| paths.iter().map(String::as_str).collect());
        let mut status_options = git2::StatusOptions::new();
        status_options
            .include_untracked(options.include_untracked)
            .recurse_untracked_dirs(true)
            .exclude_submodules(true);
        let mut tracked = Vec::new();
        let mut untracked = Vec::new();
        for entry in self.repo.statuses(Some(&mut status_options))?.iter() {
            let path = entry.path().context("file name is not valid UTF-8")?;
            // A folder is another repository inside this one.
            if path.ends_with('/') || wanted.as_ref().is_some_and(|w| !w.contains(path)) {
                continue;
            }
            if entry.status() == git2::Status::WT_NEW {
                untracked.push(path.to_string());
            } else {
                tracked.push((path.to_string(), entry.status()));
            }
        }
        if tracked.is_empty() && untracked.is_empty() {
            bail!("There is nothing to stash.");
        }

        // Three snapshots: what is staged, what is in the working tree,
        // and the new files.
        let head_tree = head.tree()?;
        let mut staged = git2::Index::new()?;
        staged.read_tree(&head_tree)?;
        let mut worktree = git2::Index::new()?;
        worktree.read_tree(&head_tree)?;
        let mut new_files = git2::Index::new()?;
        // Reads files into an index that is never saved.
        let scratch_repo = GitRepo::open(self.repo.workdir().context("repository has no files")?)?;
        let mut scratch = scratch_repo.repo.index()?;
        let copy = |from: &git2::Index, to: &mut git2::Index, path: &str| -> Result<()> {
            match from.get_path(Path::new(path), 0) {
                Some(entry) => to.add(&entry)?,
                None => {
                    if to.get_path(Path::new(path), 0).is_some() {
                        to.remove(Path::new(path), 0)?;
                    }
                }
            }
            Ok(())
        };
        const IN_WORKTREE: git2::Status = git2::Status::WT_NEW
            .union(git2::Status::WT_MODIFIED)
            .union(git2::Status::WT_DELETED)
            .union(git2::Status::WT_RENAMED)
            .union(git2::Status::WT_TYPECHANGE);
        // Removals first: a file may have taken the place of a folder.
        tracked.sort_by_key(|(path, _)| index.get_path(Path::new(path), 0).is_some());
        for (path, status) in &tracked {
            copy(&index, &mut staged, path)?;
            if status.intersects(IN_WORKTREE) {
                scratch_repo.add_to_index(&mut scratch, path)?;
            }
            copy(&scratch, &mut worktree, path)?;
        }
        for path in &untracked {
            scratch_repo.add_to_index(&mut scratch, path)?;
            copy(&scratch, &mut new_files, path)?;
        }

        let branch = self
            .current_branch_name()
            .unwrap_or_else(|| "(no branch)".to_string());
        let short_id = &head.id().to_string()[..7];
        let base = format!(
            "{branch}: {short_id} {}",
            head.summary().unwrap_or_default()
        );
        let commit = |message: &str, tree: &mut git2::Index, parents: &[&git2::Commit]| {
            let tree = self.repo.find_tree(tree.write_tree_to(&self.repo)?)?;
            let id = self
                .repo
                .commit(None, &signature, &signature, message, &tree, parents)?;
            self.repo.find_commit(id)
        };
        let staged = commit(&format!("index on {base}\n"), &mut staged, &[&head])?;
        let mut parents = vec![&head, &staged];
        let new_files = if untracked.is_empty() {
            None
        } else {
            Some(commit(
                &format!("untracked files on {base}\n"),
                &mut new_files,
                &[],
            )?)
        };
        parents.extend(&new_files);
        // One line: it goes into the reflog.
        let message = options
            .message
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        let message = if message.is_empty() {
            format!("WIP on {base}")
        } else {
            format!("On {branch}: {message}")
        };
        let stash = commit(&message, &mut worktree, &parents)?;
        self.repo.reference_ensure_log(STASH_REF)?;
        self.repo
            .reference(STASH_REF, stash.id(), true, &message)
            .context("failed to save the stash")?;

        // Saved; now take the changes out.
        if !options.keep_index {
            let mut index = self.repo.index()?;
            let mut original = git2::Index::new()?;
            original.read_tree(&head_tree)?;
            for (path, _) in &tracked {
                copy(&original, &mut index, path)?;
            }
            index.write()?;
        }
        let index = self.repo.index()?;
        let paths: Vec<&String> = tracked.iter().map(|(p, _)| p).chain(&untracked).collect();
        self.discard_files(&paths)?;
        // A new file that .gitignore matches isn't seen as untracked.
        let workdir = self.repo.workdir().context("repository has no files")?;
        for (path, _) in &tracked {
            let file = workdir.join(path);
            if index.get_path(Path::new(path), 0).is_none()
                && file.symlink_metadata().is_ok_and(|m| !m.is_dir())
            {
                std::fs::remove_file(&file)?;
            }
        }
        Ok(())
    }

    fn stash_index(&self, id: &str) -> Result<usize> {
        let id = git2::Oid::from_str(id)?;
        self.stash_log()?
            .iter()
            .position(|(stash, _)| *stash == id)
            .context("This stash no longer exists.")
    }

    /// Brings back the changes of stash `id`; `pop` then drops it. Returns
    /// the files left in conflict, in which case the stash is kept.
    pub fn stash_apply(&mut self, id: &str, pop: bool) -> Result<Vec<String>> {
        self.apply_stash(id, false)?;
        let conflicts = self.conflicted_paths()?;
        if pop && conflicts.is_empty() {
            self.stash_drop(id)?;
        }
        Ok(conflicts)
    }

    fn apply_stash(&mut self, id: &str, restore_index: bool) -> Result<()> {
        if self.merge_state()?.is_some() || self.repo.index()?.has_conflicts() {
            bail!("Finish the merge or resolve the conflicts first.");
        }
        let index = self.stash_index(id)?;
        let staged = self.check_nothing_overwritten(id)?;

        // libgit2 only applies onto a clean index, so what is staged (in
        // other files, by now) is set aside meanwhile.
        let mut aside = Vec::new();
        if !staged.is_empty() {
            let mut index = self.repo.index()?;
            let mut original = git2::Index::new()?;
            original.read_tree(&self.repo.head()?.peel_to_tree()?)?;
            for path in staged {
                let path = Path::new(&path);
                aside.push((path.to_path_buf(), index.get_path(path, 0)));
                match original.get_path(path, 0) {
                    Some(entry) => index.add(&entry)?,
                    None => index.remove(path, 0)?,
                }
            }
            index.write()?;
        }
        let mut options = git2::StashApplyOptions::new();
        if restore_index {
            options.reinstantiate_index();
        }
        let result = self
            .repo
            .stash_apply(index, Some(&mut options))
            .context("failed to apply the stash");
        if !aside.is_empty() {
            let mut index = self.repo.index()?;
            for (path, entry) in aside {
                match entry {
                    Some(entry) => index.add(&entry)?,
                    None => index.remove(&path, 0)?,
                }
            }
            index.write()?;
        }
        result
    }

    /// Fails when a file of stash `id` has uncommitted changes here, or a
    /// new file of it exists already. Returns the files that are staged.
    fn check_nothing_overwritten(&self, id: &str) -> Result<Vec<String>> {
        let mut options = git2::StatusOptions::new();
        options.include_untracked(true).recurse_untracked_dirs(true);
        let mut changed = HashSet::new();
        let mut staged = Vec::new();
        for entry in self.repo.statuses(Some(&mut options))?.iter() {
            let path = entry.path().context("file name is not valid UTF-8")?;
            changed.insert(path.to_string());
            if entry.status().intersects(
                git2::Status::INDEX_NEW
                    | git2::Status::INDEX_MODIFIED
                    | git2::Status::INDEX_DELETED
                    | git2::Status::INDEX_RENAMED
                    | git2::Status::INDEX_TYPECHANGE,
            ) {
                staged.push(path.to_string());
            }
        }
        let workdir = self.repo.workdir().context("repository has no files")?;
        for diff in self.stash_diffs(git2::Oid::from_str(id)?)? {
            for delta in diff.deltas() {
                let Some(path) = delta.new_file().path() else {
                    continue;
                };
                let name = path.to_string_lossy();
                if changed.contains(name.as_ref())
                    || (delta.status() == git2::Delta::Added
                        && workdir.join(path).symlink_metadata().is_ok())
                {
                    bail!(
                        "The stash would overwrite your version of {name}. \
                         Commit, stash or discard it first."
                    );
                }
            }
        }
        Ok(staged)
    }

    pub fn stash_drop(&mut self, id: &str) -> Result<()> {
        let index = self.stash_index(id)?;
        self.repo.stash_drop(index)?;
        Ok(())
    }

    /// Checks out a new branch `name` from the commit stash `id` was made
    /// on, applies the stash there (so without conflicts) and drops it.
    pub fn stash_branch(&mut self, id: &str, name: &str) -> Result<()> {
        if self.has_uncommitted_changes()? {
            bail!("Commit, stash or discard your changes first.");
        }
        self.stash_index(id)?;
        {
            let base = self.repo.find_commit(git2::Oid::from_str(id)?)?.parent(0)?;
            self.repo
                .branch(name, &base, false)
                .with_context(|| format!("failed to create branch: {name}"))?;
        }
        self.checkout_branch(name)?;
        self.apply_stash(id, true)?;
        self.stash_drop(id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    struct Fixture {
        dir: tempfile::TempDir,
        repo: GitRepo,
    }

    impl Fixture {
        fn new(files: &[&str]) -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path()).unwrap();
            let mut config = repo.repo.config().unwrap();
            config.set_str("user.name", "Test User").unwrap();
            config.set_str("user.email", "test@example.com").unwrap();
            let f = Self { dir, repo };
            for file in files {
                f.write(file, "one\n");
                f.repo.stage(file).unwrap();
            }
            f.commit("init");
            f
        }

        fn write(&self, name: &str, text: &str) {
            let path = self.dir.path().join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, text).unwrap();
        }

        fn read(&self, name: &str) -> Option<String> {
            fs::read_to_string(self.dir.path().join(name)).ok()
        }

        fn commit(&self, message: &str) {
            self.repo.commit_with_configured_identity(message).unwrap();
        }

        fn save(&self, message: &str, paths: Option<&[&str]>) {
            self.repo
                .stash_save(&StashOptions {
                    message: message.into(),
                    paths: paths.map(|p| p.iter().map(|s| s.to_string()).collect()),
                    include_untracked: true,
                    keep_index: false,
                })
                .unwrap();
        }

        fn newest(&self) -> StashEntry {
            self.repo.stashes().unwrap().remove(0)
        }

        fn changed(&self) -> Vec<String> {
            let mut paths: Vec<_> = self
                .repo
                .status()
                .unwrap()
                .into_iter()
                .map(|e| e.path)
                .collect();
            paths.sort();
            paths
        }
    }

    impl GitRepo {
        fn index_paths_staged(&self) -> Vec<String> {
            let status = self.status().unwrap();
            let staged = status.into_iter().filter(|e| e.staged.is_some());
            staged.map(|e| e.path).collect()
        }
    }

    #[test]
    fn stashes_everything_and_pops_it() {
        let mut f = Fixture::new(&["a.txt", "gone.txt", ".gitignore"]);
        f.write(".gitignore", "*.log\n");
        f.repo.stage(".gitignore").unwrap();
        f.commit("ignore logs");
        f.write("a.txt", "two\n");
        fs::remove_file(f.dir.path().join("gone.txt")).unwrap();
        f.write("dir/new.txt", "new\n");
        f.write("staged.txt", "staged\n");
        f.repo.stage("staged.txt").unwrap();
        f.write("forced.log", "added\n");
        f.repo.stage("forced.log").unwrap();
        f.write("other.log", "ignored\n");

        f.save("  my\nwork ", None);
        assert!(f.changed().is_empty(), "{:?}", f.changed());
        assert_eq!(f.read("a.txt").unwrap(), "one\n");
        assert_eq!(f.read("gone.txt").unwrap(), "one\n");
        for gone in ["dir/new.txt", "staged.txt", "forced.log"] {
            assert_eq!(f.read(gone), None, "{gone}");
        }
        assert_eq!(f.read("other.log").unwrap(), "ignored\n");

        let stash = f.newest();
        assert_eq!(stash.message, "my work");
        assert_eq!(stash.files, 5);
        assert!(stash.branch.is_some());
        let mut files: Vec<_> = f
            .repo
            .stash_files(&stash.id)
            .unwrap()
            .into_iter()
            .map(|e| e.path)
            .collect();
        files.sort();
        assert_eq!(
            files,
            [
                "a.txt",
                "dir/new.txt",
                "forced.log",
                "gone.txt",
                "staged.txt"
            ]
        );

        assert!(f.repo.stash_apply(&stash.id, true).unwrap().is_empty());
        assert!(f.repo.stashes().unwrap().is_empty());
        assert_eq!(f.read("a.txt").unwrap(), "two\n");
        assert_eq!(f.read("gone.txt"), None);
        assert_eq!(f.read("dir/new.txt").unwrap(), "new\n");
        assert_eq!(f.read("staged.txt").unwrap(), "staged\n");
        assert_eq!(f.read("forced.log").unwrap(), "added\n");
    }

    #[test]
    fn stashes_only_the_given_files() {
        let mut f = Fixture::new(&["a.txt", "b.txt", "c.txt"]);
        for file in ["a.txt", "b.txt", "c.txt", "new.txt", "keep.txt"] {
            f.write(file, "two\n");
        }
        f.repo.stage("a.txt").unwrap();
        f.write("a.txt", "three\n");
        f.repo.stage("c.txt").unwrap();

        f.save("", Some(&["a.txt", "new.txt"]));
        assert_eq!(f.changed(), ["b.txt", "c.txt", "keep.txt"]);
        assert_eq!(f.read("b.txt").unwrap(), "two\n");
        assert_eq!(f.read("keep.txt").unwrap(), "two\n");
        // Others keep their staged state.
        assert!(f
            .repo
            .status()
            .unwrap()
            .iter()
            .any(|e| e.path == "c.txt" && e.staged.is_some() && e.unstaged.is_none()));

        let stash = f.newest();
        assert_eq!(stash.files, 2);
        assert!(stash.message.ends_with("init"), "{}", stash.message);
        assert!(f.repo.stash_apply(&stash.id, true).unwrap().is_empty());
        assert_eq!(f.read("a.txt").unwrap(), "three\n");
        assert_eq!(f.read("b.txt").unwrap(), "two\n");
        assert_eq!(f.read("new.txt").unwrap(), "two\n");
        // Still staged after popping.
        assert_eq!(f.repo.index_paths_staged(), ["c.txt"]);
    }

    #[test]
    fn keeps_staged_changes_when_asked() {
        let f = Fixture::new(&["a.txt", "b.txt"]);
        f.write("a.txt", "two\n");
        f.repo.stage("a.txt").unwrap();
        f.write("b.txt", "two\n");
        f.write("new.txt", "new\n");
        f.repo
            .stash_save(&StashOptions {
                message: String::new(),
                paths: None,
                include_untracked: false,
                keep_index: true,
            })
            .unwrap();
        assert_eq!(f.changed(), ["a.txt", "new.txt"]);
        assert_eq!(f.read("a.txt").unwrap(), "two\n");
        assert_eq!(f.read("b.txt").unwrap(), "one\n");
    }

    #[test]
    fn a_conflicting_pop_keeps_the_stash() {
        let mut f = Fixture::new(&["a.txt"]);
        f.write("a.txt", "stashed\n");
        f.save("x", None);
        f.write("a.txt", "committed\n");
        f.repo.stage("a.txt").unwrap();
        f.commit("other");
        let id = f.newest().id;
        assert_eq!(f.repo.stash_apply(&id, true).unwrap(), ["a.txt"]);
        assert!(f.read("a.txt").unwrap().contains("<<<<<<<"));
        assert_eq!(f.repo.stashes().unwrap().len(), 1);
    }

    #[test]
    fn applying_never_overwrites_uncommitted_changes() {
        let mut f = Fixture::new(&["a.txt"]);
        f.write("a.txt", "stashed\n");
        f.write("new.txt", "stashed\n");
        f.save("x", None);
        let id = f.newest().id;
        f.write("a.txt", "precious\n");
        assert!(f.repo.stash_apply(&id, true).is_err());
        assert_eq!(f.read("a.txt").unwrap(), "precious\n");
        assert_eq!(f.read("new.txt"), None);
        f.write("a.txt", "one\n");
        f.write("new.txt", "precious\n");
        assert!(f.repo.stash_apply(&id, true).is_err());
        assert_eq!(f.read("new.txt").unwrap(), "precious\n");
        assert_eq!(f.repo.stashes().unwrap().len(), 1);
    }

    #[test]
    fn drops_the_right_one_and_makes_a_branch() {
        let mut f = Fixture::new(&["a.txt"]);
        for text in ["first\n", "second\n"] {
            f.write("a.txt", text);
            f.save(text.trim(), None);
        }
        let ids: Vec<_> = f
            .repo
            .stashes()
            .unwrap()
            .into_iter()
            .map(|s| s.id)
            .collect();
        f.repo.stash_drop(&ids[1]).unwrap();
        assert_eq!(f.newest().message, "second");
        assert!(f.repo.stash_drop(&ids[1]).is_err());

        f.write("a.txt", "committed\n");
        f.repo.stage("a.txt").unwrap();
        f.commit("other");
        f.repo.stash_branch(&ids[0], "from-stash").unwrap();
        assert_eq!(f.repo.current_branch_name().as_deref(), Some("from-stash"));
        assert_eq!(f.read("a.txt").unwrap(), "second\n");
        assert!(f.repo.stashes().unwrap().is_empty());
    }

    /// Made here, popped by git, where git is installed.
    #[test]
    fn git_can_pop_our_stash() {
        let f = Fixture::new(&["a.txt", "b.txt"]);
        f.write("a.txt", "two\n");
        f.write("b.txt", "two\n");
        f.write("new.txt", "new\n");
        f.save("ours", Some(&["a.txt", "new.txt"]));
        let Ok(output) = std::process::Command::new("git")
            .args(["-c", "safe.directory=*", "stash", "pop"])
            .current_dir(f.dir.path())
            .output()
        else {
            return;
        };
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(f.changed(), ["a.txt", "b.txt", "new.txt"]);
    }
}
