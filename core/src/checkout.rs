//! Renaming a branch, and checking out a commit or tag without a branch
//! (a "detached HEAD").

use std::cell::RefCell;

use anyhow::{bail, Context, Result};
use serde::Serialize;

use crate::git::GitRepo;

/// Where a HEAD that is on no branch is.
#[derive(Debug, Clone, Serialize)]
pub struct DetachedHead {
    pub commit_id: String,
    /// A tag on that commit, the checked-out one if there are several.
    pub tag: Option<String>,
    /// Commits on no branch or tag, which leaving would lose.
    pub unsaved: usize,
}

impl GitRepo {
    /// Renames local branch `name`, like `git branch -m`: HEAD follows, and
    /// it keeps tracking the same remote branch, which isn't renamed. Never
    /// overwrites a branch, and refuses one that another worktree uses.
    pub fn rename_branch(&self, name: &str, new_name: &str) -> Result<()> {
        if name == new_name {
            return Ok(());
        }
        if !git2::Branch::name_is_valid(new_name)? {
            bail!("'{new_name}' is not a valid branch name.");
        }
        self.repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("local branch not found: {name}"))?;
        let folder = |name: &str| format!("{}/", name.to_lowercase());
        for entry in self.repo.branches(Some(git2::BranchType::Local))? {
            let (branch, _) = entry?;
            let Some(other) = branch.name()? else {
                continue;
            };
            if other == new_name {
                bail!("Branch '{new_name}' already exists.");
            }
            // `a` and `a/b` can't both exist.
            if other != name
                && (folder(other).starts_with(&folder(new_name))
                    || folder(new_name).starts_with(&folder(other)))
            {
                bail!("'{new_name}' can't be used next to the branch '{other}'.");
            }
        }
        self.ensure_not_in_other_worktree(name)?;
        self.ensure_not_rebasing(name)?;

