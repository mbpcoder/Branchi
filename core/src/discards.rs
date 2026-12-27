//! Undoing a discard. Before uncommitted work is thrown away, the files are
//! copied to `branchi/discards` in the repository's git folder, where they
//! stay for [`KEPT_DAYS`] days.
//!
//! Plain copies, not git objects: those would need a ref to survive
//! `git gc`, which shows up in history and can be pushed, and adding them
//! runs filters that change line endings or need `git lfs`. Git ignores
//! folders it doesn't know there. A linked worktree has a git folder of its
//! own, and so its own discards.
//!
//! A copy takes no more room than the file did, and none at first where the
//! file system can share the content (APFS, Btrfs, XFS). There is no limit:
//! without room for the copy, nothing is discarded.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fs;
use std::io::{ErrorKind, Read};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::SystemTime;

use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::git::{DiffFileEntry, FileStatus, GitRepo};
use crate::lfs::Pointer;

const KEPT_DAYS: i64 = 30;
const DAY: i64 = 24 * 60 * 60 * 1000;
const FOLDER: &str = "branchi/discards";
const MANIFEST: &str = "discard.json";
/// Starts the name of a folder that isn't complete yet.
const UNFINISHED: &str = "new-";

/// Larger files aren't compared, only named.
const MAX_SHOWN: u64 = 2 * 1024 * 1024;
/// The files beyond this much patch text are compared when opened.
const MAX_PATCHES: usize = 1024 * 1024;

/// What threw the files away.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Cause {
    Discard,
    /// Another discard was restored over them.
    Restore,
    /// A merge, rebase, revert, cherry-pick or patch was aborted, or one of its
    /// commits skipped.
    Abort,
    /// A conflict was resolved by taking one side whole.
    Resolve,
}

/// A discard, for the list.
#[derive(Debug, Clone, Serialize)]
pub struct Discard {
    pub id: String,
    pub time: DateTime<Utc>,
    pub cause: Cause,
    /// The branch it was on; `None` when HEAD was detached.
    pub branch: Option<String>,
    pub files: usize,
    /// The first few of them.
    pub names: Vec<String>,
    /// How much room it takes, in bytes.
    pub size: u64,
}

#[derive(Debug, Clone, Serialize)]
pub struct RestoredDiscard {
    /// Files that are different now than the discard left them. Unless told
    /// to overwrite them, nothing was restored if there are any.
    pub conflicts: Vec<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct Manifest {
    time: DateTime<Utc>,
    cause: Cause,
    branch: Option<String>,
    files: Vec<Saved>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Saved {
    path: String,
    kind: Kind,
    /// The file with the content, or a link's target.
    content: Option<String>,
    size: u64,
    /// Unix permissions.
    mode: Option<u32>,
    /// What git had staged of it, to compare with; `None` for a new file.
    base: Option<String>,
    /// What the discard left in its place, once known.
    after: Option<State>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    /// The user had deleted the file.
    Missing,
    File,
    Link,
}

/// What is at a path, in short.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum State {
    Missing,
    Folder,
    File { sha256: String, executable: bool },
    Link { target: Vec<u8> },
}

/// Changes along with a file, at the latest when its content does.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Stamp {
    size: u64,
    modified: Option<SystemTime>,
    /// Inode and when it was changed, on Unix.
    inode: (u64, i64, i64),
}

impl Stamp {
    /// `None` if there is no file.
    fn of(file: &Path) -> Option<Self> {
        let info = file.symlink_metadata().ok().filter(|info| !info.is_dir())?;
        Some(Self {
            size: info.len(),
            modified: info.modified().ok(),
            #[cfg(unix)]
            inode: {
                use std::os::unix::fs::MetadataExt;
                (info.ino(), info.ctime(), info.ctime_nsec())
            },
            #[cfg(not(unix))]
            inode: (0, 0, 0),
        })
    }
}

/// A discard whose files are saved but still there.
struct Prepared {
    id: String,
    folder: PathBuf,
    manifest: Manifest,
    stamps: Vec<Option<Stamp>>,
}

/// What restoring has to do.
#[derive(Default)]
struct Plan {
    delete: Vec<Saved>,
    write: Vec<Saved>,
    /// Paths in the way, whose content isn't what the discard left.
    conflicts: BTreeSet<String>,
    /// The other files as they were compared.
    stamps: Vec<(Saved, Option<Stamp>)>,
}

