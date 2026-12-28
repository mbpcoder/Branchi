//! Git LFS: large files are kept outside the repository, which only holds a
//! small pointer to each.
//!
//! libgit2 doesn't run the programs git has for this (`filter.lfs.*`), so a
//! filter registered here takes their place wherever it reads or writes files:
//!
//! - Content on disk becomes a pointer. That alone needs no program, so
//!   comparing files is quick. Only [`storing`] keeps the content as well,
//!   with `git lfs clean`: whatever adds files to an index has to use it.
//! - A pointer becomes the content if that is on this computer. Otherwise the
//!   pointer is written, for [`GitRepo::lfs_download`] to replace.
//!
//! Transfers are left to `git lfs`.

use crate::credentials::{git, git_is_installed, split_url, use_proxy};
use crate::git::{configured_proxy, optional, GitRepo, Proxy};
use crate::ssh;
use anyhow::{bail, Context, Result};
use git2::Oid;
use libgit2_sys as raw;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::cell::Cell;
use std::collections::{BTreeSet, HashMap};
use std::ffi::{c_char, c_int, c_uint, c_void, CStr, CString};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, Once};
use std::time::{Duration, SystemTime};

/// Pointers are smaller than this by definition.
const MAX_POINTER: usize = 1024;

const NOT_INSTALLED: &str =
    "Git LFS isn't installed. Get it from https://git-lfs.com and try again.";

/// What is known about a large file from its pointer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Pointer {
    /// SHA-256 of the content, in hex.
    pub oid: String,
    pub size: u64,
    /// The content was changed by an extension (`lfs.extension.*`), which
    /// only `git lfs` can undo.
    extended: bool,
}

impl Pointer {
    pub(crate) fn parse(content: &[u8]) -> Option<Self> {
        if content.len() >= MAX_POINTER {
            return None;
        }
        let text = std::str::from_utf8(content).ok()?;
        let mut lines = text.lines();
        let version = lines.next()?.strip_prefix("version ")?;
        if !version.starts_with("https://git-lfs.github.com/spec/")
            && !version.starts_with("http://git-media.io/v/")
            && !version.starts_with("https://hawser.github.com/spec/")
        {
            return None;
        }
        let (mut oid, mut size, mut extended) = (None, None, false);
        for line in lines {
            match line.split_once(' ')? {
                // It becomes part of a path.
                ("oid", value) => {
                    let value = value.strip_prefix("sha256:")?;
                    let hex = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
                    if value.len() != 64 || !value.bytes().all(hex) {
                        return None;
                    }
                    oid = Some(value.to_string());
                }
                ("size", value) => size = value.parse().ok(),
                (key, _) => extended |= key.starts_with("ext-"),
            }
        }
        Some(Self {
            oid: oid?,
            size: size?,
            extended,
        })
    }

    fn text(&self) -> String {
        format!(
            "version https://git-lfs.github.com/spec/v1\noid sha256:{}\nsize {}\n",
            self.oid, self.size
        )
    }

    /// Where its content is kept in `store`, if it's there.
    fn find(&self, store: &Path) -> Option<PathBuf> {
        if self.extended {
            return None;
        }
        let path = store
            .join("objects")
            .join(&self.oid[..2])
            .join(&self.oid[2..4])
            .join(&self.oid);
        let info = fs::metadata(&path).ok()?;
        (info.is_file() && info.len() == self.size).then_some(path)
    }
}

/// The folder with the contents: `lfs` in the repository, or `lfs.storage`.
fn store_of(common: &Path, config: Option<&git2::Config>) -> PathBuf {
    let set = config.and_then(|config| config.get_path("lfs.storage").ok());
    common.join(set.unwrap_or_else(|| "lfs".into()))
}

fn has_extensions(config: Option<&git2::Config>) -> bool {
    let entries = config.and_then(|config| config.entries(Some("^lfs\\.extension\\.")).ok());
    entries.is_some_and(|mut entries| entries.next().is_some())
}

// ---- The filter ----

thread_local! {
    static STORING: Cell<bool> = const { Cell::new(false) };
}

