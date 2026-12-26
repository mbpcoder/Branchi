//! Changing what was committed: amending or undoing the last commit,
//! reverting one, and cherry-picking one from another branch.

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

use crate::git::{GitRepo, StatusEntry};
use crate::merge::{MergeOutcome, MergeResult};
use crate::signing::SigningFailed;

/// The checked-out commit, for amending or undoing it.
#[derive(Debug, Clone, Serialize)]
pub struct LastCommit {
    pub id: String,
    pub message: String,
    /// Already on a remote, so changing it needs a force push.
    pub pushed: bool,
    /// Not for the first commit or a merge.
    pub can_undo: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AmendOptions {
    /// The commit to amend, which must still be the last one.
    pub commit_id: String,
    pub message: String,
    /// Files to add to it, as in [`GitRepo::commit_selected`].
    pub staged: Vec<String>,
    pub worktree: Vec<String>,
    /// See [`GitRepo::without_hooks`].
    #[serde(default)]
    pub skip_hooks: bool,
}

impl GitRepo {
    /// `None` before the first commit.
    pub fn last_commit(&self) -> Result<Option<LastCommit>> {
        let Some(head) = self.head_commit() else {
            return Ok(None);
        };
        let mut unpushed = self.repo.revwalk()?;
        unpushed.push(head.id())?;
        unpushed.hide_glob("refs/remotes/*")?;
        Ok(Some(LastCommit {
            id: head.id().to_string(),
            message: head.message().unwrap_or_default().trim_end().to_string(),
            pushed: unpushed.next().is_none(),
            can_undo: head.parent_count() == 1,
        }))
    }

    fn head_commit(&self) -> Option<git2::Commit<'_>> {
        self.repo.head().ok()?.peel_to_commit().ok()
    }