impl GitRepo {
    /// Discards working-tree changes to `paths`, restoring them to the
    /// version in the index (equivalent to `git checkout -- <paths>`).
    /// Untracked files among them are removed instead. Staged changes and
    /// files that aren't listed are left alone.
    ///
    /// Returns the id to [restore](Self::restore_discard) them by; `None`
    /// if nothing changed.
    pub fn discard_files(&self, paths: &[impl AsRef<Path>]) -> Result<Option<String>> {
        let names = paths
            .iter()
            .map(|path| Ok(name_of(path.as_ref())?.to_string()))
            .collect::<Result<Vec<_>>>()?;
        let ((), id) = self.saving(Cause::Discard, &names, || {
            let index = self.repo.index()?;
            for name in &names {
                if index.get_path(Path::new(name), 0).is_none() {
                    continue;
                }
                // libgit2 stops at a file in the place of a folder.
                if let Some((parent, _)) = self.blocking(name)? {
                    remove_if_there(&self.file(&parent)?)?;
                }
            }
            self.drop_changes(paths)
        })?;
        Ok(id)
    }

    /// Saves the files at `paths`, then calls `run`, which may change them.
    /// It isn't called if saving fails. Only the files it did change are
    /// kept, under the id returned.
    pub(crate) fn saving<T>(
        &self,
        cause: Cause,
        paths: &[String],
        run: impl FnOnce() -> Result<T>,
    ) -> Result<(T, Option<String>)> {
        if paths.is_empty() {
            return Ok((run()?, None));
        }
        let saved = self
            .save_files(cause, paths)
            .context("Nothing was discarded, because the changes could not be saved first")?;
        let result = run();
        // It is on disk already. Without this step, restoring it only asks
        // more often than it has to.
        let id = saved.id.clone();
        let changed = self.settle(saved).unwrap_or_else(|error| {
            log::warn!("could not finish discard {id}: {error:?}");
            true
        });
        Ok((result?, changed.then_some(id)))
    }

    fn save_files(&self, cause: Cause, paths: &[String]) -> Result<Prepared> {
        let mut files = BTreeMap::new();
        for path in paths {
            self.collect(path.trim_end_matches('/'), &mut files)?;
        }

        let root = self.repo.path().join(FOLDER);
        fs::create_dir_all(&root)?;
        let time = Utc::now();
        // Its age can be told without reading it.
        let prefix = format!("{UNFINISHED}{:013}-", time.timestamp_millis());
        // Deleted again unless it's finished.
        let unfinished = tempfile::Builder::new().prefix(&prefix).tempdir_in(&root)?;

        let index = self.repo.index()?;
        let mut stamps = Vec::new();
        for (number, saved) in files.values_mut().enumerate() {
            saved.base = index
                .get_path(Path::new(&saved.path), 0)
                // "Ours", while in conflict.
                .or_else(|| index.get_path(Path::new(&saved.path), 2))
                .map(|entry| entry.id.to_string());
            let source = self.file(&saved.path)?;
            let before = Stamp::of(&source).filter(|_| saved.kind != Kind::Missing);
            if saved.kind != Kind::Missing {
                let name = number.to_string();
                saved
                    .copy_to(&source, &unfinished.path().join(&name))
                    .with_context(|| format!("cannot save {}", saved.path))?;
                saved.content = Some(name);
            }
            stamps.push(before);
        }
        let manifest = Manifest {
            time,
            cause,
            branch: self.current_branch_name(),
            files: files.into_values().collect(),
        };
        write_manifest(unfinished.path(), &manifest)?;

        for (saved, stamp) in manifest.files.iter().zip(&stamps) {
            if self.stamp(saved)? != *stamp {
                bail!("{} is being changed. Try again.", saved.path);
            }
        }
        let name = unfinished.path().file_name().context("no name")?;
        let id = name_of(Path::new(name))?
            .trim_start_matches(UNFINISHED)
            .to_string();
        let folder = root.join(&id);
        fs::rename(unfinished.path(), &folder)?;
        let _ = unfinished.keep();
        Ok(Prepared {
            id,
            folder,
            manifest,
            stamps,
        })
    }