/// While this is held, the filter keeps the content of the files it turns
/// into pointers, as they are about to be committed.
pub(crate) struct Storing(bool);

pub(crate) fn storing() -> Storing {
    Storing(STORING.replace(true))
}

impl Drop for Storing {
    fn drop(&mut self) {
        STORING.set(self.0);
    }
}

/// `git_filter` of `git2/sys/filter.h`, which `libgit2-sys` leaves out.
#[repr(C)]
struct Filter {
    version: c_uint,
    attributes: *const c_char,
    initialize: Option<extern "C" fn(*mut Filter) -> c_int>,
    shutdown: Option<extern "C" fn(*mut Filter)>,
    check: Option<
        extern "C" fn(*mut Filter, *mut *mut c_void, *const Source, *const *const c_char) -> c_int,
    >,
    /// Deprecated.
    apply: *const c_void,
    stream: Option<
        extern "C" fn(
            *mut *mut raw::git_writestream,
            *mut Filter,
            *mut *mut c_void,
            *const Source,
            *mut raw::git_writestream,
        ) -> c_int,
    >,
    cleanup: Option<extern "C" fn(*mut Filter, *mut c_void)>,
}

/// `git_filter_source`
#[repr(C)]
struct Source {
    _private: [u8; 0],
}

/// `GIT_FILTER_TO_WORKTREE`
const TO_WORKTREE: c_int = 0;
/// `GIT_FILTER_DRIVER_PRIORITY`
const PRIORITY: c_int = 200;

extern "C" {
    fn git_filter_register(name: *const c_char, filter: *mut Filter, priority: c_int) -> c_int;
    fn git_filter_source_repo(source: *const Source) -> *mut raw::git_repository;
    fn git_filter_source_path(source: *const Source) -> *const c_char;
    fn git_filter_source_mode(source: *const Source) -> c_int;
}

/// Has libgit2 use the filter, from the first repository on.
pub(crate) fn register() {
    static REGISTERED: Once = Once::new();
    REGISTERED.call_once(|| {
        raw::init();
        let filter = Box::leak(Box::new(Filter {
            version: 1,
            attributes: c"filter=lfs".as_ptr(),
            initialize: None,
            shutdown: None,
            check: None,
            apply: std::ptr::null(),
            stream: Some(open_stream),
            cleanup: None,
        }));
        // SAFETY: the name and the filter live as long as the program.
        let result = unsafe { git_filter_register(c"lfs".as_ptr(), filter, PRIORITY) };
        if result < 0 {
            log::error!("Git LFS can't be used: {}", git2::Error::last_error(result));
        }
    });
}

/// Gets the content of one file from libgit2, and passes on the other form
/// of it to `next` at the end.
#[repr(C)]
struct Stream {
    /// First, as libgit2 only knows this part.
    base: raw::git_writestream,
    next: *mut raw::git_writestream,
    job: Job,
}

struct Job {
    /// In the repository, with `/`.
    path: String,
    workdir: PathBuf,
    store: PathBuf,
    kind: Kind,
}

enum Kind {
    /// To the pointer.
    Clean {
        /// The start, as it may be a pointer already.
        start: Vec<u8>,
        size: u64,
        hash: Sha256,
        /// The file as it was before, and its pointer from then.
        seen: Option<(Stamp, Option<Pointer>)>,
        extensions: bool,
    },
    /// To the content. Once it's too long for a pointer, it's passed on.
    Smudge { start: Vec<u8>, passing: bool },
}

/// A file's size and time, by which a change is noticed.
#[derive(Clone, PartialEq, Eq)]
struct Stamp {
    size: u64,
    modified: SystemTime,
}

impl Stamp {
    /// `None` if it was changed so recently that another change may leave
    /// the same time.
    fn of(file: &Path) -> Option<Self> {
        let info = fs::metadata(file).ok()?;
        let modified = info.modified().ok()?;
        let age = SystemTime::now().duration_since(modified).ok()?;
        (age > Duration::from_secs(2)).then_some(Self {
            size: info.len(),
            modified,
        })
    }
}

