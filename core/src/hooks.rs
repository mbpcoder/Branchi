//! Git hooks: managing the scripts, and running them around commits, merges
//! and pushes. libgit2 never runs hooks, so this does what `git` would.

use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{bail, Context, Result};
use serde::Serialize;

use crate::git::GitRepo;

/// The hooks git runs on a user's own machine.
const KNOWN: [&str; 16] = [
    "pre-commit",
    "prepare-commit-msg",
    "commit-msg",
    "post-commit",
    "pre-merge-commit",
    "pre-push",
    "pre-rebase",
    "post-checkout",
    "post-merge",
    "post-rewrite",
    "applypatch-msg",
    "pre-applypatch",
    "post-applypatch",
    "pre-auto-gc",
    "post-index-change",
    "reference-transaction",
];

/// The first ones of [`KNOWN`], which Branchi runs too.
const RUN_HERE: usize = 6;

/// Added to a hook's file name to turn it off. Clearing the executable bit,
/// git's own way, doesn't exist on Windows.
const DISABLED: &str = ".disabled";

/// The end of a hook's output that is kept.
const MAX_OUTPUT: usize = 64 * 1024;

#[derive(Debug, Clone, Serialize)]
pub struct HookInfo {
    pub name: String,
    pub enabled: bool,
    /// Whether Branchi runs it, or only `git` itself.
    pub runs_here: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct HooksInfo {
    /// The folder git takes hooks from.
    pub folder: String,
    /// It was set with `core.hooksPath`, e.g. by Husky.
    pub custom_folder: bool,
    pub hooks: Vec<HookInfo>,
    /// Hooks that could be added.
    pub available: Vec<HookInfo>,
}

/// A hook refused what was about to happen, or could not be run.
#[derive(Debug, Clone, Serialize)]
pub struct HookFailed {
    pub name: String,
    pub output: String,
}

impl std::fmt::Display for HookFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "The {} hook failed.", self.name)?;
        if !self.output.is_empty() {
            write!(f, "\n{}", self.output)?;
        }
        Ok(())
    }
}

impl std::error::Error for HookFailed {}

/// Index entries by path.
type Entries = HashMap<Vec<u8>, git2::IndexEntry>;

impl GitRepo {
    /// Commits, merges and pushes made with this skip the hooks, like
    /// git's `--no-verify`.
    pub fn without_hooks(mut self, skip: bool) -> Self {
        self.skip_hooks = skip;
        self
    }

    /// Where hooks run: the top folder.
    fn hooks_cwd(&self) -> &Path {
        self.repo.workdir().unwrap_or_else(|| self.repo.path())
    }

    /// The folder hooks are in, and whether `core.hooksPath` chose it.
    fn hooks_folder(&self) -> Result<(PathBuf, bool)> {
        match self.repo.config()?.get_path("core.hooksPath") {
            Ok(path) if !path.as_os_str().is_empty() => Ok((self.hooks_cwd().join(path), true)),
            _ => Ok((self.repo.commondir().join("hooks"), false)),
        }
    }

    pub fn hooks(&self) -> Result<HooksInfo> {
        let (folder, custom_folder) = self.hooks_folder()?;
        let mut hooks = Vec::new();
        let mut available = Vec::new();
        for (i, name) in KNOWN.iter().enumerate() {
            let found = find(&folder, name);
            let info = HookInfo {
                name: name.to_string(),
                enabled: found.as_ref().is_some_and(|(_, enabled)| *enabled),
                runs_here: i < RUN_HERE,
            };
            if found.is_some() {
                hooks.push(info);
            } else {
                available.push(info);
            }
        }
        Ok(HooksInfo {
            folder: folder.to_string_lossy().into_owned(),
            custom_folder,
            hooks,
            available,
        })
    }

    fn existing_hook(&self, name: &str) -> Result<(PathBuf, bool)> {
        check_name(name)?;
        find(&self.hooks_folder()?.0, name)
            .with_context(|| format!("There is no {name} hook any more."))
    }

    pub fn read_hook(&self, name: &str) -> Result<String> {
        let bytes = fs::read(self.existing_hook(name)?.0)?;
        String::from_utf8(bytes)
            .ok()
            .filter(|text| !text.contains('\0'))
            .with_context(|| format!("The {name} hook is a program, not a script."))
    }

