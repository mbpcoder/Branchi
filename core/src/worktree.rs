//! Worktrees: more folders for the same repository, each with its own
//! branch checked out.

use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::Serialize;

use crate::git::GitRepo;

#[derive(Debug, Clone, Serialize)]
pub struct WorktreeInfo {
    pub path: String,
    /// `None` when HEAD is detached.
    pub branch: Option<String>,
    /// The repository's own folder, which can't be removed.
    pub is_main: bool,
    /// The one this list was asked from.
    pub is_current: bool,
    pub locked: bool,
    /// Its folder is gone.
    pub missing: bool,
}

/// Compares folders whatever way they are written.
fn same_folder(a: &Path, b: &Path) -> bool {
    let full = |p: &Path| p.canonicalize().unwrap_or_else(|_| p.to_path_buf());
    full(a) == full(b)
}

fn display(path: &Path) -> String {
    let text = path.to_string_lossy();
    let trimmed = text.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() { &text } else { trimmed }.to_string()
}

/// The branch HEAD points at, also when it has no commits yet.
fn head_branch(repo: &git2::Repository) -> Option<String> {
    let head = repo.find_reference("HEAD").ok()?;
    let target = head.symbolic_target()?;
    target.strip_prefix("refs/heads/").map(str::to_string)
}

impl GitRepo {
    fn linked_worktrees(&self) -> Result<Vec<git2::Worktree>> {
        Ok(self
            .repo
            .worktrees()?
            .iter()
            .flatten()
            .filter_map(|name| self.repo.find_worktree(name).ok())
            .collect())
    }

    /// The main folder first, then the others by path.
    pub fn worktrees(&self) -> Result<Vec<WorktreeInfo>> {
        let current = self.repo.workdir().map(Path::to_path_buf);
        let is_current = |path: &Path| current.as_deref().is_some_and(|c| same_folder(c, path));
        let mut list = Vec::new();
        // A bare repository has no folder of its own.
        let main = git2::Repository::open(self.repo.commondir())?;
        if let Some(path) = main.workdir() {
            list.push(WorktreeInfo {
                path: display(path),
                branch: head_branch(&main),
                is_main: true,
                is_current: is_current(path),
                locked: false,
                missing: false,
            });
        }
        let mut linked: Vec<_> = self
            .linked_worktrees()?
            .iter()
            .map(|worktree| {
                let opened = git2::Repository::open_from_worktree(worktree).ok();
                WorktreeInfo {
                    path: display(worktree.path()),
                    branch: opened.as_ref().and_then(head_branch),
                    is_main: false,
                    is_current: is_current(worktree.path()),
                    locked: !matches!(worktree.is_locked(), Ok(git2::WorktreeLockStatus::Unlocked)),
                    missing: !worktree.path().exists(),
                }
            })
            .collect();
        linked.sort_by(|a, b| a.path.cmp(&b.path));
        list.extend(linked);
        Ok(list)
    }

    /// Fails when `branch` is checked out in another worktree, where moving
    /// or checking it out would make that folder look changed.
    pub(crate) fn ensure_not_in_other_worktree(&self, branch: &str) -> Result<()> {
        let other = self
            .worktrees()?
            .into_iter()
            .find(|w| !w.is_current && w.branch.as_deref() == Some(branch));
        match other {
            Some(other) => bail!("'{branch}' is checked out in {}", other.path),
            None => Ok(()),
        }
    }

    /// Creates a worktree in the new folder `path` with `branch` checked
    /// out. With `start`, `branch` is created from that branch first.
    pub fn add_worktree(&self, path: &str, branch: &str, start: Option<&str>) -> Result<()> {
        let folder = PathBuf::from(path);
        if !folder.is_absolute() {
            bail!("Choose a full folder path.");
        }
        let existed = folder.exists();
        if existed && std::fs::read_dir(&folder).map_or(true, |mut f| f.next().is_some()) {
            bail!("{path} already exists and is not empty.");
        }
        if start.is_some() {
            self.create_branch(branch, start)?;
        } else {
            self.ensure_not_in_other_worktree(branch)?;
        }
        let result = self.create_worktree(&folder, existed, branch);
        if result.is_err() && start.is_some() {
            // Don't leave the new branch behind.
            let _ = self.delete_branch(branch, false);
        }
        result
    }

    fn create_worktree(&self, folder: &Path, existed: bool, branch: &str) -> Result<()> {
        let base = folder
            .file_name()
            .and_then(|n| n.to_str())
            .context("Choose a folder name.")?;
        let taken = |name: &str| self.repo.commondir().join("worktrees").join(name).exists();
        let name = std::iter::once(base.to_string())
            .chain((1..).map(|n| format!("{base}{n}")))
            .find(|name| !taken(name))
            .context("no free worktree name")?;
        if let Some(parent) = folder.parent() {
            std::fs::create_dir_all(parent)?;
        }
        if existed {
            // It has to be created by libgit2.
            std::fs::remove_dir(folder)?;
        }
        let reference = self
            .repo
            .find_branch(branch, git2::BranchType::Local)
            .with_context(|| format!("local branch not found: {branch}"))?
            .into_reference();
        let mut options = git2::WorktreeAddOptions::new();
        options.reference(Some(&reference));
        self.repo
            .worktree(&name, folder, Some(&options))
            .with_context(|| format!("failed to create a worktree in {}", folder.display()))?;
        Ok(())
    }