    /// HEAD's commit, if it is still `id` and nothing is in progress.
    fn last_commit_to_change(&self, id: &str) -> Result<git2::Commit<'_>> {
        if self.merge_state()?.is_some() {
            bail!("Finish the merge or rebase in progress first.");
        }
        let head = self.head_commit().context("There is no commit yet.")?;
        if head.id().to_string() != id {
            bail!("The last commit has changed since. Refresh and try again.");
        }
        Ok(head)
    }

    /// Replaces the last commit with one that has the new message and the
    /// given files added. Keeps its author and parents. Anything else that
    /// is staged stays staged. Runs the commit hooks. Returns the new
    /// commit's id.
    pub fn amend(&self, options: &AmendOptions) -> Result<String> {
        let head = self.last_commit_to_change(&options.commit_id)?;
        let committer = self
            .repo
            .signature()
            .context("no user.name/user.email configured for this repository")?;
        let mut index = self.repo.index()?;
        if index.has_conflicts() {
            bail!("Resolve all conflicts before committing.");
        }
        let tree =
            self.selected_tree(&mut index, Some(&head), &options.staged, &options.worktree)?;
        let (tree, message) = self.before_commit(
            "pre-commit",
            &["commit", &options.commit_id],
            &mut index,
            tree.id(),
            &options.message,
        )?;
        let tree = self.repo.find_tree(tree)?;
        let id = self.new_amended_commit(&head, &committer, &message, &tree)?;
        index.write()?;
        self.move_head(Some(head.id()), id, "commit (amend)")?;
        self.after_commit();
        Ok(id.to_string())
    }

    /// Takes the last commit back, leaving its changes staged (like
    /// `git reset --soft HEAD~1`).
    pub fn undo_commit(&self, id: &str) -> Result<()> {
        let head = self.last_commit_to_change(id)?;
        if head.parent_count() != 1 {
            bail!("The first commit and merges can't be undone. Revert it instead.");
        }
        self.repo
            .reset(head.parent(0)?.as_object(), git2::ResetType::Soft, None)?;
        Ok(())
    }

    /// Adds a commit that takes back what commit `id` changed. A merge is
    /// taken back as a whole, compared with its first parent. With
    /// conflicts it is left in progress, like a merge.
    pub fn revert_commit(&self, id: &str) -> Result<MergeOutcome> {
        let commit = self.commit_to_apply(id)?;
        let mut options = git2::RevertOptions::new();
        options.checkout_builder(conflict_checkout());
        if commit.parent_count() > 1 {
            options.mainline(1);
        }
        self.repo
            .revert(&commit, Some(&mut options))
            .with_context(|| format!("failed to revert {id}"))?;
        let message = format!(
            "Revert \"{}\"\n\nThis reverts commit {id}.",
            commit.summary().unwrap_or_default()
        );
        self.finish_apply(&message)
    }

    /// Copies commit `id` onto the current branch, keeping its message and
    /// author. With conflicts it is left in progress, like a merge.
    pub fn cherry_pick(&self, id: &str) -> Result<MergeOutcome> {
        let commit = self.commit_to_apply(id)?;
        let mut options = git2::CherrypickOptions::new();
        options.checkout_builder(conflict_checkout());
        if commit.parent_count() > 1 {
            options.mainline(1);
        }
        self.repo
            .cherrypick(&commit, Some(&mut options))
            .with_context(|| format!("failed to cherry-pick {id}"))?;
        self.finish_apply(commit.message().unwrap_or_default())
    }

    fn commit_to_apply(&self, id: &str) -> Result<git2::Commit<'_>> {
        if self.merge_state()?.is_some() {
            bail!("Finish the merge or rebase in progress first.");
        }
        if self.has_uncommitted_changes()? {
            bail!("Commit, stash or discard your changes first.");
        }
        self.repo
            .signature()
            .context("no user.name/user.email configured for this repository")?;
        self.repo
            .find_commit(git2::Oid::from_str(id)?)
            .with_context(|| format!("commit not found: {id}"))
    }

    fn finish_apply(&self, message: &str) -> Result<MergeOutcome> {
        // Prefills the commit form when there are conflicts.
        std::fs::write(self.repo.path().join("MERGE_MSG"), message)?;
        let conflicts = self.conflicted_paths()?;
        if !conflicts.is_empty() {
            return Ok(MergeOutcome {
                result: MergeResult::Conflicts,
                commit_id: None,
                conflicts,
            });
        }
        let tree = self.repo.index()?.write_tree()?;
        if self.head_commit().is_some_and(|h| h.tree_id() == tree) {
            // Everything it would change is that way already.
            self.repo.cleanup_state()?;
            return Ok(MergeOutcome {
                result: MergeResult::UpToDate,
                commit_id: None,
                conflicts,
            });
        }
        // Without hooks, like git: the change was checked when first made.
        let id = match self.commit_index(message, None) {
            Err(e) if e.is::<SigningFailed>() => {
                self.abort_apply()?;
                return Err(e);
            }
            result => result?,
        };
        Ok(MergeOutcome {
            result: MergeResult::Committed,
            commit_id: Some(id),
            conflicts,
        })
    }

    /// Cancels a revert or cherry-pick in progress. Only the files it
    /// changed go back: one started in a terminal may have run next to
    /// other uncommitted edits.
    pub(crate) fn abort_apply(&self) -> Result<()> {
        let head = self.repo.head()?.peel_to_commit()?;
        let mut paths: Vec<PathBuf> = self
            .status()?
            .into_iter()
            .filter(|StatusEntry { staged, .. }| staged.is_some())
            .map(|entry| PathBuf::from(entry.path))
            .collect();
        paths.extend(self.conflicted_paths()?.into_iter().map(PathBuf::from));

        self.repo
            .reset(head.as_object(), git2::ResetType::Mixed, None)?;
        self.discard_files(&paths)?;
        self.repo.cleanup_state()?;
        Ok(())
    }
}

