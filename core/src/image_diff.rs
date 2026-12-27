//! The old and new content of a changed image, so the app can show both
//! pictures instead of "binary file".

use anyhow::{bail, Context, Result};
use git2::{ObjectType, Oid, Tree};
use serde::{Deserialize, Serialize};
use std::io::{ErrorKind, Read};
use std::path::{Component, Path};

use crate::git::GitRepo;
use crate::lfs::Pointer;

/// Larger images aren't loaded, only their size is reported.
const MAX_SIZE: u64 = 20 * 1024 * 1024;

/// Git LFS pointers are smaller than this by definition.
const MAX_LFS_POINTER: usize = 1024;

#[derive(Debug, Clone, Deserialize)]
pub struct ImageDiffQuery {
    /// Relative to the repository, with `/`.
    pub file: String,
    /// Its path before, if it was renamed.
    #[serde(default)]
    pub old_file: Option<String>,
    pub change: Change,
}

/// Which change of the file: the same ones the text diffs show.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Change {
    /// The index against HEAD, or the working tree against the index.
    Working { staged: bool },
    /// The first parent of `oldest` against `newest`.
    Commits { oldest: String, newest: String },
    /// What the stash with this id holds.
    Stash { id: String },
    /// What this discard threw away.
    Discard { id: String },
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct ImageDiff {
    pub old: Side,
    pub new: Side,
}

/// The file before or after the change. Sizes are in bytes.
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Side {
    /// Not there: the file was added or deleted.
    Absent,
    /// `data` is base64.
    Content {
        size: u64,
        data: String,
    },
    TooLarge {
        size: u64,
    },
    /// Only a Git LFS pointer is stored; `size` is the real file's.
    Lfs {
        size: Option<u64>,
    },
}

impl Side {
    fn of(content: &[u8]) -> Self {
        if let Some(size) = lfs_pointer(content) {
            return Side::Lfs { size };
        }
        Side::Content {
            size: content.len() as u64,
            data: base64(content),
        }
    }
}

impl GitRepo {
    /// Both sides of a changed file.
    pub fn image_diff(&self, query: &ImageDiffQuery) -> Result<ImageDiff> {
        self.image_diff_up_to(query, MAX_SIZE)
    }

    fn image_diff_up_to(&self, query: &ImageDiffQuery, max: u64) -> Result<ImageDiff> {
        let file = query.file.as_str();
        let old_file = query.old_file.as_deref().unwrap_or(file);
        for name in [file, old_file] {
            let mut parts = Path::new(name).components();
            if name.is_empty() || parts.any(|c| !matches!(c, Component::Normal(_))) {
                bail!("not a file of the repository: {name}");
            }
        }
        let blob = |id: Option<Oid>| self.blob_side(id, max);
        let (old, new) = match &query.change {
            Change::Working { staged: true } => {
                // Not in an empty repository.
                let head = self.repo.head().ok().map(|h| h.peel_to_tree());
                let head = head.transpose()?;
                (
                    blob(blob_in(head.as_ref(), old_file)?)?,
                    blob(self.blob_in_index(file)?)?,
                )
            }
            Change::Working { staged: false } => (
                blob(self.blob_in_index(old_file)?)?,
                self.working_side(file, max)?,
            ),
            Change::Commits { oldest, newest } => {
                let oldest = self.repo.find_commit(Oid::from_str(oldest)?)?;
                let newest = self.repo.find_commit(Oid::from_str(newest)?)?;
                let before = oldest.parents().next().map(|p| p.tree()).transpose()?;
                (
                    blob(blob_in(before.as_ref(), old_file)?)?,
                    blob(blob_in(Some(&newest.tree()?), file)?)?,
                )
            }
            Change::Stash { id } => {
                let stash = self.repo.find_commit(Oid::from_str(id)?)?;
                // New files are in a commit of their own.
                let untracked = stash.parent(2).ok().map(|c| c.tree()).transpose()?;
                let new = match blob_in(untracked.as_ref(), file)? {
                    Some(id) => Some(id),
                    None => blob_in(Some(&stash.tree()?), file)?,
                };
                (
                    blob(blob_in(Some(&stash.parent(0)?.tree()?), old_file)?)?,
                    blob(new)?,
                )
            }
            Change::Discard { id } => {
                let (base, saved) = self.saved_image(id, file)?;
                let new = match saved {
                    Some(saved) => self.side_on_disk(&saved, max)?,
                    None => Side::Absent,
                };
                (blob(base)?, new)
            }
        };
        Ok(ImageDiff { old, new })
    }