    /// Adds what is at `path` to `files`: every file if it's a folder. A
    /// file in the place of one of its folders would be replaced, so it is
    /// added too.
    fn collect(&self, path: &str, files: &mut BTreeMap<String, Saved>) -> Result<()> {
        let mut add = |path: &str, kind, info: Option<&fs::Metadata>| {
            let saved = Saved {
                path: path.to_string(),
                kind,
                content: None,
                size: info.map_or(0, |info| info.len()),
                mode: info.and_then(mode_of),
                base: None,
                after: None,
            };
            files.insert(path.to_string(), saved);
        };
        if let Some((parent, info)) = self.blocking(path)? {
            add(&parent, kind_of(&parent, &info)?, Some(&info));
            add(path, Kind::Missing, None);
            return Ok(());
        }
        let Some(info) = info_of(&self.file(path)?)? else {
            add(path, Kind::Missing, None);
            return Ok(());
        };
        if !info.is_dir() {
            add(path, kind_of(path, &info)?, Some(&info));
            return Ok(());
        }
        if self.is_submodule(path)? {
            // Its files stay.
            return Ok(());
        }
        add(path, Kind::Missing, None);
        for entry in fs::read_dir(self.file(path)?)? {
            let name = entry?.file_name();
            self.collect(&format!("{path}/{}", name_of(Path::new(&name))?), files)?;
        }
        Ok(())
    }

    /// Notes what `saved` was replaced with, and drops the files that
    /// weren't touched. False if that was none.
    fn settle(&self, saved: Prepared) -> Result<bool> {
        let Prepared {
            folder,
            mut manifest,
            stamps,
            ..
        } = saved;
        let mut dropped = Vec::new();
        let mut kept = Vec::new();
        for (mut file, stamp) in manifest.files.into_iter().zip(stamps) {
            if self.stamp(&file)? == stamp {
                dropped.extend(file.content);
            } else {
                file.after = Some(self.state(&file.path)?);
                kept.push(file);
            }
        }
        if kept.is_empty() {
            fs::remove_dir_all(folder)?;
            return Ok(false);
        }
        manifest.files = kept;
        write_manifest(&folder, &manifest)?;
        for name in dropped {
            fs::remove_file(folder.join(name))?;
        }
        Ok(true)
    }

    /// What was discarded in this worktree and not deleted yet, newest
    /// first.
    pub fn discards(&self) -> Result<Vec<Discard>> {
        let mut found: Vec<Discard> = Vec::new();
        for id in discard_ids(&self.repo.path().join(FOLDER))? {
            if is_old(&id) {
                continue;
            }
            // One that can't be read shouldn't hide the others.
            let manifest = match self.manifest(&id) {
                Ok(manifest) => manifest,
                Err(error) => {
                    log::warn!("{error:?}");
                    continue;
                }
            };
            found.push(Discard {
                id,
                time: manifest.time,
                cause: manifest.cause,
                branch: manifest.branch,
                files: manifest.files.len(),
                size: manifest.files.iter().map(|file| file.size).sum(),
                names: manifest
                    .files
                    .into_iter()
                    .take(3)
                    .map(|file| file.path)
                    .collect(),
            });
        }
        found.sort_by_key(|discard| std::cmp::Reverse(discard.time));
        Ok(found)
    }

    /// The files of discard `id`, compared with what git had staged.
    pub fn discard_diff(&self, id: &str) -> Result<Vec<DiffFileEntry>> {
        let mut room = MAX_PATCHES;
        let mut entries = Vec::new();
        for file in &self.manifest(id)?.files {
            let mut entry = DiffFileEntry {
                path: file.path.clone(),
                status: match (file.kind, &file.base) {
                    (Kind::Missing, _) => FileStatus::Deleted,
                    (_, None) => FileStatus::New,
                    _ => FileStatus::Modified,
                },
                additions: 0,
                deletions: 0,
                patch: None,
            };
            if room > 0 {
                let (patch, additions, deletions) = self.saved_patch(id, file)?;
                room = room.saturating_sub(patch.len());
                entry.patch = Some(patch);
                (entry.additions, entry.deletions) = (additions, deletions);
            }
            entries.push(entry);
        }
        Ok(entries)
    }

