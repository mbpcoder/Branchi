//! Force pushing a branch with a lease (`git push --force-with-lease`), and
//! telling why an ordinary push was refused.

use std::cell::Cell;

use anyhow::{bail, Context, Result};
use serde::Serialize;

use crate::git::GitRepo;

/// What force pushing a branch would do, as far as known from the last
/// fetch.
#[derive(Debug, Clone, Serialize)]
pub struct ForcePushPreview {
    /// Where it goes: the branch of the same name on this remote.
    pub remote: String,
    /// That branch here, e.g. `origin/main`.
    pub tracking: String,
    /// The commit it's on. [`GitRepo::force_push`] replaces only this one.
    pub lease: String,
    /// Commits it has that the local branch doesn't: they are dropped.
    pub dropped: usize,
    /// Commits it gets.
    pub added: usize,
    /// Whether it's the remote's default branch.
    pub is_default: bool,
}

/// An ordinary push was refused as the server's branch has commits the local
/// one doesn't.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PushRejected {
    /// Its commits aren't known here yet.
    FetchFirst,
    /// It's as last fetched.
    Diverged,
}

impl std::fmt::Display for PushRejected {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str(match self {
            Self::FetchFirst => {
                "Someone pushed commits that you don't have yet. Fetch and look at them first."
            }
            Self::Diverged => {
                "The branch on the server has commits that yours doesn't. \
                 Pull, merge or rebase first."
            }
        })
    }
}

impl GitRepo {
    /// The remote branch that [`push`](Self::push) sends local branch `name`
    /// to: its remote, where it's stored here, and its commit as of the last
    /// fetch. It has the local branch's name even if the upstream has
    /// another one, so a branch started from `origin/main` never overwrites
    /// `main`.
    fn pushed_branch(&self, name: &str) -> Result<(String, String, git2::Oid)> {
        self.repo
            .find_branch(name, git2::BranchType::Local)
            .with_context(|| format!("local branch not found: {name}"))?;
        let config = self.repo.config()?;
        if config.get_string(&format!("branch.{name}.remote")).is_err() {
            bail!("'{name}' isn't on a remote yet. Push it normally first.");
        }
        let remote = self.upstream_remote(name)?;
        let known = self.tracking_branch(&remote, name).and_then(|tracking| {
            let id = self
                .repo
                .refname_to_id(&format!("refs/remotes/{tracking}"))
                .ok()?;
            Some((tracking, id))
        });
        let Some((tracking, id)) = known else {
            bail!(
                "Branchi doesn't know what '{name}' on {remote} has, so it can't be \
                 replaced safely. Fetch first, or push normally if it isn't there yet."
            );
        };
        Ok((remote, tracking, id))
    }

    pub fn force_push_preview(&self, name: &str) -> Result<ForcePushPreview> {
        let (remote, tracking, lease) = self.pushed_branch(name)?;
        let local = self.repo.refname_to_id(&format!("refs/heads/{name}"))?;
        let (added, dropped) = self.repo.graph_ahead_behind(local, lease)?;
        let is_default = self.is_remote_default(&remote, name, &tracking);
        Ok(ForcePushPreview {
            remote,
            tracking,
            lease: lease.to_string(),
            dropped,
            added,
            is_default,
        })
    }

    /// Whether branch `name` is `remote`'s default one; a guess by its name
    /// when that isn't known.
    fn is_remote_default(&self, remote: &str, name: &str, tracking: &str) -> bool {
        let heads = [
            // Where git keeps it, and where a fetch refspec may put it.
            Some(format!("{remote}/HEAD")),
            tracking
                .strip_suffix(name)
                .map(|folder| format!("{folder}HEAD")),
        ];
        let default = heads.into_iter().flatten().find_map(|head| {
            let head = self.repo.find_reference(&format!("refs/remotes/{head}"));
            head.ok()?.symbolic_target().map(str::to_string)
        });
        match default {
            Some(default) => default == format!("refs/remotes/{tracking}"),
            None => matches!(name, "main" | "master"),
        }
    }