    /// Writes hook `name`. A new one is enabled; an existing one stays as
    /// it is.
    pub fn save_hook(&self, name: &str, text: &str) -> Result<()> {
        check_name(name)?;
        let folder = self.hooks_folder()?.0;
        let (path, enabled) = find(&folder, name).unwrap_or_else(|| (folder.join(name), true));
        fs::create_dir_all(&folder)
            .with_context(|| format!("cannot create {}", folder.display()))?;
        // A carriage return would end up in the interpreter's name.
        fs::write(&path, text.replace("\r\n", "\n"))
            .with_context(|| format!("cannot write {}", path.display()))?;
        if enabled {
            make_executable(&path)?;
        }
        Ok(())
    }

    pub fn enable_hook(&self, name: &str, enabled: bool) -> Result<()> {
        let (path, was_enabled) = self.existing_hook(name)?;
        if enabled == was_enabled {
            return Ok(());
        }
        let folder = self.hooks_folder()?.0;
        let target = match enabled {
            true => folder.join(name),
            false => folder.join(format!("{name}{DISABLED}")),
        };
        if target != path {
            if fs::symlink_metadata(&target).is_ok() {
                bail!("{} already exists.", target.display());
            }
            fs::rename(&path, &target)?;
        }
        if enabled {
            make_executable(&target)?;
        }
        Ok(())
    }

    pub fn delete_hook(&self, name: &str) -> Result<()> {
        let path = self.existing_hook(name)?.0;
        fs::remove_file(&path).with_context(|| format!("cannot delete {}", path.display()))
    }

    /// The enabled hook `name`, unless hooks are skipped.
    fn hook_to_run(&self, name: &str) -> Option<PathBuf> {
        if self.skip_hooks {
            return None;
        }
        let (path, enabled) = find(&self.hooks_folder().ok()?.0, name)?;
        enabled.then_some(path)
    }