        if name.to_lowercase() != new_name.to_lowercase() {
            return self.move_branch(name, new_name);
        }
        // Where file names ignore case, the new name looks taken by the
        // branch itself.
        let step = format!("{name}-branchi-rename");
        self.move_branch(name, &step)?;
        self.move_branch(&step, new_name).inspect_err(|_| {
            let _ = self.move_branch(&step, name);
        })
    }

    /// Moves branch `from` to the name `to`, with its config and any HEAD
    /// on it.
    fn move_branch(&self, from: &str, to: &str) -> Result<()> {
        let mut branch = self.repo.find_branch(from, git2::BranchType::Local)?;
        let refname = format!("refs/heads/{from}");
        let tip = self.repo.refname_to_id(&refname)?;
        if let Err(error) = branch.rename(to, false) {
            // libgit2 deletes the old name before it writes the new one, so
            // failing in between (e.g. on a lock file) would lose the branch.
            if self.repo.find_reference(&refname).is_err() {
                self.repo
                    .reference(&refname, tip, false, "branchi: restore after rename")?;
            }
            return Err(error).with_context(|| format!("failed to rename branch: {from}"));
        }
        Ok(())
    }

    /// Fails while `branch` is being rebased in any worktree: HEAD is
    /// detached then, but the rebase ends by moving that branch.
    fn ensure_not_rebasing(&self, branch: &str) -> Result<()> {
        for worktree in self.worktrees()? {
            let state = match GitRepo::open(&worktree.path) {
                Ok(repo) => repo.merge_state()?,
                Err(_) if worktree.missing => None,
                Err(error) => return Err(error),
            };
            if state.is_some_and(|state| state.branch.as_deref() == Some(branch)) {
                bail!(
                    "'{branch}' is being rebased in {}. Finish or abort that first.",
                    worktree.path
                );
            }
        }
        Ok(())
    }

    /// Checks out the commit `rev` (an id, or a ref such as `refs/tags/v1`)
    /// without a branch. Changes nothing when that would overwrite
    /// uncommitted changes or ignored files.
    pub fn checkout_detached(&self, rev: &str) -> Result<()> {
        let unfinished = !matches!(
            self.repo.state(),
            git2::RepositoryState::Clean | git2::RepositoryState::Bisect
        );
        if unfinished || self.merge_state()?.is_some() {
            bail!("A merge or rebase is in progress. Finish or abort it first.");
        }
        let commit = self
            .repo
            .revparse_single(rev)
            .and_then(|object| object.peel_to_commit())
            .with_context(|| format!("commit not found: {rev}"))?;

        self.ensure_staged_survives(&commit)?;
        let conflicts = RefCell::new(Vec::new());
        let mut options = git2::build::CheckoutBuilder::new();
        options
            .safe()
            .overwrite_ignored(false)
            .notify_on(git2::CheckoutNotificationType::CONFLICT)
            .notify(|_, path, _, _, _| {
                if let Some(path) = path {
                    conflicts.borrow_mut().push(path.display().to_string());
                }
                true
            });
        let result = self
            .repo
            .checkout_tree(commit.as_object(), Some(&mut options));
        drop(options);
        let conflicts = conflicts.into_inner();
        if !conflicts.is_empty() {
            return Err(would_overwrite(&conflicts));
        }
        result.with_context(|| format!("failed to check out {rev}"))?;

        // Names the tag in the reflog, for `detached_head`.
        match self.repo.find_reference(rev) {
            Ok(reference) => {
                let target = self.repo.reference_to_annotated_commit(&reference)?;
                self.repo.set_head_detached_from_annotated(target)?;
            }
            Err(_) => self.repo.set_head_detached(commit.id())?,
        }
        Ok(())
    }

    /// Fails when `commit` has another version of a file that is staged.
    /// The checkout itself only looks at the files on disk.
    fn ensure_staged_survives(&self, commit: &git2::Commit<'_>) -> Result<()> {
        let head = self.repo.head()?.peel_to_tree()?;
        let target = commit.tree()?;
        let index = self.repo.index()?;
        let staged = self
            .repo
            .diff_tree_to_index(Some(&head), Some(&index), None)?;
        let lost: Vec<String> = staged
            .deltas()
            .filter_map(|delta| delta.new_file().path())
            .filter(|path| {
                let version = |tree: &git2::Tree| {
                    tree.get_path(path)
                        .ok()
                        .map(|entry| (entry.id(), entry.filemode()))
                };
                let wanted = version(&target);
                let kept = index
                    .get_path(path, 0)
                    .map(|entry| (entry.id, entry.mode as i32));
                wanted != version(&head) && wanted != kept
            })
            .map(|path| path.display().to_string())
            .collect();
        if lost.is_empty() {
            Ok(())
        } else {
            Err(would_overwrite(&lost))
        }
    }

    /// Where HEAD is when it's on no branch; `None` when it's on one, or
    /// only detached for a rebase.
    pub fn detached_head(&self) -> Result<Option<DetachedHead>> {
        if !self.repo.head_detached()?
            || self
                .merge_state()?
                .is_some_and(|state| state.branch.is_some())
        {
            return Ok(None);
        }
        let head = self.repo.head()?.peel_to_commit()?.id();

        let mut walk = self.repo.revwalk()?;
        walk.push(head)?;
        for kind in ["heads", "remotes", "tags"] {
            for reference in self.repo.references_glob(&format!("refs/{kind}/*"))? {
                // A tag can also mark a file, and `origin/HEAD` be dangling.
                if let Ok(commit) = reference?.peel_to_commit() {
                    walk.hide(commit.id())?;
                }
            }
        }

        let tags: Vec<String> = self
            .tags()?
            .into_iter()
            .filter(|tag| tag.commit_id == head.to_string())
            .map(|tag| tag.name)
            .collect();
        let checked_out = self.last_checkout_target();
        let tag = tags
            .iter()
            .find(|tag| checked_out.as_ref() == Some(tag))
            .or(tags.first())
            .cloned();
        Ok(Some(DetachedHead {
            commit_id: head.to_string(),
            tag,
            unsaved: walk.count(),
        }))
    }

    /// What the last checkout went to, from "checkout: moving from a to b"
    /// in HEAD's reflog, as a short name.
    fn last_checkout_target(&self) -> Option<String> {
        let log = self.repo.reflog("HEAD").ok()?;
        let target = log.iter().find_map(|entry| {
            let message = entry.message()?.strip_prefix("checkout: moving from ")?;
            Some(message.rsplit_once(" to ")?.1.trim().to_string())
        })?;
        let short = target.strip_prefix("refs/tags/").map(str::to_string);
        Some(short.unwrap_or(target))
    }
}