/// The pointers of changed files, so that not each refresh hashes them.
static SEEN: Mutex<Option<HashMap<PathBuf, (Stamp, Pointer)>>> = Mutex::new(None);

fn seen<T>(run: impl FnOnce(&mut HashMap<PathBuf, (Stamp, Pointer)>) -> T) -> T {
    let mut seen = SEEN.lock().unwrap_or_else(|e| e.into_inner());
    run(seen.get_or_insert_default())
}

extern "C" fn open_stream(
    out: *mut *mut raw::git_writestream,
    _filter: *mut Filter,
    _payload: *mut *mut c_void,
    source: *const Source,
    next: *mut raw::git_writestream,
) -> c_int {
    guard(|| {
        // SAFETY: libgit2 passes valid pointers; the strings are copied.
        let (repo, path, mode) = unsafe {
            (
                git_filter_source_repo(source),
                CStr::from_ptr(git_filter_source_path(source)),
                git_filter_source_mode(source),
            )
        };
        let folder = |path: *const c_char| -> Result<PathBuf> {
            if path.is_null() {
                bail!("the repository has no files");
            }
            // SAFETY: not null, so a string of the repository.
            let path = unsafe { CStr::from_ptr(path) };
            Ok(PathBuf::from(path.to_str()?))
        };
        // SAFETY: `repo` is open during the call.
        let (common, workdir) = unsafe {
            (
                folder(raw::git_repository_commondir(repo))?,
                folder(raw::git_repository_workdir(repo))?,
            )
        };
        let config = open_config(repo);
        let path = path.to_str()?.to_string();
        let kind = if mode == TO_WORKTREE {
            Kind::Smudge {
                start: Vec::new(),
                passing: false,
            }
        } else {
            let file = workdir.join(&path);
            let stamp = Stamp::of(&file).filter(|_| !STORING.get());
            Kind::Clean {
                start: Vec::new(),
                size: 0,
                hash: Sha256::new(),
                seen: stamp.map(|stamp| {
                    let known = seen(|seen| seen.get(&file).cloned());
                    let known = known.filter(|(then, _)| *then == stamp);
                    (stamp, known.map(|(_, pointer)| pointer))
                }),
                extensions: has_extensions(config.as_ref()),
            }
        };
        let stream = Box::new(Stream {
            base: raw::git_writestream {
                write: Some(write_stream),
                close: Some(close_stream),
                free: Some(free_stream),
            },
            next,
            job: Job {
                store: store_of(&common, config.as_ref()),
                path,
                workdir,
                kind,
            },
        });
        // SAFETY: `free_stream` takes it back.
        unsafe { *out = Box::into_raw(stream).cast() };
        Ok(())
    })
}

/// The config of a repository of libgit2, which `git2` can't wrap itself.
fn open_config(repo: *mut raw::git_repository) -> Option<git2::Config> {
    // SAFETY: `repo` is open. Opened again by its path, for a config of its
    // own.
    let path = unsafe { CStr::from_ptr(raw::git_repository_path(repo)) };
    let repo = git2::Repository::open(path.to_str().ok()?).ok()?;
    repo.config().ok()
}

extern "C" fn write_stream(
    stream: *mut raw::git_writestream,
    data: *const c_char,
    len: usize,
) -> c_int {
    guard(|| {
        // SAFETY: made by `open_stream`, and `data` has `len` bytes.
        let stream = unsafe { &mut *stream.cast::<Stream>() };
        let data = match len {
            0 => &[],
            _ => unsafe { std::slice::from_raw_parts(data.cast::<u8>(), len) },
        };
        let mut next = Next(stream.next);
        match &mut stream.job.kind {
            Kind::Clean {
                start,
                size,
                hash,
                seen,
                ..
            } => {
                *size += data.len() as u64;
                let room = MAX_POINTER - start.len();
                start.extend_from_slice(&data[..data.len().min(room)]);
                if !matches!(seen, Some((_, Some(_)))) {
                    hash.update(data);
                }
            }
            Kind::Smudge { passing: true, .. } => next.write_all(data)?,
            Kind::Smudge { start, passing } => {
                start.extend_from_slice(data);
                if start.len() >= MAX_POINTER {
                    *passing = true;
                    next.write_all(&std::mem::take(start))?;
                }
            }
        }
        Ok(())
    })
}