    /// Runs hook `name`, if there is one, with `index` as git's index and
    /// `input` on its standard input.
    fn run_hook(
        &self,
        name: &str,
        args: &[&str],
        index: Option<&Path>,
        input: Option<&str>,
    ) -> Result<()> {
        let Some(hook) = self.hook_to_run(name) else {
            return Ok(());
        };
        let failed = |output: String| HookFailed {
            name: name.to_string(),
            output,
        };
        // A file, not pipes: it keeps both streams in order and doesn't wait
        // for programs the hook leaves running.
        let log = TempFile::new(self.repo.path(), "hook-output");
        let mut out = OpenOptions::new()
            .create_new(true)
            .append(true)
            .open(&log.0)?;
        let mut child = spawn(&hook, |command| {
            command
                .args(args)
                .current_dir(self.hooks_cwd())
                .env("GIT_EDITOR", ":")
                .stdin(if input.is_some() {
                    Stdio::piped()
                } else {
                    Stdio::null()
                })
                .stdout(out.try_clone()?)
                .stderr(out.try_clone()?);
            for inherited in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX"] {
                command.env_remove(inherited);
            }
            if let Some(index) = index {
                command.env("GIT_INDEX_FILE", index);
            }
            if let Some(path) = login_path() {
                command.env("PATH", path);
            }
            Ok(())
        })
        .map_err(|e| failed(format!("{}: {e}", hook.display())))?;
        if let (Some(input), Some(mut stdin)) = (input, child.stdin.take()) {
            // The hook may not read it.
            let _ = stdin.write_all(input.as_bytes());
        }
        let status = child.wait()?;
        let _ = out.flush();
        if status.success() {
            return Ok(());
        }
        Err(failed(clean_output(&fs::read(&log.0).unwrap_or_default())).into())
    }

    /// Runs the hooks that come before a commit: `first` (`pre-commit` or
    /// `pre-merge-commit`), `prepare-commit-msg` with `source` and
    /// `commit-msg`. The commit is to hold `tree`; `index` is the
    /// repository's index with what the commit stages, not saved yet.
    ///
    /// Returns the tree and message to commit, as the hooks left them, and
    /// updates `index` with what they staged; the caller saves it. The hooks
    /// see their own index, so nothing changes when one of them fails.
    pub(crate) fn before_commit(
        &self,
        first: &str,
        source: &[&str],
        index: &mut git2::Index,
        tree: git2::Oid,
        message: &str,
    ) -> Result<(git2::Oid, String)> {
        let unchanged = (tree, message.to_string());
        if ![first, "prepare-commit-msg", "commit-msg"]
            .iter()
            .any(|name| self.hook_to_run(name).is_some())
        {
            return Ok(unchanged);
        }

        let planned = entries(index);
        let mut saved = git2::Index::open(index.path().context("the index has no file")?)?;
        saved.read(true)?;
        let saved = entries(&saved);

        let file = TempFile::new(self.repo.path(), "hook-index");
        let mut selected = git2::Index::new()?;
        selected.read_tree(&self.repo.find_tree(tree)?)?;
        let mut hook_index = git2::Index::open(&file.0)?;
        for entry in selected.iter() {
            // The one in the index also knows the file's size and time.
            let known = planned.get(&entry.path).filter(|e| same(e, &entry));
            hook_index.add(known.unwrap_or(&entry))?;
        }
        hook_index.write()?;
        let before = entries(&hook_index);

        self.run_hook(first, &[], Some(&file.0), None)?;
        let message = self.message_hooks(source, message, &file.0)?;

        hook_index.read(true)?;
        if hook_index.has_conflicts() {
            bail!("Resolve all conflicts before committing.");
        }
        let after = entries(&hook_index);

        // The index may have changed on disk while the hooks ran.
        index.read(true)?;
        apply(index, &changes(&saved, &planned), |_| true)?;
        let now = entries(index);
        apply(index, &changes(&before, &after), |path| {
            same_option(now.get(path), before.get(path))
        })?;
        Ok((hook_index.write_tree_to(&self.repo)?, message))
    }

    fn message_hooks(&self, source: &[&str], message: &str, index: &Path) -> Result<String> {
        if self.hook_to_run("prepare-commit-msg").is_none()
            && self.hook_to_run("commit-msg").is_none()
        {
            return Ok(message.to_string());
        }
        let file = self.repo.path().join("COMMIT_EDITMSG");
        let written = format!("{}\n", message.trim_end());
        fs::write(&file, &written)?;
        let name = file.to_string_lossy();
        let args: Vec<&str> = std::iter::once(&*name)
            .chain(source.iter().copied())
            .collect();
        self.run_hook("prepare-commit-msg", &args, Some(index), None)?;
        self.run_hook("commit-msg", &args[..1], Some(index), None)?;
        let edited = fs::read(&file)?;
        if edited == written.as_bytes() {
            return Ok(message.to_string());
        }
        let edited = git2::message_prettify(String::from_utf8_lossy(&edited).as_ref(), None)?;
        if edited.is_empty() {
            bail!("A hook left the commit message empty.");
        }
        Ok(edited)
    }

    /// Runs `post-commit`, which can't undo anything any more.
    pub(crate) fn after_commit(&self) {
        if let Err(e) = self.run_hook("post-commit", &[], None, None) {
            log::warn!("{e}");
        }
    }

    /// Runs `pre-push` for pushing `refname` to the same name on
    /// `remote_name`.
    pub(crate) fn before_push(&self, remote_name: &str, refname: &str) -> Result<()> {
        let local = self.repo.refname_to_id(refname)?;
        // Also without its hook, or the files would be missing there.
        self.lfs_upload(remote_name, refname, local)?;
        let Some(hook) = self.hook_to_run("pre-push") else {
            return Ok(());
        };
        if fs::read_to_string(hook).is_ok_and(|text| crate::lfs::is_lfs_hook(&text)) {
            return Ok(());
        }
        // Asked for in a connection of its own: a server may not wait until
        // the hook is done.
        let there = self
            .remote_ref(remote_name, refname)?
            .unwrap_or_else(git2::Oid::zero);
        let remote = self.repo.find_remote(remote_name)?;
        let url = remote.pushurl().or(remote.url()).unwrap_or(remote_name);
        self.run_hook(
            "pre-push",
            &[remote_name, url],
            None,
            Some(&format!("{refname} {local} {refname} {there}\n")),
        )
    }
}

fn check_name(name: &str) -> Result<()> {
    if !KNOWN.contains(&name) {
        bail!("Unknown hook: {name}");
    }
    Ok(())
}

