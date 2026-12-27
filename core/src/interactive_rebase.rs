//! Interactive rebase: squashing, reordering, rewording, dropping and
//! editing the last commits of the current branch.
//!
//! libgit2 can only replay commits as they are, so this replays a plan of
//! its own. New commits are made without touching any file for as long as
//! nothing conflicts; HEAD (detached) and the files only follow when the
//! rebase stops for the user. The branch itself moves once, at the very end.
//!
//! A stopped rebase lives in `rebase-merge` in the git folder, the one git
//! uses, with the files git expects there. So `git status` describes it,
//! `git rebase --abort` undoes it, git refuses to check the branch out
//! elsewhere, and `git rebase --continue` works too (it asks for the messages
//! again). What git has no place for is in [`STATE`] next to them.

use std::cell::RefCell;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use git2::Oid;
use serde::{Deserialize, Serialize};

use crate::git::{CommitInfo, GitRepo, StatusEntry};
use crate::merge::{MergeKind, MergeOutcome, MergeResult, MergeState};
use crate::signing::SigningFailed;

const DIR: &str = "rebase-merge";
/// In [`DIR`]; git removes it along with the rest.
const STATE: &str = "branchi.json";
const TODO: &str = "git-rebase-todo";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RebaseAction {
    Pick,
    /// Pick with a new message.
    Reword,
    /// Combine with the commit before, and the messages too.
    Squash,
    /// Combine with the commit before, keeping only its message.
    Fixup,
    Drop,
    /// Pick, then stop so the commit can be amended.
    Edit,
}

impl RebaseAction {
    fn joins(self) -> bool {
        matches!(self, Self::Squash | Self::Fixup)
    }