    /// The patch of one file that [`discard_diff`](Self::discard_diff) left
    /// out.
    pub fn discard_file_patch(&self, id: &str, path: &str) -> Result<String> {
        Ok(self.saved_patch(id, &self.saved_file(id, path)?)?.0)
    }

    /// Patch, added and deleted lines.
    fn saved_patch(&self, id: &str, file: &Saved) -> Result<(String, usize, usize)> {
        // It may be gone, if it was only ever staged.
        let base = file
            .base
            .as_ref()
            .and_then(|id| self.repo.find_blob(git2::Oid::from_str(id).ok()?).ok());
        let old = base.as_ref().map_or(&[][..], |blob| blob.content());
        let large = Pointer::parse(old).and_then(|p| self.lfs_content(&p, MAX_SHOWN));
        let old = large.as_deref().unwrap_or(old);
        if file.size.max(old.len() as u64) > MAX_SHOWN {
            // Shown the same as a binary file.
            return Ok((format!("Binary files differ: {}\n", file.path), 0, 0));
        }
        let mut new = match &file.content {
            Some(name) => fs::read(self.discard_folder(id)?.join(name))?,
            None => Vec::new(),
        };
        if new.contains(&b'\r') && !old.is_empty() && !old.contains(&b'\r') {
            // As git would store it, or every line would look changed.
            new = String::from_utf8(new)
                .map(|text| text.replace("\r\n", "\n").into_bytes())
                .unwrap_or_else(|error| error.into_bytes());
        }
        let name = Some(Path::new(&file.path));
        let mut patch = git2::Patch::from_buffers(old, name, &new, name, None)?;
        let (_, additions, deletions) = patch.line_stats()?;
        let text = String::from_utf8_lossy(&patch.to_buf()?).into_owned();
        // Without the lines that name the file.
        let start = match text.find("\n@@ ") {
            Some(at) => at + 1,
            None => text.find("Binary files").unwrap_or(text.len()),
        };
        Ok((text[start..].to_string(), additions, deletions))
    }

    /// The saved copy of `path` and the blob it was compared with, for the
    /// image view.
    pub(crate) fn saved_image(
        &self,
        id: &str,
        path: &str,
    ) -> Result<(Option<git2::Oid>, Option<PathBuf>)> {
        let file = self.saved_file(id, path)?;
        let base = file.base.as_deref().map(git2::Oid::from_str).transpose()?;
        let folder = self.discard_folder(id)?;
        Ok((
            base.filter(|id| self.repo.find_blob(*id).is_ok()),
            file.content.map(|name| folder.join(name)),
        ))
    }

    /// Puts back the files of discard `id`, or only `only`, as they were.
    /// The discard is kept.
    ///
    /// Files changed since then are only replaced with `overwrite`, and
    /// become a discard of their own.
    pub fn restore_discard(
        &self,
        id: &str,
        only: Option<&[String]>,
        overwrite: bool,
    ) -> Result<RestoredDiscard> {
        let folder = self.discard_folder(id)?;
        let mut files = self.manifest(id)?.files;
        if let Some(only) = only {
            files.retain(|file| only.contains(&file.path));
            if files.is_empty() {
                bail!("These files aren't in the discard.");
            }
        }
        let plan = self.plan(&folder, files)?;
        let conflicts: Vec<String> = plan.conflicts.iter().cloned().collect();
        if conflicts.is_empty() || overwrite {
            self.saving(Cause::Restore, &conflicts, || {
                self.carry_out(&folder, &plan)
            })?;
        }
        Ok(RestoredDiscard { conflicts })
    }

