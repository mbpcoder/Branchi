//! Submodules: other repositories kept in a folder of this one, each at a
//! fixed commit.

use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::Serialize;

use crate::git::GitRepo;

const GITMODULES: &str = ".gitmodules";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SubmoduleState {
    /// Its files aren't here yet.
    NotCloned,
    /// At the commit this repository wants.
    Current,
    /// At another commit.
    Moved,
}

#[derive(Debug, Clone, Serialize)]
pub struct SubmoduleInfo {
    pub name: String,
    /// Relative to the repository.
    pub path: String,
    /// Its full folder.
    pub folder: String,
    /// From `.gitmodules`; `None` when it isn't listed there.
    pub url: Option<String>,
    /// The branch it follows, if set in `.gitmodules`.
    pub branch: Option<String>,
    pub state: SubmoduleState,
    /// The commit this repository wants.
    pub commit_id: Option<String>,
    /// The commit that is checked out.
    pub current_id: Option<String>,
    /// Cloned from another address than `.gitmodules` has now.
    pub url_changed: bool,
    pub local: LocalWork,
}

/// What exists only in the submodule's folder here.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct LocalWork {
    pub changed_files: usize,
    pub unpushed_commits: usize,
    pub stashes: usize,
}

impl LocalWork {
    fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

/// A submodule by its name, with a path that is safe to use.
struct Found<'r> {
    submodule: git2::Submodule<'r>,
    name: String,
    path: PathBuf,
}

impl GitRepo {
    pub fn submodules(&self) -> Result<Vec<SubmoduleInfo>> {
        let config = self.repo.config()?.snapshot()?;
        let mut list = Vec::new();
        for submodule in self.repo.submodules()? {
            let (Some(name), Some(path)) = (submodule.name(), submodule.path().to_str()) else {
                continue;
            };
            if submodule.index_id().is_none() && submodule.url().is_none() {
                // Removed, but still in the last commit.
                continue;
            }
            let opened = submodule.open().ok().map(GitRepo::from);
            let current = opened.as_ref().and_then(|r| r.head_id());
            let state = match current {
                // Not fully cloned either: no commit checked out.
                None => SubmoduleState::NotCloned,
                current if current == submodule.index_id() => SubmoduleState::Current,
                _ => SubmoduleState::Moved,
            };
            let url = submodule.url().map(str::to_string);
            let cloned_from = config.get_string(&format!("submodule.{name}.url")).ok();
            // A relative address is stored in full, so can't be compared.
            let url_changed = match (&url, cloned_from) {
                (Some(url), Some(from)) => !url.starts_with('.') && *url != from,
                _ => false,
            };
            list.push(SubmoduleInfo {
                name: name.to_string(),
                path: path.replace('\\', "/"),
                folder: self.workdir()?.join(path).to_string_lossy().into_owned(),
                url,
                branch: submodule.branch().map(str::to_string),
                state,
                commit_id: submodule.index_id().map(|id| id.to_string()),
                current_id: current.map(|id| id.to_string()),
                url_changed,
                local: match &opened {
                    Some(repo) => repo.local_work()?,
                    None => LocalWork::default(),
                },
            });
        }
        list.sort_by(|a, b| a.path.cmp(&b.path));
        Ok(list)
    }

    fn workdir(&self) -> Result<&Path> {
        self.repo.workdir().context("repository has no files")
    }

    fn head_id(&self) -> Option<git2::Oid> {
        Some(self.repo.head().ok()?.peel_to_commit().ok()?.id())
    }

    fn local_work(&self) -> Result<LocalWork> {
        let mut walk = self.repo.revwalk()?;
        walk.push_glob("refs/heads/*")?;
        if let Some(head) = self.head_id() {
            walk.push(head)?;
        }
        walk.hide_glob("refs/remotes/*")?;
        let stashes = match self.repo.find_reference("refs/stash") {
            Ok(_) => self.repo.reflog("refs/stash")?.len().max(1),
            Err(_) => 0,
        };
        Ok(LocalWork {
            changed_files: self.status()?.len(),
            unpushed_commits: walk.count(),
            stashes,
        })
    }