    /// As in git's todo list.
    fn name(self) -> &'static str {
        match self {
            Self::Pick => "pick",
            Self::Reword => "reword",
            Self::Squash => "squash",
            Self::Fixup => "fixup",
            Self::Drop => "drop",
            Self::Edit => "edit",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RebaseStep {
    pub id: String,
    pub action: RebaseAction,
    /// The new message: of the commit for a reword, of the whole combined
    /// commit for a squash (`None` puts the messages together).
    #[serde(default)]
    pub message: Option<String>,
}

impl RebaseStep {
    fn oid(&self) -> Result<Oid> {
        Ok(Oid::from_str(&self.id)?)
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct InteractiveRebase {
    /// The branch's last commit when the plan was made.
    pub head: String,
    /// What to do with each of the branch's last commits, oldest first.
    pub steps: Vec<RebaseStep>,
}

#[derive(Debug, Clone, Serialize)]
pub struct RebaseCommit {
    #[serde(flatten)]
    pub info: CommitInfo,
    pub message: String,
    /// Already on a remote.
    pub pushed: bool,
}

/// The commits an interactive rebase would go over.
#[derive(Debug, Clone, Serialize)]
pub struct RebaseRange {
    pub branch: String,
    pub head: String,
    /// Oldest first.
    pub commits: Vec<RebaseCommit>,
    /// Whether there are uncommitted changes (rebasing is refused then).
    pub dirty: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Stop {
    /// Applying step `next` left conflicts, or did until they were resolved.
    Conflict,
    /// The step before `next` is done and may be amended.
    Edit,
    /// Between two steps: something else got in the way.
    Paused,
}

/// A rebase in progress, as saved in [`STATE`].
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Progress {
    /// Full name of the branch.
    branch: String,
    orig_head: String,
    /// The commit the steps go on top of. When the branch's first commit is
    /// among them, an empty one that stands in for "nothing yet".
    onto: String,
    from_root: bool,
    /// Without the dropped commits.
    steps: Vec<RebaseStep>,
    /// The first step that isn't done.
    next: usize,
    stop: Stop,
    /// Where HEAD was left.
    head: String,
    /// Whether HEAD is the commit a following squash or fixup belongs to:
    /// not after that one was skipped.
    open: bool,
}

impl Progress {
    fn joins(&self, step: usize) -> bool {
        self.open && self.steps[step].action.joins()
    }

    /// The commits made so far end in `head`; `None` when there are none and
    /// the next one becomes the branch's first.
    fn tip(&self, head: Oid) -> Option<Oid> {
        (!self.from_root || head.to_string() != self.onto).then_some(head)
    }

    fn head_of(&self, tip: Option<Oid>) -> Result<Oid> {
        match tip {
            Some(tip) => Ok(tip),
            None => Ok(Oid::from_str(&self.onto)?),
        }
    }

    /// How many steps git would count as done.
    fn started(&self) -> usize {
        self.next + usize::from(self.stop == Stop::Conflict)
    }
}

impl GitRepo {
    /// The commits from `oldest` to the end of the current branch, or why
    /// they can't be rebased.
    pub fn rebase_range(&self, oldest: &str) -> Result<RebaseRange> {
        let branch = self.branch_to_rebase()?;
        let head = self.repo.head()?.peel_to_commit()?;
        let oldest = Oid::from_str(oldest)?;
        if head.id() != oldest && !self.repo.graph_descendant_of(head.id(), oldest)? {
            bail!("This commit is not on the current branch.");
        }
        let mut unpushed = self.repo.revwalk()?;
        unpushed.push(head.id())?;
        unpushed.hide_glob("refs/remotes/*")?;
        let unpushed = unpushed.collect::<Result<std::collections::HashSet<_>, _>>()?;

        let mut commits = Vec::new();
        let mut commit = head.clone();
        loop {
            check_no_merge(&commit)?;
            commits.push(RebaseCommit {
                info: CommitInfo::of(&commit),
                message: message_of(&commit).trim_end().to_string(),
                pushed: !unpushed.contains(&commit.id()),
            });
            if commit.id() == oldest {
                break;
            }
            commit = commit
                .parent(0)
                .context("The history before this isn't here (shallow clone).")?;
        }
        commits.reverse();
        Ok(RebaseRange {
            branch,
            head: head.id().to_string(),
            commits,
            dirty: self.has_uncommitted_changes()?,
        })
    }

    /// The current branch, unless it can't be rebased now.
    fn branch_to_rebase(&self) -> Result<String> {
        if self.repo.state() != git2::RepositoryState::Clean || self.merge_state()?.is_some() {
            bail!("Another operation is already in progress. Finish or abort it first.");
        }
        self.current_branch_name()
            .context("HEAD is detached; check out a branch first.")
    }

    /// Replaces the last commits of the current branch by what `plan` makes
    /// of them. Stops on conflicts and on commits to edit, leaving the
    /// rebase in progress. A commit whose change is there already is left
    /// out, as in an ordinary rebase; and like that one, this runs no hooks.
    pub fn interactive_rebase(&self, plan: &InteractiveRebase) -> Result<MergeOutcome> {
        self.branch_to_rebase()?;
        if self.has_uncommitted_changes()? {
            bail!("Commit, stash or discard your changes before rebasing.");
        }
        let committer = self.committer()?;
        let head_ref = self.repo.head()?;
        let head = head_ref.peel_to_commit()?;

        let mut wanted: Vec<&str> = plan.steps.iter().map(|s| s.id.as_str()).collect();
        let mut range = Vec::new();
        let mut base = Some(head.clone());
        while range.len() < plan.steps.len() {
            let Some(commit) = base else { break };
            check_no_merge(&commit)?;
            range.push(commit.id().to_string());
            base = match commit.parent_count() {
                0 => None,
                _ => Some(
                    commit
                        .parent(0)
                        .context("The history before this isn't here (shallow clone).")?,
                ),
            };
        }
        wanted.sort_unstable();
        range.sort_unstable();
        if head.id().to_string() != plan.head || wanted != range {
            bail!("The branch has changed since. Open the rebase again.");
        }

        let mut steps = plan.steps.clone();
        steps.retain(|s| s.action != RebaseAction::Drop);
        let Some(first) = steps.first() else {
            bail!("Keep at least one commit.");
        };
        if first.action.joins() {
            bail!("The oldest commit has no commit before it to be combined with.");
        }
        for step in &mut steps {
            step.message = match step.action {
                RebaseAction::Reword | RebaseAction::Squash => step.message.take(),
                _ => None,
            };
            let empty = step.message.as_ref().is_some_and(|m| m.trim().is_empty());
            if empty || step.action == RebaseAction::Reword && step.message.is_none() {
                bail!("Enter a commit message.");
            }
        }

        let onto = match &base {
            Some(base) => base.id(),
            None => {
                let empty = self.repo.find_tree(self.repo.treebuilder(None)?.write()?)?;
                self.repo.commit(
                    None,
                    &committer,
                    &committer,
                    "Before the start",
                    &empty,
                    &[],
                )?
            }
        };
        let branch = head_ref.name().context("the branch has no name")?;
        let mut progress = Progress {
            branch: branch.to_string(),
            orig_head: head.id().to_string(),
            onto: onto.to_string(),
            from_root: base.is_none(),
            steps,
            next: 0,
            stop: Stop::Paused,
            head: onto.to_string(),
            open: false,
        };

        let mut tip = base.map(|b| b.id());
        let Some(stop) = self.replay(&mut progress, &mut tip)? else {
            return self.finish_replay(&progress, tip);
        };
        // From here on there is something to abort.
        let mut started = progress.clone();
        started.next = 0;
        started.open = false;
        let result = self
            .save_progress(&started)
            .and_then(|()| self.stop_replay(&mut progress, tip, stop));
        if result.is_err() {
            self.abort_interactive_rebase()?;
        }
        result
    }

    pub(crate) fn committer(&self) -> Result<git2::Signature<'static>> {
        self.repo
            .signature()
            .context("no user.name/user.email configured for this repository")
    }

    /// Makes the commits of the steps from `next` on, on top of `tip`,
    /// without changing any file. Returns why it stopped before the end.
    fn replay(&self, progress: &mut Progress, tip: &mut Option<Oid>) -> Result<Option<Stop>> {
        while progress.next < progress.steps.len() {
            let step = &progress.steps[progress.next];
            let commit = self.repo.find_commit(step.oid()?)?;
            let joins = progress.joins(progress.next);
            // Nothing before it changed.
            let in_place = !joins && *tip == commit.parent_id(0).ok();
            let tree = if in_place {
                commit.tree_id()
            } else {
                let ours = self.repo.find_commit(progress.head_of(*tip)?)?;
                let mut index = self.repo.cherrypick_commit(&commit, &ours, 0, None)?;
                if index.has_conflicts() {
                    return Ok(Some(Stop::Conflict));
                }
                index.write_tree_to(&self.repo)?
            };
            let edit = step.action == RebaseAction::Edit;
            if in_place && step.message.is_none() {
                *tip = Some(commit.id());
                progress.open = true;
            } else {
                let message = self.step_message(progress, *tip)?;
                self.commit_step(progress, tip, tree, &message)?;
            }
            progress.next += 1;
            if edit {
                return Ok(Some(Stop::Edit));
            }
        }
        Ok(None)
    }

    /// Makes the commit of step `next`, with `tree`, on top of `tip`; or
    /// leaves it out when it has no changes any more.
    fn commit_step(
        &self,
        progress: &mut Progress,
        tip: &mut Option<Oid>,
        tree: Oid,
        message: &str,
    ) -> Result<()> {
        let committer = self.committer()?;
        let step = &progress.steps[progress.next];
        let commit = self.repo.find_commit(step.oid()?)?;
        let before = self.repo.find_commit(progress.head_of(*tip)?)?;
        let new_tree = self.repo.find_tree(tree)?;
        if progress.joins(progress.next) {
            *tip = Some(self.new_amended_commit(&before, &committer, message, &new_tree)?);
            return Ok(());
        }

        let was_empty = match commit.parent(0) {
            Ok(parent) => parent.tree_id() == commit.tree_id(),
            Err(_) => commit.tree()?.is_empty(),
        };
        // Others are still to be combined with it.
        let followed = progress
            .steps
            .get(progress.next + 1)
            .is_some_and(|s| s.action.joins());
        if tree == before.tree_id() && !was_empty && !followed && step.action != RebaseAction::Edit
        {
            progress.open = false;
            return Ok(());
        }
        let parents: Vec<_> = tip.iter().map(|_| &before).collect();
        *tip = Some(self.new_commit(&commit.author(), &committer, message, &new_tree, &parents)?);
        progress.open = true;
        Ok(())
    }

    /// The message planned for the commit step `next` leads to.
    fn step_message(&self, progress: &Progress, tip: Option<Oid>) -> Result<String> {
        let step = &progress.steps[progress.next];
        if let Some(message) = &step.message {
            return Ok(message.clone());
        }
        let own = message_of(&self.repo.find_commit(step.oid()?)?);
        if !progress.joins(progress.next) {
            return Ok(own);
        }
        let before = message_of(&self.repo.find_commit(progress.head_of(tip)?)?);
        Ok(match step.action {
            RebaseAction::Squash => format!("{}\n\n{}", before.trim_end(), own.trim()),
            _ => before,
        })
    }

    /// Brings HEAD and the files to `tip`, applies what conflicts there, and
    /// saves the rebase for later.
    fn stop_replay(
        &self,
        progress: &mut Progress,
        tip: Option<Oid>,
        stop: Stop,
    ) -> Result<MergeOutcome> {
        let head = progress.head_of(tip)?;
        self.checkout_carefully(head)?;
        self.repo.set_head_detached(head)?;
        progress.head = head.to_string();
        // Until the conflicts are there.
        progress.stop = match stop {
            Stop::Conflict => Stop::Paused,
            stop => stop,
        };
        self.save_progress(progress)?;
        if stop != Stop::Conflict {
            return Ok(MergeOutcome {
                result: MergeResult::Stopped,
                commit_id: Some(head.to_string()),
                conflicts: Vec::new(),
            });
        }

        let commit = self
            .repo
            .find_commit(progress.steps[progress.next].oid()?)?;
        self.pick_with_conflicts(&commit)?;
        // It's the rebase that is in progress, for git too.
        remove_file(self.repo.path().join("CHERRY_PICK_HEAD"))?;
        progress.stop = Stop::Conflict;
        self.save_progress(progress)?;
        Ok(MergeOutcome {
            result: MergeResult::Conflicts,
            commit_id: None,
            conflicts: self.conflicted_paths()?,
        })
    }

    /// Applies `commit` to the files and the index, conflicts included.
    pub(crate) fn pick_with_conflicts(&self, commit: &git2::Commit<'_>) -> Result<()> {
        self.check_nothing_in_the_way(commit)?;
        let mut checkout = git2::build::CheckoutBuilder::new();
        checkout
            .allow_conflicts(true)
            .conflict_style_merge(true)
            .overwrite_ignored(false);
        let mut options = git2::CherrypickOptions::new();
        options.checkout_builder(checkout);
        self.repo
            .cherrypick(commit, Some(&mut options))
            .context("Files that git doesn't track are in the way")
    }

    /// Fails if git doesn't track a file that `commit` would add. Where
    /// there are conflicts, libgit2 leaves such a file as it is without
    /// saying so, and it would then be taken for one of the commit.
    fn check_nothing_in_the_way(&self, commit: &git2::Commit<'_>) -> Result<()> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        let head = self.repo.head()?.peel_to_tree()?;
        let parent = commit.parents().next().map(|p| p.tree()).transpose()?;
        let diff = self
            .repo
            .diff_tree_to_tree(parent.as_ref(), Some(&commit.tree()?), None)?;
        // Only another case of the same name, where that is the same file.
        let is_removed = |path: &Path| {
            let path = path.to_string_lossy().to_lowercase();
            diff.deltas()
                .filter(|delta| delta.status() == git2::Delta::Deleted)
                .filter_map(|delta| delta.old_file().path())
                .any(|old| old.to_string_lossy().to_lowercase() == path)
        };
        let mut in_the_way = Vec::new();
        for delta in diff.deltas() {
            if delta.status() != git2::Delta::Added {
                continue;
            }
            let Some(path) = delta.new_file().path() else {
                continue;
            };
            let found = path.ancestors().find(|part| {
                let there = fs::symlink_metadata(workdir.join(part));
                there.is_ok_and(|info| *part == path || !info.is_dir())
            });
            if let Some(found) = found {
                if head.get_path(found).is_err() && !is_removed(found) {
                    in_the_way.push(found.to_string_lossy().into_owned());
                }
            }
        }
        match in_the_way.is_empty() {
            true => Ok(()),
            false => bail!(
                "These files are in the way: {}. Move them elsewhere and try again.",
                in_the_way.join(", ")
            ),
        }
    }

    /// Changes the files, which are all as in HEAD, to those of `commit`.
    /// Fails before changing anything when that would overwrite files git
    /// doesn't track, even ignored ones.
    pub(crate) fn checkout_carefully(&self, commit: Oid) -> Result<()> {
        let in_the_way = RefCell::new(Vec::new());
        let mut checkout = git2::build::CheckoutBuilder::new();
        checkout
            .safe()
            .overwrite_ignored(false)
            .notify_on(git2::CheckoutNotificationType::CONFLICT)
            .notify(|_, path, _, _, _| {
                in_the_way
                    .borrow_mut()
                    .extend(path.map(|p| p.to_string_lossy().into_owned()));
                true
            });
        let commit = self.repo.find_commit(commit)?;
        let result = self
            .repo
            .checkout_tree(commit.as_object(), Some(&mut checkout));
        drop(checkout);
        let in_the_way = in_the_way.into_inner();
        if result.is_err() && !in_the_way.is_empty() {
            bail!(
                "These files are in the way: {}. Move them elsewhere and try again.",
                in_the_way.join(", ")
            );
        }
        Ok(result?)
    }

    /// Moves the branch to `tip`, with the files, and checks it out again.
    fn finish_replay(&self, progress: &Progress, tip: Option<Oid>) -> Result<MergeOutcome> {
        let tip = tip.context("No commit would be left. Abort the rebase instead.")?;
        let orig_head = Oid::from_str(&progress.orig_head)?;

        // Locked, so that it can't change until the files are done.
        let mut transaction = self.repo.transaction()?;
        transaction.lock_ref(&progress.branch)?;
        let current = self
            .repo
            .refname_to_id(&progress.branch)
            .context("The branch was deleted meanwhile. Abort the rebase to get it back.")?;
        // It is `tip` already after a crash right before the end.
        if current != orig_head && current != tip {
            bail!("The branch was changed meanwhile. Abort the rebase.");
        }
        self.checkout_carefully(tip)?;
        if current != tip {
            transaction.set_target(
                &progress.branch,
                tip,
                Some(&self.committer()?),
                &format!(
                    "rebase (finish): {} onto {}",
                    progress.branch, progress.onto
                ),
            )?;
        }
        transaction.commit()?;
        if self.repo.head_detached()? {
            self.repo.set_head(&progress.branch)?;
        }
        if tip != orig_head {
            self.repo
                .reference("ORIG_HEAD", orig_head, true, "rebase")?;
        }
        self.forget_interactive_rebase()?;
        Ok(MergeOutcome {
            result: match tip == orig_head {
                true => MergeResult::UpToDate,
                false => MergeResult::Committed,
            },
            commit_id: Some(tip.to_string()),
            conflicts: Vec::new(),
        })
    }

    fn rebase_dir(&self) -> PathBuf {
        self.repo.path().join(DIR)
    }

    /// Whether an interactive rebase is in progress, git's own included.
    pub(crate) fn is_rebasing_interactively(&self) -> bool {
        self.rebase_dir().join(TODO).exists()
    }

    fn save_progress(&self, progress: &Progress) -> Result<()> {
        let dir = self.rebase_dir();
        fs::create_dir_all(&dir)?;
        let write = |name: &str, text: &str| -> Result<()> {
            let mut file = tempfile::NamedTempFile::new_in(&dir)?;
            std::io::Write::write_all(&mut file, text.as_bytes())?;
            file.persist(dir.join(name))?;
            Ok(())
        };
        write(STATE, &serde_json::to_string(progress)?)?;

        let started = progress.started();
        let (done, todo) = progress.steps.split_at(started);
        write("head-name", &format!("{}\n", progress.branch))?;
        write("orig-head", &format!("{}\n", progress.orig_head))?;
        write("onto", &format!("{}\n", progress.onto))?;
        write("interactive", "")?;
        write("done", &self.todo_list(done)?)?;
        write("msgnum", &format!("{started}\n"))?;
        write("end", &format!("{}\n", progress.steps.len()))?;
        if progress.from_root {
            write("squash-onto", &format!("{}\n", progress.onto))?;
        }

        let git_dir = self.repo.path();
        for file in [
            dir.join("stopped-sha"),
            dir.join("amend"),
            dir.join("message"),
            dir.join("author-script"),
            git_dir.join("REBASE_HEAD"),
            git_dir.join("MERGE_MSG"),
        ] {
            remove_file(file)?;
        }
        if progress.stop != Stop::Paused {
            let step = &progress.steps[started - 1];
            let commit = self.repo.find_commit(step.oid()?)?;
            let head = self.repo.find_commit(Oid::from_str(&progress.head)?)?;
            let amends = progress.stop == Stop::Edit || progress.joins(started - 1);
            let author = if amends {
                head.author().to_owned()
            } else {
                commit.author().to_owned()
            };
            let message = match progress.stop {
                Stop::Conflict => self.step_message(progress, progress.tip(head.id()))?,
                _ => message_of(&head),
            };
            write("stopped-sha", &format!("{}\n", step.id))?;
            write("message", &message)?;
            write("author-script", &author_script(&author))?;
            if amends {
                write("amend", &format!("{}\n", progress.head))?;
            }
            if progress.stop == Stop::Conflict {
                fs::write(git_dir.join("REBASE_HEAD"), format!("{}\n", step.id))?;
                fs::write(git_dir.join("MERGE_MSG"), &message)?;
            }
        }
        // Last: with this it is a rebase, for this and for git.
        write(TODO, &self.todo_list(todo)?)
    }

    fn todo_list(&self, steps: &[RebaseStep]) -> Result<String> {
        let mut list = String::new();
        for step in steps {
            let commit = self.repo.find_commit(step.oid()?)?;
            let summary = String::from_utf8_lossy(commit.summary_bytes().unwrap_or_default());
            list += &format!("{} {} {summary}\n", step.action.name(), step.id);
        }
        Ok(list)
    }

    fn forget_interactive_rebase(&self) -> Result<()> {
        for name in ["REBASE_HEAD", "MERGE_MSG", "CHERRY_PICK_HEAD"] {
            remove_file(self.repo.path().join(name))?;
        }
        let dir = self.rebase_dir();
        if dir.exists() {
            fs::remove_dir_all(dir)?;
        }
        Ok(())
    }

    /// The rebase in progress, if it was started here.
    fn progress(&self) -> Result<Progress> {
        let text = fs::read_to_string(self.rebase_dir().join(STATE))
            .context("This rebase was started outside Branchi. Finish or abort it there.")?;
        serde_json::from_str(&text).context("the state of the rebase can't be read")
    }

    /// Whether git itself went on with `progress` or changed its plan.
    fn continued_elsewhere(&self, progress: &Progress) -> Result<bool> {
        let todo = fs::read_to_string(self.rebase_dir().join(TODO)).unwrap_or_default();
        let started = progress.started().min(progress.steps.len());
        Ok(todo.trim() != self.todo_list(&progress.steps[started..])?.trim())
    }

    /// The rebase in progress, to go on with it.
    fn progress_to_continue(&self) -> Result<Progress> {
        let progress = self.progress()?;
        if self.continued_elsewhere(&progress)? {
            bail!("This rebase was continued outside Branchi. Finish it there, or abort it.");
        }
        if !self.repo.head_detached()? {
            bail!("A branch was checked out during the rebase. Abort the rebase.");
        }
        Ok(progress)
    }

    pub(crate) fn interactive_rebase_state(&self) -> Result<MergeState> {
        let read = |name: &str| {
            fs::read_to_string(self.rebase_dir().join(name))
                .unwrap_or_default()
                .trim()
                .to_string()
        };
        let mut state = MergeState {
            kind: MergeKind::Rebase,
            message: read("message"),
            conflicts: self.conflicted_paths()?,
            branch: Some(
                read("head-name")
                    .trim_start_matches("refs/heads/")
                    .to_string(),
            ),
            onto: Some(read("onto").chars().take(7).collect()),
            step: read("msgnum").parse().unwrap_or(0),
            total: read("end").parse().unwrap_or(0),
            interactive: true,
            editing: false,
            unapplied: false,
        };
        let ours = match self.progress() {
            Ok(progress) if !self.continued_elsewhere(&progress)? => Some(progress),
            _ => None,
        };
        match ours {
            // Newer versions of git list the conflicts below the message.
            None => {
                if let Some(end) = state.message.find("\n# Conflicts:\n") {
                    state.message.truncate(end);
                    state.message.truncate(state.message.trim_end().len());
                }
            }
            Some(progress) if progress.stop != Stop::Conflict => {
                // It may have been amended in a terminal.
                let head = self.repo.head()?.peel_to_commit()?;
                state.message = message_of(&head).trim_end().to_string();
                state.editing = progress.stop == Stop::Edit;
            }
            Some(_) => {}
        }
        Ok(state)
    }

    /// Goes on with a stopped rebase. On conflicts, commits what was
    /// resolved; at a commit to edit, amends it with what is staged. Both
    /// with `message`, or the planned one.
    pub(crate) fn continue_interactive_rebase(
        &self,
        message: Option<&str>,
    ) -> Result<MergeOutcome> {
        let mut progress = self.progress_to_continue()?;
        let mut index = self.repo.index()?;
        if index.has_conflicts() {
            bail!("Resolve all conflicts before continuing.");
        }
        if self.has_unstaged_changes()? {
            bail!("Some changes are not staged. Stage or discard them before continuing.");
        }
        if message.is_some_and(|m| m.trim().is_empty()) {
            bail!("Enter a commit message.");
        }
        // Wording that wasn't touched stays as it is, final newline included.
        let edited = |planned: String| match message {
            Some(message) if message.trim() != planned.trim() => message.to_string(),
            _ => planned,
        };

        let head = self.repo.head()?.peel_to_commit()?;
        let mut tip = progress.tip(head.id());
        let tree = index.write_tree()?;
        let staged = tree != head.tree_id();
        // By a commit made in a terminal, say.
        let moved = head.id().to_string() != progress.head;
        match progress.stop {
            Stop::Conflict if moved && !staged => {
                progress.next += 1;
                progress.open = true;
            }
            Stop::Conflict => {
                let message = edited(self.step_message(&progress, tip)?);
                self.commit_step(&mut progress, &mut tip, tree, &message)?;
                progress.next += 1;
            }
            Stop::Edit if staged && moved => {
                bail!("There are new commits. Commit the staged changes too, then continue.");
            }
            Stop::Edit if !moved => {
                let planned = message_of(&head);
                let message = edited(planned.clone());
                if staged || message != planned {
                    tip = Some(self.new_amended_commit(
                        &head,
                        &self.committer()?,
                        &message,
                        &self.repo.find_tree(tree)?,
                    )?);
                }
            }
            Stop::Paused if staged => {
                bail!("Commit or discard your changes before continuing.");
            }
            Stop::Edit | Stop::Paused => {}
        }
        // The files are as in the new commit.
        self.pause_at(&mut progress, tip)?;
        self.resume(progress, tip)
    }

    /// Records that everything before step `next` is done and in HEAD.
    fn pause_at(&self, progress: &mut Progress, tip: Option<Oid>) -> Result<()> {
        let head = progress.head_of(tip)?;
        self.repo.set_head_detached(head)?;
        progress.head = head.to_string();
        progress.stop = Stop::Paused;
        self.save_progress(progress)
    }

    fn resume(&self, mut progress: Progress, mut tip: Option<Oid>) -> Result<MergeOutcome> {
        // What was done before is saved already.
        let stop = self
            .replay(&mut progress, &mut tip)
            .map_err(SigningFailed::in_rebase)?;
        match stop {
            Some(stop) => self.stop_replay(&mut progress, tip, stop),
            None => self.finish_replay(&progress, tip),
        }
    }

    /// Drops the commit that conflicts and goes on with the rest.
    pub(crate) fn skip_interactive_rebase_commit(&self) -> Result<MergeOutcome> {
        let mut progress = self.progress_to_continue()?;
        if progress.stop != Stop::Conflict {
            bail!("Only a commit that has conflicts can be skipped.");
        }
        self.discard_tracked_changes()?;
        let tip = progress.tip(self.repo.head()?.peel_to_commit()?.id());
        if !progress.joins(progress.next) {
            progress.open = false;
        }
        progress.next += 1;
        self.pause_at(&mut progress, tip)?;
        self.resume(progress, tip)
    }

    /// Puts the branch, HEAD and the files back as they were before the
    /// rebase. Also after git itself continued it.
    pub(crate) fn abort_interactive_rebase(&self) -> Result<()> {
        let progress = self.progress()?;
        let orig_head = Oid::from_str(&progress.orig_head)?;
        self.discard_tracked_changes()?;
        let target = match self.repo.find_reference(&progress.branch) {
            // Only something else can have moved it; that isn't undone.
            Ok(branch) => branch.peel_to_commit()?.id(),
            Err(e) if e.code() == git2::ErrorCode::NotFound => orig_head,
            Err(e) => return Err(e.into()),
        };
        self.checkout_carefully(target)?;
        if self.repo.find_reference(&progress.branch).is_err() {
            self.repo
                .reference(&progress.branch, target, false, "rebase (abort)")?;
        }
        if self.repo.head_detached()? || self.repo.head()?.name() != Some(&progress.branch) {
            self.repo.set_head(&progress.branch)?;
        }
        self.forget_interactive_rebase()
    }

    pub(crate) fn has_unstaged_changes(&self) -> Result<bool> {
        let mut options = git2::DiffOptions::new();
        // Submodules aren't updated along with the commits.
        options.include_untracked(false).ignore_submodules(true);
        let diff = self.repo.diff_index_to_workdir(None, Some(&mut options))?;
        Ok(diff.deltas().len() > 0)
    }

    /// Puts the files git tracks back to how they are in HEAD.
    pub(crate) fn discard_tracked_changes(&self) -> Result<()> {
        let head = self.repo.head()?.peel_to_commit()?;
        let mut paths: Vec<PathBuf> = self
            .status()?
            .into_iter()
            .filter(
                |StatusEntry {
                     staged, unstaged, ..
                 }| {
                    staged.is_some() || !matches!(unstaged, Some(crate::git::FileStatus::New))
                },
            )
            .map(|entry| PathBuf::from(entry.path))
            .collect();
        paths.extend(self.conflicted_paths()?.into_iter().map(PathBuf::from));
        // Not with a reset: libgit2 would also end the rebase.
        let mut index = self.repo.index()?;
        index.read_tree(&head.tree()?)?;
        index.write()?;
        self.discard_files(&paths)
    }
}

fn check_no_merge(commit: &git2::Commit<'_>) -> Result<()> {
    if commit.parent_count() > 1 {
        bail!(
            "There is a merge among these commits (\"{}\"). Start after it.",
            commit.summary().unwrap_or_default()
        );
    }
    Ok(())
}

fn message_of(commit: &git2::Commit<'_>) -> String {
    String::from_utf8_lossy(commit.message_bytes()).into_owned()
}

pub(crate) fn remove_file(path: PathBuf) -> Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
        _ => Ok(()),
    }
}

/// The author in the form git reads it back from, a shell script.
pub(crate) fn author_script(author: &git2::Signature<'_>) -> String {
    let quote = |bytes: &[u8]| {
        String::from_utf8_lossy(bytes)
            .replace('\'', "'\\''")
            .replace('!', "'\\!'")
    };
    let when = author.when();
    format!(
        "GIT_AUTHOR_NAME='{}'\nGIT_AUTHOR_EMAIL='{}'\nGIT_AUTHOR_DATE='@{} {}{:02}{:02}'\n",
        quote(author.name_bytes()),
        quote(author.email_bytes()),
        when.seconds(),
        when.sign(),
        when.offset_minutes().abs() / 60,
        when.offset_minutes().abs() % 60,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;
    use RebaseAction::*;

    struct Fixture {
        dir: tempfile::TempDir,
        repo: GitRepo,
    }

    impl Fixture {
        /// Commits "one" (a.txt), "two" (b.txt), "three" (c.txt) and "four"
        /// (d.txt), by Ali.
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path()).unwrap();
            let mut config = repo.repo.config().unwrap();
            config.set_str("user.name", "Me").unwrap();
            config.set_str("user.email", "me@example.com").unwrap();
            config.set_bool("commit.gpgsign", false).unwrap();
            config.set_bool("core.autocrlf", false).unwrap();
            let f = Self { dir, repo };
            f.commit("a.txt", "a\n", "one");
            f.commit("b.txt", "b\n", "two");
            f.commit("c.txt", "c\n", "three");
            f.commit("d.txt", "d\n", "four");
            f
        }

        /// "one" writes a.txt; "two", "three" and "four" each change its
        /// only line, so they conflict in any other order.
        fn conflicting() -> Self {
            let f = Self::new();
            let one = f.id("one");
            f.git(&["reset", "-q", "--hard", &one]);
            f.reopened(|_| ());
            f.commit("a.txt", "2\n", "two");
            f.commit("a.txt", "3\n", "three");
            f.commit("d.txt", "d\n", "four");
            f
        }

        /// As the app does: with the repository opened anew.
        fn reopened<T>(&self, run: impl FnOnce(&GitRepo) -> T) -> T {
            run(&GitRepo::open(self.dir.path()).unwrap())
        }

        fn write(&self, name: &str, text: &str) {
            fs::write(self.dir.path().join(name), text).unwrap();
        }

        fn read(&self, name: &str) -> Option<String> {
            fs::read_to_string(self.dir.path().join(name)).ok()
        }

        fn commit(&self, name: &str, text: &str, message: &str) {
            self.write(name, text);
            self.reopened(|repo| {
                let mut index = repo.repo.index().unwrap();
                index.add_path(Path::new(name)).unwrap();
                index.write().unwrap();
                let tree = repo.repo.find_tree(index.write_tree().unwrap()).unwrap();
                let when = git2::Time::new(1_600_000_000 + self.log().len() as i64, 210);
                let ali = git2::Signature::new("Ali O'Neil", "ali@example.com", &when).unwrap();
                let parent = repo.repo.head().ok().map(|h| h.peel_to_commit().unwrap());
                let parents: Vec<_> = parent.iter().collect();
                repo.repo
                    .commit(Some("HEAD"), &ali, &ali, message, &tree, &parents)
                    .unwrap();
            });
        }

        /// Runs the real git. The output; panics when it fails.
        fn git(&self, args: &[&str]) -> String {
            let output = Command::new("git")
                .args(args)
                .current_dir(self.dir.path())
                .env("GIT_EDITOR", "true")
                .output()
                .unwrap();
            assert!(output.status.success(), "git {args:?}: {output:?}");
            String::from_utf8(output.stdout).unwrap().trim().to_string()
        }

        fn head(&self) -> git2::Commit<'_> {
            self.repo.repo.head().unwrap().peel_to_commit().unwrap()
        }

        /// The summaries, oldest first.
        fn log(&self) -> Vec<String> {
            let Ok(head) = self.repo.repo.head() else {
                return Vec::new();
            };
            let mut commit = head.peel_to_commit().unwrap();
            let mut log = Vec::new();
            loop {
                log.insert(0, commit.summary().unwrap().to_string());
                match commit.parent(0) {
                    Ok(parent) => commit = parent,
                    Err(_) => return log,
                }
            }
        }

        fn id(&self, summary: &str) -> String {
            let mut commit = self.head();
            while commit.summary() != Some(summary) {
                commit = commit.parent(0).unwrap();
            }
            commit.id().to_string()
        }

        fn plan(&self, steps: &[(RebaseAction, &str)]) -> InteractiveRebase {
            InteractiveRebase {
                head: self.head().id().to_string(),
                steps: steps
                    .iter()
                    .map(|(action, summary)| {
                        let (summary, message) = match summary.split_once('=') {
                            Some((summary, message)) => (summary, Some(message.to_string())),
                            None => (*summary, None),
                        };
                        RebaseStep {
                            id: self.id(summary),
                            action: *action,
                            message,
                        }
                    })
                    .collect(),
            }
        }

        /// Steps are named by summary; `=text` adds a message.
        fn rebase(&self, steps: &[(RebaseAction, &str)]) -> Result<MergeOutcome> {
            let plan = self.plan(steps);
            self.reopened(|repo| repo.interactive_rebase(&plan))
        }

        fn proceed(&self, message: Option<&str>) -> Result<MergeOutcome> {
            self.reopened(|repo| repo.continue_rebase(message))
        }

        fn skip(&self) -> Result<MergeOutcome> {
            self.reopened(|repo| repo.skip_rebase_commit())
        }

        fn state(&self) -> Option<MergeState> {
            self.reopened(|repo| repo.merge_state().unwrap())
        }

        fn stage(&self, name: &str, text: &str) {
            self.write(name, text);
            self.reopened(|repo| repo.stage(name).unwrap());
        }

        /// Nothing is in progress and the files are as committed.
        fn assert_done(&self) {
            assert!(self.state().is_none());
            assert_eq!(self.repo.repo.state(), git2::RepositoryState::Clean);
            assert!(!self.repo.repo.head_detached().unwrap());
            assert!(!self.repo.rebase_dir().exists());
            for left in ["REBASE_HEAD", "MERGE_MSG", "CHERRY_PICK_HEAD"] {
                assert!(!self.repo.repo.path().join(left).exists(), "{left}");
            }
            assert_eq!(self.git(&["status", "--porcelain"]), "");
        }

        /// Aborts, and checks that everything is as at `before`.
        fn assert_aborts_to(&self, before: Oid) {
            self.reopened(|repo| repo.abort_merge()).unwrap();
            self.assert_done();
            assert_eq!(self.head().id(), before);
        }

        /// That it was refused, saying `reason`, and nothing happened.
        fn assert_refused(&self, result: Result<MergeOutcome>, reason: &str, before: Oid) {
            let error = format!("{:#}", result.unwrap_err());
            assert!(error.contains(reason), "{error}");
            assert_eq!(self.head().id(), before);
            assert!(!self.repo.rebase_dir().exists());
        }
    }

