//! Applying patch files: as uncommitted changes, or as commits with the
//! author, date and message of each mail, like `git am`.
//!
//! What a patch makes of the files is worked out first, without touching
//! any. Where the lines don't fit, the versions the patch was made from are
//! looked up by their ids, and git's three-way merge takes over; without
//! them nothing is changed at all.
//!
//! Commits that stop on a conflict wait in `rebase-apply` in the git folder,
//! with the files `git am` has there. So `git status` describes it, and
//! `git am --continue`, `--skip` and `--abort` work too. [`SESSION`] next to
//! them says that it was started here. Uncommitted changes with conflicts
//! are no state git knows; they are noted in [`CHANGES`].

use std::cell::RefCell;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use git2::Oid;
use serde::{Deserialize, Serialize};

use crate::git::{optional, GitRepo};
use crate::interactive_rebase::{author_script, remove_file};
use crate::merge::{MergeKind, MergeOutcome, MergeResult, MergeState};
use crate::patch_file::{check_path, FilePatch, Part, PatchFile, LINK, SUBMODULE};
use crate::signing::SigningFailed;

const DIR: &str = "rebase-apply";
/// In [`DIR`]; git removes it along with the rest.
const SESSION: &str = "branchi.json";
const CHANGES: &str = "branchi-patch.json";

const FOLDER: u32 = 0o040000;
const NEW_FILE: u32 = 0o100644;

#[derive(Debug, Deserialize)]
pub struct PatchToApply {
    pub file: String,
    /// Of [`crate::patch_file::PatchInfo`]: what the user has seen.
    pub digest: String,
    /// Else as uncommitted changes.
    pub as_commits: bool,
}

/// The kind of a file and its content; for a submodule, its commit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Version {
    mode: u32,
    id: Oid,
}

/// Files by path, `None` for one that isn't there.
type Files = BTreeMap<String, Option<Version>>;

/// The files a patch is about, before and after it.
#[derive(Debug, Default)]
struct Change {
    before: Files,
    after: Files,
}

/// What a patch makes of some tree.
enum Applied {
    Tree(Oid),
    /// These two and the tree are to be merged.
    Conflicts {
        base: Oid,
        theirs: Oid,
    },
    /// Files whose lines don't fit, with nothing to merge from.
    Unfit(Vec<String>),
}

/// Commits being applied, as saved in [`SESSION`]. How far it is, is in
/// git's own files, as git may go on with it.
#[derive(Debug, Serialize, Deserialize)]
struct Session {
    /// The commit before the first one.
    orig_head: String,
    /// What HEAD points to: a branch, or `HEAD` itself without one.
    branch: String,
    /// The mail that left conflicts, counted from 1.
    conflict: Option<usize>,
    /// The files as that mail has them, as a tree.
    #[serde(default)]
    theirs: Option<String>,
}

/// Uncommitted changes with conflicts, as saved in [`CHANGES`].
#[derive(Debug, Serialize, Deserialize)]
struct PatchedFiles {
    /// Once there is another commit, it's over.
    head: String,
    message: String,
    /// The files as the patch has them, as a tree.
    theirs: String,
    /// The files before, with mode and id.
    before: BTreeMap<String, Option<(u32, String)>>,
}

impl GitRepo {
    /// Applies a patch file. With conflicts it is left in progress, like a
    /// merge. Like `git am`, this runs none of the commit hooks.
    pub fn apply_patch(&self, options: &PatchToApply) -> Result<MergeOutcome> {
        let patch = PatchFile::open(Path::new(&options.file))?;
        if patch.digest != options.digest {
            bail!("The patch file has changed since. Open it again.");
        }
        let index = self.repo.index()?;
        if self.repo.state() != git2::RepositoryState::Clean
            || self.merge_state()?.is_some()
            || index.has_conflicts()
        {
            bail!("Another operation is already in progress. Finish or abort it first.");
        }
        let files = patch.parts.iter().flat_map(|part| &part.files);
        for file in files {
            for path in file.old.iter().chain(&file.new) {
                self.refuse_link(&index, path)?;
            }
        }
        if options.as_commits {
            if !patch.is_mailbox() {
                bail!("This patch has no author and message. Apply it as changes instead.");
            }
            self.apply_as_commits(patch.parts)
        } else {
            self.apply_as_changes(&patch.parts)
        }
    }