    fn blob_in_index(&self, file: &str) -> Result<Option<Oid>> {
        let mut index = self.repo.index()?;
        index.read(false)?;
        let entry = index
            .get_path(Path::new(file), 0)
            // "Ours", while in conflict.
            .or_else(|| index.get_path(Path::new(file), 2));
        let intent_to_add = git2::IndexEntryExtendedFlag::INTENT_TO_ADD.bits();
        Ok(entry
            // `git add -N` stores no content yet.
            .filter(|entry| entry.flags_extended & intent_to_add == 0)
            .map(|entry| entry.id))
    }

    fn blob_side(&self, id: Option<Oid>, max: u64) -> Result<Side> {
        let Some(id) = id else {
            return Ok(Side::Absent);
        };
        // The size first, without loading the content.
        let (size, kind) = self.repo.odb()?.read_header(id)?;
        if kind != ObjectType::Blob {
            return Ok(Side::Absent);
        }
        if size as u64 > max {
            return Ok(Side::TooLarge { size: size as u64 });
        }
        Ok(self.side_of(self.repo.find_blob(id)?.content(), max))
    }

    /// `file` as it is on disk. Never reads outside of the working tree: a
    /// link in the place of the file is its target's name, as in git.
    fn working_side(&self, file: &str, max: u64) -> Result<Side> {
        let root = self.repo.workdir().context("repository has no files")?;
        let full = root.join(file);
        let info = match full.symlink_metadata() {
            Ok(info) => info,
            Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => {
                return Ok(Side::Absent)
            }
            Err(e) => return Err(e.into()),
        };
        let folder = full.parent().context("the file has no folder")?;
        if !folder.canonicalize()?.starts_with(root.canonicalize()?) {
            bail!("the file is outside of the repository: {file}");
        }
        if info.is_symlink() {
            let target = std::fs::read_link(&full)?;
            return Ok(Side::of(target.to_string_lossy().as_bytes()));
        }
        if !info.is_file() {
            return Ok(Side::Absent);
        }
        self.side_on_disk(&full, max)
    }

    fn side_on_disk(&self, file: &Path, max: u64) -> Result<Side> {
        let size = file.metadata()?.len();
        if size > max {
            return Ok(Side::TooLarge { size });
        }
        // It may be growing.
        let mut content = Vec::new();
        std::fs::File::open(file)?
            .take(max + 1)
            .read_to_end(&mut content)?;
        if content.len() as u64 > max {
            return Ok(Side::TooLarge {
                size: content.len() as u64,
            });
        }
        Ok(self.side_of(&content, max))
    }

    /// The real content of a Git LFS file, if it's on this computer.
    fn side_of(&self, content: &[u8], max: u64) -> Side {
        let Some(pointer) = Pointer::parse(content) else {
            return Side::of(content);
        };
        match self.lfs_content(&pointer, max) {
            Some(content) => Side::of(&content),
            None if pointer.size > max => Side::TooLarge { size: pointer.size },
            None => Side::Lfs {
                size: Some(pointer.size),
            },
        }
    }
}