fn conflict_checkout() -> git2::build::CheckoutBuilder<'static> {
    let mut checkout = git2::build::CheckoutBuilder::new();
    checkout.allow_conflicts(true).conflict_style_merge(true);
    checkout
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::merge::MergeKind;
    use std::path::Path;

    struct Fixture {
        dir: tempfile::TempDir,
        repo: GitRepo,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path()).unwrap();
            let mut config = repo.repo.config().unwrap();
            config.set_str("user.name", "Me").unwrap();
            config.set_str("user.email", "me@example.com").unwrap();
            let fixture = Self { dir, repo };
            fixture.commit("a.txt", "one\n");
            fixture
        }

        fn write(&self, name: &str, text: &str) {
            std::fs::write(self.dir.path().join(name), text).unwrap();
        }

        fn read(&self, name: &str) -> Option<String> {
            std::fs::read_to_string(self.dir.path().join(name)).ok()
        }

        /// Commits `text` as `name`, by someone else. Returns the id.
        fn commit(&self, name: &str, text: &str) -> String {
            self.write(name, text);
            self.repo.stage(name).unwrap();
            self.repo
                .commit(&format!("Write {name}"), "Ali", "ali@example.com")
                .unwrap()
        }

        fn head(&self) -> git2::Commit<'_> {
            self.repo.head_commit().unwrap()
        }

        /// A commit on branch `other` that writes `text` to a.txt.
        fn commit_elsewhere(&self, text: &str) -> String {
            let main = self.repo.current_branch_name().unwrap();
            self.repo.create_branch("other", None).unwrap();
            self.repo.checkout_branch("other").unwrap();
            let id = self.commit("a.txt", text);
            self.repo.checkout_branch(&main).unwrap();
            id
        }
    }

    #[test]
    fn amend_changes_message_and_adds_only_the_given_files() {
        let f = Fixture::new();
        let id = f.commit("b.txt", "b");
        let parent = f.head().parent_id(0).unwrap();
        f.write("c.txt", "c");
        f.write("d.txt", "d");
        f.repo.stage("d.txt").unwrap();
        let mut options = AmendOptions {
            commit_id: id,
            message: "Better".into(),
            staged: vec![],
            worktree: vec!["c.txt".into()],
            skip_hooks: false,
        };
        f.repo.amend(&options).unwrap();

        let head = f.head();
        assert_eq!(head.message(), Some("Better"));
        assert_eq!(head.author().name(), Some("Ali"));
        assert_eq!(head.committer().name(), Some("Me"));
        assert_eq!(head.parent_id(0).unwrap(), parent);
        let tree = head.tree().unwrap();
        assert!(tree.get_name("b.txt").is_some() && tree.get_name("c.txt").is_some());
        assert!(tree.get_name("d.txt").is_none());
        assert_eq!(f.repo.status().unwrap().len(), 1);

        // It isn't the last commit any more.
        options.message = "Again".into();
        assert!(f.repo.amend(&options).is_err());
    }

    #[test]
    fn undo_keeps_the_changes_staged() {
        let f = Fixture::new();
        let first = f.head().id().to_string();
        let id = f.commit("b.txt", "b");
        assert!(f.repo.undo_commit(&first).is_err());
        f.repo.undo_commit(&id).unwrap();
        assert_eq!(f.head().id().to_string(), first);
        let status = f.repo.status().unwrap();
        assert_eq!(status.len(), 1);
        assert!(status[0].staged.is_some());
        assert!(f.repo.undo_commit(&first).is_err());
    }

    #[test]
    fn last_commit_knows_whether_it_was_pushed() {
        let f = Fixture::new();
        assert!(!f.repo.last_commit().unwrap().unwrap().pushed);
        let server = tempfile::tempdir().unwrap();
        git2::Repository::init_bare(server.path()).unwrap();
        f.repo
            .add_remote("origin", server.path().to_str().unwrap())
            .unwrap();
        let branch = f.repo.current_branch_name().unwrap();
        f.repo.push(&branch, None).unwrap();
        assert!(f.repo.last_commit().unwrap().unwrap().pushed);
        f.commit("b.txt", "b");
        assert!(!f.repo.last_commit().unwrap().unwrap().pushed);
    }

    #[test]
    fn revert_adds_a_commit_that_takes_it_back() {
        let f = Fixture::new();
        let id = f.commit("a.txt", "two\n");
        f.commit("b.txt", "b");
        let out = f.repo.revert_commit(&id).unwrap();
        assert!(matches!(out.result, MergeResult::Committed));
        assert_eq!(f.read("a.txt").unwrap(), "one\n");
        assert_eq!(f.read("b.txt").unwrap(), "b");
        assert_eq!(
            f.head().message().unwrap(),
            format!("Revert \"Write a.txt\"\n\nThis reverts commit {id}.")
        );
        assert_eq!(f.head().author().name(), Some("Me"));
        assert!(f.repo.merge_state().unwrap().is_none());
    }

    #[test]
    fn cherry_pick_keeps_the_author_and_skips_what_is_there() {
        let f = Fixture::new();
        let id = f.commit_elsewhere("two\n");
        let out = f.repo.cherry_pick(&id).unwrap();
        assert!(matches!(out.result, MergeResult::Committed));
        assert_eq!(f.read("a.txt").unwrap(), "two\n");
        assert_eq!(f.head().message(), Some("Write a.txt"));
        assert_eq!(f.head().author().name(), Some("Ali"));

        let before = f.head().id();
        let out = f.repo.cherry_pick(&id).unwrap();
        assert!(matches!(out.result, MergeResult::UpToDate));
        assert_eq!(f.head().id(), before);
        assert!(f.repo.merge_state().unwrap().is_none());

        f.write("a.txt", "edited\n");
        assert!(f.repo.cherry_pick(&id).is_err());
        assert_eq!(f.read("a.txt").unwrap(), "edited\n");
    }

    #[test]
    fn conflicting_cherry_pick_is_finished_or_aborted() {
        let f = Fixture::new();
        let id = f.commit_elsewhere("theirs\n");
        f.commit("a.txt", "ours\n");
        f.commit("b.txt", "b\n");
        let before = f.head().id();

        let out = f.repo.cherry_pick(&id).unwrap();
        assert!(matches!(out.result, MergeResult::Conflicts));
        let state = f.repo.merge_state().unwrap().unwrap();
        assert!(matches!(state.kind, MergeKind::CherryPick));
        assert_eq!(state.message, "Write a.txt");
        // An unrelated edit survives the abort.
        f.write("b.txt", "edited\n");
        f.repo.abort_merge().unwrap();
        assert_eq!(f.head().id(), before);
        assert_eq!(f.read("a.txt").unwrap(), "ours\n");
        assert_eq!(f.read("b.txt").unwrap(), "edited\n");
        assert!(f.repo.merge_state().unwrap().is_none());

        f.write("b.txt", "b\n");
        f.repo.cherry_pick(&id).unwrap();
        f.repo.resolve_conflict("a.txt", "theirs").unwrap();
        f.repo.commit_with_configured_identity("Picked").unwrap();
        assert_eq!(f.head().author().name(), Some("Ali"));
        assert_eq!(f.head().parent_count(), 1);
        assert_eq!(f.read("a.txt").unwrap(), "theirs\n");
        assert!(f.repo.merge_state().unwrap().is_none());
    }

    #[test]
    fn aborting_removes_files_the_revert_brought_back() {
        let f = Fixture::new();
        f.commit("b.txt", "b\n");
        std::fs::remove_file(f.dir.path().join("b.txt")).unwrap();
        f.write("a.txt", "two\n");
        f.repo.stage("a.txt").unwrap();
        let id = f.commit_removed("b.txt");
        f.commit("a.txt", "three\n");

        let out = f.repo.revert_commit(&id).unwrap();
        assert!(matches!(out.result, MergeResult::Conflicts));
        assert!(f.read("b.txt").is_some());
        f.repo.abort_merge().unwrap();
        assert!(f.read("b.txt").is_none());
        assert_eq!(f.read("a.txt").unwrap(), "three\n");
        assert!(f.repo.status().unwrap().is_empty());
    }

    impl Fixture {
        fn commit_removed(&self, name: &str) -> String {
            let mut index = self.repo.repo.index().unwrap();
            index.remove_path(Path::new(name)).unwrap();
            index.write().unwrap();
            self.repo.commit("Remove", "Ali", "a@example.com").unwrap()
        }
    }
}