    /// Replaces the branch that [`push`](Self::push) sends local branch
    /// `name` to, but only if it's still on commit `lease`, as shown by
    /// [`force_push_preview`](Self::force_push_preview). The caller passes
    /// it so that a fetch in between can't bring in commits that the user
    /// then drops without having seen them.
    pub fn force_push(&self, name: &str, lease: &str) -> Result<()> {
        let lease = git2::Oid::from_str(lease)?;
        let (remote, ..) = self.pushed_branch(name)?;
        let refname = format!("refs/heads/{name}");
        self.before_push(&remote, &refname)?;

        // libgit2 has no lease of its own, so it's checked in the push's own
        // connection, before anything is sent. A push after that check is
        // caught too: libgit2 sends the id checked here as the old one
        // (`roid` in gen_pktline, smart_protocol.c), and the server updates
        // the branch only while it's on that. Only a remote that is a folder
        // on this computer has no such second check (transports/local.c).
        let stale = Cell::new(false);
        let result = self.push_refspec_if(
            &remote,
            &format!("+{refname}:{refname}"),
            &format!("force push branch: {name}"),
            |there| {
                stale.set(there != Some(lease));
                if stale.get() {
                    return Err(git2::Error::from_str("the branch has moved"));
                }
                Ok(())
            },
        );
        if stale.get() {
            bail!(
                "'{name}' on {remote} has changed since you last fetched: someone pushed to \
                 it or deleted it. Nothing was changed. Fetch and look first."
            );
        }
        result
    }