    fn plan(&self, folder: &Path, files: Vec<Saved>) -> Result<Plan> {
        let deleted: HashSet<String> = files
            .iter()
            .filter(|file| file.kind == Kind::Missing)
            .map(|file| file.path.clone())
            .collect();
        let mut plan = Plan::default();
        for file in files {
            let blocking = self
                .blocking(&file.path)?
                .map(|(parent, _)| parent)
                .filter(|parent| !deleted.contains(parent));
            let stamp = self.stamp(&file)?;
            let now = match &blocking {
                Some(_) => State::Missing,
                None => self.state(&file.path)?,
            };
            let changed = file.after.as_ref() != Some(&now);
            if !changed {
                plan.stamps.push((file.clone(), stamp));
            }
            match (file.kind, &now) {
                (Kind::Missing, State::Missing | State::Folder) => continue,
                (Kind::Missing, _) => {
                    if changed {
                        plan.conflicts.insert(file.path.clone());
                    }
                    plan.delete.push(file);
                    continue;
                }
                (_, State::Missing) => plan.conflicts.extend(blocking),
                (_, State::Folder) => {
                    if self.is_submodule(&file.path)? {
                        bail!("{} is a submodule now.", file.path);
                    }
                    let mut inside = BTreeMap::new();
                    self.collect(&file.path, &mut inside)?;
                    if inside
                        .values()
                        .any(|f| f.kind != Kind::Missing && !deleted.contains(&f.path))
                    {
                        plan.conflicts.insert(file.path.clone());
                    }
                }
                _ if file.is_same(folder, &self.file(&file.path)?)? => continue,
                _ if changed => {
                    plan.conflicts.insert(file.path.clone());
                }
                _ => {}
            }
            plan.write.push(file);
        }
        Ok(plan)
    }

    fn carry_out(&self, folder: &Path, plan: &Plan) -> Result<()> {
        for (file, stamp) in &plan.stamps {
            if self.stamp(file)? != *stamp {
                bail!("{} is being changed. Try again.", file.path);
            }
        }
        // First, as a file may take the place of a folder or the reverse.
        for file in &plan.delete {
            remove_if_there(&self.file(&file.path)?)?;
        }
        for file in &plan.write {
            if let Some((parent, _)) = self.blocking(&file.path)? {
                if !plan.conflicts.contains(&parent) {
                    bail!("{parent} is in the way of {}. Try again.", file.path);
                }
                remove_if_there(&self.file(&parent)?)?;
            }
            let target = self.file(&file.path)?;
            if info_of(&target)?.is_some_and(|info| info.is_dir()) {
                if plan.conflicts.contains(&file.path) {
                    fs::remove_dir_all(&target)?;
                } else {
                    remove_empty_folders(&target)?;
                }
            }
            file.write(folder, &target)
                .with_context(|| format!("failed to restore {}", file.path))?;
        }
        Ok(())
    }

    /// Deletes discard `id` for good.
    pub fn delete_discard(&self, id: &str) -> Result<()> {
        fs::remove_dir_all(self.discard_folder(id)?).context("failed to delete the discard")
    }

    /// Deletes the discards that are older than [`KEPT_DAYS`], in all
    /// worktrees: some may never be opened again.
    pub fn delete_old_discards(&self) -> Result<()> {
        let common = self.repo.commondir();
        let mut roots = vec![common.join(FOLDER)];
        if let Ok(worktrees) = fs::read_dir(common.join("worktrees")) {
            roots.extend(worktrees.flatten().map(|w| w.path().join(FOLDER)));
        }
        for root in roots {
            let Ok(entries) = fs::read_dir(&root) else {
                continue;
            };
            for entry in entries.flatten() {
                let name = entry.file_name();
                let name = name.to_string_lossy();
                // Those left unfinished by a crash too.
                if is_old(name.trim_start_matches(UNFINISHED)) {
                    if let Err(error) = fs::remove_dir_all(entry.path()) {
                        log::warn!("could not delete old discard {name}: {error}");
                    }
                }
            }
        }
        Ok(())
    }

    /// The files that aborting or skipping puts back and that nothing else
    /// has: not those the merge or commit in progress brought along as they
    /// are.
    pub(crate) fn work_in_progress(&self) -> Result<Vec<String>> {
        let mut sources = Vec::new();
        for name in [
            "MERGE_HEAD",
            "CHERRY_PICK_HEAD",
            "REBASE_HEAD",
            "rebase-merge/current",
        ] {
            sources.extend(self.commit_in_file(name)?.map(|c| c.tree()).transpose()?);
        }
        if let Some(reverted) = self.commit_in_file("REVERT_HEAD")? {
            sources.extend(reverted.parent(0).ok().map(|c| c.tree()).transpose()?);
        }
        sources.extend(self.tree_of_patch());
        let mut index = self.repo.index()?;
        index.read(false)?;
        let mut work: Vec<String> = Vec::new();
        for entry in self.status()? {
            match entry.unstaged {
                Some(FileStatus::New)
                    if entry.staged.is_none() && !self.is_patched_file(&entry.path) =>
                {
                    continue
                }
                Some(FileStatus::Conflicted) => continue,
                None => {
                    let path = Path::new(&entry.path);
                    let staged = index.get_path(path, 0).map(|entry| entry.id);
                    let is_from = |tree: &git2::Tree| {
                        tree.get_path(path).ok().map(|entry| entry.id()) == staged
                    };
                    if sources.iter().any(is_from) {
                        continue;
                    }
                }
                Some(_) => {}
            }
            work.push(entry.path);
        }
        for path in self.conflicted_paths()? {
            if !self.is_untouched_conflict(&path)? {
                work.push(path);
            }
        }
        Ok(work)
    }