extern "C" fn close_stream(stream: *mut raw::git_writestream) -> c_int {
    guard(|| {
        // SAFETY: made by `open_stream`.
        let stream = unsafe { &mut *stream.cast::<Stream>() };
        let mut next = Next(stream.next);
        stream.job.finish(&mut next)?;
        next.close()
    })
}

extern "C" fn free_stream(stream: *mut raw::git_writestream) {
    // SAFETY: made by `open_stream`, and freed once.
    drop(unsafe { Box::from_raw(stream.cast::<Stream>()) });
}

/// Hands an error, or a panic, to libgit2.
fn guard(run: impl FnOnce() -> Result<()>) -> c_int {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(run));
    let message = match result {
        Ok(Ok(())) => return 0,
        // libgit2's own error stays as it is.
        Ok(Err(e)) if e.is::<Passed>() => return e.downcast_ref::<Passed>().unwrap().0,
        Ok(Err(e)) => format!("{e:#}"),
        Err(_) => "Git LFS failed unexpectedly".to_string(),
    };
    let message = CString::new(message.replace('\0', " ")).unwrap_or_default();
    // SAFETY: libgit2 copies the message.
    unsafe { raw::git_error_set_str(raw::GIT_ERROR_FILTER as c_int, message.as_ptr()) };
    raw::GIT_ERROR as c_int
}

/// An error code of the stream after this one.
#[derive(Debug)]
struct Passed(c_int);

impl std::fmt::Display for Passed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "failed to write")
    }
}

impl std::error::Error for Passed {}

/// The stream the result goes to.
struct Next(*mut raw::git_writestream);

impl Next {
    fn write_all(&mut self, data: &[u8]) -> Result<()> {
        // SAFETY: libgit2 keeps it open until this stream is closed.
        let code = unsafe { ((*self.0).write.unwrap())(self.0, data.as_ptr().cast(), data.len()) };
        Self::check(code)
    }

    fn close(&mut self) -> Result<()> {
        // SAFETY: as above.
        Self::check(unsafe { ((*self.0).close.unwrap())(self.0) })
    }

    fn check(code: c_int) -> Result<()> {
        match code {
            0.. => Ok(()),
            code => Err(Passed(code).into()),
        }
    }
}