    /// Pushes branch `refname`, not forced. A refusal as the server has other
    /// commits is a [`PushRejected`].
    pub(crate) fn push_branch(&self, remote: &str, refname: &str, name: &str) -> Result<()> {
        let there = Cell::new(None);
        let result = self.push_refspec_if(
            remote,
            &format!("{refname}:{refname}"),
            &format!("push branch: {name}"),
            |id| {
                there.set(id);
                Ok(())
            },
        );
        result.map_err(|error| {
            let refused = error
                .downcast_ref::<git2::Error>()
                .is_some_and(|e| e.code() == git2::ErrorCode::NotFastForward);
            if !refused {
                return error;
            }
            let known = self
                .tracking_branch(remote, name)
                .and_then(|t| self.repo.refname_to_id(&format!("refs/remotes/{t}")).ok());
            error.context(if known.is_some() && known == there.get() {
                PushRejected::Diverged
            } else {
                PushRejected::FetchFirst
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Fixture {
        dir: tempfile::TempDir,
        server: git2::Repository,
        repo: GitRepo,
    }

    impl Fixture {
        /// A repository with two commits on `main`, pushed to `server`.
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let bare = dir.path().join("server");
            let server = git2::Repository::init_bare(&bare).unwrap();
            server.set_head("refs/heads/main").unwrap();
            let work = dir.path().join("work");
            std::fs::create_dir(&work).unwrap();
            let repo = GitRepo::init(&work).unwrap();
            repo.repo.set_head("refs/heads/main").unwrap();
            repo.add_remote("origin", bare.to_str().unwrap()).unwrap();
            commit(&repo, "one");
            commit(&repo, "two");
            repo.push("main", None).unwrap();
            Self { dir, server, repo }
        }

        fn there(&self, name: &str) -> Option<git2::Oid> {
            self.server
                .refname_to_id(&format!("refs/heads/{name}"))
                .ok()
        }

        fn tracked(&self) -> git2::Oid {
            self.repo
                .repo
                .refname_to_id("refs/remotes/origin/main")
                .unwrap()
        }

        /// Adds a commit on the server from another clone.
        fn someone_pushes(&self) -> git2::Oid {
            let other = self.dir.path().join("other");
            let other = GitRepo::clone(self.server.path().to_str().unwrap(), other).unwrap();
            let id = commit(&other, "theirs");
            other.push("main", None).unwrap();
            id
        }

        fn force(&self, name: &str) -> Result<()> {
            let lease = self.repo.force_push_preview(name)?.lease;
            self.repo.force_push(name, &lease)
        }

        /// Replaces the last commit of the checked-out branch.
        fn rewrite(&self, message: &str) -> git2::Oid {
            let head = self.repo.repo.head().unwrap().peel_to_commit().unwrap();
            let parent = head.parent(0).unwrap();
            self.repo
                .repo
                .reset(parent.as_object(), git2::ResetType::Hard, None)
                .unwrap();
            commit(&self.repo, message)
        }
    }

    fn commit(repo: &GitRepo, message: &str) -> git2::Oid {
        let id = repo.commit(message, "T", "t@example.com").unwrap();
        git2::Oid::from_str(&id).unwrap()
    }

    fn rejected(result: Result<()>) -> Option<PushRejected> {
        result.unwrap_err().downcast_ref().copied()
    }

    #[test]
    fn replaces_the_branch_again_and_again() {
        let f = Fixture::new();
        for message in ["two, better", "two, best"] {
            let new = f.rewrite(message);
            assert_eq!(
                rejected(f.repo.push("main", None)),
                Some(PushRejected::Diverged)
            );
            let preview = f.repo.force_push_preview("main").unwrap();
            assert_eq!((preview.dropped, preview.added), (1, 1));
            assert_eq!(preview.tracking, "origin/main");
            f.force("main").unwrap();
            assert_eq!(f.there("main"), Some(new));
            // Moved by the push, or the next lease would fail.
            assert_eq!(f.tracked(), new);
        }
        assert_eq!(f.repo.force_push_preview("main").unwrap().dropped, 0);
        f.force("main").unwrap();
    }

    #[test]
    fn refuses_when_someone_pushed() {
        let f = Fixture::new();
        let ours = f.rewrite("two, better");
        let lease = f.repo.force_push_preview("main").unwrap().lease;
        let theirs = f.someone_pushes();

        assert_eq!(
            rejected(f.repo.push("main", None)),
            Some(PushRejected::FetchFirst)
        );
        let refused = |result: Result<()>| {
            let error = result.unwrap_err().to_string();
            assert!(error.contains("someone pushed"), "{error}");
            assert_eq!(f.there("main"), Some(theirs));
        };
        refused(f.force("main"));
        assert_eq!(f.tracked().to_string(), lease);
        assert_eq!(f.repo.repo.refname_to_id("HEAD").unwrap(), ours);

        // Fetching meanwhile doesn't renew what the user agreed to.
        f.repo.fetch_remote_for_branch("origin/HEAD").unwrap();
        refused(f.repo.force_push("main", &lease));
        assert_eq!(
            rejected(f.repo.push("main", None)),
            Some(PushRejected::Diverged)
        );

        // Having looked again, it goes.
        assert_eq!(f.repo.force_push_preview("main").unwrap().dropped, 2);
        f.force("main").unwrap();
        assert_eq!(f.there("main"), Some(ours));
    }

    #[test]
    fn refuses_a_branch_deleted_on_the_server() {
        let f = Fixture::new();
        f.rewrite("two, better");
        let mut there = f.server.find_reference("refs/heads/main").unwrap();
        there.delete().unwrap();
        assert!(f.force("main").is_err());
        assert_eq!(f.there("main"), None);
    }

    #[test]
    fn needs_a_known_remote_branch() {
        let f = Fixture::new();
        f.repo.create_branch("new", None).unwrap();
        let error = f.force("new").unwrap_err().to_string();
        assert!(error.contains("Push it normally first"), "{error}");
        assert!(f.force("missing").is_err());

        let tracking = f.repo.repo.find_reference("refs/remotes/origin/main");
        tracking.unwrap().delete().unwrap();
        let before = f.there("main");
        f.rewrite("two, better");
        let error = f.force("main").unwrap_err().to_string();
        assert!(error.contains("Fetch first"), "{error}");
        assert_eq!(f.there("main"), before);
    }

    /// `remote.origin.fetch` can store the branches under another name than
    /// the remote's.
    #[test]
    fn finds_the_tracking_branch_through_the_refspec() {
        let f = Fixture::new();
        // Left over from before the refspec was changed, and outdated.
        let first = f.repo.repo.revparse_single("main~1").unwrap().id();
        f.repo
            .repo
            .reference("refs/remotes/origin/main", first, true, "")
            .unwrap();
        let mut config = f.repo.local_config().unwrap();
        config
            .set_str(
                "remote.origin.fetch",
                "+refs/heads/*:refs/remotes/git.example.i/*",
            )
            .unwrap();
        f.repo.fetch_remote_for_branch("origin/HEAD").unwrap();
        for message in ["two, better", "two, best"] {
            let new = f.rewrite(message);
            let preview = f.repo.force_push_preview("main").unwrap();
            assert_eq!(preview.tracking, "git.example.i/main");
            assert_eq!(preview.remote, "origin");
            assert!(preview.is_default);
            f.force("main").unwrap();
            assert_eq!(f.there("main"), Some(new));
        }
    }

    /// Like an ordinary push it goes to the branch's own name, never to an
    /// upstream called otherwise.
    #[test]
    fn leaves_an_upstream_of_another_name_alone() {
        let f = Fixture::new();
        let main = f.there("main");
        f.repo.create_branch("fix", None).unwrap();
        f.repo.checkout_branch("fix").unwrap();
        let mut config = f.repo.local_config().unwrap();
        config.set_str("branch.fix.remote", "origin").unwrap();
        config
            .set_str("branch.fix.merge", "refs/heads/main")
            .unwrap();
        f.rewrite("two, better");
        // Not there yet, so there is nothing to replace.
        assert!(f.force("fix").is_err());
        assert_eq!((f.there("main"), f.there("fix")), (main, None));

        f.repo.push("fix", None).unwrap();
        let new = f.rewrite("two, best");
        let preview = f.repo.force_push_preview("fix").unwrap();
        assert_eq!(preview.tracking, "origin/fix");
        assert!(!preview.is_default);
        f.force("fix").unwrap();
        assert_eq!((f.there("main"), f.there("fix")), (main, Some(new)));
    }

    #[test]
    fn knows_the_default_branch() {
        let f = Fixture::new();
        f.repo.create_branch("dev", None).unwrap();
        f.repo.push("dev", None).unwrap();
        let is_default = |name: &str| f.repo.force_push_preview(name).unwrap().is_default;
        assert!(is_default("main"));
        assert!(!is_default("dev"));
        f.repo
            .repo
            .reference_symbolic(
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/dev",
                true,
                "",
            )
            .unwrap();
        assert!(is_default("dev"));
        assert!(!is_default("main"));
    }

    #[cfg(unix)]
    fn write_script(path: &std::path::Path, script: &str) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    #[cfg(unix)]
    fn runs_the_pre_push_hook() {
        let f = Fixture::new();
        let before = f.there("main").unwrap();
        let new = f.rewrite("two, better");
        let hook = f.repo.repo.path().join("hooks/pre-push");
        write_script(&hook, "cat > \"$(dirname \"$0\")/log\"; exit 1");
        let error = f.force("main").unwrap_err();
        assert!(error.downcast_ref::<crate::hooks::HookFailed>().is_some());
        assert_eq!(f.there("main"), Some(before));
        let log = std::fs::read_to_string(hook.with_file_name("log")).unwrap();
        assert_eq!(
            log,
            format!("refs/heads/main {new} refs/heads/main {before}\n")
        );

        let repo = GitRepo::open(f.repo.repo.workdir().unwrap()).unwrap();
        repo.without_hooks(true)
            .force_push("main", &before.to_string())
            .unwrap();
        assert_eq!(f.there("main"), Some(new));
    }

    /// Over the real protocol, with git on the server's side.
    #[test]
    #[cfg(unix)]
    fn the_server_has_the_last_word() {
        // Only used when ssh is installed.
        if !std::process::Command::new("ssh")
            .arg("-V")
            .output()
            .is_ok_and(|o| o.status.success())
        {
            return;
        }
        let f = Fixture::new();
        let before = f.there("main").unwrap();
        let theirs = f.someone_pushes();
        f.server
            .reference("refs/heads/main", before, true, "")
            .unwrap();
        // Runs here what ssh would run on the server.
        let ssh = f.dir.path().join("ssh");
        write_script(&ssh, "for command; do :; done; eval \"$command\"");
        let mut config = f.repo.local_config().unwrap();
        config
            .set_str("core.sshCommand", ssh.to_str().unwrap())
            .unwrap();
        let url = format!("git@host:{}", f.server.path().display());
        config.set_str("remote.origin.url", &url).unwrap();
        let new = f.rewrite("two, better");

        // A protected branch.
        let mut server_config = f.server.config().unwrap();
        server_config
            .set_bool("receive.denyNonFastForwards", true)
            .unwrap();
        let error = f.force("main").unwrap_err().to_string();
        assert!(error.starts_with("origin refused to force push"), "{error}");
        assert_eq!(f.there("main"), Some(before));
        server_config
            .set_bool("receive.denyNonFastForwards", false)
            .unwrap();

        // Someone pushes between our look at the branch and its update.
        let hook = f.server.path().join("hooks/pre-receive");
        write_script(
            &hook,
            &format!("unset GIT_QUARANTINE_PATH; git update-ref refs/heads/main {theirs}"),
        );
        let error = f.force("main").unwrap_err().to_string();
        assert!(error.starts_with("origin refused to force push"), "{error}");
        assert_eq!(f.there("main"), Some(theirs));
        assert_eq!(f.tracked(), before);
        std::fs::remove_file(&hook).unwrap();

        let error = f.force("main").unwrap_err().to_string();
        assert!(error.contains("someone pushed"), "{error}");
        f.repo.fetch_remote_for_branch("origin/HEAD").unwrap();
        f.force("main").unwrap();
        assert_eq!(f.there("main"), Some(new));
    }
}