    /// Whether the conflicted file `path` is still as git wrote it, with
    /// nothing in it that someone typed.
    pub(crate) fn is_untouched_conflict(&self, path: &str) -> Result<bool> {
        let index = self.repo.index()?;
        let sides = [1, 2, 3].map(|stage| index.get_path(Path::new(path), stage));
        let file = self.file(path)?;
        let Some(info) = info_of(&file)? else {
            // Git leaves nothing only when a side deleted it.
            return Ok(sides.iter().any(Option::is_none));
        };
        if !info.is_file() || info.len() > MAX_SHOWN {
            return Ok(false);
        }
        let content = fs::read(&file)?;
        let id = git2::Oid::hash_object(git2::ObjectType::Blob, &content)?;
        if sides[1..].iter().flatten().any(|side| side.id == id) {
            return Ok(true);
        }
        let [Some(base), Some(ours), Some(theirs)] = &sides else {
            return Ok(false);
        };
        let Ok(merged) = self.repo.merge_file_from_index(base, ours, theirs, None) else {
            return Ok(false);
        };
        Ok(without_labels(merged.content()) == without_labels(&content))
    }

    fn manifest(&self, id: &str) -> Result<Manifest> {
        let text = fs::read(self.discard_folder(id)?.join(MANIFEST))
            .with_context(|| format!("cannot read discard {id}"))?;
        let manifest: Manifest =
            serde_json::from_slice(&text).with_context(|| format!("cannot read discard {id}"))?;
        // The git folder may have come from someone else, e.g. unpacked.
        for file in &manifest.files {
            let content = file.content.as_deref().unwrap_or("0");
            if !is_inside(&file.path) || !content.bytes().all(|b| b.is_ascii_digit()) {
                bail!("discard {id} names a file outside the repository");
            }
        }
        Ok(manifest)
    }

    fn saved_file(&self, id: &str, path: &str) -> Result<Saved> {
        let mut files = self.manifest(id)?.files.into_iter();
        files
            .find(|file| file.path == path)
            .with_context(|| format!("{path} is not in this discard"))
    }

    fn discard_folder(&self, id: &str) -> Result<PathBuf> {
        let folder = self.repo.path().join(FOLDER).join(id);
        let is_name = id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
        if id.is_empty() || !is_name || !folder.is_dir() {
            bail!("This discard no longer exists.");
        }
        Ok(folder)
    }

    fn file(&self, path: &str) -> Result<PathBuf> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        Ok(workdir.join(path))
    }

    /// The first parent folder of `path` that isn't a folder but a file or
    /// link.
    pub(crate) fn blocking(&self, path: &str) -> Result<Option<(String, fs::Metadata)>> {
        for (at, _) in path.match_indices('/') {
            match info_of(&self.file(&path[..at])?)? {
                Some(info) if info.is_dir() => {}
                Some(info) => return Ok(Some((path[..at].to_string(), info))),
                None => return Ok(None),
            }
        }
        Ok(None)
    }

    fn is_submodule(&self, path: &str) -> Result<bool> {
        let entry = self.repo.index()?.get_path(Path::new(path), 0);
        Ok(entry.is_some_and(|entry| entry.mode == u32::from(git2::FileMode::Commit)))
    }

    fn stamp(&self, saved: &Saved) -> Result<Option<Stamp>> {
        Ok(match self.blocking(&saved.path)? {
            // Not through a link to another folder.
            Some(_) => None,
            None => Stamp::of(&self.file(&saved.path)?),
        })
    }

    fn state(&self, path: &str) -> Result<State> {
        let file = self.file(path)?;
        if self.blocking(path)?.is_some() {
            return Ok(State::Missing);
        }
        let Some(info) = info_of(&file)? else {
            return Ok(State::Missing);
        };
        if info.is_dir() {
            return Ok(State::Folder);
        }
        if info.is_symlink() {
            return Ok(State::Link {
                target: target_bytes(&file)?,
            });
        }
        let mut hash = Sha256::new();
        std::io::copy(&mut fs::File::open(&file)?, &mut hash)?;
        let sha256 = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
        Ok(State::File {
            sha256,
            executable: mode_of(&info).is_some_and(|mode| mode & 0o111 != 0),
        })
    }
}