impl Job {
    fn finish(&mut self, next: &mut Next) -> Result<()> {
        let file = self.workdir.join(&self.path);
        match &mut self.kind {
            Kind::Smudge { passing: true, .. } => Ok(()),
            Kind::Smudge { start, .. } => {
                let content = Pointer::parse(start).and_then(|p| p.find(&self.store));
                let Some(content) = content else {
                    return next.write_all(start);
                };
                let mut content = File::open(content)?;
                let mut part = vec![0; 256 * 1024];
                loop {
                    match content.read(&mut part)? {
                        0 => return Ok(()),
                        n => next.write_all(&part[..n])?,
                    }
                }
            }
            // An empty file has no pointer, and a pointer stays as it is.
            Kind::Clean { start, size, .. }
                if *size == 0
                    || (*size < MAX_POINTER as u64 && Pointer::parse(start).is_some()) =>
            {
                next.write_all(start)
            }
            Kind::Clean {
                size,
                hash,
                seen: before,
                extensions,
                ..
            } => {
                let pointer = match before {
                    Some((_, Some(known))) if known.size == *size => known.clone(),
                    _ => Pointer {
                        oid: hex(&std::mem::take(hash).finalize()),
                        size: *size,
                        extended: false,
                    },
                };
                if *extensions {
                    let text = clean(&self.workdir, &self.path, &file)?;
                    return next.write_all(text.as_bytes());
                }
                if STORING.get() && pointer.find(&self.store).is_none() {
                    let text = clean(&self.workdir, &self.path, &file)?;
                    if Pointer::parse(text.as_bytes()).as_ref() != Some(&pointer) {
                        bail!("{} was changed meanwhile. Try again.", self.path);
                    }
                } else if let Some((stamp, None)) = before.take() {
                    // Unless it changed while it was read.
                    if Stamp::of(&file).as_ref() == Some(&stamp) {
                        seen(|seen| seen.insert(file, (stamp, pointer.clone())));
                    }
                }
                next.write_all(pointer.text().as_bytes())
            }
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Has `git lfs` keep the content of `file`; returns its pointer.
fn clean(workdir: &Path, path: &str, file: &Path) -> Result<String> {
    if !is_installed() {
        bail!("{path} belongs in Git LFS. {NOT_INSTALLED}");
    }
    let mut command = git(workdir);
    command
        .args(["lfs", "clean", "--", path])
        .stdin(File::open(file)?);
    run(command)
}

/// What `git lfs` printed.
fn run(mut command: Command) -> Result<String> {
    let output = command.stderr(Stdio::piped()).output()?;
    if !output.status.success() {
        bail!("{}", explain(&output.stderr, &output.stdout));
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn explain(stderr: &[u8], stdout: &[u8]) -> String {
    for said in [stderr, stdout] {
        let said = String::from_utf8_lossy(said);
        // Progress is drawn over with `\r`.
        let lines: Vec<&str> = said
            .lines()
            .map(|line| line.rsplit('\r').next().unwrap_or(line).trim())
            .filter(|line| !line.is_empty())
            .collect();
        if !lines.is_empty() {
            return lines.join("\n");
        }
    }
    "git lfs failed without saying why".into()
}

/// Asked again until it is, as it may get installed meanwhile.
fn is_installed() -> bool {
    static INSTALLED: AtomicBool = AtomicBool::new(false);
    #[cfg(test)]
    if tests::PRETEND_MISSING.get() {
        return false;
    }
    if INSTALLED.load(Ordering::Relaxed) {
        return true;
    }
    let mut command = git(&std::env::temp_dir());
    command.args(["lfs", "version"]).stdin(Stdio::null());
    let found = git_is_installed() && command.output().is_ok_and(|o| o.status.success());
    INSTALLED.store(found, Ordering::Relaxed);
    found
}

// ---- The repository ----

/// How a repository uses Git LFS, for the UI.
#[derive(Debug, Default, PartialEq, Eq, Serialize)]
pub struct LfsState {
    /// Some files belong in it.
    pub used: bool,
    /// `git lfs` can be run. Not looked up when it isn't `used`.
    pub installed: bool,
    /// Files whose content isn't downloaded: only the pointer is there.
    pub missing: Vec<String>,
    /// Git is set up not to download them by itself.
    pub manual: bool,
}

/// Which files belong in Git LFS: a line of a `.gitattributes`.
#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct LfsPattern {
    pub pattern: String,
    /// The `.gitattributes`, whose folder the pattern is for.
    pub file: String,
}

impl GitRepo {
    pub fn lfs_state(&self) -> Result<LfsState> {
        if !self.uses_lfs()? {
            return Ok(LfsState::default());
        }
        let workdir = self.repo.workdir().context("repository has no files")?;
        let mut missing = Vec::new();
        for entry in self.repo.index()?.iter() {
            // Both the pointer and what the index says about it are small.
            if entry.file_size as usize >= MAX_POINTER || entry.mode & 0o170000 != 0o100000 {
                continue;
            }
            let Ok(path) = std::str::from_utf8(&entry.path) else {
                continue;
            };
            if self.is_lfs(path)? && read_pointer(&workdir.join(path)).is_some() {
                missing.push(path.to_string());
            }
        }
        // A conflict has several entries.
        missing.dedup();
        let config = self.repo.config()?;
        let smudge = optional(config.get_string("filter.lfs.smudge"))?;
        Ok(LfsState {
            used: true,
            installed: is_installed(),
            missing,
            manual: smudge.is_some_and(|command| command.contains("--skip"))
                || std::env::var("GIT_LFS_SKIP_SMUDGE").is_ok_and(|v| v != "0" && !v.is_empty()),
        })
    }

    /// Whether `path` belongs in Git LFS.
    pub(crate) fn is_lfs(&self, path: &str) -> Result<bool> {
        let flags = git2::AttrCheckFlags::FILE_THEN_INDEX;
        let filter = self.repo.get_attr(Path::new(path), "filter", flags)?;
        Ok(filter == Some("lfs"))
    }

    fn uses_lfs(&self) -> Result<bool> {
        let info = fs::read(self.repo.commondir().join("info/attributes")).unwrap_or_default();
        Ok(!patterns_in(&info).is_empty() || !self.lfs_patterns()?.is_empty())
    }

    /// The patterns of every `.gitattributes`, as they are on disk.
    pub fn lfs_patterns(&self) -> Result<Vec<LfsPattern>> {
        const NAME: &str = ".gitattributes";
        let workdir = self.repo.workdir().context("repository has no files")?;
        let mut files = BTreeSet::from([NAME.to_string()]);
        for entry in self.repo.index()?.iter() {
            if entry.path.ends_with(NAME.as_bytes()) {
                files.extend(String::from_utf8(entry.path).ok());
            }
        }
        let mut found = Vec::new();
        for file in files {
            let content = fs::read(workdir.join(&file)).unwrap_or_default();
            found.extend(patterns_in(&content).into_iter().map(|pattern| LfsPattern {
                pattern,
                file: file.clone(),
            }));
        }
        Ok(found)
    }

    fn lfs(&self, folder: &Path) -> Result<Command> {
        if !is_installed() {
            bail!(NOT_INSTALLED);
        }
        let mut command = git(folder);
        command.arg("lfs").stdin(Stdio::null());
        Ok(command)
    }

    /// Has files like `pattern` kept in Git LFS from now on, or with `exact`
    /// only the file of that name. Those already committed show up as
    /// changed; what is in the history stays there.
    pub fn lfs_track(&self, pattern: &str, exact: bool) -> Result<()> {
        let pattern = pattern.trim();
        if pattern.is_empty() || pattern.contains(['\n', '\r', '\0']) {
            bail!("Enter which files to track, such as *.psd.");
        }
        let workdir = self.repo.workdir().context("repository has no files")?;
        let mut command = self.lfs(workdir)?;
        command.arg("track");
        if exact {
            command.arg("--filename");
        }
        command.args(["--", pattern]);
        run(command)?;
        // For git in a terminal, if `git lfs install` was never run.
        if optional(self.repo.config()?.get_string("filter.lfs.clean"))?.is_none() {
            let mut command = self.lfs(workdir)?;
            command.args(["install", "--local", "--skip-repo"]);
            run(command)?;
        }
        Ok(())
    }

    /// Undoes [`lfs_track`](Self::lfs_track) for a pattern of
    /// [`lfs_patterns`](Self::lfs_patterns).
    pub fn lfs_untrack(&self, pattern: &str, file: &str) -> Result<()> {
        let known = self.lfs_patterns()?;
        if !known.iter().any(|p| p.pattern == pattern && p.file == file) {
            bail!("{pattern} isn't in {file}");
        }
        // Not with `git lfs untrack`, which misses names it had to escape.
        let workdir = self.repo.workdir().context("repository has no files")?;
        let path = workdir.join(file);
        let content = fs::read(&path)?;
        let kept: Vec<u8> = content
            .split_inclusive(|byte| *byte == b'\n')
            .filter(|line| !patterns_in(line).iter().any(|p| p == pattern))
            .flatten()
            .copied()
            .collect();
        fs::write(&path, kept).with_context(|| format!("cannot write {file}"))
    }

    /// Downloads the contents the current commit needs and puts them in
    /// place of the pointers.
    pub fn lfs_download(&self) -> Result<()> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        let remote = self.lfs_remote();
        self.transfer(remote.as_deref(), |command| {
            command.arg("pull").args(&remote).current_dir(workdir);
            None
        })
        .context("could not download the Git LFS files")
    }

    /// The remote `git lfs` would use: the branch's, `origin` or the only one.
    fn lfs_remote(&self) -> Option<String> {
        let branch = self.current_branch_name();
        let config = self.repo.config().ok()?;
        let set = branch.and_then(|b| config.get_string(&format!("branch.{b}.remote")).ok());
        let remotes = self.repo.remotes().ok()?;
        let names: Vec<&str> = remotes.iter().flatten().collect();
        let set = set.filter(|name| names.contains(&name.as_str()));
        set.or_else(|| match names.as_slice() {
            names if names.contains(&"origin") => Some("origin".into()),
            [only] => Some(only.to_string()),
            _ => None,
        })
    }

    /// Uploads the contents that commits of `local` need and `remote_name`
    /// lacks, before the commits themselves are pushed.
    pub(crate) fn lfs_upload(&self, remote_name: &str, refname: &str, local: Oid) -> Result<()> {
        if self.repo.is_bare() || !self.pushes_pointers(remote_name, local)? {
            return Ok(());
        }
        let remote = self.repo.find_remote(remote_name)?;
        let url = remote.pushurl().or(remote.url()).unwrap_or(remote_name);
        let none = Oid::zero();
        self.transfer(Some(remote_name), |command| {
            command.args(["pre-push", remote_name, url]);
            Some(format!("{refname} {local} {refname} {none}\n"))
        })
        .context("could not upload the Git LFS files")
    }

    /// Whether a commit that `remote` isn't known to have adds a pointer.
    fn pushes_pointers(&self, remote: &str, local: Oid) -> Result<bool> {
        let mut commits = self.repo.revwalk()?;
        let tip = self.repo.find_object(local, None)?;
        commits.push(tip.peel_to_commit()?.id())?;
        commits.hide_glob(&format!("refs/remotes/{remote}/*"))?;
        for id in commits {
            let commit = self.repo.find_commit(id?)?;
            let parent = commit.parents().next().map(|p| p.tree()).transpose()?;
            let diff = self
                .repo
                .diff_tree_to_tree(parent.as_ref(), Some(&commit.tree()?), None)?;
            for delta in diff.deltas() {
                let new = delta.new_file();
                if new.mode() != git2::FileMode::Blob
                    && new.mode() != git2::FileMode::BlobExecutable
                {
                    continue;
                }
                let (size, _) = self.repo.odb()?.read_header(new.id())?;
                if size < MAX_POINTER
                    && Pointer::parse(self.repo.find_blob(new.id())?.content()).is_some()
                {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }

    /// Runs a `git lfs` command that talks to `remote`, asking the user to
    /// sign in as fetch and push do. `prepare` adds its arguments and
    /// returns its input.
    fn transfer(
        &self,
        remote: Option<&str>,
        prepare: impl Fn(&mut Command) -> Option<String>,
    ) -> Result<()> {
        if !is_installed() {
            bail!(NOT_INSTALLED);
        }
        let workdir = self.repo.workdir().context("repository has no files")?;
        let config = self.repo.config()?;
        let url = remote.and_then(|name| self.repo.find_remote(name).ok());
        let url = url.and_then(|remote| remote.url().map(str::to_string));
        let url = url.unwrap_or_default();
        let is_http = url.starts_with("http://") || url.starts_with("https://");
        // `git lfs` doesn't know `remote.<name>.proxy`.
        let proxy = configured_proxy(Some(&config), remote, &url);
        // It knows SOCKS proxies, but the credential helpers it runs may not.
        // Plain HTTP can't use the bridge: `git lfs` may send requests for
        // several hosts over one connection.
        let https = split_url(&url).filter(|(protocol, ..)| protocol == "https");
        let bridge = match https {
            Some((_, _, host, _)) => Some((Proxy::find(Some(&config), remote, &url)?, host)),
            None => None,
        };
        let bridge_url = bridge
            .as_ref()
            .and_then(|(proxy, host)| Some((proxy.bridge_url()?, host)));
        let result = ssh::run_asking(
            !self.quiet,
            || "signing in was cancelled".into(),
            |askpass, answers| {
                let mut command = git(workdir);
                if let Some((proxy, host)) = &bridge_url {
                    use_proxy(&mut command, "https", host, proxy);
                } else if let Some(proxy) = proxy.as_ref().filter(|proxy| !proxy.is_empty()) {
                    command.args(["-c", &format!("http.proxy={proxy}")]);
                }
                command
                    .env("GIT_TERMINAL_PROMPT", "0")
                    .env_remove("GIT_ASKPASS")
                    .env_remove("SSH_ASKPASS");
                if self.quiet {
                    command
                        .args(["-c", "core.askPass="])
                        .env("GCM_INTERACTIVE", "0");
                }
                // Would also be asked for passwords, instead of the helpers.
                if !is_http {
                    askpass.prepare(&mut command, answers);
                }
                let input = {
                    command.arg("lfs");
                    prepare(&mut command)
                };
                let mut child = command
                    .stdin(match input {
                        Some(_) => Stdio::piped(),
                        None => Stdio::null(),
                    })
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped())
                    .spawn()?;
                if let (Some(input), Some(mut stdin)) = (input, child.stdin.take()) {
                    // It may have failed without reading it.
                    let _ = stdin.write_all(input.as_bytes());
                }
                let output = child.wait_with_output()?;
                Ok(match output.status.success() {
                    true => Ok(()),
                    false => Err(explain(&output.stderr, &output.stdout)),
                })
            },
            str::to_string,
        );
        result.map_err(|e| match &bridge {
            Some((proxy, _)) => proxy.explain(e),
            None => e,
        })
    }

    /// Keeps `content` of `path` in Git LFS; returns its pointer.
    pub(crate) fn lfs_store(&self, path: &str, content: &[u8]) -> Result<Vec<u8>> {
        let workdir = self.repo.workdir().context("repository has no files")?;
        let mut file = tempfile::NamedTempFile::new_in(self.repo.path())?;
        file.write_all(content)?;
        Ok(clean(workdir, path, file.path())?.into_bytes())
    }

    /// The content a pointer stands for, if it's on this computer and no
    /// larger than `max`.
    pub(crate) fn lfs_content(&self, pointer: &Pointer, max: u64) -> Option<Vec<u8>> {
        let config = self.repo.config().ok();
        let file = pointer.find(&store_of(self.repo.commondir(), config.as_ref()))?;
        (pointer.size <= max).then(|| fs::read(file).ok()).flatten()
    }
}

/// Whether hook `text` is the `pre-push` that Git LFS installs, whose work
/// [`GitRepo::lfs_upload`] does.
pub(crate) fn is_lfs_hook(text: &str) -> bool {
    let mut lines = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .peekable();
    lines.peek().is_some()
        && lines.all(|line| {
            line.starts_with("command -v git-lfs ") || line == "git lfs pre-push \"$@\""
        })
}

fn read_pointer(file: &Path) -> Option<Pointer> {
    let info = fs::symlink_metadata(file).ok()?;
    if !info.is_file() || info.len() >= MAX_POINTER as u64 {
        return None;
    }
    Pointer::parse(&fs::read(file).ok()?)
}

/// The patterns with `filter=lfs` in a `.gitattributes`.
fn patterns_in(content: &[u8]) -> Vec<String> {
    let text = String::from_utf8_lossy(content);
    let lines = text.trim_start_matches('\u{feff}').lines().map(str::trim);
    lines
        .filter(|line| !line.starts_with('#') && !line.starts_with("[attr]"))
        .filter_map(|line| {
            let (pattern, attributes) = match line.strip_prefix('"') {
                Some(rest) => rest.split_once('"')?,
                None => line.split_once(char::is_whitespace)?,
            };
            let lfs = attributes.split_whitespace().any(|a| a == "filter=lfs");
            lfs.then(|| pattern.replace("[[:space:]]", " "))
        })
        .collect()
}

#[cfg(test)]
#[path = "lfs_tests.rs"]
mod tests;