fn blob_in(tree: Option<&Tree<'_>>, file: &str) -> Result<Option<Oid>> {
    let Some(tree) = tree else {
        return Ok(None);
    };
    match tree.get_path(Path::new(file)) {
        // Not a folder or submodule that had the name.
        Ok(entry) => Ok((entry.kind() == Some(ObjectType::Blob)).then(|| entry.id())),
        Err(e) if e.code() == git2::ErrorCode::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

/// `Some` if `content` is a Git LFS pointer, with the real file's size.
fn lfs_pointer(content: &[u8]) -> Option<Option<u64>> {
    if content.len() >= MAX_LFS_POINTER {
        return None;
    }
    let text = std::str::from_utf8(content).ok()?;
    if !text.starts_with("version https://git-lfs.github.com/spec/") {
        return None;
    }
    let size = text.lines().find_map(|line| line.strip_prefix("size "));
    Some(size.and_then(|size| size.trim().parse().ok()))
}

fn base64(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut text = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let byte = |i: usize| u32::from(chunk.get(i).copied().unwrap_or(0));
        let bits = (byte(0) << 16) | (byte(1) << 8) | byte(2);
        for i in 0..4 {
            text.push(if i <= chunk.len() {
                DIGITS[((bits >> (18 - 6 * i)) & 63) as usize] as char
            } else {
                '='
            });
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    const OLD: &[u8] = b"\x89PNG\0old";
    const NEW: &[u8] = b"\x89PNG\0new!";

    struct Fixture {
        dir: tempfile::TempDir,
        repo: GitRepo,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path()).unwrap();
            let mut config = repo.local_config().unwrap();
            config.set_str("user.name", "Sara").unwrap();
            config.set_str("user.email", "sara@example.com").unwrap();
            config.set_bool("core.autocrlf", false).unwrap();
            Self { dir, repo }
        }

        fn git(&self, args: &[&str]) -> String {
            let output = std::process::Command::new("git")
                .arg("-C")
                .arg(self.dir.path())
                .args(args)
                .output()
                .unwrap();
            assert!(output.status.success(), "{args:?}: {output:?}");
            String::from_utf8(output.stdout).unwrap().trim().to_string()
        }

        fn write(&self, file: &str, content: &[u8]) {
            let path = self.dir.path().join(file);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, content).unwrap();
        }

        /// Commits everything and returns the commit's id.
        fn commit(&self) -> String {
            self.git(&["add", "-A"]);
            self.git(&["commit", "--allow-empty", "-m", "x"]);
            self.git(&["rev-parse", "HEAD"])
        }

        fn diff(&self, file: &str, change: Change) -> ImageDiff {
            self.try_diff(file, change).unwrap()
        }

        fn try_diff(&self, file: &str, change: Change) -> Result<ImageDiff> {
            self.repo.image_diff(&ImageDiffQuery {
                file: file.into(),
                old_file: None,
                change,
            })
        }
    }

    const STAGED: Change = Change::Working { staged: true };
    const UNSTAGED: Change = Change::Working { staged: false };

    fn commits(oldest: &str, newest: &str) -> Change {
        Change::Commits {
            oldest: oldest.into(),
            newest: newest.into(),
        }
    }

    fn sides(old: Side, new: Side) -> ImageDiff {
        ImageDiff { old, new }
    }

    #[test]
    fn encodes_base64() {
        for (bytes, text) in [
            (&b""[..], ""),
            (b"f", "Zg=="),
            (b"fo", "Zm8="),
            (b"foo", "Zm9v"),
            (b"foob", "Zm9vYg=="),
            (&[0xff, 0xfe, 0xfd, 0], "//79AA=="),
        ] {
            assert_eq!(base64(bytes), text);
        }
    }

    #[test]
    fn reads_the_query() {
        let query: ImageDiffQuery =
            serde_json::from_str(r#"{"file": "a.png", "change": {"working": {"staged": true}}}"#)
                .unwrap();
        assert!(matches!(query.change, Change::Working { staged: true }));
        assert!(query.old_file.is_none());
    }

    #[test]
    fn staged_and_unstaged_changes() {
        let f = Fixture::new();
        // Before the first commit.
        f.write("img/a.png", OLD);
        assert_eq!(
            f.diff("img/a.png", UNSTAGED),
            sides(Side::Absent, Side::of(OLD))
        );
        f.git(&["add", "-A"]);
        assert_eq!(
            f.diff("img/a.png", STAGED),
            sides(Side::Absent, Side::of(OLD))
        );
        f.commit();

        f.write("img/a.png", NEW);
        assert_eq!(
            f.diff("img/a.png", UNSTAGED),
            sides(Side::of(OLD), Side::of(NEW))
        );
        f.commit();
        std::fs::remove_dir_all(f.dir.path().join("img")).unwrap();
        assert_eq!(
            f.diff("img/a.png", UNSTAGED),
            sides(Side::of(NEW), Side::Absent)
        );
        f.git(&["add", "-A"]);
        assert_eq!(
            f.diff("img/a.png", STAGED),
            sides(Side::of(NEW), Side::Absent)
        );
    }

    #[test]
    fn a_file_added_without_content_is_new() {
        let f = Fixture::new();
        f.write("a.png", OLD);
        f.git(&["add", "-N", "a.png"]);
        assert_eq!(
            f.diff("a.png", UNSTAGED),
            sides(Side::Absent, Side::of(OLD))
        );
    }

    #[test]
    fn commits_and_ranges() {
        let f = Fixture::new();
        f.write("a.png", OLD);
        let first = f.commit();
        f.write("b.txt", b"b");
        let second = f.commit();
        f.write("a.png", NEW);
        let third = f.commit();

        let added = sides(Side::Absent, Side::of(OLD));
        assert_eq!(f.diff("a.png", commits(&first, &first)), added);
        let changed = sides(Side::of(OLD), Side::of(NEW));
        assert_eq!(f.diff("a.png", commits(&third, &third)), changed);
        assert_eq!(f.diff("a.png", commits(&second, &third)), changed);
        assert!(f.try_diff("a.png", commits("nope", &third)).is_err());
    }

    #[test]
    fn a_renamed_file_is_read_by_its_old_name() {
        let f = Fixture::new();
        f.write("old.png", OLD);
        f.commit();
        f.git(&["mv", "old.png", "new.png"]);
        f.write("new.png", NEW);
        let id = f.commit();
        let query = ImageDiffQuery {
            file: "new.png".into(),
            old_file: Some("old.png".into()),
            change: commits(&id, &id),
        };
        assert_eq!(
            f.repo.image_diff(&query).unwrap(),
            sides(Side::of(OLD), Side::of(NEW))
        );
    }

    #[test]
    fn stashes_with_new_files() {
        let f = Fixture::new();
        f.write("a.png", OLD);
        f.commit();
        f.write("a.png", NEW);
        f.write("b.png", NEW);
        f.git(&["stash", "-u"]);
        let stash = Change::Stash {
            id: f.git(&["rev-parse", "stash@{0}"]),
        };
        assert_eq!(
            f.diff("a.png", stash.clone()),
            sides(Side::of(OLD), Side::of(NEW))
        );
        assert_eq!(f.diff("b.png", stash), sides(Side::Absent, Side::of(NEW)));
    }

    #[test]
    fn large_files_are_not_loaded() {
        let f = Fixture::new();
        f.write("a.png", OLD);
        f.commit();
        f.write("a.png", NEW);
        let query = |max| {
            let query = ImageDiffQuery {
                file: "a.png".into(),
                old_file: None,
                change: UNSTAGED,
            };
            f.repo.image_diff_up_to(&query, max).unwrap()
        };
        let (old, new) = (OLD.len() as u64, NEW.len() as u64);
        assert_eq!(
            query(old),
            sides(Side::of(OLD), Side::TooLarge { size: new })
        );
        assert_eq!(
            query(old - 1),
            sides(Side::TooLarge { size: old }, Side::TooLarge { size: new })
        );
    }

    #[test]
    fn recognizes_lfs_pointers() {
        let f = Fixture::new();
        let pointer = "version https://git-lfs.github.com/spec/v1\n\
             oid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\n\
             size 12345\n";
        f.write("a.png", pointer.as_bytes());
        f.commit();
        f.write("a.png", NEW);
        assert_eq!(
            f.diff("a.png", UNSTAGED),
            sides(Side::Lfs { size: Some(12345) }, Side::of(NEW))
        );
    }

    #[test]
    fn stays_inside_the_working_tree() {
        let f = Fixture::new();
        let outside = tempfile::tempdir().unwrap();
        let secret = outside.path().join("secret.png");
        std::fs::write(&secret, NEW).unwrap();
        assert!(f.try_diff("../secret.png", UNSTAGED).is_err());
        assert!(f.try_diff(secret.to_str().unwrap(), UNSTAGED).is_err());

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            symlink(&secret, f.dir.path().join("link.png")).unwrap();
            symlink(outside.path(), f.dir.path().join("folder")).unwrap();
            // The link itself, not what it points to.
            let name = secret.to_str().unwrap().as_bytes();
            assert_eq!(
                f.diff("link.png", UNSTAGED),
                sides(Side::Absent, Side::of(name))
            );
            assert!(f.try_diff("folder/secret.png", UNSTAGED).is_err());
        }
    }

    #[test]
    fn folders_and_missing_files_are_absent() {
        let f = Fixture::new();
        f.write("a.png/b", OLD);
        let id = f.commit();
        let none = || sides(Side::Absent, Side::Absent);
        assert_eq!(f.diff("a.png", UNSTAGED), none());
        assert_eq!(f.diff("a.png", commits(&id, &id)), none());
        assert_eq!(f.diff("gone.png", UNSTAGED), none());
    }
}