impl Saved {
    /// Copies the content of `source` as it is, without git's filters.
    fn copy_to(&self, source: &Path, copy: &Path) -> Result<()> {
        if self.kind == Kind::Link {
            fs::write(copy, target_bytes(source)?)?;
            return Ok(());
        }
        fs::copy(source, copy)?;
        writable(copy)
    }

    /// Whether `file` is what was saved already.
    fn is_same(&self, folder: &Path, file: &Path) -> Result<bool> {
        let Some(info) = info_of(file)? else {
            return Ok(false);
        };
        let copy = folder.join(self.content.as_deref().context("nothing was saved")?);
        match self.kind {
            Kind::Link => Ok(info.is_symlink() && target_bytes(file)? == fs::read(copy)?),
            Kind::File => {
                let executable = |mode: Option<u32>| mode.is_some_and(|mode| mode & 0o111 != 0);
                Ok(info.is_file()
                    && executable(mode_of(&info)) == executable(self.mode)
                    && info.len() == copy.metadata()?.len()
                    && same_content(file, &copy)?)
            }
            Kind::Missing => Ok(false),
        }
    }

    /// Puts the saved file at `target`, in one step: never half of it.
    fn write(&self, folder: &Path, target: &Path) -> Result<()> {
        static NUMBER: AtomicU64 = AtomicU64::new(0);

        let copy = folder.join(self.content.as_deref().context("nothing was saved")?);
        let parent = target.parent().context("the file has no folder")?;
        fs::create_dir_all(parent)?;
        let number = NUMBER.fetch_add(1, Ordering::Relaxed);
        let new = parent.join(format!(".branchi-{}-{number}", std::process::id()));
        let written = (|| {
            if self.kind == Kind::Link {
                make_link(&fs::read(&copy)?, &new)?;
            } else {
                fs::copy(&copy, &new)?;
                #[cfg(unix)]
                if let Some(mode) = self.mode {
                    use std::os::unix::fs::PermissionsExt;
                    fs::set_permissions(&new, fs::Permissions::from_mode(mode))?;
                }
            }
            fs::rename(&new, target)?;
            Ok(())
        })();
        if written.is_err() {
            let _ = fs::remove_file(&new);
        }
        written
    }
}

fn write_manifest(folder: &Path, manifest: &Manifest) -> Result<()> {
    let new = folder.join("new.json");
    fs::write(&new, serde_json::to_vec(manifest)?)?;
    fs::rename(new, folder.join(MANIFEST))?;
    Ok(())
}

fn discard_ids(root: &Path) -> Result<Vec<String>> {
    let entries = match fs::read_dir(root) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries?,
    };
    Ok(entries
        .flatten()
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| !name.starts_with(UNFINISHED))
        .collect())
}

/// By the time that `id` starts with. False for any other name.
fn is_old(id: &str) -> bool {
    id.split('-')
        .next()
        .and_then(|time| time.parse::<i64>().ok())
        .is_some_and(|time| Utc::now().timestamp_millis() - time > KEPT_DAYS * DAY)
}

fn name_of(path: &Path) -> Result<&str> {
    path.to_str()
        .with_context(|| format!("file name is not valid UTF-8: {}", path.display()))
}

/// Whether `path` stays in the working tree, and out of any git folder at its
/// top.
fn is_inside(path: &str) -> bool {
    let mut parts = Path::new(path).components().peekable();
    let in_git = matches!(parts.peek(), Some(Component::Normal(name))
        if name.to_string_lossy().trim_end_matches([' ', '.']).eq_ignore_ascii_case(".git"));
    parts.peek().is_some() && !in_git && parts.all(|part| matches!(part, Component::Normal(_)))
}