/// The file of hook `name`, on or off.
fn find(folder: &Path, name: &str) -> Option<(PathBuf, bool)> {
    let path = folder.join(name);
    if path.is_file() {
        let enabled = is_executable(&path);
        return Some((path, enabled));
    }
    let path = folder.join(format!("{name}{DISABLED}"));
    path.is_file().then_some((path, false))
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    fs::metadata(path).is_ok_and(|m| m.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(_path: &Path) -> bool {
    true
}

#[cfg(unix)]
fn make_executable(path: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let mut permissions = fs::metadata(path)?.permissions();
    // For whoever may read it.
    let mode = permissions.mode();
    permissions.set_mode(mode | 0o100 | ((mode & 0o444) >> 2));
    fs::set_permissions(path, permissions)?;
    Ok(())
}

#[cfg(not(unix))]
fn make_executable(_path: &Path) -> Result<()> {
    Ok(())
}

/// Starts `hook`, after `setup` has filled in the command.
#[cfg(not(windows))]
fn spawn(
    hook: &Path,
    setup: impl Fn(&mut Command) -> std::io::Result<()>,
) -> std::io::Result<std::process::Child> {
    for attempt in 0.. {
        let mut command = Command::new(hook);
        setup(&mut command)?;
        match command.spawn() {
            // Still open somewhere that just wrote it.
            Err(e) if e.kind() == ErrorKind::ExecutableFileBusy && attempt < 20 => {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            // No `#!` line (ENOEXEC): a shell script, as for git.
            Err(e) if e.raw_os_error() == Some(8) => break,
            result => return result,
        }
    }
    let mut command = Command::new("/bin/sh");
    command.arg(hook);
    setup(&mut command)?;
    command.spawn()
}

/// Windows can't run scripts itself, so this uses the shell that comes with
/// Git for Windows, as git does.
#[cfg(windows)]
fn spawn(
    hook: &Path,
    setup: impl Fn(&mut Command) -> std::io::Result<()>,
) -> std::io::Result<std::process::Child> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let shell = git_shell().ok_or_else(|| {
        std::io::Error::new(
            ErrorKind::NotFound,
            "running hooks needs the shell of Git for Windows, which was not found",
        )
    })?;
    let mut command = Command::new(shell);
    let path = hook.to_string_lossy().replace('\\', "/");
    if fs::read(hook)?.starts_with(b"#!") {
        // The shell picks the program named there.
        command.args(["-c", "exec \"$0\" \"$@\""]);
    }
    command.arg(path).creation_flags(CREATE_NO_WINDOW);
    setup(&mut command)?;
    command.spawn()
}

#[cfg(windows)]
pub(crate) fn git_shell() -> Option<PathBuf> {
    let env = |name: &str| std::env::var_os(name).map(PathBuf::from);
    // `git.exe` is in `cmd`, `bin` or `mingw64/bin` of its folder.
    let from_path = std::env::var_os("PATH").into_iter().flat_map(|path| {
        std::env::split_paths(&path)
            .filter(|folder| folder.join("git.exe").is_file())
            .flat_map(|folder| {
                folder
                    .ancestors()
                    .skip(1)
                    .take(2)
                    .map(Path::to_path_buf)
                    .collect::<Vec<_>>()
            })
            .collect::<Vec<_>>()
    });
    from_path
        .chain(env("ProgramFiles").map(|p| p.join("Git")))
        .chain(env("ProgramW6432").map(|p| p.join("Git")))
        .chain(env("LOCALAPPDATA").map(|p| p.join("Programs").join("Git")))
        .map(|git| git.join("bin").join("sh.exe"))
        .find(|shell| shell.is_file())
}

/// `PATH` as in the user's terminal. Apps started from the Finder get a bare
/// one, without the tools (`node`, `php`, …) hooks call.
#[cfg(target_os = "macos")]
pub(crate) fn login_path() -> Option<&'static str> {
    use std::sync::OnceLock;
    use std::time::{Duration, Instant};
    static PATH: OnceLock<Option<String>> = OnceLock::new();
    PATH.get_or_init(|| {
        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".to_string());
        let file = TempFile::new(&std::env::temp_dir(), "path");
        let mut child = Command::new(shell)
            .args(["-l", "-i", "-c", "/usr/bin/env"])
            .stdin(Stdio::null())
            .stdout(fs::File::create(&file.0).ok()?)
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let end = Instant::now() + Duration::from_secs(5);
        while child.try_wait().ok()?.is_none() {
            if Instant::now() > end {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let env = String::from_utf8_lossy(&fs::read(&file.0).ok()?).into_owned();
        env.lines()
            .rev()
            .find_map(|line| line.strip_prefix("PATH="))
            .map(str::to_string)
    })
    .as_deref()
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn login_path() -> Option<&'static str> {
    None
}

/// The end of `output` as text, without color codes.
fn clean_output(output: &[u8]) -> String {
    let start = output.len().saturating_sub(MAX_OUTPUT);
    let text = String::from_utf8_lossy(&output[start..]);
    let mut clean = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' && chars.peek() == Some(&'[') {
            chars.next();
            // Parameters, then one letter.
            while chars.next().is_some_and(|c| !('@'..='~').contains(&c)) {}
        } else if c == '\n' || c == '\t' || !c.is_control() {
            clean.push(c);
        }
    }
    clean.trim().to_string()
}

/// A file name of our own, deleted when dropped.
struct TempFile(PathBuf);

impl TempFile {
    fn new(folder: &Path, what: &str) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let file = folder.join(format!("branchi-{what}-{}-{n}", std::process::id()));
        // Left behind by a crash.
        let _ = fs::remove_file(&file);
        Self(file)
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn entries(index: &git2::Index) -> Entries {
    index.iter().map(|e| (e.path.clone(), e)).collect()
}

fn same(a: &git2::IndexEntry, b: &git2::IndexEntry) -> bool {
    a.id == b.id && a.mode == b.mode
}

fn same_option(a: Option<&git2::IndexEntry>, b: Option<&git2::IndexEntry>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => same(a, b),
        (None, None) => true,
        _ => false,
    }
}

/// What to set (or with `None`, remove) to get from `old` to `new`.
fn changes<'a>(
    old: &'a Entries,
    new: &'a Entries,
) -> Vec<(&'a [u8], Option<&'a git2::IndexEntry>)> {
    // Removals first: a folder may take the place of a file.
    let removed = old
        .keys()
        .filter(|path| !new.contains_key(*path))
        .map(|path| (path.as_slice(), None));
    let set = new
        .iter()
        .filter(|(path, entry)| !same_option(old.get(*path), Some(entry)))
        .map(|(path, entry)| (path.as_slice(), Some(entry)));
    removed.chain(set).collect()
}

fn apply(
    index: &mut git2::Index,
    changes: &[(&[u8], Option<&git2::IndexEntry>)],
    wanted: impl Fn(&[u8]) -> bool,
) -> Result<()> {
    for (path, entry) in changes.iter().filter(|(path, _)| wanted(path)) {
        match entry {
            Some(entry) => index.add(entry)?,
            None => {
                let path = Path::new(std::str::from_utf8(path)?);
                if index.get_path(path, 0).is_some() {
                    index.remove(path, 0)?;
                }
            }
        }
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::merge::MergeMode;
    use crate::rewrite::AmendOptions;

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
            // Not the machine's own hooks.
            config.set_str("core.hooksPath", "hooks-here").unwrap();
            let fixture = Self { dir, repo };
            fixture.write("a.txt", "one\n");
            fixture.write("b.txt", "one\n");
            fixture.write(".gitignore", "hooks-here\nlog\n");
            fixture.commit(&["a.txt", "b.txt", ".gitignore"]).unwrap();
            fixture
        }

        fn write(&self, name: &str, text: &str) {
            fs::write(self.dir.path().join(name), text).unwrap();
        }

        fn read(&self, name: &str) -> String {
            fs::read_to_string(self.dir.path().join(name)).unwrap()
        }

        fn hook(&self, name: &str, script: &str) {
            self.repo
                .save_hook(name, &format!("#!/bin/sh\n{script}\n"))
                .unwrap();
        }

        fn commit(&self, files: &[&str]) -> Result<String> {
            let files: Vec<String> = files.iter().map(|f| f.to_string()).collect();
            self.repo.commit_selected("message", &[], &files)
        }

        fn head(&self) -> git2::Commit<'_> {
            self.repo.repo.head().unwrap().peel_to_commit().unwrap()
        }

        fn committed(&self, name: &str) -> String {
            let entry = self.head().tree().unwrap().get_name(name).unwrap().id();
            let blob = self.repo.repo.find_blob(entry).unwrap();
            String::from_utf8(blob.content().to_vec()).unwrap()
        }

        /// `path staged unstaged`, of changed files.
        fn status(&self) -> Vec<String> {
            let mut list: Vec<String> = GitRepo::open(self.dir.path())
                .unwrap()
                .status()
                .unwrap()
                .iter()
                .map(|e| format!("{} {} {}", e.path, e.staged.is_some(), e.unstaged.is_some()))
                .collect();
            list.sort();
            list
        }

        fn leftovers(&self) -> usize {
            fs::read_dir(self.repo.repo.path())
                .unwrap()
                .filter(|e| {
                    let name = e.as_ref().unwrap().file_name();
                    name.to_string_lossy().starts_with("branchi-")
                })
                .count()
        }
    }

    fn failed(result: Result<impl std::fmt::Debug>) -> HookFailed {
        result
            .unwrap_err()
            .downcast::<HookFailed>()
            .expect("a hook failure")
    }

    #[test]
    fn manages_hooks() {
        let f = Fixture::new();
        assert!(f.repo.hooks().unwrap().hooks.is_empty());
        f.repo
            .save_hook("pre-commit", "#!/bin/sh\r\nexit 1\r\n")
            .unwrap();
        assert_eq!(
            f.repo.read_hook("pre-commit").unwrap(),
            "#!/bin/sh\nexit 1\n"
        );

        let info = f.repo.hooks().unwrap();
        assert!(info.custom_folder && info.folder.ends_with("hooks-here"));
        assert_eq!(info.hooks.len(), 1);
        assert!(info.hooks[0].enabled && info.hooks[0].runs_here);
        assert!(info.available.iter().all(|h| h.name != "pre-commit"));

        f.repo.enable_hook("pre-commit", false).unwrap();
        assert!(!f.repo.hooks().unwrap().hooks[0].enabled);
        // Editing it doesn't turn it on.
        f.hook("pre-commit", "exit 2");
        assert!(!f.repo.hooks().unwrap().hooks[0].enabled);
        f.write("a.txt", "two\n");
        f.commit(&["a.txt"]).unwrap();

        f.repo.enable_hook("pre-commit", true).unwrap();
        f.write("a.txt", "three\n");
        failed(f.commit(&["a.txt"]));

        f.repo.delete_hook("pre-commit").unwrap();
        assert!(f.repo.hooks().unwrap().hooks.is_empty());
        assert!(f.repo.delete_hook("pre-commit").is_err());
        assert!(f.repo.save_hook("../config", "x").is_err());
    }

    #[test]
    fn a_hook_without_the_executable_bit_is_off() {
        use std::os::unix::fs::PermissionsExt;
        let f = Fixture::new();
        f.hook("pre-commit", "exit 1");
        let path = f.dir.path().join("hooks-here/pre-commit");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(!f.repo.hooks().unwrap().hooks[0].enabled);
        f.repo.enable_hook("pre-commit", true).unwrap();
        assert!(f.repo.hooks().unwrap().hooks[0].enabled);
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o755
        );
    }

    #[test]
    fn a_failing_hook_changes_nothing() {
        let f = Fixture::new();
        let head = f.head().id();
        f.hook(
            "pre-commit",
            "printf '\\033[31mbad\\033[0m\\n'; echo worse >&2; exit 3",
        );
        f.write("a.txt", "two\n");
        let error = failed(f.commit(&["a.txt"]));
        assert_eq!(error.name, "pre-commit");
        assert_eq!(error.output, "bad\nworse");
        assert_eq!(f.head().id(), head);
        assert_eq!(f.status(), ["a.txt false true"]);
        assert_eq!(f.leftovers(), 0);

        let repo = GitRepo::open(f.dir.path()).unwrap().without_hooks(true);
        repo.commit_selected("skipped", &[], &["a.txt".into()])
            .unwrap();
        assert_eq!(f.committed("a.txt"), "two\n");
    }

    #[test]
    fn a_script_without_an_interpreter_line_runs() {
        let f = Fixture::new();
        f.repo
            .save_hook("pre-commit", "echo plain; exit 1\n")
            .unwrap();
        f.write("a.txt", "two\n");
        assert_eq!(failed(f.commit(&["a.txt"])).output, "plain");
    }

    #[test]
    fn hooks_see_only_the_selected_files_and_can_change_them() {
        let f = Fixture::new();
        // Like a formatter that stages what it fixed.
        f.hook(
            "pre-commit",
            "git diff --cached --name-only > log\necho fixed >> a.txt\ngit add a.txt",
        );
        f.write("a.txt", "two\n");
        f.write("b.txt", "two\n");
        f.repo.stage("b.txt").unwrap();
        f.commit(&["a.txt"]).unwrap();
        assert_eq!(f.read("log"), "a.txt\n");
        assert_eq!(f.committed("a.txt"), "two\nfixed\n");
        assert_eq!(f.committed("b.txt"), "one\n");
        assert_eq!(f.status(), ["b.txt true false"]);
        assert_eq!(f.leftovers(), 0);
    }

    #[test]
    fn what_is_staged_while_a_hook_runs_stays_staged() {
        let f = Fixture::new();
        f.hook("pre-commit", "env -u GIT_INDEX_FILE git add b.txt");
        f.write("a.txt", "two\n");
        f.write("b.txt", "two\n");
        f.commit(&["a.txt"]).unwrap();
        assert_eq!(f.committed("b.txt"), "one\n");
        assert_eq!(f.status(), ["b.txt true false"]);
    }

    #[test]
    fn message_hooks_change_and_check_the_message() {
        let f = Fixture::new();
        f.hook(
            "prepare-commit-msg",
            "echo \"$2\" > log\necho \"T-1 $(cat \"$1\")\" > \"$1\"",
        );
        f.hook("post-commit", "echo done >> log; exit 1");
        f.write("a.txt", "two\n");
        f.commit(&["a.txt"]).unwrap();
        assert_eq!(f.head().message(), Some("T-1 message\n"));
        assert_eq!(f.read("log"), "message\ndone\n");

        f.hook("commit-msg", "grep -q FIX \"$1\"");
        f.write("a.txt", "three\n");
        assert_eq!(failed(f.commit(&["a.txt"])).name, "commit-msg");
    }

    #[test]
    fn amending_runs_hooks() {
        let f = Fixture::new();
        let options = AmendOptions {
            commit_id: f.head().id().to_string(),
            message: "new".into(),
            staged: vec![],
            worktree: vec![],
            skip_hooks: false,
        };
        f.hook("prepare-commit-msg", "echo \"$2 $3\" > log");
        f.hook("commit-msg", "exit 1");
        failed(f.repo.amend(&options));
        assert_eq!(f.read("log"), format!("commit {}\n", options.commit_id));
        f.repo.delete_hook("commit-msg").unwrap();
        f.repo.amend(&options).unwrap();
        assert_eq!(f.head().message(), Some("new"));
    }

    #[test]
    fn a_refused_merge_is_undone() {
        let f = Fixture::new();
        let main = f.repo.current_branch_name().unwrap();
        f.repo.create_branch("other", None).unwrap();
        f.repo.checkout_branch("other").unwrap();
        f.write("a.txt", "other\n");
        f.commit(&["a.txt"]).unwrap();
        f.repo.checkout_branch(&main).unwrap();
        let head = f.head().id();

        for (hook, mode) in [
            ("pre-merge-commit", MergeMode::NoFastForward),
            ("pre-commit", MergeMode::Squash),
        ] {
            f.hook(hook, "exit 1");
            assert_eq!(failed(f.repo.merge("other", mode, "Merge")).name, hook);
            assert!(f.repo.merge_state().unwrap().is_none());
            assert_eq!(f.head().id(), head);
            assert!(f.status().is_empty());
            f.repo.delete_hook(hook).unwrap();
        }
        f.repo
            .merge("other", MergeMode::NoFastForward, "Merge")
            .unwrap();
        assert_eq!(f.head().parent_count(), 2);
    }

    #[test]
    fn pre_push_gets_what_is_pushed() {
        let f = Fixture::new();
        let server_dir = tempfile::tempdir().unwrap();
        let server = git2::Repository::init_bare(server_dir.path()).unwrap();
        let url = server_dir.path().to_str().unwrap();
        f.repo.add_remote("origin", url).unwrap();
        let branch = f.repo.current_branch_name().unwrap();
        let refname = format!("refs/heads/{branch}");
        let first = f.head().id();

        f.hook("pre-push", "echo \"$1 $2 $(cat)\" > log; exit 1");
        failed(f.repo.push(&branch, None));
        let zero = git2::Oid::zero();
        assert_eq!(
            f.read("log"),
            format!("origin {url} {refname} {first} {refname} {zero}\n")
        );
        assert!(server.find_reference(&refname).is_err());

        f.hook("pre-push", "echo \"$(cat)\" > log");
        f.repo.push(&branch, None).unwrap();
        assert!(server.find_reference(&refname).is_ok());
        f.write("a.txt", "two\n");
        let second = f.commit(&["a.txt"]).unwrap();
        f.repo.push(&branch, None).unwrap();
        assert_eq!(
            f.read("log"),
            format!("{refname} {second} {refname} {first}\n")
        );
    }
}