    fn submodule(&self, name: &str) -> Result<Found<'_>> {
        let submodule = self
            .repo
            .submodules()?
            .into_iter()
            .find(|s| s.name() == Some(name))
            .with_context(|| format!("submodule not found: {name}"))?;
        // Both come from a file anyone with access can write.
        inner_path(name)?;
        let path = inner_path(submodule.path().to_str().context("the path is not UTF-8")?)?;
        self.ensure_inside(&path)?;
        Ok(Found {
            submodule,
            name: name.to_string(),
            path,
        })
    }

    /// Fails when `path` leads out of the repository through a link.
    fn ensure_inside(&self, path: &Path) -> Result<()> {
        let mut folder = self.workdir()?.to_path_buf();
        for part in path.components() {
            folder.push(part);
            if fs::symlink_metadata(&folder).is_ok_and(|m| m.is_symlink()) {
                bail!("{} is a link.", folder.display());
            }
        }
        Ok(())
    }

    /// Where the repositories of submodules are kept.
    fn modules_folder(&self) -> PathBuf {
        self.repo.path().join("modules")
    }

    /// Clones submodule `only` (or every one, when `None`) if it isn't here
    /// yet and checks out the commit this repository wants, then does the
    /// same for the submodules inside it. One that fails doesn't stop the
    /// others.
    pub fn update_submodules(&self, only: Option<&str>) -> Result<()> {
        let names: Vec<String> = match only {
            Some(name) => vec![name.to_string()],
            None => self
                .repo
                .submodules()?
                .iter()
                .filter(|s| s.update_strategy() != git2::SubmoduleUpdate::None)
                // Only in `.gitmodules`, or with no address there.
                .filter(|s| s.index_id().is_some() && s.url().is_some())
                .filter_map(|s| s.name().map(str::to_string))
                .collect(),
        };
        let mut errors = Vec::new();
        for name in names {
            if let Err(e) = self.update_submodule(&name) {
                log::error!("{name}: {e:?}");
                errors.push(match only {
                    Some(_) => format!("{e:#}"),
                    None => format!("{name}: {e:#}"),
                });
            }
        }
        if !errors.is_empty() {
            bail!(errors.join("\n"));
        }
        Ok(())
    }

    fn update_submodule(&self, name: &str) -> Result<()> {
        let Found {
            mut submodule,
            path,
            ..
        } = self.submodule(name)?;
        let wanted = submodule
            .index_id()
            .context("This repository doesn't say which commit it wants.")?;
        let folder = self.workdir()?.join(&path);
        let mut checkout = git2::build::CheckoutBuilder::new();
        checkout.safe();

        let opened = submodule.open().ok().map(GitRepo::from);
        // What cloning creates, to remove again if it fails.
        let mut created = None;
        match &opened {
            Some(repo) => repo.ensure_head_is_kept(wanted)?,
            None => {
                if !is_empty_folder(&folder) {
                    bail!("{} is not empty.", folder.display());
                }
                match self.kept_repository(name, &path) {
                    Some(kept) => {
                        // Its folder was deleted, e.g. by switching branches.
                        self.attach(&kept, &path)?;
                        submodule = self.submodule(name)?.submodule;
                        checkout.force();
                    }
                    None => created = Some(self.modules_folder().join(&path)),
                }
            }
        }

        if opened.as_ref().and_then(|r| r.head_id()) != Some(wanted) {
            let url = submodule.url().unwrap_or_default().to_string();
            let result = self.with_fetch_options(&url, |fetch| {
                let mut options = git2::SubmoduleUpdateOptions::new();
                options.fetch(fetch).checkout(checkout);
                submodule
                    .update(true, Some(&mut options))
                    .with_context(|| format!("failed to update {name}"))
            });
            if let (Err(_), Some(created)) = (&result, created) {
                let _ = remove_folder(&created);
                let _ = fs::remove_file(folder.join(".git"));
            }
            result?;
        }
        GitRepo::open(&folder)?.update_submodules(None)
    }

    /// Fails when moving away from HEAD would leave commits behind that no
    /// branch or tag has.
    fn ensure_head_is_kept(&self, wanted: git2::Oid) -> Result<()> {
        let Some(head) = self.head_id().filter(|head| *head != wanted) else {
            return Ok(());
        };
        let mut walk = self.repo.revwalk()?;
        walk.push(head)?;
        walk.hide_glob("refs/*")?;
        if self.repo.find_commit(wanted).is_ok() {
            walk.hide(wanted)?;
        }
        if walk.next().is_some() {
            bail!(
                "It has commits that are on no branch. Open it and create a branch for them first."
            );
        }
        Ok(())
    }

    /// The repository of a submodule whose folder is gone.
    fn kept_repository(&self, name: &str, path: &Path) -> Option<PathBuf> {
        // Git keeps it under the name, libgit2 under the path.
        [
            self.modules_folder().join(name),
            self.modules_folder().join(path),
        ]
        .into_iter()
        .find(|folder| folder.join("HEAD").is_file())
    }

    /// Connects the empty folder `path` with the submodule repository `kept`.
    fn attach(&self, kept: &Path, path: &Path) -> Result<()> {
        let top = self.workdir()?;
        let folder = top.join(path);
        // Relative, so the repository can be moved. In a linked worktree the
        // two have no common folder.
        let up = |depth: usize| "../".repeat(depth);
        let (repository, worktree) = match kept.strip_prefix(top) {
            Ok(inner) => (
                up(path.components().count()) + &inner.to_string_lossy(),
                up(inner.components().count()) + &path.to_string_lossy(),
            ),
            Err(_) => (
                kept.to_string_lossy().into_owned(),
                folder.to_string_lossy().into_owned(),
            ),
        };
        fs::create_dir_all(&folder)?;
        git2::Config::open(&kept.join("config"))?
            .set_str("core.worktree", &worktree.replace('\\', "/"))?;
        let link = format!("gitdir: {}\n", repository.replace('\\', "/"));
        fs::write(folder.join(".git"), link)?;
        Ok(())
    }

    /// Clones `url` into the new folder `path` as a submodule, following
    /// `branch` when given, and stages it.
    pub fn add_submodule(&self, url: &str, path: &str, branch: Option<&str>) -> Result<()> {
        let url = url.trim();
        if url.is_empty() {
            bail!("Enter the address of the repository.");
        }
        let relative = inner_path(path)?;
        let path = relative
            .components()
            .map(|part| part.as_os_str().to_string_lossy())
            .collect::<Vec<_>>()
            .join("/");
        self.ensure_inside(&relative)?;
        let folder = self.workdir()?.join(&relative);
        if !is_empty_folder(&folder) {
            bail!("{path} already exists and is not empty.");
        }
        let index = self.repo.index()?;
        let inside = format!("{path}/");
        if index
            .iter()
            .any(|e| e.path == path.as_bytes() || e.path.starts_with(inside.as_bytes()))
        {
            bail!("{path} is already in this repository.");
        }
        if self.submodules()?.iter().any(|s| s.path == path) {
            bail!("There is already a submodule {path}.");
        }
        if self.repo.find_submodule(&path).is_ok() {
            bail!("Commit the removal of {path} before adding it again.");
        }
        let kept = self.modules_folder().join(&relative);
        if kept.exists() {
            bail!(
                "An earlier submodule is still kept in {}. Delete that folder first.",
                kept.display()
            );
        }
        self.ensure_gitmodules_staged()?;

        let file = self.workdir()?.join(GITMODULES);
        let before = fs::read(&file).ok();
        let existed = folder.exists();
        let result = self.clone_new_submodule(url, &path, branch);
        if result.is_err() {
            // Leave no trace.
            match before {
                Some(text) => fs::write(&file, text)?,
                None => drop(fs::remove_file(&file)),
            }
            self.forget_in_config(&path)?;
            remove_folder(&folder)?;
            remove_folder(&kept)?;
            if existed {
                fs::create_dir_all(&folder)?;
            } else {
                self.remove_empty_parents(&relative);
            }
        }
        result
    }

    fn clone_new_submodule(&self, url: &str, path: &str, branch: Option<&str>) -> Result<()> {
        let mut submodule = self
            .repo
            .submodule(url, Path::new(path), true)
            .with_context(|| format!("failed to add {path}"))?;
        // A relative address is resolved by now.
        let full = submodule
            .open()?
            .find_remote("origin")?
            .url()
            .unwrap_or(url)
            .to_string();
        let cloned = self.with_fetch_options(&full, |fetch| {
            let mut options = git2::SubmoduleUpdateOptions::new();
            options.fetch(fetch);
            submodule
                .clone(Some(&mut options))
                .with_context(|| format!("failed to clone {url}"))
        })?;
        let cloned = GitRepo::from(cloned);
        if let Some(branch) = branch {
            if cloned
                .repo
                .find_branch(branch, git2::BranchType::Local)
                .is_err()
            {
                let remote = format!("origin/{branch}");
                if cloned
                    .repo
                    .find_branch(&remote, git2::BranchType::Remote)
                    .is_err()
                {
                    bail!("There is no branch {branch} in {url}.");
                }
                cloned.create_branch(branch, Some(&remote))?;
            }
            cloned.checkout_branch(branch)?;
            self.write_gitmodules(path, "branch", Some(branch))?;
        }
        if cloned.head_id().is_none() {
            bail!("{url} has no commits yet.");
        }
        cloned.update_submodules(None)?;
        submodule.add_finalize()?;
        Ok(())
    }

    /// Removes a submodule: its files, its repository and its settings. The
    /// removal is staged. Without `force`, not when it has work that exists
    /// only here.
    pub fn remove_submodule(&self, name: &str, force: bool) -> Result<()> {
        let Found {
            submodule,
            name,
            path,
        } = self.submodule(name)?;
        self.ensure_gitmodules_staged()?;
        let folder = self.workdir()?.join(&path);
        match submodule.open() {
            Ok(repo) => {
                if !force && !GitRepo::from(repo).local_work()?.is_empty() {
                    bail!("{name} has changes, commits or stashes that exist only here.");
                }
            }
            Err(_) if !force && !is_empty_folder(&folder) => {
                bail!("{} is not empty.", folder.display());
            }
            Err(_) => {}
        }

        let kept = [
            self.modules_folder().join(&name),
            self.modules_folder().join(&path),
        ];
        let others: Vec<PathBuf> = self
            .repo
            .submodules()?
            .iter()
            .filter(|s| s.name() != Some(&name))
            .flat_map(|s| [s.name().map(PathBuf::from), Some(s.path().to_path_buf())])
            .flatten()
            .map(|other| self.modules_folder().join(other))
            .collect();

        remove_folder(&folder)?;
        self.remove_empty_parents(&path);
        let mut index = self.repo.index()?;
        if index.get_path(&path, 0).is_some() {
            index.remove(&path, 0)?;
        }
        let file = self.workdir()?.join(GITMODULES);
        if let Ok(text) = fs::read_to_string(&file) {
            let rest = without_section(&text, &name);
            if rest.trim().is_empty() {
                fs::remove_file(&file)?;
                index.remove_path(Path::new(GITMODULES))?;
            } else if rest != text {
                fs::write(&file, rest)?;
                index.add_path(Path::new(GITMODULES))?;
            }
        }
        index.write()?;
        self.forget_in_config(&name)?;
        for folder in kept {
            // Submodule `a/b` can be kept inside `a`.
            if !others.iter().any(|other| other.starts_with(&folder)) {
                remove_folder(&folder)?;
            }
        }
        Ok(())
    }

    /// Changes the address and followed branch in `.gitmodules`, and uses
    /// the address here from now on.
    pub fn set_submodule(&self, name: &str, url: &str, branch: Option<&str>) -> Result<()> {
        let name = self.submodule(name)?.name;
        let url = url.trim();
        if url.is_empty() {
            bail!("Enter the address of the repository.");
        }
        self.write_gitmodules(&name, "url", Some(url))?;
        self.write_gitmodules(&name, "branch", branch)?;
        self.sync_submodule(&name)
    }

    /// Uses the address in `.gitmodules` for a submodule that was cloned
    /// from another one.
    pub fn sync_submodule(&self, name: &str) -> Result<()> {
        let mut submodule = self.submodule(name)?.submodule;
        submodule.reload(true)?;
        submodule
            .sync()
            .with_context(|| format!("failed to sync {name}"))
    }

    fn write_gitmodules(&self, name: &str, key: &str, value: Option<&str>) -> Result<()> {
        let mut file = git2::Config::open(&self.workdir()?.join(GITMODULES))?;
        let key = format!("submodule.{name}.{key}");
        match value {
            Some(value) => file.set_str(&key, value)?,
            None => match file.remove(&key) {
                Err(e) if e.code() != git2::ErrorCode::NotFound => return Err(e.into()),
                _ => {}
            },
        }
        Ok(())
    }

    /// Adding and removing stage the whole file, so it can't have other
    /// edits.
    fn ensure_gitmodules_staged(&self) -> Result<()> {
        let status = match self.repo.status_file(Path::new(GITMODULES)) {
            Ok(status) => status,
            Err(e) if e.code() == git2::ErrorCode::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        if status.intersects(
            git2::Status::WT_NEW
                | git2::Status::WT_MODIFIED
                | git2::Status::WT_DELETED
                | git2::Status::CONFLICTED,
        ) {
            bail!("Stage or discard the changes to {GITMODULES} first.");
        }
        Ok(())
    }

    fn forget_in_config(&self, name: &str) -> Result<()> {
        let mut config = self.repo.config()?.open_level(git2::ConfigLevel::Local)?;
        let prefix = format!("submodule.{name}.");
        let mut keys = Vec::new();
        config.entries(None)?.for_each(|entry| {
            if let Some(key) = entry.name().filter(|key| key.starts_with(&prefix)) {
                keys.push(key.to_string());
            }
        })?;
        for key in keys {
            config.remove_multivar(&key, ".*")?;
        }
        Ok(())
    }

    fn remove_empty_parents(&self, path: &Path) {
        let Ok(top) = self.workdir() else { return };
        for parent in path.ancestors().skip(1) {
            // Fails for a folder that isn't empty.
            if parent.as_os_str().is_empty() || fs::remove_dir(top.join(parent)).is_err() {
                return;
            }
        }
    }
}