    fn find_worktree_at(&self, path: &str) -> Result<git2::Worktree> {
        self.linked_worktrees()?
            .into_iter()
            .find(|w| same_folder(w.path(), Path::new(path)))
            .with_context(|| format!("no worktree in {path}"))
    }

    /// A locked worktree can't be removed.
    pub fn set_worktree_locked(&self, path: &str, locked: bool) -> Result<()> {
        let worktree = self.find_worktree_at(path)?;
        if locked {
            worktree.lock(None)?;
        } else {
            worktree.unlock()?;
        }
        Ok(())
    }

    /// Deletes the worktree's folder; its branch stays. Without `force`,
    /// fails when it has uncommitted changes or new files.
    pub fn remove_worktree(&self, path: &str, force: bool) -> Result<()> {
        let worktree = self.find_worktree_at(path)?;
        if !matches!(worktree.is_locked()?, git2::WorktreeLockStatus::Unlocked) {
            bail!("This worktree is locked. Unlock it first.");
        }
        if worktree.path().exists() && !force {
            let opened = GitRepo::open(worktree.path())?;
            if !opened.status()?.is_empty() {
                bail!("This worktree has uncommitted changes.");
            }
        }
        let mut options = git2::WorktreePruneOptions::new();
        options.valid(true).working_tree(true);
        worktree
            .prune(Some(&mut options))
            .with_context(|| format!("failed to remove {path}"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup() -> (tempfile::TempDir, GitRepo, String) {
        let dir = tempfile::tempdir().unwrap();
        let main = dir.path().join("shop");
        let repo = GitRepo::init(&main).unwrap();
        std::fs::write(main.join("a.txt"), "one").unwrap();
        repo.stage("a.txt").unwrap();
        repo.commit("init", "Test User", "test@example.com")
            .unwrap();
        let folder = dir.path().join("shop-x").to_str().unwrap().to_string();
        (dir, repo, folder)
    }

    #[test]
    fn adds_lists_locks_and_removes() {
        let (dir, repo, folder) = setup();
        let base = repo.current_branch_name().unwrap();
        repo.add_worktree(&folder, "feature/x", Some(&base))
            .unwrap();

        let linked = GitRepo::open(&folder).unwrap();
        let list = linked.worktrees().unwrap();
        assert_eq!(list.len(), 2);
        assert!(list[0].is_main && !list[0].is_current);
        assert_eq!(list[0].branch.as_deref(), Some(base.as_str()));
        assert!(!list[1].is_main && list[1].is_current && !list[1].locked);
        assert_eq!(list[1].branch.as_deref(), Some("feature/x"));

        // The same branch can't be used twice.
        assert!(repo.checkout_branch("feature/x").is_err());
        let second = dir.path().join("second");
        assert!(repo
            .add_worktree(second.to_str().unwrap(), "feature/x", None)
            .is_err());
        assert!(!second.exists());

        repo.set_worktree_locked(&folder, true).unwrap();
        assert!(repo.worktrees().unwrap()[1].locked);
        assert!(repo.remove_worktree(&folder, true).is_err());
        repo.set_worktree_locked(&folder, false).unwrap();

        std::fs::write(Path::new(&folder).join("new.txt"), "x").unwrap();
        assert!(repo.remove_worktree(&folder, false).is_err());
        assert!(Path::new(&folder).exists());
        repo.remove_worktree(&folder, true).unwrap();
        assert!(!Path::new(&folder).exists());
        assert_eq!(repo.worktrees().unwrap().len(), 1);
        // Its branch is still there, and can be used again.
        repo.add_worktree(&folder, "feature/x", None).unwrap();
        assert!(repo
            .remove_worktree(&repo.worktrees().unwrap()[0].path, true)
            .is_err());
    }

    #[test]
    fn a_refused_checkout_changes_no_files() {
        let (_dir, repo, folder) = setup();
        let base = repo.current_branch_name().unwrap();
        repo.add_worktree(&folder, "x", Some(&base)).unwrap();
        let linked = GitRepo::open(&folder).unwrap();
        std::fs::write(Path::new(&folder).join("a.txt"), "two").unwrap();
        linked.stage("a.txt").unwrap();
        linked
            .commit("two", "Test User", "test@example.com")
            .unwrap();
        assert!(repo.checkout_branch("x").is_err());
        assert!(repo.status().unwrap().is_empty());
    }

    #[test]
    fn a_failed_add_leaves_nothing_behind() {
        let (_dir, repo, folder) = setup();
        let base = repo.current_branch_name().unwrap();
        std::fs::create_dir(&folder).unwrap();
        std::fs::write(Path::new(&folder).join("mine.txt"), "x").unwrap();
        assert!(repo.add_worktree(&folder, "x", Some(&base)).is_err());
        assert!(repo.branches().unwrap().iter().all(|b| b.name != "x"));

        // An empty folder is fine, and a deleted one can still be removed.
        std::fs::remove_file(Path::new(&folder).join("mine.txt")).unwrap();
        repo.add_worktree(&folder, "x", Some(&base)).unwrap();
        std::fs::remove_dir_all(&folder).unwrap();
        assert!(repo.worktrees().unwrap()[1].missing);
        repo.remove_worktree(&folder, false).unwrap();
        assert_eq!(repo.worktrees().unwrap().len(), 1);
    }
}