    fn result(outcome: Result<MergeOutcome>) -> &'static str {
        match outcome.unwrap().result {
            MergeResult::Committed => "committed",
            MergeResult::Conflicts => "conflicts",
            MergeResult::Stopped => "stopped",
            MergeResult::UpToDate => "up to date",
            MergeResult::FastForward => "fast forward",
        }
    }

    #[test]
    fn lists_the_range_oldest_first() {
        let f = Fixture::new();
        f.git(&["update-ref", "refs/remotes/origin/x", &f.id("two")]);
        let range = f.repo.rebase_range(&f.id("two")).unwrap();
        let commits: Vec<_> = range
            .commits
            .iter()
            .map(|c| (c.message.as_str(), c.pushed))
            .collect();
        assert_eq!(commits, [("two", true), ("three", false), ("four", false)]);
        assert_eq!(range.head, f.head().id().to_string());
        assert!(!range.dirty);
        f.write("a.txt", "changed");
        assert!(f.repo.rebase_range(&f.id("two")).unwrap().dirty);
    }

    #[test]
    fn picking_everything_changes_nothing() {
        let f = Fixture::new();
        let before = f.head().id();
        let out = f.rebase(&[(Pick, "two"), (Pick, "three"), (Pick, "four")]);
        assert_eq!(result(out), "up to date");
        assert_eq!(f.head().id(), before);
        f.assert_done();
    }

    #[test]
    fn stops_at_no_conflict_over_an_ignored_file() {
        let f = Fixture::conflicting();
        f.git(&["checkout", "-q", "HEAD~1"]);
        f.git(&["branch", "-qf", "with-new"]);
        f.git(&["switch", "-q", "with-new"]);
        f.write("new.txt", "new\n");
        f.commit("a.txt", "4\n", "five");
        f.git(&["add", "new.txt"]);
        f.git(&["commit", "-q", "--amend", "--no-edit"]);
        let two = f.id("two");
        f.git(&["reset", "-q", "--hard", &two]);
        let five = f.git(&["rev-parse", "HEAD@{1}"]);
        f.write("new.txt", "mine\n");
        fs::write(f.dir.path().join(".git/info/exclude"), "new.txt\n").unwrap();
        f.reopened(|repo| {
            let five = repo
                .repo
                .find_commit(Oid::from_str(&five).unwrap())
                .unwrap();
            let error = repo.pick_with_conflicts(&five).unwrap_err();
            assert!(error.to_string().contains("new.txt"), "{error}");
        });
        assert_eq!(f.read("new.txt").unwrap(), "mine\n");
        assert_eq!(f.read("a.txt").unwrap(), "2\n");
    }

    #[test]
    fn reorders() {
        let f = Fixture::new();
        let out = f.rebase(&[(Pick, "four"), (Pick, "two"), (Pick, "three")]);
        assert_eq!(result(out), "committed");
        assert_eq!(f.log(), ["one", "four", "two", "three"]);
        assert_eq!(f.read("d.txt").unwrap(), "d\n");
        f.assert_done();
    }

    #[test]
    fn rewords_and_leaves_earlier_commits_alone() {
        let f = Fixture::new();
        let two = f.id("two");
        let out = f.rebase(&[(Pick, "two"), (Reword, "three=III\n\nWhy"), (Pick, "four")]);
        assert_eq!(result(out), "committed");
        assert_eq!(f.log(), ["one", "two", "III", "four"]);
        assert_eq!(f.id("two"), two);
        assert_eq!(f.head().parent(0).unwrap().message(), Some("III\n\nWhy"));
        f.assert_done();
    }

    #[test]
    fn squash_joins_messages_and_fixup_does_not() {
        let f = Fixture::new();
        f.rebase(&[(Pick, "two"), (Squash, "three"), (Fixup, "four")])
            .unwrap();
        assert_eq!(f.log(), ["one", "two"]);
        assert_eq!(f.head().message(), Some("two\n\nthree"));
        for file in ["b.txt", "c.txt", "d.txt"] {
            assert!(f.read(file).is_some());
        }
        f.assert_done();
    }

    #[test]
    fn squash_with_a_message_of_its_own() {
        let f = Fixture::new();
        f.rebase(&[
            (Reword, "two=ignored"),
            (Squash, "three"),
            (Squash, "four=All of it"),
        ])
        .unwrap();
        assert_eq!(f.log(), ["one", "All of it"]);
    }

    #[test]
    fn drops() {
        let f = Fixture::new();
        // The fixup goes into "two": "three" is gone.
        f.rebase(&[(Pick, "two"), (Drop, "three"), (Fixup, "four")])
            .unwrap();
        assert_eq!(f.log(), ["one", "two"]);
        assert!(f.read("c.txt").is_none());
        assert!(f.read("d.txt").is_some());
        f.assert_done();
    }

    #[test]
    fn everything_at_once() {
        let f = Fixture::new();
        f.commit("e.txt", "e\n", "five");
        f.rebase(&[
            (Reword, "five=V"),
            (Fixup, "two"),
            (Drop, "three"),
            (Pick, "four"),
        ])
        .unwrap();
        assert_eq!(f.log(), ["one", "V", "four"]);
        assert_eq!(
            f.git(&["show", "--format=", "--name-only", "HEAD~1"]),
            "b.txt\ne.txt"
        );
        f.assert_done();
    }

    #[test]
    fn keeps_authors_and_sets_the_committer() {
        let f = Fixture::new();
        let format = "%an|%ae|%at|%ai";
        let two = f.git(&["log", "-1", &format!("--format={format}"), &f.id("two")]);
        let four = f.git(&["log", "-1", &format!("--format={format}"), &f.id("four")]);
        f.rebase(&[(Pick, "four"), (Pick, "two"), (Squash, "three")])
            .unwrap();
        let log = f.git(&["log", "-2", &format!("--format={format}")]);
        assert_eq!(log, format!("{two}\n{four}"));
        assert_eq!(f.git(&["log", "-2", "--format=%cn"]), "Me\nMe");
    }

    #[test]
    fn the_old_tip_can_be_found() {
        let f = Fixture::new();
        let before = f.head().id().to_string();
        f.rebase(&[(Pick, "two"), (Fixup, "three"), (Pick, "four")])
            .unwrap();
        assert_eq!(f.git(&["rev-parse", "ORIG_HEAD"]), before);
        assert_eq!(f.git(&["rev-parse", "@{1}"]), before);
        assert_eq!(f.git(&["rev-parse", "HEAD@{1}"]), before);
        assert!(f.git(&["reflog", "-1"]).contains("rebase (finish)"));
    }

    #[test]
    fn includes_the_first_commit() {
        let f = Fixture::new();
        let out = f.rebase(&[
            (Reword, "two=Start"),
            (Fixup, "one"),
            (Pick, "three"),
            (Pick, "four"),
        ]);
        assert_eq!(result(out), "committed");
        assert_eq!(f.log(), ["Start", "three", "four"]);
        assert!(f.read("a.txt").is_some());
        f.assert_done();
    }

    #[test]
    fn stops_before_there_is_a_first_commit() {
        let f = Fixture::conflicting();
        let before = f.head().id();
        // "two" changes a file nothing has added yet.
        let steps = [
            (Pick, "two"),
            (Drop, "one"),
            (Drop, "three"),
            (Pick, "four"),
        ];
        assert_eq!(result(f.rebase(&steps)), "conflicts");
        assert!(f.git(&["status"]).contains("rebas"));
        f.assert_aborts_to(before);

        f.rebase(&steps).unwrap();
        f.stage("a.txt", "2\n");
        assert_eq!(result(f.proceed(None)), "committed");
        assert_eq!(f.log(), ["two", "four"]);
        f.assert_done();

        // Nothing at all is left.
        let before = f.head().id();
        f.commit("a.txt", "x\n", "x");
        f.rebase(&[(Pick, "x"), (Drop, "two"), (Drop, "four")])
            .unwrap();
        assert!(f.skip().is_err());
        assert!(f.proceed(None).is_err());
        f.reopened(|repo| repo.abort_merge()).unwrap();
        f.assert_done();
        assert_eq!(f.head().parent_id(0).unwrap(), before);
    }

    #[test]
    fn conflict_then_continue() {
        let f = Fixture::conflicting();
        let before = f.head().id();
        let out = f
            .rebase(&[(Pick, "three"), (Pick, "two"), (Pick, "four")])
            .unwrap();
        assert!(matches!(out.result, MergeResult::Conflicts));
        assert_eq!(out.conflicts, ["a.txt"]);
        assert!(f.read("a.txt").unwrap().contains("<<<<<<<"));
        let state = f.state().unwrap();
        assert!(matches!(state.kind, MergeKind::Rebase));
        assert!(state.interactive && !state.editing);
        assert_eq!((state.step, state.total), (1, 3));
        assert_eq!(state.message, "three");
        assert_eq!(state.conflicts, ["a.txt"]);
        // The branch hasn't moved.
        let branch = state.branch.unwrap();
        assert_eq!(f.git(&["rev-parse", &branch]), before.to_string());

        assert!(f.proceed(None).is_err());
        f.stage("a.txt", "3\n");
        assert_eq!(result(f.proceed(Some("Third"))), "conflicts");
        assert_eq!(f.state().unwrap().message, "two");
        f.stage("a.txt", "both\n");
        assert_eq!(result(f.proceed(None)), "committed");
        assert_eq!(f.log(), ["one", "Third", "two", "four"]);
        assert_eq!(f.read("a.txt").unwrap(), "both\n");
        let authors = f.git(&["log", "-3", "--format=%an"]);
        assert_eq!(authors, "Ali O'Neil\nAli O'Neil\nAli O'Neil");
        assert_eq!(f.git(&["rev-parse", "ORIG_HEAD"]), before.to_string());
        f.assert_done();
    }

    #[test]
    fn conflict_then_skip() {
        let f = Fixture::conflicting();
        f.rebase(&[(Pick, "three"), (Pick, "two"), (Pick, "four")])
            .unwrap();
        // A file staged meanwhile goes away with the commit.
        f.stage("new.txt", "new");
        f.write("mine.txt", "untracked");
        // "two" applies cleanly without "three".
        assert_eq!(result(f.skip()), "committed");
        assert_eq!(f.log(), ["one", "two", "four"]);
        assert_eq!(f.read("a.txt").unwrap(), "2\n");
        assert!(f.read("new.txt").is_none());
        assert_eq!(f.git(&["status", "--porcelain"]), "?? mine.txt");
    }

    #[test]
    fn a_fixup_does_not_move_on_to_another_commit_when_its_own_is_skipped() {
        let f = Fixture::conflicting();
        f.rebase(&[(Pick, "three"), (Fixup, "four"), (Drop, "two")])
            .unwrap();
        f.skip().unwrap();
        assert_eq!(f.log(), ["one", "four"]);
        assert_eq!(
            f.git(&["show", "--format=", "--name-only", "HEAD~1"]),
            "a.txt"
        );
    }

    #[test]
    fn conflict_then_abort() {
        let f = Fixture::conflicting();
        let before = f.head().id();
        f.write("mine.txt", "untracked");
        f.rebase(&[(Pick, "four"), (Pick, "three"), (Pick, "two")])
            .unwrap();
        f.stage("a.txt", "half done");
        f.write("d.txt", "changed");
        f.reopened(|repo| repo.abort_merge()).unwrap();
        assert_eq!(f.head().id(), before);
        assert_eq!(f.read("a.txt").unwrap(), "3\n");
        assert_eq!(f.read("mine.txt").unwrap(), "untracked");
        assert_eq!(f.git(&["status", "--porcelain"]), "?? mine.txt");
        assert!(!f.repo.repo.head_detached().unwrap());
        assert!(f.state().is_none());
    }

    #[test]
    fn conflict_in_a_squash() {
        let f = Fixture::conflicting();
        f.rebase(&[(Drop, "two"), (Pick, "four"), (Squash, "three")])
            .unwrap();
        assert_eq!(f.state().unwrap().message, "four\n\nthree");
        f.stage("a.txt", "3\n");
        f.proceed(None).unwrap();
        assert_eq!(f.log(), ["one", "four"]);
        assert_eq!(f.head().message(), Some("four\n\nthree"));
        assert_eq!(f.read("a.txt").unwrap(), "3\n");
        f.assert_done();
    }

    #[test]
    fn commits_without_changes_left_are_dropped() {
        let f = Fixture::conflicting();
        // Resolved so that "two" has nothing to add.
        f.rebase(&[(Pick, "three"), (Pick, "two"), (Pick, "four")])
            .unwrap();
        f.stage("a.txt", "3\n");
        f.proceed(None).unwrap();
        f.reopened(|repo| repo.resolve_conflict("a.txt", "ours"))
            .unwrap();
        assert_eq!(result(f.proceed(None)), "committed");
        assert_eq!(f.log(), ["one", "three", "four"]);

        // Without conflicts: the revert undoes nothing any more.
        f.commit("e.txt", "e\n", "add e");
        f.git(&["rm", "-q", "e.txt"]);
        f.git(&["commit", "-qm", "remove e"]);
        f.commit("g.txt", "g\n", "g");
        let before = f.log();
        // But a commit that was empty from the start stays.
        f.git(&["commit", "-qm", "empty", "--allow-empty"]);
        f.rebase(&[
            (Reword, "g=G"),
            (Pick, "empty"),
            (Pick, "add e"),
            (Fixup, "remove e"),
        ])
        .unwrap();
        assert_eq!(before.len(), 6);
        assert_eq!(f.log(), ["one", "three", "four", "G", "empty", "add e"]);
    }

    #[test]
    fn a_change_that_is_there_already_is_dropped() {
        let f = Fixture::new();
        f.commit("a.txt", "x\n", "x");
        f.commit("a.txt", "a\n", "back");
        f.commit("a.txt", "x\n", "x again");
        // "x again" first; then "x" has nothing to do.
        f.rebase(&[(Pick, "x again"), (Pick, "x"), (Drop, "back")])
            .unwrap();
        assert_eq!(f.log().last().unwrap(), "x again");
        assert_eq!(f.log().len(), 5);
        f.assert_done();
    }

    /// A stopped rebase isn't a commit the user checked out, and nothing may
    /// move HEAD or its branch away; afterwards it can be force pushed.
    #[test]
    fn goes_with_renaming_checking_out_and_force_pushing() {
        let f = Fixture::new();
        let server = tempfile::tempdir().unwrap();
        let bare = git2::Repository::init_bare(server.path()).unwrap();
        let branch = f.repo.current_branch_name().unwrap();
        let there = || bare.refname_to_id(&format!("refs/heads/{branch}")).unwrap();
        f.repo
            .add_remote("origin", server.path().to_str().unwrap())
            .unwrap();
        f.repo.push(&branch, None).unwrap();
        let one = f.id("one");

        f.rebase(&[(Edit, "three"), (Pick, "four")]).unwrap();
        f.reopened(|repo| {
            assert!(repo.detached_head().unwrap().is_none());
            assert!(repo.checkout_detached(&one).is_err());
            assert!(repo.rename_branch(&branch, "other").is_err());
        });
        f.proceed(Some("three, edited")).unwrap();
        assert_eq!(f.log(), ["one", "two", "three, edited", "four"]);

        f.reopened(|repo| {
            assert!(repo.push(&branch, None).is_err());
            let preview = repo.force_push_preview(&branch).unwrap();
            assert_eq!((preview.dropped, preview.added), (2, 2));
            repo.force_push(&branch, &preview.lease).unwrap();
        });
        assert_eq!(there(), f.head().id());
    }

    #[test]
    fn edit_and_amend() {
        let f = Fixture::new();
        let before = f.head().id();
        let steps = [(Pick, "two"), (Edit, "three"), (Pick, "four")];
        assert_eq!(result(f.rebase(&steps)), "stopped");
        let state = f.state().unwrap();
        assert!(state.editing && state.interactive);
        assert_eq!((state.step, state.total), (2, 3));
        assert_eq!(state.message, "three");
        assert!(f.read("d.txt").is_none());
        assert!(f.skip().is_err());
        f.assert_aborts_to(before);

        f.rebase(&steps).unwrap();
        f.write("c.txt", "better\n");
        // Not staged: it would be left behind.
        let error = f.proceed(None).unwrap_err().to_string();
        assert!(error.contains("not staged"), "{error}");
        assert_eq!(f.read("c.txt").unwrap(), "better\n");
        f.stage("c.txt", "better\n");
        f.stage("extra.txt", "extra\n");
        assert_eq!(result(f.proceed(Some("Three, better"))), "committed");
        assert_eq!(f.log(), ["one", "two", "Three, better", "four"]);
        assert_eq!(f.git(&["show", "HEAD~1:c.txt"]), "better");
        assert_eq!(f.git(&["show", "HEAD~1:extra.txt"]), "extra");
        assert_eq!(
            f.git(&["log", "-1", "--format=%an", "HEAD~1"]),
            "Ali O'Neil"
        );
        f.assert_done();
    }

    #[test]
    fn edit_the_last_commit_without_changing_it() {
        let f = Fixture::new();
        let before = f.head().id();
        f.rebase(&[(Edit, "four")]).unwrap();
        assert_eq!(result(f.proceed(Some("four"))), "up to date");
        assert_eq!(f.head().id(), before);
        f.assert_done();
    }

    #[test]
    fn edit_with_commits_made_in_a_terminal() {
        let f = Fixture::new();
        f.rebase(&[(Edit, "three"), (Pick, "four")]).unwrap();
        // Split in two.
        f.git(&["commit", "-q", "--amend", "-m", "three, amended"]);
        f.write("c2.txt", "c2\n");
        f.git(&["add", "c2.txt"]);
        assert!(f.proceed(None).is_err());
        f.git(&["commit", "-qm", "more"]);
        assert_eq!(f.state().unwrap().message, "more");
        // A message from before isn't put on the new commit.
        f.proceed(Some("three")).unwrap();
        assert_eq!(f.log(), ["one", "two", "three, amended", "more", "four"]);
        f.assert_done();
    }

    #[test]
    fn git_describes_aborts_and_continues_it() {
        let f = Fixture::conflicting();
        let before = f.head().id();
        let steps = [(Pick, "three"), (Pick, "two"), (Pick, "four")];
        f.rebase(&steps).unwrap();
        let status = f.git(&["status"]);
        assert!(
            status.contains("interactive rebase in progress"),
            "{status}"
        );
        assert!(status.contains("Unmerged paths"), "{status}");
        f.git(&["rebase", "--abort"]);
        f.assert_done();
        assert_eq!(f.head().id(), before);

        // All the rest in the terminal.
        f.rebase(&steps).unwrap();
        f.stage("a.txt", "2\n3\n");
        let git = Command::new("git")
            .args(["rebase", "--continue"])
            .env("GIT_EDITOR", "true")
            .current_dir(f.dir.path())
            .output()
            .unwrap();
        // "two" conflicts, and Branchi can tell it isn't where it left off.
        assert!(!git.status.success());
        let state = f.state().unwrap();
        assert_eq!((state.step, state.message.as_str()), (2, "two"));
        let error = f.proceed(None).unwrap_err().to_string();
        assert!(error.contains("outside Branchi"), "{error}");
        f.stage("a.txt", "done\n");
        f.git(&["rebase", "--continue"]);
        f.assert_done();
        assert_eq!(f.log(), ["one", "three", "two", "four"]);
        assert_eq!(f.git(&["log", "-1", "--format=%an|%ai", "HEAD~2"]), {
            let old = format!("{before}~1");
            f.git(&["log", "-1", "--format=%an|%ai", &old])
        });
    }

    #[test]
    fn git_continues_an_edit_and_a_squash_with_conflicts() {
        let f = Fixture::conflicting();
        f.rebase(&[(Drop, "two"), (Edit, "four"), (Squash, "three")])
            .unwrap();
        let status = f.git(&["status"]);
        assert!(status.contains("editing a commit"), "{status}");
        assert_eq!(result(f.proceed(None)), "conflicts");
        f.stage("a.txt", "3\n");
        f.git(&["rebase", "--continue"]);
        // Git leaves this behind after its last step.
        let _ = fs::remove_file(f.repo.repo.path().join("REBASE_HEAD"));
        f.assert_done();
        assert_eq!(f.log(), ["one", "four"]);
        assert!(f.head().message().unwrap().contains("three"));
    }

    #[test]
    fn git_continues_from_the_first_commit() {
        let f = Fixture::conflicting();
        f.rebase(&[
            (Pick, "two"),
            (Drop, "one"),
            (Drop, "three"),
            (Pick, "four"),
        ])
        .unwrap();
        f.stage("a.txt", "2\n");
        f.git(&["rebase", "--continue"]);
        f.assert_done();
        // Git doesn't take out the empty commit it started from here, in
        // rebases of its own neither.
        assert_eq!(f.log()[1..], ["two", "four"]);
    }

    #[test]
    fn a_rebase_started_by_git_is_left_to_git() {
        let f = Fixture::conflicting();
        let before = f.head().id();
        let output = Command::new("git")
            .args(["-c", "sequence.editor=sed -i 1d", "rebase", "-i", "HEAD~3"])
            .current_dir(f.dir.path())
            .output()
            .unwrap();
        assert!(!output.status.success());
        let state = f.state().unwrap();
        assert_eq!(state.conflicts, ["a.txt"]);
        assert!(f.reopened(|repo| repo.abort_merge()).is_err());
        assert!(f.skip().is_err());
        assert!(f.rebase(&[(Reword, "one=x")]).is_err());
        f.git(&["rebase", "--abort"]);
        assert_eq!(f.head().id(), before);
    }

    #[test]
    fn refusals() {
        let f = Fixture::new();
        let before = f.head().id();
        let refused = |steps: &[(RebaseAction, &str)], reason: &str| {
            f.assert_refused(f.rebase(steps), reason, before);
        };
        refused(&[(Squash, "three"), (Pick, "four")], "no commit before it");
        refused(
            &[(Drop, "two"), (Fixup, "three"), (Pick, "four")],
            "no commit before it",
        );
        refused(&[(Drop, "three"), (Drop, "four")], "Keep at least one");
        refused(&[(Reword, "four= ")], "Enter a commit message");
        refused(&[(Reword, "four")], "Enter a commit message");
        refused(&[(Pick, "three")], "has changed since");
        refused(&[(Pick, "four"), (Pick, "four")], "has changed since");
        refused(&[], "Keep at least one");

        // The branch moved after the plan was made.
        let mut plan = f.plan(&[(Fixup, "four"), (Pick, "three")]);
        plan.head = f.id("three");
        let result = f.reopened(|repo| repo.interactive_rebase(&plan));
        f.assert_refused(result, "has changed since", before);

        f.write("a.txt", "changed");
        refused(
            &[(Pick, "four"), (Pick, "three")],
            "Commit, stash or discard",
        );
        assert_eq!(f.read("a.txt").unwrap(), "changed");
        f.git(&["checkout", "-q", "a.txt"]);

        f.git(&["checkout", "-q", "--detach"]);
        refused(&[(Pick, "four"), (Pick, "three")], "detached");
        assert!(f.repo.rebase_range(&f.id("four")).is_err());
    }

    #[test]
    fn refuses_merges_and_other_operations() {
        let f = Fixture::new();
        f.git(&["checkout", "-qb", "side", "HEAD~1"]);
        f.commit("s.txt", "s\n", "side");
        let side = f.id("side");
        f.git(&["checkout", "-q", "-"]);
        f.git(&["merge", "-q", "-m", "merge", "side"]);
        f.commit("e.txt", "e\n", "five");
        let before = f.head().id();
        let result = f.rebase(&[(Pick, "five"), (Pick, "merge")]);
        f.assert_refused(result, "There is a merge", before);
        assert!(f.repo.rebase_range(&f.id("two")).is_err());
        assert_eq!(f.repo.rebase_range(&f.id("five")).unwrap().commits.len(), 1);
        f.git(&["branch", "-q", "other", &side]);
        f.git(&["checkout", "-q", "other"]);
        let five = before.to_string();
        let error = f.repo.rebase_range(&five).unwrap_err().to_string();
        assert!(error.contains("not on the current branch"), "{error}");

        f.git(&["bisect", "start"]);
        let before = f.head().id();
        f.assert_refused(f.rebase(&[(Reword, "side=x")]), "in progress", before);
        f.git(&["bisect", "reset"]);

        let f = Fixture::conflicting();
        f.rebase(&[(Pick, "three"), (Pick, "two"), (Pick, "four")])
            .unwrap();
        let error = f.rebase(&[(Reword, "one=x")]).unwrap_err().to_string();
        assert!(error.contains("in progress"), "{error}");
        assert!(f.reopened(|repo| repo.rebase("side")).is_err());
    }

    #[test]
    fn untracked_and_ignored_files_are_never_overwritten() {
        let f = Fixture::new();
        f.git(&["rm", "-q", "c.txt"]);
        f.write(".git/info/exclude", "c.txt\n");
        f.git(&["commit", "-qm", "remove c"]);
        f.write("c.txt", "mine");
        let before = f.head().id();
        // At "four", c.txt is still there.
        let error = f
            .rebase(&[(Edit, "four"), (Pick, "remove c")])
            .unwrap_err()
            .to_string();
        assert!(error.contains("c.txt"), "{error}");
        assert_eq!(f.read("c.txt").unwrap(), "mine");
        assert_eq!(f.head().id(), before);
        f.assert_done();
        // Same when it is finished without a stop.
        let result = f.rebase(&[(Pick, "four"), (Drop, "remove c")]);
        assert!(result.is_err());
        assert_eq!(f.head().id(), before);
        assert_eq!(f.read("c.txt").unwrap(), "mine");
    }

    #[test]
    fn goes_on_after_files_in_the_way_are_moved() {
        let f = Fixture::new();
        f.rebase(&[(Edit, "two"), (Pick, "three"), (Pick, "four")])
            .unwrap();
        f.write("d.txt", "mine");
        let error = f.proceed(None).unwrap_err().to_string();
        assert!(error.contains("d.txt"), "{error}");
        assert_eq!(f.read("d.txt").unwrap(), "mine");
        assert!(f.reopened(|repo| repo.abort_merge()).is_err());
        assert_eq!(f.read("d.txt").unwrap(), "mine");
        fs::remove_file(f.dir.path().join("d.txt")).unwrap();
        assert_eq!(result(f.proceed(None)), "up to date");
        assert_eq!(f.log(), ["one", "two", "three", "four"]);
        f.assert_done();
    }

    #[test]
    fn the_branch_changing_meanwhile_is_noticed() {
        let f = Fixture::new();
        let before = f.head().id().to_string();
        f.rebase(&[(Edit, "two"), (Fixup, "three"), (Pick, "four")])
            .unwrap();
        let branch = f.state().unwrap().branch.unwrap();
        f.git(&["update-ref", &format!("refs/heads/{branch}"), "HEAD~1"]);
        let error = f.proceed(None).unwrap_err().to_string();
        assert!(error.contains("changed meanwhile"), "{error}");
        f.git(&["update-ref", "-d", &format!("refs/heads/{branch}")]);
        assert!(f.proceed(None).is_err());
        // Deleted: aborting brings it back.
        f.reopened(|repo| repo.abort_merge()).unwrap();
        assert_eq!(f.git(&["rev-parse", &branch]), before);
        f.assert_done();
    }

    #[test]
    fn works_in_a_linked_worktree() {
        let f = Fixture::conflicting();
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("linked");
        f.git(&["worktree", "add", "-qb", "linked", path.to_str().unwrap()]);
        let linked = GitRepo::open(&path).unwrap();
        let plan = f.plan(&[(Pick, "three"), (Pick, "two"), (Pick, "four")]);
        linked.interactive_rebase(&plan).unwrap();
        // The main one isn't affected.
        assert!(f.state().is_none());
        assert!(linked.merge_state().unwrap().is_some());
        let linked = GitRepo::open(&path).unwrap();
        linked.skip_rebase_commit().unwrap();
        assert!(linked.merge_state().unwrap().is_none());
        let tip = linked.repo.head().unwrap().peel_to_commit().unwrap();
        assert_eq!(f.git(&["rev-parse", "linked"]), tip.id().to_string());
        f.assert_done();
    }

    #[test]
    fn goes_past_commits_that_move_a_submodule() {
        let f = Fixture::new();
        let library = Fixture::new();
        let url = library.dir.path().to_str().unwrap();
        let local = "protocol.file.allow=always";
        f.git(&["-c", local, "submodule", "add", "-q", url, "sub"]);
        f.git(&["commit", "-qm", "add sub"]);
        f.git(&["-C", "sub", "checkout", "-q", "HEAD~1"]);
        f.git(&["commit", "-qam", "move sub"]);
        f.commit("e.txt", "e\n", "five");
        let before = f.head().id();

        let steps = [(Edit, "add sub"), (Pick, "move sub"), (Reword, "five=V")];
        f.rebase(&steps).unwrap();
        f.assert_aborts_to(before);
        f.rebase(&steps).unwrap();
        assert_eq!(result(f.proceed(None)), "committed");
        assert_eq!(f.log()[4..], ["add sub", "move sub", "V"]);
        f.assert_done();
    }

    #[cfg(unix)]
    #[test]
    fn runs_no_hooks_like_an_ordinary_rebase() {
        let f = Fixture::new();
        f.repo.save_hook("pre-commit", "exit 1\n").unwrap();
        f.repo.save_hook("commit-msg", "exit 1\n").unwrap();
        f.rebase(&[(Edit, "three"), (Squash, "four")]).unwrap();
        f.stage("c.txt", "changed\n");
        f.proceed(None).unwrap();
        assert_eq!(f.log(), ["one", "two", "three"]);
    }
}