    /// Fails if a folder in `path` is a link git doesn't know, whose target
    /// would be written to. Those it knows are found in the trees.
    fn refuse_link(&self, index: &git2::Index, path: &str) -> Result<()> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        for folder in folders_of(path) {
            let is_link = fs::symlink_metadata(workdir.join(folder)).is_ok_and(|m| m.is_symlink());
            if is_link && index.get_path(Path::new(folder), 0).is_none() {
                return Err(through_link(path, folder));
            }
        }
        Ok(())
    }

    // ---- What a patch makes of the files ----

    /// Works out what `parts`, one after the other, make of the files that
    /// `current` gives, or of the versions they were made from (`merging`).
    /// Fails with the paths that don't fit.
    fn patched(
        &self,
        parts: &[Part],
        merging: bool,
        mut current: impl FnMut(&str) -> Result<Option<Version>>,
    ) -> Result<std::result::Result<Change, Vec<String>>> {
        let mut change = Change::default();
        let mut unfit = Vec::new();
        for part in parts {
            // Within a diff, the names on the left are all from before it.
            let removed: HashSet<&str> = part
                .files
                .iter()
                .filter(|file| file.old != file.new && !file.copy)
                .filter_map(|file| file.old.as_deref())
                .collect();
            let mut made = Files::new();
            for file in &part.files {
                let fits = self.patch_file(
                    file,
                    &part.text,
                    merging,
                    &removed,
                    &mut change,
                    &mut made,
                    &mut current,
                )?;
                if !fits {
                    unfit.push(file.path().to_string());
                }
            }
            change.after.extend(made);
        }
        unfit.sort();
        unfit.dedup();
        Ok(if unfit.is_empty() {
            Ok(change)
        } else {
            Err(unfit)
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn patch_file(
        &self,
        file: &FilePatch,
        text: &[u8],
        merging: bool,
        removed: &HashSet<&str>,
        change: &mut Change,
        made: &mut Files,
        current: &mut impl FnMut(&str) -> Result<Option<Version>>,
    ) -> Result<bool> {
        let moved = file.old != file.new;
        let old = match &file.old {
            None => None,
            Some(path) => {
                let known = made.get(path).filter(|_| !moved);
                let old = match known.or(change.after.get(path)) {
                    Some(version) => *version,
                    None => {
                        let mut found = current(path)?;
                        let original = merging.then(|| self.find_blob_id(&file.old_id)).flatten();
                        if let Some(id) = original {
                            let mode = file.old_mode.or(found.map(|v| v.mode));
                            let mode = mode.unwrap_or(NEW_FILE);
                            found = Some(Version { mode, id });
                        }
                        change.before.insert(path.clone(), found);
                        found
                    }
                };
                match old {
                    Some(old) if old.mode != FOLDER => Some(old),
                    _ => return Ok(false),
                }
            }
        };
        if let Some(path) = file.new.as_ref().filter(|_| moved) {
            let there = match made.get(path).or(change.after.get(path)) {
                Some(version) => version.is_some() && !removed.contains(path.as_str()),
                None if removed.contains(path.as_str()) => false,
                None => {
                    let found = current(path)?;
                    // Merged with the one that is there.
                    change
                        .before
                        .insert(path.clone(), found.filter(|_| !merging));
                    found.is_some_and(|found| !merging || found.mode == FOLDER)
                }
            };
            if there || made.get(path).is_some_and(Option::is_some) {
                return Ok(false);
            }
        }

        let content = match old {
            None => Vec::new(),
            Some(Version {
                mode: SUBMODULE,
                id,
            }) => format!("Subproject commit {id}\n").into(),
            Some(old) => self.repo.find_blob(old.id)?.content().to_vec(),
        };
        let Some(content) = file.apply(text, &content)? else {
            return Ok(false);
        };
        if let Some(path) = &file.new {
            let mode = file
                .new_mode
                .or(old.map(|old| old.mode))
                .unwrap_or(NEW_FILE);
            let id = match mode {
                SUBMODULE => std::str::from_utf8(&content)
                    .ok()
                    .and_then(|text| text.trim_end().strip_prefix("Subproject commit "))
                    .and_then(|id| Oid::from_str(id).ok())
                    .with_context(|| format!("The patch is damaged: {path} has no commit."))?,
                _ if old.is_some_and(|old| old.mode != SUBMODULE) && file.keeps_content() => {
                    old.unwrap().id
                }
                _ => self.repo.blob(&content)?,
            };
            made.insert(path.clone(), Some(Version { mode, id }));
        } else if !content.is_empty() {
            // Something was added to it that would be lost.
            return Ok(false);
        }
        if let Some(path) = file.old.as_ref().filter(|_| moved && !file.copy) {
            made.entry(path.clone()).or_insert(None);
        }
        Ok(true)
    }

    /// The blob whose id starts with `id`, if it's here.
    fn find_blob_id(&self, id: &str) -> Option<Oid> {
        if id.is_empty() || id.bytes().all(|byte| byte == b'0') {
            return None;
        }
        let odb = self.repo.odb().ok()?;
        let id = odb.exists_prefix(Oid::from_str(id).ok()?, id.len()).ok()?;
        self.repo.find_blob(id).ok().map(|blob| blob.id())
    }

    /// `tree` with `files` changed; or those that have no place there.
    fn tree_with(&self, tree: Oid, files: &Files) -> Result<std::result::Result<Oid, Vec<String>>> {
        let mut index = git2::Index::new()?;
        index.read_tree(&self.repo.find_tree(tree)?)?;
        for path in files.keys() {
            optional(index.remove(Path::new(path), 0))?;
        }
        let ignore_case = self.ignores_case();
        let key = |path: &str| match ignore_case {
            true => path.to_lowercase(),
            false => path.to_string(),
        };
        let is_link = |mode: u32| matches!(mode, LINK | SUBMODULE);
        let mut links: HashSet<String> = index
            .iter()
            .filter(|entry| is_link(entry.mode))
            .map(|entry| key(&String::from_utf8_lossy(&entry.path)))
            .collect();
        links.extend(
            files.iter().filter_map(|(path, version)| {
                version.filter(|v| is_link(v.mode)).map(|_| key(path))
            }),
        );

        let mut unfit = Vec::new();
        for (path, version) in files {
            let Some(version) = version else { continue };
            if let Some(folder) = folders_of(path).find(|folder| links.contains(&key(folder))) {
                return Err(through_link(path, folder));
            }
            // Adding it would remove a file that has the name of a folder,
            // and the other way round.
            let in_the_way = folders_of(path).any(|f| index.get_path(Path::new(f), 0).is_some())
                || index.find_prefix(format!("{path}/")).is_ok();
            if in_the_way {
                unfit.push(path.clone());
                continue;
            }
            index
                .add(&entry(path, *version))
                .with_context(|| format!("cannot add {path}"))?;
        }
        Ok(match unfit.is_empty() {
            true => Ok(index.write_tree_to(&self.repo)?),
            false => Err(unfit),
        })
    }

    fn ignores_case(&self) -> bool {
        let config = self.repo.config();
        config.is_ok_and(|config| config.get_bool("core.ignorecase").unwrap_or(false))
    }

    /// What `parts` make of `ours`. `store` is run on the result, to put the
    /// files that belong in Git LFS there.
    fn merge_patch(
        &self,
        parts: &[Part],
        ours: Oid,
        store: impl Fn(&mut Change) -> Result<()>,
    ) -> Result<Applied> {
        let tree = self.repo.find_tree(ours)?;
        let current = |path: &str| -> Result<Option<Version>> {
            Ok(
                optional(tree.get_path(Path::new(path)))?.map(|entry| Version {
                    mode: entry.filemode() as u32,
                    id: entry.id(),
                }),
            )
        };
        if let Ok(mut change) = self.patched(parts, false, current)? {
            store(&mut change)?;
            if let Ok(tree) = self.tree_with(ours, &change.after)? {
                return Ok(Applied::Tree(tree));
            }
        }
        let mut change = match self.patched(parts, true, current)? {
            Ok(change) => change,
            Err(unfit) => return Ok(Applied::Unfit(unfit)),
        };
        store(&mut change)?;
        let base = match self.tree_with(ours, &change.before)? {
            Ok(tree) => tree,
            Err(unfit) => return Ok(Applied::Unfit(unfit)),
        };
        let theirs = match self.tree_with(base, &change.after)? {
            Ok(tree) => tree,
            Err(unfit) => return Ok(Applied::Unfit(unfit)),
        };
        let mut merged = self.merge_versions(base, ours, theirs)?;
        Ok(match merged.has_conflicts() {
            true => Applied::Conflicts { base, theirs },
            false => Applied::Tree(merged.write_tree_to(&self.repo)?),
        })
    }

    fn merge_versions(&self, base: Oid, ours: Oid, theirs: Oid) -> Result<git2::Index> {
        let tree = |id| self.repo.find_tree(id);
        Ok(self
            .repo
            .merge_trees(&tree(base)?, &tree(ours)?, &tree(theirs)?, None)?)
    }

    // ---- As uncommitted changes ----

    fn apply_as_changes(&self, parts: &[Part]) -> Result<MergeOutcome> {
        let mut files = parts.iter().flat_map(|part| &part.files);
        if let Some(file) = files.find(|file| file.is_submodule()) {
            bail!(
                "The patch changes the submodule {}, which only works as a commit.",
                file.path()
            );
        }
        let index = RefCell::new(self.repo.index()?);
        let staged = index.borrow_mut().write_tree()?;
        // The index in memory is only borrowed to read files as git would.
        let direct = self.patched(parts, false, |path| {
            self.version_on_disk(&mut index.borrow_mut(), path)
        });
        index.borrow_mut().read(true)?;
        if let Ok(change) = direct? {
            if let Ok(tree) = self.tree_with(staged, &change.after)? {
                self.check_free(&change)?;
                return self.write_changes(tree, staged, &change);
            }
        }

        let (merged, theirs) = match self.merge_patch(parts, staged, |change| {
            self.store_large_files(change, &|path| self.is_lfs(path))
        })? {
            Applied::Unfit(files) => return Err(unfit(&files, None)),
            Applied::Tree(tree) => {
                let mut merged = git2::Index::new()?;
                merged.read_tree(&self.repo.find_tree(tree)?)?;
                (merged, tree)
            }
            Applied::Conflicts { base, theirs } => {
                (self.merge_versions(base, staged, theirs)?, theirs)
            }
        };
        let change = self.difference(staged, &merged)?;
        let mut index = index.into_inner();
        let mut changed = Vec::new();
        for (path, before) in &change.before {
            if self.version_on_disk(&mut index, path)? != *before {
                changed.push(path.clone());
            }
        }
        index.read(true)?;
        if !changed.is_empty() {
            bail!(
                "The patch has to be merged into files with changes of their own: {}. \
                 Commit or stash those first.",
                changed.join(", ")
            );
        }
        self.check_free(&change)?;
        if !merged.has_conflicts() {
            let tree = self.tree_with(staged, &change.after)?;
            let tree = tree.map_err(|files| unfit(&files, None))?;
            return self.write_changes(tree, staged, &change);
        }

        let message = match parts {
            [Part {
                mail: Some(mail), ..
            }] => mail.message.trim_end().to_string(),
            _ => String::new(),
        };
        let before = change
            .before
            .iter()
            .map(|(path, version)| (path.clone(), version.map(|v| (v.mode, v.id.to_string()))));
        let note = PatchedFiles {
            head: self.current_commit(),
            message,
            theirs: theirs.to_string(),
            before: before.collect(),
        };
        fs::write(self.changes_file(), serde_json::to_string(&note)?)?;
        if let Err(e) = self.write_conflicts(&merged, &change) {
            self.abort_patched_files()?;
            return Err(e);
        }
        Ok(MergeOutcome {
            result: MergeResult::Conflicts,
            commit_id: None,
            conflicts: self.conflicted_paths()?,
        })
    }

    /// How git sees `path` on disk, with changes that aren't staged.
    fn version_on_disk(&self, index: &mut git2::Index, path: &str) -> Result<Option<Version>> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        match fs::symlink_metadata(workdir.join(path)) {
            Err(_) => return Ok(None),
            Ok(info) if info.is_dir() => {
                let id = Oid::zero();
                return Ok(Some(Version { mode: FOLDER, id }));
            }
            Ok(_) => self.add_to_index(index, path)?,
        };
        let entry = index.get_path(Path::new(path), 0);
        Ok(entry.map(|entry| Version {
            mode: entry.mode,
            id: entry.id,
        }))
    }

    /// Fails if a new file can't be written, as something that git doesn't
    /// track has its name or that of its folder.
    fn check_free(&self, change: &Change) -> Result<()> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        let ignore_case = self.ignores_case();
        let is_removed = |path: &str| {
            change.after.iter().any(|(removed, version)| {
                version.is_none()
                    && (removed == path || ignore_case && removed.eq_ignore_ascii_case(path))
            })
        };
        let mut taken = Vec::new();
        for (path, _) in change.after.iter().filter(|(_, after)| after.is_some()) {
            if let Some(folder) = folders_of(path).find(|folder| {
                fs::symlink_metadata(workdir.join(folder)).is_ok_and(|info| !info.is_dir())
                    && !is_removed(folder)
            }) {
                taken.push(folder.to_string());
            }
            let is_new = change.before.get(path).is_none_or(Option::is_none);
            if is_new && workdir.join(path).symlink_metadata().is_ok() && !is_removed(path) {
                taken.push(path.clone());
            }
        }
        taken.sort();
        taken.dedup();
        match taken.is_empty() {
            true => Ok(()),
            false => bail!(
                "These files are in the way: {}. Move them elsewhere and try again.",
                taken.join(", ")
            ),
        }
    }

    /// Writes the files of `tree` that `change` is about, and leaves them
    /// unstaged. If that fails, puts back those already written.
    fn write_changes(&self, tree: Oid, staged: Oid, change: &Change) -> Result<MergeOutcome> {
        let done = |result| MergeOutcome {
            result,
            commit_id: None,
            conflicts: Vec::new(),
        };
        let after = |path: &String| change.after.get(path);
        if change
            .before
            .iter()
            .all(|(path, old)| after(path) == Some(old))
        {
            return Ok(done(MergeResult::UpToDate));
        }
        if let Err(e) = self.write_files(tree, &change.after) {
            if let Ok(before) = self.tree_with(staged, &change.before)? {
                self.write_files(before, &change.before)
                    .context("The files couldn't be put back after a failure")?;
            }
            return Err(e.context("could not write the files"));
        }
        Ok(done(MergeResult::Committed))
    }

    /// Brings `files` to how they are in `tree`, without staging them.
    fn write_files(&self, tree: Oid, files: &Files) -> Result<()> {
        for (path, _) in files.iter().filter(|(_, version)| version.is_none()) {
            self.delete_file(path)?;
        }
        let mut checkout = git2::build::CheckoutBuilder::new();
        checkout
            .force()
            .update_index(false)
            .disable_pathspec_match(true);
        let mut any = false;
        for (path, _) in files.iter().filter(|(_, version)| version.is_some()) {
            checkout.path(path);
            any = true;
        }
        // Without any path, it would check out everything.
        if any {
            let tree = self.repo.find_tree(tree)?;
            self.repo
                .checkout_tree(tree.as_object(), Some(&mut checkout))?;
        }
        Ok(())
    }

    /// Deletes a file, with the folders this leaves empty.
    fn delete_file(&self, path: &str) -> Result<()> {
        if self.blocking(path)?.is_some() {
            // Not through a link to another folder.
            return Ok(());
        }
        let workdir = self.repo.workdir().context("repository has no files")?;
        remove_file(workdir.join(path)).with_context(|| format!("cannot delete {path}"))?;
        for folder in folders_of(path).collect::<Vec<_>>().into_iter().rev() {
            if fs::remove_dir(workdir.join(folder)).is_err() {
                break;
            }
        }
        Ok(())
    }

    /// The files that differ between tree `ours` and `merged`; those with
    /// conflicts are none afterwards.
    fn difference(&self, ours: Oid, merged: &git2::Index) -> Result<Change> {
        let mut index = git2::Index::new()?;
        index.read_tree(&self.repo.find_tree(ours)?)?;
        let versions = |index: &git2::Index| -> Files {
            let whole = index.iter().filter(|entry| stage(entry) == 0);
            whole
                .map(|entry| {
                    let (mode, id) = (entry.mode, entry.id);
                    let path = String::from_utf8_lossy(&entry.path).into_owned();
                    (path, Some(Version { mode, id }))
                })
                .collect()
        };
        let (ours, theirs) = (versions(&index), versions(merged));
        let mut change = Change::default();
        for path in ours.keys().chain(theirs.keys()) {
            let old = ours.get(path).copied().flatten();
            let new = theirs.get(path).copied().flatten();
            if old != new {
                change.before.insert(path.clone(), old);
                change.after.insert(path.clone(), new);
            }
        }
        // One that is only theirs, say.
        for entry in merged.iter().filter(|entry| stage(entry) != 0) {
            let path = String::from_utf8_lossy(&entry.path).into_owned();
            change.after.entry(path.clone()).or_insert(None);
            let old = ours.get(&path).copied().flatten();
            change.before.entry(path).or_insert(old);
        }
        Ok(change)
    }

    /// Takes the files of `change` from `merged`, conflicts included.
    fn write_conflicts(&self, merged: &git2::Index, change: &Change) -> Result<()> {
        let mut index = self.repo.index()?;
        for path in change.before.keys() {
            index.remove_path(Path::new(path))?;
        }
        let mut checkout = git2::build::CheckoutBuilder::new();
        checkout
            .force()
            .allow_conflicts(true)
            .conflict_style_merge(true)
            .disable_pathspec_match(true);
        let mut there = HashSet::new();
        for entry in merged.iter() {
            let path = String::from_utf8_lossy(&entry.path).into_owned();
            if change.before.contains_key(&path) {
                index.add(&entry)?;
                checkout.path(&path);
                there.insert(path);
            }
        }
        index.write()?;
        for path in change.before.keys().filter(|path| !there.contains(*path)) {
            self.delete_file(path)?;
        }
        self.repo
            .checkout_index(Some(&mut index), Some(&mut checkout))?;
        Ok(())
    }

    fn current_commit(&self) -> String {
        let head = self.repo.head().ok().and_then(|head| head.target());
        head.map(|id| id.to_string()).unwrap_or_default()
    }

    fn changes_file(&self) -> PathBuf {
        self.repo.path().join(CHANGES)
    }

    fn patched_files(&self) -> Option<PatchedFiles> {
        let text = fs::read_to_string(self.changes_file()).ok()?;
        let note: PatchedFiles = serde_json::from_str(&text).ok()?;
        // The git folder may have come from someone else, e.g. unpacked.
        let is_inside = note.before.keys().all(|path| check_path(path).is_ok());
        // Else they were committed in a terminal.
        (is_inside && note.head == self.current_commit()).then_some(note)
    }

    /// Forgets that a patch was applied with conflicts.
    pub(crate) fn forget_patched_files(&self) -> Result<()> {
        remove_file(self.changes_file())
    }

    /// Puts the files a patch has changed back to how they were.
    fn abort_patched_files(&self) -> Result<()> {
        let note = self.patched_files().context("No patch in progress.")?;
        let mut index = self.repo.index()?;
        let mut checkout = git2::build::CheckoutBuilder::new();
        checkout.force().disable_pathspec_match(true);
        let mut any = false;
        for path in note.before.keys() {
            index.remove_path(Path::new(path))?;
        }
        for (path, version) in &note.before {
            match version {
                Some((mode, id)) => {
                    let (mode, id) = (*mode, Oid::from_str(id)?);
                    index.add(&entry(path, Version { mode, id }))?;
                    checkout.path(path);
                    any = true;
                }
                None => self.delete_file(path)?,
            }
        }
        index.write()?;
        if any {
            self.repo
                .checkout_index(Some(&mut index), Some(&mut checkout))?;
        }
        self.forget_patched_files()
    }

    // ---- As commits ----

    fn apply_as_commits(&self, mails: Vec<Part>) -> Result<MergeOutcome> {
        if self.has_uncommitted_changes()? {
            bail!("Commit, stash or discard your changes first, or apply the patch as changes.");
        }
        self.committer()?;
        for mail in &mails {
            mail.mail.as_ref().context("no mail")?.author()?;
        }
        let start = self.repo.head().ok().and_then(|head| head.target());
        let (mut next, mut tip) = (0, start);
        let stop = self.replay_mails(&mails, &mut next, &mut tip, None)?;
        let Some(stop) = stop else {
            self.move_to(start, tip)?;
            return Ok(outcome(start, tip));
        };
        let (base, theirs) = match stop {
            Applied::Conflicts { base, theirs } => (base, theirs),
            Applied::Unfit(files) => return Err(unfit(&files, mails[next].mail.as_ref())),
            Applied::Tree(_) => unreachable!(),
        };
        let Some(orig_head) = start else {
            bail!("The patch changes files that don't exist here, as there is no commit yet.");
        };
        let head = self.repo.find_reference("HEAD")?;
        let session = Session {
            orig_head: orig_head.to_string(),
            branch: head.symbolic_target().unwrap_or("HEAD").to_string(),
            conflict: None,
            theirs: None,
        };
        // From here on there is something to abort.
        self.start_session(&session, &mails, orig_head)?;
        let result = self
            .move_to(start, tip)
            .and_then(|()| self.stop_at_conflict(session, &mails[next], next + 1, base, theirs));
        if result.is_err() {
            self.abort_session()?;
        }
        result
    }

    /// Makes the commits of `mails` from `next` on, on top of `tip`, without
    /// changing any file. Returns why it stopped before the end. `message`
    /// replaces the first one's.
    fn replay_mails(
        &self,
        mails: &[Part],
        next: &mut usize,
        tip: &mut Option<Oid>,
        mut message: Option<&str>,
    ) -> Result<Option<Applied>> {
        let large = LargeFiles::new(self)?;
        while let Some(part) = mails.get(*next) {
            let mail = part.mail.as_ref().context("no mail")?;
            let parent = tip.map(|tip| self.repo.find_commit(tip)).transpose()?;
            let ours = match &parent {
                Some(parent) => parent.tree_id(),
                None => self.repo.treebuilder(None)?.write()?,
            };
            let applied = self.merge_patch(std::slice::from_ref(part), ours, |change| {
                let tree = self.tree_with(ours, &change.after)?;
                large.look_in(tree.unwrap_or(ours))?;
                self.store_large_files(change, &|path| large.contains(path))
            })?;
            let Applied::Tree(tree) = applied else {
                return Ok(Some(applied));
            };
            // Else everything in it is here already.
            if tree != ours {
                let message = message.unwrap_or(&mail.message);
                let tree = self.repo.find_tree(tree)?;
                let parents: Vec<_> = parent.iter().collect();
                *tip = Some(self.new_commit(
                    &mail.author()?,
                    &self.committer()?,
                    message,
                    &tree,
                    &parents,
                )?);
            }
            message = None;
            *next += 1;
        }
        Ok(None)
    }

    /// Moves the current branch, and the files, from commit `from` to `to`.
    fn move_to(&self, from: Option<Oid>, to: Option<Oid>) -> Result<()> {
        let Some(id) = to.filter(|_| from != to) else {
            return Ok(());
        };
        self.checkout_carefully(id)?;
        if let Err(e) = self.move_head(from, id, "am") {
            if let Some(from) = from {
                self.checkout_carefully(from)?;
            }
            return Err(e);
        }
        if let Some(from) = from {
            self.repo.reference("ORIG_HEAD", from, true, "am")?;
        }
        Ok(())
    }

    /// Writes the conflicts of mail `number` into the files, for the user to
    /// resolve.
    fn stop_at_conflict(
        &self,
        mut session: Session,
        part: &Part,
        number: usize,
        base: Oid,
        theirs: Oid,
    ) -> Result<MergeOutcome> {
        // Until the conflicts are there.
        session.conflict = None;
        self.save_session(&session, Some(part), number)?;
        // As a commit, for libgit2 to pick it.
        let committer = self.committer()?;
        let commit = |tree: Oid, message: &str, parents: &[&git2::Commit<'_>]| {
            let tree = self.repo.find_tree(tree)?;
            let id = self
                .repo
                .commit(None, &committer, &committer, message, &tree, parents)?;
            self.repo.find_commit(id)
        };
        let mail = part.mail.as_ref().context("no mail")?;
        let base = commit(base, "Base of the patch", &[])?;
        let theirs = commit(theirs, &mail.message, &[&base])?;
        let picked = self.pick_with_conflicts(&theirs);
        // It's the patches that are in progress, for git too.
        remove_file(self.repo.path().join("CHERRY_PICK_HEAD"))?;
        remove_file(self.repo.path().join("MERGE_MSG"))?;
        picked?;
        session.conflict = Some(number);
        session.theirs = Some(theirs.tree_id().to_string());
        self.save_session(&session, Some(part), number)?;
        Ok(MergeOutcome {
            result: MergeResult::Conflicts,
            commit_id: None,
            conflicts: self.conflicted_paths()?,
        })
    }

    fn session_dir(&self) -> PathBuf {
        self.repo.path().join(DIR)
    }

    /// Whether commits are being applied, by git itself too.
    pub(crate) fn is_applying_commits(&self) -> bool {
        self.repo.state() == git2::RepositoryState::ApplyMailbox
    }

    /// Creates the folder with what git keeps in it.
    fn start_session(&self, session: &Session, mails: &[Part], head: Oid) -> Result<()> {
        // All at once, so that it's never there by half.
        let folder = tempfile::Builder::new()
            .prefix("branchi-am")
            .tempdir_in(self.repo.path())?;
        let write = |name: &str, content: &[u8]| fs::write(folder.path().join(name), content);
        for (i, mail) in mails.iter().enumerate() {
            write(&format!("{:04}", i + 1), &mail.raw)?;
        }
        let head = format!("{head}\n");
        for (name, content) in [
            ("applying", ""),
            ("threeway", "t\n"),
            ("quiet", "f\n"),
            ("sign", "f\n"),
            ("utf8", "t\n"),
            ("keep", "b\n"),
            ("messageid", "f\n"),
            ("scissors", "f\n"),
            ("quoted-cr", "nowarn\n"),
            ("apply-opt", "\n"),
            ("rerere-autoupdate", ""),
            ("abort-safety", &head),
            ("orig-head", &head),
            ("next", "1\n"),
            ("last", &format!("{}\n", mails.len())),
            (SESSION, &serde_json::to_string(session)?),
        ] {
            write(name, content.as_bytes())?;
        }
        fs::rename(folder.keep(), self.session_dir()).context("cannot start applying patches")?;
        Ok(())
    }

    /// Notes that mail `number` (`part`) is next, on top of HEAD.
    fn save_session(&self, session: &Session, part: Option<&Part>, number: usize) -> Result<()> {
        let dir = self.session_dir();
        let write = |name: &str, content: &[u8]| -> Result<()> {
            let mut file = tempfile::NamedTempFile::new_in(&dir)?;
            std::io::Write::write_all(&mut file, content)?;
            file.persist(dir.join(name))?;
            Ok(())
        };
        if let Some((part, mail)) = part.and_then(|part| Some((part, part.mail.as_ref()?))) {
            write("final-commit", mail.message.as_bytes())?;
            write("author-script", author_script(&mail.author()?).as_bytes())?;
            write("patch", &part.text)?;
        }
        write(
            "abort-safety",
            format!("{}\n", self.current_commit()).as_bytes(),
        )?;
        write("next", format!("{number}\n").as_bytes())?;
        write(SESSION, serde_json::to_string(session)?.as_bytes())
    }

    fn session(&self) -> Result<Session> {
        let text = fs::read_to_string(self.session_dir().join(SESSION))
            .context("These patches were applied outside Branchi. Finish or abort that there.")?;
        let session: Session = serde_json::from_str(&text).context("its state can't be read")?;
        let head = self.repo.find_reference("HEAD")?;
        if head.symbolic_target().unwrap_or("HEAD") != session.branch {
            bail!("Another branch was checked out meanwhile. Go back to it first.");
        }
        Ok(session)
    }

    fn read_number(&self, name: &str) -> usize {
        let text = fs::read_to_string(self.session_dir().join(name)).unwrap_or_default();
        text.trim().parse().unwrap_or(0)
    }

    /// The mails, those before `next` too, as they keep their numbers.
    fn session_mails(&self) -> Result<Vec<Part>> {
        (1..=self.read_number("last"))
            .map(|number| {
                let file = self.session_dir().join(format!("{number:04}"));
                // Git deletes those it's done with.
                let raw = match number < self.read_number("next") {
                    true => Vec::new(),
                    false => fs::read(&file).with_context(|| format!("{number:04} is missing"))?,
                };
                Part::of_mail(&raw)
            })
            .collect()
    }

    /// The patch waiting to be finished, if any.
    pub(crate) fn patch_state(&self) -> Result<Option<MergeState>> {
        let mut state = MergeState {
            kind: MergeKind::Patch,
            message: String::new(),
            conflicts: self.conflicted_paths()?,
            branch: None,
            onto: None,
            step: 0,
            total: 0,
            interactive: false,
            editing: false,
            unapplied: false,
        };
        if self.is_applying_commits() {
            let message = fs::read_to_string(self.session_dir().join("final-commit"));
            state.kind = MergeKind::PatchCommits;
            state.message = message.unwrap_or_default().trim_end().to_string();
            state.step = self.read_number("next");
            state.total = self.read_number("last");
            // Git's own have none of this, and can't be continued here.
            state.unapplied = self
                .session()
                .is_ok_and(|session| session.conflict != Some(state.step));
            return Ok(Some(state));
        }
        Ok(self.patched_files().map(|note| {
            state.message = note.message;
            state
        }))
    }

    /// Whether the uncommitted changes of a patch wait, for their conflicts
    /// to be resolved.
    pub(crate) fn is_patching_files(&self) -> bool {
        self.patched_files().is_some()
    }

    /// Keeps the changes of a patch whose conflicts are resolved.
    pub(crate) fn keep_patched_files(&self) -> Result<MergeOutcome> {
        if self.repo.index()?.has_conflicts() {
            bail!("Resolve all conflicts before continuing.");
        }
        self.forget_patched_files()?;
        Ok(MergeOutcome {
            result: MergeResult::Committed,
            commit_id: None,
            conflicts: Vec::new(),
        })
    }

    /// Commits what was resolved, with `message` or the mail's, and goes on
    /// with the next mails. Tries again if nothing was in the way but a
    /// signature, or a patch that didn't fit.
    pub(crate) fn continue_patches(&self, message: Option<&str>) -> Result<MergeOutcome> {
        let mut session = self.session()?;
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
        let mails = self.session_mails()?;
        let mut number = self.read_number("next").max(1);
        let head = self.repo.head()?.peel_to_commit()?;
        let mut tip = head.id();
        let tree = index.write_tree()?;
        let mut message = message;
        if let Some(mail) = mails.get(number - 1).and_then(|part| part.mail.as_ref()) {
            // Wording that wasn't touched stays as it is.
            message = message.filter(|message| message.trim() != mail.message.trim());
            // Also one that was applied by hand.
            let staged = tree != head.tree_id();
            if staged {
                tip = self.new_commit(
                    &mail.author()?,
                    &self.committer()?,
                    message.unwrap_or(&mail.message),
                    &self.repo.find_tree(tree)?,
                    &[&head],
                )?;
                self.move_head(Some(head.id()), tip, "am")?;
            }
            // Without changes, theirs were not wanted or are committed.
            if staged || session.conflict == Some(number) {
                number += 1;
                message = None;
                session.conflict = None;
                self.save_session(&session, mails.get(number - 1), number)?;
            }
        }
        self.resume_patches(session, &mails, number, tip, message)
    }

    /// Drops the mail that is in the way and goes on with the rest.
    pub(crate) fn skip_patch(&self) -> Result<MergeOutcome> {
        let mut session = self.session()?;
        let mails = self.session_mails()?;
        self.discard_tracked_changes()?;
        let number = self.read_number("next").max(1) + 1;
        session.conflict = None;
        self.save_session(&session, mails.get(number - 1), number)?;
        let tip = self.repo.head()?.peel_to_commit()?.id();
        self.resume_patches(session, &mails, number, tip, None)
    }

    fn resume_patches(
        &self,
        session: Session,
        mails: &[Part],
        number: usize,
        head: Oid,
        message: Option<&str>,
    ) -> Result<MergeOutcome> {
        let (mut next, mut tip) = (number - 1, Some(head));
        // What was done before is saved already.
        let stop = self
            .replay_mails(mails, &mut next, &mut tip, message)
            .map_err(SigningFailed::in_rebase)?;
        self.move_to(Some(head), tip)?;
        let orig_head = Oid::from_str(&session.orig_head)?;
        self.repo.reference("ORIG_HEAD", orig_head, true, "am")?;
        match stop {
            Some(Applied::Conflicts { base, theirs }) => {
                self.stop_at_conflict(session, &mails[next], next + 1, base, theirs)
            }
            Some(Applied::Unfit(files)) => {
                self.save_session(&session, Some(&mails[next]), next + 1)?;
                Err(unfit(&files, mails[next].mail.as_ref()))
            }
            Some(Applied::Tree(_)) | None => {
                fs::remove_dir_all(self.session_dir())?;
                Ok(outcome(Some(orig_head), tip))
            }
        }
    }

    /// Puts the branch and the files back as they were before the patches.
    fn abort_session(&self) -> Result<()> {
        let session = self.session()?;
        let head = self.repo.head()?.peel_to_commit()?.id();
        let known = fs::read_to_string(self.session_dir().join("abort-safety"));
        if known.is_ok_and(|known| known.trim() != head.to_string()) {
            bail!("There are new commits since, which would be lost. Continue instead.");
        }
        let orig_head = Oid::from_str(&session.orig_head)?;
        self.discard_tracked_changes()?;
        self.checkout_carefully(orig_head)?;
        if head != orig_head {
            self.move_head(Some(head), orig_head, "am --abort")?;
        }
        fs::remove_dir_all(self.session_dir())?;
        Ok(())
    }

    /// The files as the patch in progress has them, if there is one: those
    /// are not the user's work.
    pub(crate) fn tree_of_patch(&self) -> Option<git2::Tree<'_>> {
        let theirs = match self.is_applying_commits() {
            true => self.session().ok()?.theirs?,
            false => self.patched_files()?.theirs,
        };
        self.repo.find_tree(Oid::from_str(&theirs).ok()?).ok()
    }

    /// Whether aborting would put back or delete `path`, also if git doesn't
    /// track it any more.
    pub(crate) fn is_patched_file(&self, path: &str) -> bool {
        !self.is_applying_commits()
            && self
                .patched_files()
                .is_some_and(|note| note.before.contains_key(path))
    }

    /// Undoes whichever of the two is in progress.
    pub(crate) fn abort_patch(&self) -> Result<()> {
        match self.is_applying_commits() {
            true => self.abort_session(),
            false => self.abort_patched_files(),
        }
    }

    // ---- Git LFS ----

    /// Puts files that a patch holds as a whole, but which belong in Git
    /// LFS, there.
    fn store_large_files(
        &self,
        change: &mut Change,
        is_large: &dyn Fn(&str) -> Result<bool>,
    ) -> Result<()> {
        for (path, version) in &mut change.after {
            let Some(version) = version.as_mut().filter(|v| v.mode & 0o170000 == 0o100000) else {
                continue;
            };
            let blob = self.repo.find_blob(version.id)?;
            let content = blob.content();
            if !content.is_empty()
                && crate::lfs::Pointer::parse(content).is_none()
                && is_large(path)?
            {
                version.id = self.repo.blob(&self.lfs_store(path, content)?)?;
            }
        }
        Ok(())
    }
}