/// `text` as a path that stays inside the repository and out of `.git`.
fn inner_path(text: &str) -> Result<PathBuf> {
    let path: PathBuf = Path::new(text.trim())
        .components()
        .filter(|part| *part != Component::CurDir)
        .collect();
    let fine = path.components().all(|part| match part {
        Component::Normal(name) => !name.eq_ignore_ascii_case(".git"),
        _ => false,
    });
    if !fine || path.as_os_str().is_empty() {
        bail!("'{text}' is not a folder inside this repository.");
    }
    Ok(path)
}

/// Also when it doesn't exist.
fn is_empty_folder(folder: &Path) -> bool {
    match fs::read_dir(folder) {
        Ok(mut files) => files.next().is_none(),
        Err(e) => e.kind() == std::io::ErrorKind::NotFound,
    }
}

/// Deletes `folder`, if it is there, with everything in it.
fn remove_folder(folder: &Path) -> Result<()> {
    match fs::remove_dir_all(folder) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
            Err(e).with_context(|| format!("cannot delete {}", folder.display()))
        }
        _ => Ok(()),
    }
}

/// `.gitmodules` without the section of submodule `name`.
fn without_section(text: &str, name: &str) -> String {
    let escaped = name.replace('\\', "\\\\").replace('"', "\\\"");
    let mut inside = false;
    text.split_inclusive('\n')
        .filter(|line| {
            let line = line.trim_start();
            if line.starts_with('[') {
                inside = line
                    .strip_prefix('[')
                    .map(str::trim_start)
                    .and_then(|l| {
                        let (section, rest) = l.split_at_checked("submodule".len())?;
                        section.eq_ignore_ascii_case("submodule").then_some(rest)
                    })
                    .and_then(|l| l.trim_start().strip_prefix('"'))
                    .and_then(|l| l.strip_prefix(escaped.as_str()))
                    .is_some_and(|l| l.starts_with("\"]"));
            }
            !inside
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn configure(repo: &GitRepo) {
        let mut config = repo.repo.config().unwrap();
        config.set_str("user.name", "Me").unwrap();
        config.set_str("user.email", "me@example.com").unwrap();
        config.set_str("core.autocrlf", "false").unwrap();
        config.set_str("core.hooksPath", "no-hooks").unwrap();
    }

    fn commit(repo: &GitRepo, file: &str, text: &str) -> String {
        fs::write(repo.workdir().unwrap().join(file), text).unwrap();
        repo.commit_selected(text, &[], &[file.to_string()])
            .unwrap()
    }

    /// A repository `app`, and `lib` and `nested` to use as submodules.
    struct Fixture {
        dir: tempfile::TempDir,
        app: GitRepo,
        lib: GitRepo,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let make = |name: &str| {
                let repo = GitRepo::init(dir.path().join(name)).unwrap();
                configure(&repo);
                commit(&repo, "file.txt", "one");
                repo
            };
            let (app, lib) = (make("app"), make("lib"));
            Self { dir, app, lib }
        }

        fn url(&self, name: &str) -> String {
            self.dir
                .path()
                .join(name)
                .to_str()
                .unwrap()
                .replace('\\', "/")
        }

        fn add(&self) {
            self.app
                .add_submodule(&self.url("lib"), "libs/one", None)
                .unwrap();
        }

        fn commit_app(&self) {
            self.reopen()
                .commit_with_configured_identity("submodule")
                .unwrap();
        }

        fn only(&self) -> SubmoduleInfo {
            let mut list = self.reopen().submodules().unwrap();
            assert_eq!(list.len(), 1);
            list.remove(0)
        }

        fn reopen(&self) -> GitRepo {
            GitRepo::open(self.dir.path().join("app")).unwrap()
        }

        fn path(&self, path: &str) -> PathBuf {
            self.dir.path().join("app").join(path)
        }

        fn sub(&self) -> GitRepo {
            let repo = GitRepo::open(self.path("libs/one")).unwrap();
            configure(&repo);
            repo
        }

        fn staged(&self) -> Vec<String> {
            let status = self.reopen().status().unwrap();
            assert!(status.iter().all(|e| e.unstaged.is_none()), "{status:?}");
            status.into_iter().map(|e| e.path).collect()
        }
    }

    #[test]
    fn adds_and_removes() {
        let f = Fixture::new();
        let head = f.lib.head_id().unwrap().to_string();
        f.add();
        assert_eq!(f.staged(), [".gitmodules", "libs/one"]);
        assert_eq!(
            fs::read_to_string(f.path("libs/one/file.txt")).unwrap(),
            "one"
        );
        let info = f.only();
        assert_eq!(info.path, "libs/one");
        assert_eq!(info.url, Some(f.url("lib")));
        assert_eq!(info.state, SubmoduleState::Current);
        assert_eq!(info.commit_id.as_deref(), Some(head.as_str()));
        assert!(info.local.is_empty(), "{:?}", info.local);
        assert!(!info.url_changed);
        assert!(f
            .app
            .add_submodule(&f.url("lib"), "libs/one", None)
            .is_err());
        f.commit_app();

        f.reopen().remove_submodule("libs/one", false).unwrap();
        assert_eq!(f.staged(), [".gitmodules", "libs/one"]);
        assert!(!f.path("libs").exists() && !f.path(".gitmodules").exists());
        assert!(!f.path(".git/modules/libs/one").exists());
        assert!(f.reopen().submodules().unwrap().is_empty());
        let again = || f.reopen().add_submodule(&f.url("lib"), "libs/one", None);
        assert!(again().unwrap_err().to_string().contains("Commit"));
        f.reopen()
            .commit_with_configured_identity("remove")
            .unwrap();
        again().unwrap();
        assert_eq!(f.staged(), [".gitmodules", "libs/one"]);
    }

    #[test]
    fn a_failed_add_leaves_nothing_behind() {
        let f = Fixture::new();
        let add = |url: &str, path: &str, branch| f.reopen().add_submodule(url, path, branch);
        assert!(add(&f.url("missing"), "libs/one", None).is_err());
        let error = add(&f.url("lib"), "libs/one", Some("nope")).unwrap_err();
        assert!(error.to_string().contains("no branch nope"), "{error}");
        for path in ["", "..", "../x", "/x", ".git/x", "file.txt", "file.txt/x"] {
            assert!(add(&f.url("lib"), path, None).is_err(), "{path}");
        }
        assert!(f.staged().is_empty());
        assert!(!f.path("libs").exists() && !f.path(".gitmodules").exists());
        assert!(f.reopen().submodules().unwrap().is_empty());
        let config = fs::read_to_string(f.path(".git/config")).unwrap();
        assert!(!config.contains("url"), "{config}");
        f.add();
    }

    #[test]
    fn follows_a_branch() {
        let f = Fixture::new();
        f.lib.create_branch("dev", None).unwrap();
        f.lib.checkout_branch("dev").unwrap();
        let dev = commit(&f.lib, "file.txt", "dev");
        f.lib
            .repo
            .set_head_detached(f.lib.head_id().unwrap())
            .unwrap();
        f.app
            .add_submodule(&f.url("lib"), "libs/one", Some("dev"))
            .unwrap();
        let info = f.only();
        assert_eq!(info.branch.as_deref(), Some("dev"));
        assert_eq!(info.commit_id, Some(dev));
        assert_eq!(f.sub().current_branch_name().as_deref(), Some("dev"));
        assert_eq!(f.staged(), [".gitmodules", "libs/one"]);
    }

    #[test]
    fn updates_a_clone_with_nested_submodules() {
        let f = Fixture::new();
        let nested = GitRepo::init(f.dir.path().join("nested")).unwrap();
        configure(&nested);
        commit(&nested, "deep.txt", "deep");
        f.lib.add_submodule(&f.url("nested"), "deep", None).unwrap();
        f.lib.commit_with_configured_identity("nested").unwrap();
        f.add();
        assert!(f.path("libs/one/deep/deep.txt").exists());
        f.commit_app();

        let clone = f.dir.path().join("clone");
        let clone_repo = GitRepo::clone(&f.url("app"), &clone).unwrap();
        let info = clone_repo.submodules().unwrap().remove(0);
        assert_eq!(info.state, SubmoduleState::NotCloned);
        clone_repo.update_submodules(None).unwrap();
        assert!(clone.join("libs/one/deep/deep.txt").exists());
        let clone_repo = GitRepo::open(&clone).unwrap();
        let info = clone_repo.submodules().unwrap().remove(0);
        assert_eq!(info.state, SubmoduleState::Current);
        assert!(info.local.is_empty(), "{:?}", info.local);
        assert!(clone_repo.status().unwrap().is_empty());

        // The folder is gone but its repository isn't, as after switching
        // to a branch without it and back.
        fs::remove_dir_all(clone.join("libs/one")).unwrap();
        fs::create_dir_all(clone.join("libs/one")).unwrap();
        let clone_repo = GitRepo::open(&clone).unwrap();
        clone_repo.update_submodules(Some("libs/one")).unwrap();
        assert!(clone.join("libs/one/deep/deep.txt").exists());
        assert!(GitRepo::open(&clone).unwrap().status().unwrap().is_empty());
    }

    #[test]
    fn a_failed_clone_can_be_tried_again() {
        let f = Fixture::new();
        f.add();
        f.commit_app();
        let clone = f.dir.path().join("clone");
        let repo = GitRepo::clone(&f.url("app"), &clone).unwrap();
        fs::rename(f.dir.path().join("lib"), f.dir.path().join("away")).unwrap();
        assert!(repo.update_submodules(None).is_err());
        fs::rename(f.dir.path().join("away"), f.dir.path().join("lib")).unwrap();
        GitRepo::open(&clone)
            .unwrap()
            .update_submodules(None)
            .unwrap();
        assert!(clone.join("libs/one/file.txt").exists());
    }

    #[test]
    fn update_fetches_a_newer_commit_and_keeps_local_work() {
        let f = Fixture::new();
        f.add();
        f.commit_app();
        let clone = f.dir.path().join("clone");
        GitRepo::clone(&f.url("app"), &clone)
            .unwrap()
            .update_submodules(None)
            .unwrap();

        // `app` moves on to a newer commit.
        let newer = commit(&f.lib, "file.txt", "two");
        let sub = f.sub();
        sub.fetch_remote_for_branch("origin/x").unwrap();
        let id = git2::Oid::from_str(&newer).unwrap();
        let commit_there = sub.repo.find_object(id, None).unwrap();
        sub.repo.checkout_tree(&commit_there, None).unwrap();
        sub.repo.set_head_detached(id).unwrap();
        assert_eq!(f.only().state, SubmoduleState::Moved);
        f.reopen().stage("libs/one").unwrap();
        f.reopen().commit_with_configured_identity("newer").unwrap();

        let repo = GitRepo::open(&clone).unwrap();
        let branch = repo.current_branch_name().unwrap();
        repo.update_branch(&branch).unwrap();
        let repo = GitRepo::open(&clone).unwrap();
        assert_eq!(repo.submodules().unwrap()[0].state, SubmoduleState::Moved);
        repo.update_submodules(None).unwrap();
        assert_eq!(
            fs::read_to_string(clone.join("libs/one/file.txt")).unwrap(),
            "two"
        );

        // A commit on no branch would be lost.
        let sub = GitRepo::open(clone.join("libs/one")).unwrap();
        configure(&sub);
        commit(&sub, "file.txt", "mine");
        let repo = GitRepo::open(&clone).unwrap();
        assert_eq!(repo.submodules().unwrap()[0].local.unpushed_commits, 1);
        let error = repo.update_submodules(Some("libs/one")).unwrap_err();
        assert!(error.to_string().contains("on no branch"), "{error}");
        sub.create_branch("mine", None).unwrap();
        repo.update_submodules(Some("libs/one")).unwrap();
        assert_eq!(repo.submodules().unwrap()[0].local.unpushed_commits, 1);
        assert!(repo.remove_submodule("libs/one", false).is_err());
        repo.remove_submodule("libs/one", true).unwrap();
        assert!(!clone.join("libs").exists());
    }

    #[test]
    fn removing_asks_about_changes_first() {
        let f = Fixture::new();
        f.add();
        f.commit_app();
        fs::write(f.path("libs/one/new.txt"), "new").unwrap();
        assert_eq!(f.only().local.changed_files, 1);
        assert!(f.reopen().remove_submodule("libs/one", false).is_err());
        assert!(f.path("libs/one/new.txt").exists());
    }

    #[test]
    fn changes_the_address_and_syncs() {
        let f = Fixture::new();
        f.add();
        f.commit_app();
        let other = f.url("other");
        f.reopen()
            .set_submodule("libs/one", &other, Some("dev"))
            .unwrap();
        let info = f.only();
        assert_eq!((info.url, info.url_changed), (Some(other.clone()), false));
        assert_eq!(info.branch.as_deref(), Some("dev"));
        let origin = f.sub().remotes().unwrap().remove(0).url;
        assert_eq!(origin, other);

        // Someone else changed it.
        f.reopen()
            .write_gitmodules("libs/one", "url", Some(&f.url("lib")))
            .unwrap();
        assert!(f.only().url_changed);
        f.reopen().sync_submodule("libs/one").unwrap();
        assert!(!f.only().url_changed);
        assert_eq!(f.sub().remotes().unwrap()[0].url, f.url("lib"));

        f.reopen()
            .set_submodule("libs/one", &f.url("lib"), None)
            .unwrap();
        assert_eq!(f.only().branch, None);
    }

    #[test]
    fn a_hostile_gitmodules_reaches_nothing_outside() {
        let f = Fixture::new();
        f.add();
        let text = fs::read_to_string(f.path(".gitmodules")).unwrap();
        for bad in ["../../lib", "../lib"] {
            fs::write(f.path(".gitmodules"), text.replace("libs/one", bad)).unwrap();
            f.reopen().stage(GITMODULES).unwrap();
            let _ = f.reopen().remove_submodule(bad, true);
            let _ = f.reopen().update_submodules(None);
            assert!(f.dir.path().join("lib/.git").exists());
        }
    }

    /// Made and checked by git itself, where it is installed.
    #[test]
    fn works_with_git() {
        let f = Fixture::new();
        let git = |args: &[&str]| {
            let output = std::process::Command::new("git")
                .args(["-c", "safe.directory=*", "-c", "protocol.file.allow=always"])
                .args(args)
                .current_dir(f.path(""))
                .output()
                .ok()?;
            assert!(
                output.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            Some(String::from_utf8(output.stdout).unwrap())
        };
        let url = f.url("lib");
        // A name that isn't the path.
        let add = ["submodule", "add", "--name", "the lib", &url, "libs/one"];
        if git(&add).is_none() {
            return;
        }
        f.commit_app();
        let info = f.only();
        assert_eq!(
            (info.name.as_str(), info.path.as_str()),
            ("the lib", "libs/one")
        );
        assert_eq!(info.state, SubmoduleState::Current);

        fs::remove_dir_all(f.path("libs/one")).unwrap();
        fs::create_dir_all(f.path("libs/one")).unwrap();
        f.reopen().update_submodules(None).unwrap();
        let status = git(&["submodule", "status"]).unwrap();
        assert!(status.starts_with(' '), "{status}");

        f.reopen().remove_submodule("the lib", false).unwrap();
        assert!(!f.path(".git/modules/the lib").exists());
        assert_eq!(git(&["submodule", "status"]).unwrap(), "");
        f.commit_app();

        f.reopen().add_submodule(&url, "libs/two", None).unwrap();
        f.commit_app();
        let status = git(&["submodule", "status"]).unwrap();
        assert!(status.starts_with(' ') && status.contains("libs/two"));
        assert_eq!(git(&["status", "--porcelain"]).unwrap(), "");
    }

    #[test]
    fn removes_only_the_named_section() {
        let text = "# mine\n[submodule \"a\"]\n\tpath = a\n[submodule \"a/b\"]\n\tpath = b\n";
        assert_eq!(
            without_section(text, "a"),
            "# mine\n[submodule \"a/b\"]\n\tpath = b\n"
        );
        assert_eq!(
            without_section(text, "a/b"),
            "# mine\n[submodule \"a\"]\n\tpath = a\n"
        );
        assert_eq!(without_section(text, "c"), text);
    }
}