fn would_overwrite(files: &[String]) -> anyhow::Error {
    const SHOWN: usize = 5;
    let mut names = files[..files.len().min(SHOWN)].join(", ");
    if files.len() > SHOWN {
        names.push_str(", …");
    }
    anyhow::anyhow!(
        "This would overwrite your version of {names}. \
         Commit, stash or discard your changes first."
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    struct Fixture {
        dir: tempfile::TempDir,
        repo: GitRepo,
        /// The first commit; `main` is one ahead of it.
        first: String,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path().join("work")).unwrap();
            repo.repo.set_head("refs/heads/main").unwrap();
            let mut config = repo.repo.config().unwrap();
            config.set_str("user.name", "T").unwrap();
            config.set_str("user.email", "t@example.com").unwrap();
            let mut f = Self {
                dir,
                repo,
                first: String::new(),
            };
            f.write("a.txt", "one");
            f.first = f.commit("a.txt");
            f.write("a.txt", "two");
            f.commit("a.txt");
            f
        }

        fn path(&self, name: &str) -> std::path::PathBuf {
            self.dir.path().join("work").join(name)
        }

        fn write(&self, name: &str, text: &str) {
            std::fs::write(self.path(name), text).unwrap();
        }

        fn read(&self, name: &str) -> String {
            std::fs::read_to_string(self.path(name)).unwrap()
        }

        fn commit(&self, name: &str) -> String {
            self.repo.stage(name).unwrap();
            self.repo.commit("c", "T", "t@example.com").unwrap()
        }

        fn head(&self) -> git2::Oid {
            self.repo.repo.refname_to_id("HEAD").unwrap()
        }

        fn branch(&self) -> Option<String> {
            self.repo.current_branch_name()
        }

        /// A bare server as `origin`, with `main` pushed to it.
        fn server(&self) -> git2::Repository {
            let path = self.dir.path().join("server");
            let server = git2::Repository::init_bare(&path).unwrap();
            self.repo
                .add_remote("origin", path.to_str().unwrap())
                .unwrap();
            self.repo.push("main", None).unwrap();
            server
        }

        fn detached(&self) -> DetachedHead {
            self.repo.detached_head().unwrap().unwrap()
        }
    }

    #[test]
    fn rename_moves_head_and_keeps_tracking() {
        let f = Fixture::new();
        let server = f.server();
        let tip = f.head();
        f.write("a.txt", "mine");
        f.repo.rename_branch("main", "trunk/new").unwrap();

        assert_eq!(f.branch().as_deref(), Some("trunk/new"));
        assert_eq!(f.head(), tip);
        assert_eq!(f.read("a.txt"), "mine");
        assert!(f.repo.repo.find_reference("refs/heads/main").is_err());
        assert_eq!(
            f.repo.upstream_name("trunk/new").as_deref(),
            Some("origin/main")
        );
        assert!(server.find_reference("refs/heads/main").is_ok());
        assert!(server.find_reference("refs/heads/trunk/new").is_err());
        let config = f.repo.local_config().unwrap().snapshot().unwrap();
        assert!(config.get_str("branch.main.merge").is_err());

        let branches = f.repo.branches().unwrap();
        let entry = branches.iter().find(|b| b.name == "trunk/new").unwrap();
        assert!(entry.is_head && entry.has_upstream);
        assert_eq!(entry.upstream_branch.as_deref(), Some("main"));
    }

    #[test]
    fn pushing_a_renamed_branch_makes_it_track_its_own_name() {
        let f = Fixture::new();
        let server = f.server();
        let old = f.head();
        f.repo.rename_branch("main", "trunk").unwrap();
        f.write("a.txt", "three");
        f.commit("a.txt");

        // To a chosen remote, the upstream stays.
        f.repo.push("trunk", Some("origin")).unwrap();
        assert_eq!(
            f.repo.upstream_name("trunk").as_deref(),
            Some("origin/main")
        );

        f.repo.push("trunk", None).unwrap();
        assert_eq!(server.refname_to_id("refs/heads/trunk").unwrap(), f.head());
        assert_eq!(server.refname_to_id("refs/heads/main").unwrap(), old);
        assert_eq!(
            f.repo.upstream_name("trunk").as_deref(),
            Some("origin/trunk")
        );
    }

    #[test]
    fn rename_works_around_folders_and_case() {
        let f = Fixture::new();
        for (from, to) in [
            ("main", "main/sub"),
            ("main/sub", "main"),
            ("main", "Main"),
            ("Main", "شاخه"),
        ] {
            f.repo.rename_branch(from, to).unwrap();
            assert_eq!(f.branch().as_deref(), Some(to));
            assert_eq!(f.repo.branches().unwrap().len(), 1);
        }
    }

    #[test]
    fn rename_refuses_bad_and_taken_names() {
        let f = Fixture::new();
        f.repo.create_branch("other", None).unwrap();
        f.repo.create_branch("dir/x", None).unwrap();
        for bad in [
            "", "a b", "-x", "HEAD", "a..b", "x.lock", "other", "dir", "other/x",
        ] {
            assert!(f.repo.rename_branch("main", bad).is_err(), "{bad}");
            assert_eq!(f.branch().as_deref(), Some("main"), "{bad}");
            assert!(f.repo.repo.find_reference("refs/heads/main").is_ok());
        }
        assert!(f.repo.rename_branch("missing", "x").is_err());
        f.repo.rename_branch("main", "main").unwrap();

        // Something else is writing the new name.
        let heads = f.path(".git/refs/heads");
        std::fs::write(heads.join("busy.lock"), "").unwrap();
        std::fs::write(heads.join("MAIN.lock"), "").unwrap();
        for busy in ["busy", "MAIN"] {
            assert!(f.repo.rename_branch("main", busy).is_err());
            assert_eq!(f.branch().as_deref(), Some("main"), "{busy}");
        }
        assert_eq!(f.repo.branches().unwrap().len(), 3);
    }

    #[test]
    fn rename_refuses_a_branch_another_worktree_uses() {
        let f = Fixture::new();
        let folder = f.dir.path().join("linked");
        f.repo
            .add_worktree(folder.to_str().unwrap(), "x", Some("main"))
            .unwrap();
        let error = f.repo.rename_branch("x", "y").unwrap_err().to_string();
        assert!(error.contains("linked"), "{error}");
        let linked = GitRepo::open(&folder).unwrap();
        assert!(linked.rename_branch("main", "y").is_err());
        linked.rename_branch("x", "y").unwrap();
        assert_eq!(linked.current_branch_name().as_deref(), Some("y"));

        // Being rebased there, it's on no HEAD but still in use.
        linked.checkout_detached(&f.first).unwrap();
        linked.create_branch("z", None).unwrap();
        linked.checkout_branch("z").unwrap();
        std::fs::write(folder.join("a.txt"), "other").unwrap();
        linked.stage("a.txt").unwrap();
        linked.commit("c", "T", "t@example.com").unwrap();
        assert_eq!(linked.rebase("main").unwrap().conflicts.len(), 1);
        for repo in [&f.repo, &linked] {
            let error = repo.rename_branch("z", "w").unwrap_err().to_string();
            assert!(error.contains("being rebased"), "{error}");
        }
        assert!(linked.detached_head().unwrap().is_none());
        assert!(linked.checkout_detached(&f.first).is_err());
        linked.abort_merge().unwrap();
        linked.rename_branch("z", "w").unwrap();
    }

    #[test]
    fn checks_out_commits_and_tags() {
        let f = Fixture::new();
        assert!(f.repo.detached_head().unwrap().is_none());
        f.repo.create_tag("light", &f.first, "").unwrap();
        f.repo.create_tag("v1", &f.first, "First").unwrap();
        f.write("new.txt", "untracked");

        for tag in ["v1", "light"] {
            f.repo
                .checkout_detached(&format!("refs/tags/{tag}"))
                .unwrap();
            let head = f.detached();
            // Peeled: an annotated tag is an object of its own.
            assert_eq!(head.commit_id, f.first);
            assert_eq!(head.tag.as_deref(), Some(tag));
            assert_eq!(head.unsaved, 0);
            assert_eq!(f.branch(), None);
            assert!(f.repo.branches().unwrap().iter().all(|b| !b.is_head));
            assert_eq!(f.read("a.txt"), "one");
            assert_eq!(f.read("new.txt"), "untracked");
            f.repo.checkout_branch("main").unwrap();
        }

        f.repo.checkout_detached(&f.first).unwrap();
        assert_eq!(f.head().to_string(), f.first);
        assert!(f.repo.checkout_detached("refs/tags/missing").is_err());
        assert!(f.repo.checkout_detached(&"0".repeat(40)).is_err());
    }

    #[test]
    fn checkout_never_overwrites_uncommitted_work() {
        let f = Fixture::new();
        f.write(".gitignore", "*.env\n");
        f.write("gone.txt", "x");
        f.write("b.env", "committed");
        let mut index = f.repo.repo.index().unwrap();
        for name in [".gitignore", "gone.txt", "b.env"] {
            index.add_path(Path::new(name)).unwrap();
        }
        index.write().unwrap();
        let with_files = f.commit("a.txt");
        for name in ["gone.txt", "b.env"] {
            std::fs::remove_file(f.path(name)).unwrap();
            index.remove_path(Path::new(name)).unwrap();
        }
        index.write().unwrap();
        f.repo.repo.index().unwrap().read(true).unwrap();
        f.repo.commit("c", "T", "t@example.com").unwrap();
        let tip = f.head();
        let refuses = |target: &str, name: &str, text: &str| {
            let error = f.repo.checkout_detached(target).unwrap_err().to_string();
            assert!(error.contains(name), "{error}");
            assert_eq!(f.branch().as_deref(), Some("main"));
            assert_eq!(f.head(), tip);
            assert_eq!(f.read(name), text);
        };

        // Not staged, staged, and staged but undone on disk.
        f.write("a.txt", "mine");
        refuses(&f.first, "a.txt", "mine");
        f.repo.stage("a.txt").unwrap();
        refuses(&f.first, "a.txt", "mine");
        f.write("a.txt", "two");
        refuses(&f.first, "a.txt", "two");
        assert!(f.repo.status().unwrap()[0].staged.is_some());
        f.repo.unstage("a.txt").unwrap();

        // New files, also ignored ones.
        f.write("gone.txt", "mine");
        refuses(&with_files, "gone.txt", "mine");
        std::fs::remove_file(f.path("gone.txt")).unwrap();
        f.write("b.env", "secret");
        refuses(&with_files, "b.env", "secret");
        std::fs::remove_file(f.path("b.env")).unwrap();

        // A change the commit doesn't touch is kept.
        f.write("a.txt", "mine");
        f.repo.stage("a.txt").unwrap();
        f.repo.checkout_detached(&with_files).unwrap();
        assert_eq!(f.read("a.txt"), "mine");
        assert!(f.repo.status().unwrap()[0].staged.is_some());
    }

    #[test]
    fn checkout_refuses_during_a_merge() {
        let f = Fixture::new();
        f.repo.create_branch("side", None).unwrap();
        f.write("a.txt", "main");
        f.commit("a.txt");
        f.repo.checkout_branch("side").unwrap();
        f.write("a.txt", "side");
        f.commit("a.txt");
        let outcome = f
            .repo
            .merge("main", crate::merge::MergeMode::Merge, "")
            .unwrap();
        assert_eq!(outcome.conflicts.len(), 1);
        let error = f.repo.checkout_detached(&f.first).unwrap_err().to_string();
        assert!(error.contains("in progress"), "{error}");
        assert_eq!(f.branch().as_deref(), Some("side"));
    }

    #[test]
    fn counts_commits_that_are_on_no_branch() {
        let f = Fixture::new();
        f.repo.checkout_detached(&f.first).unwrap();
        for text in ["x", "y"] {
            f.write("a.txt", text);
            f.repo.stage("a.txt").unwrap();
            f.repo.commit_with_configured_identity(text).unwrap();
        }
        let tip = f.head();
        assert_eq!(f.branch(), None);
        assert_eq!(f.detached().unsaved, 2);
        assert_eq!(f.repo.log(10).unwrap().len(), 3);

        f.repo.create_tag("v1", &tip.to_string(), "Tag").unwrap();
        assert_eq!(f.detached().unsaved, 0);
        assert_eq!(f.detached().tag.as_deref(), Some("v1"));
        f.repo.delete_tag("v1", None).unwrap();

        f.repo.create_branch("kept", None).unwrap();
        assert_eq!(f.detached().unsaved, 0);
        f.repo.checkout_branch("kept").unwrap();
        assert_eq!(f.head(), tip);
        assert!(f.repo.detached_head().unwrap().is_none());
    }

    #[test]
    fn an_empty_repository_is_not_detached() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        assert!(repo.detached_head().unwrap().is_none());
    }
}