/// Which files belong in Git LFS at a commit that isn't checked out.
struct LargeFiles {
    /// With an index of its own.
    repo: git2::Repository,
    tree: std::cell::Cell<Option<Oid>>,
}

impl LargeFiles {
    fn new(repo: &GitRepo) -> Result<Self> {
        Ok(Self {
            repo: git2::Repository::open(repo.repo.path())?,
            tree: Default::default(),
        })
    }

    fn look_in(&self, tree: Oid) -> Result<()> {
        if self.tree.replace(Some(tree)) != Some(tree) {
            let tree = self.repo.find_tree(tree)?;
            self.repo.index()?.read_tree(&tree)?;
        }
        Ok(())
    }

    fn contains(&self, path: &str) -> Result<bool> {
        let flags = git2::AttrCheckFlags::INDEX_ONLY;
        let filter = self.repo.get_attr(Path::new(path), "filter", flags)?;
        Ok(filter == Some("lfs"))
    }
}

/// The folders of `path`, the outermost first.
fn folders_of(path: &str) -> impl Iterator<Item = &str> {
    path.match_indices('/').map(|(end, _)| &path[..end])
}

fn stage(entry: &git2::IndexEntry) -> u16 {
    entry.flags >> 12 & 3
}

fn entry(path: &str, version: Version) -> git2::IndexEntry {
    let never = git2::IndexTime::new(0, 0);
    git2::IndexEntry {
        ctime: never,
        mtime: never,
        dev: 0,
        ino: 0,
        mode: version.mode,
        uid: 0,
        gid: 0,
        file_size: 0,
        id: version.id,
        flags: 0,
        flags_extended: 0,
        path: path.as_bytes().to_vec(),
    }
}

fn outcome(start: Option<Oid>, tip: Option<Oid>) -> MergeOutcome {
    MergeOutcome {
        result: match start == tip {
            true => MergeResult::UpToDate,
            false => MergeResult::Committed,
        },
        commit_id: tip.map(|id| id.to_string()),
        conflicts: Vec::new(),
    }
}

fn through_link(path: &str, folder: &str) -> anyhow::Error {
    anyhow::anyhow!("The patch wants to change {path}, but {folder} is a link or submodule.")
}

fn unfit(files: &[String], mail: Option<&crate::patch_file::Mail>) -> anyhow::Error {
    let files = files.join(", ");
    match mail {
        Some(mail) => anyhow::anyhow!(
            "\"{}\" doesn't fit these files, and what it was made from isn't here: {files}.",
            mail.summary()
        ),
        None => anyhow::anyhow!(
            "The patch doesn't fit these files, and what it was made from isn't here: {files}."
        ),
    }
}

#[cfg(test)]
#[path = "patch_tests.rs"]
mod tests;