/// Of the file or link itself; `None` if there is nothing.
fn info_of(file: &Path) -> Result<Option<fs::Metadata>> {
    match file.symlink_metadata() {
        Ok(info) => Ok(Some(info)),
        Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => Ok(None),
        Err(e) => Err(e).with_context(|| format!("cannot read {}", file.display())),
    }
}

fn kind_of(path: &str, info: &fs::Metadata) -> Result<Kind> {
    if info.is_symlink() {
        Ok(Kind::Link)
    } else if info.is_file() {
        Ok(Kind::File)
    } else {
        // Such as a socket.
        bail!("{path} is not a regular file")
    }
}

#[cfg(unix)]
fn mode_of(info: &fs::Metadata) -> Option<u32> {
    use std::os::unix::fs::PermissionsExt;
    Some(info.permissions().mode() & 0o777)
}

#[cfg(not(unix))]
fn mode_of(_: &fs::Metadata) -> Option<u32> {
    None
}

/// A copy of a read-only file couldn't be deleted on Windows.
#[cfg(windows)]
fn writable(file: &Path) -> Result<()> {
    let mut permissions = file.metadata()?.permissions();
    #[allow(clippy::permissions_set_readonly_false)]
    permissions.set_readonly(false);
    Ok(fs::set_permissions(file, permissions)?)
}

#[cfg(not(windows))]
fn writable(_: &Path) -> Result<()> {
    Ok(())
}

#[cfg(unix)]
fn target_bytes(link: &Path) -> Result<Vec<u8>> {
    use std::os::unix::ffi::OsStringExt;
    Ok(fs::read_link(link)?.into_os_string().into_vec())
}

#[cfg(not(unix))]
fn target_bytes(link: &Path) -> Result<Vec<u8>> {
    Ok(name_of(&fs::read_link(link)?)?.as_bytes().to_vec())
}

#[cfg(unix)]
fn make_link(target: &[u8], link: &Path) -> Result<()> {
    use std::os::unix::ffi::OsStrExt;
    Ok(std::os::unix::fs::symlink(
        std::ffi::OsStr::from_bytes(target),
        link,
    )?)
}

#[cfg(not(unix))]
fn make_link(target: &[u8], link: &Path) -> Result<()> {
    let target = Path::new(std::str::from_utf8(target)?);
    // Windows has two kinds of links.
    let to_folder = link.parent().is_some_and(|p| p.join(target).is_dir());
    Ok(if to_folder {
        std::os::windows::fs::symlink_dir(target, link)?
    } else {
        std::os::windows::fs::symlink_file(target, link)?
    })
}

fn same_content(a: &Path, b: &Path) -> Result<bool> {
    let mut a = std::io::BufReader::new(fs::File::open(a)?);
    let mut b = std::io::BufReader::new(fs::File::open(b)?);
    let (mut left, mut right) = (Vec::new(), Vec::new());
    loop {
        left.clear();
        right.clear();
        a.by_ref().take(1 << 16).read_to_end(&mut left)?;
        b.by_ref().take(1 << 16).read_to_end(&mut right)?;
        if left != right {
            return Ok(false);
        }
        if left.is_empty() {
            return Ok(true);
        }
    }
}

fn remove_if_there(file: &Path) -> Result<()> {
    match fs::remove_file(file) {
        Err(e) if e.kind() != ErrorKind::NotFound => {
            Err(e).with_context(|| format!("cannot delete {}", file.display()))
        }
        _ => Ok(()),
    }
}

/// Fails, with the files left in place, unless there are only folders.
fn remove_empty_folders(folder: &Path) -> Result<()> {
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            remove_empty_folders(&entry.path())?;
        }
    }
    fs::remove_dir(folder).with_context(|| format!("cannot replace {}", folder.display()))
}

/// Text with conflicts, without the names after its markers.
fn without_labels(content: &[u8]) -> Vec<&[u8]> {
    content
        .split(|byte| *byte == b'\n')
        .map(|line| {
            let is_marker = [b"<<<<<<< ", b">>>>>>> "]
                .iter()
                .any(|m| line.starts_with(*m));
            if is_marker {
                &line[..7]
            } else {
                line
            }
        })
        .collect()
}

#[cfg(test)]
#[path = "discards_tests.rs"]
mod tests;
