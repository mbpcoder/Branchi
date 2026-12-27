use super::*;
use crate::image_diff::{Change, ImageDiffQuery, Side};
use crate::merge::{MergeMode, MergeResult};

struct Fixture {
    dir: tempfile::TempDir,
    repo: GitRepo,
}

impl Fixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path().join("work")).unwrap();
        repo.repo.set_head("refs/heads/main").unwrap();
        let mut config = repo.repo.config().unwrap();
        config.set_str("user.name", "T").unwrap();
        config.set_str("user.email", "t@example.com").unwrap();
        config.set_bool("commit.gpgsign", false).unwrap();
        config.set_bool("core.autocrlf", false).unwrap();
        Self { dir, repo }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join("work").join(name)
    }

    fn write(&self, name: &str, content: impl AsRef<[u8]>) {
        fs::create_dir_all(self.path(name).parent().unwrap()).unwrap();
        fs::write(self.path(name), content).unwrap();
    }

    fn commit(&self, files: &[(&str, &str)]) {
        for (name, content) in files {
            self.write(name, content);
            self.repo.stage(name).unwrap();
        }
        self.repo.commit("c", "T", "t@example.com").unwrap();
    }

    fn read(&self, name: &str) -> Option<Vec<u8>> {
        fs::read(self.path(name)).ok()
    }

    fn text(&self, name: &str) -> String {
        String::from_utf8(self.read(name).unwrap()).unwrap()
    }

    fn discard(&self, paths: &[&str]) -> String {
        self.repo.discard_files(paths).unwrap().unwrap()
    }

    fn restore(&self, id: &str) -> Vec<String> {
        let restored = self.repo.restore_discard(id, None, false).unwrap();
        restored.conflicts
    }

    fn store(&self) -> PathBuf {
        self.repo.repo.path().join(FOLDER)
    }
}

#[test]
fn restores_every_kind_of_file_byte_for_byte() {
    let f = Fixture::new();
    f.repo
        .repo
        .config()
        .unwrap()
        .set_bool("core.autocrlf", true)
        .unwrap();
    f.commit(&[
        ("text.txt", "one\ntwo\n"),
        ("gone.txt", "gone"),
        (".gitattributes", "*.txt text\n"),
    ]);
    let files: [(&str, &[u8]); 5] = [
        // Line endings git would change, and mixed.
        ("text.txt", b"one\r\ntwo\nthree\r\n"),
        ("new/deep/binary", b"\0\x01\xff\r\n\0"),
        ("latin.txt", b"caf\xe9\n"),
        ("[a]* b's \u{e9}\u{4f60}.txt", b"odd"),
        ("empty", b""),
    ];
    for (name, content) in files {
        f.write(name, content);
    }
    fs::remove_file(f.path("gone.txt")).unwrap();
    let mut names: Vec<&str> = files.iter().map(|(name, _)| *name).collect();
    names.push("gone.txt");

    let id = f.discard(&names);
    assert!(f.repo.status().unwrap().is_empty());
    assert!(!f.path("new").exists());
    assert_eq!(f.text("gone.txt"), "gone");

    let list = f.repo.discards().unwrap();
    assert_eq!(list.len(), 1);
    assert_eq!((list[0].files, list[0].names.len()), (6, 3));
    assert_eq!(list[0].cause, Cause::Discard);
    assert_eq!(list[0].branch.as_deref(), Some("main"));

    assert!(f.restore(&id).is_empty());
    for (name, content) in files {
        assert_eq!(f.read(name).unwrap(), content, "{name}");
    }
    assert!(!f.path("gone.txt").exists());
    // Again, with everything there already.
    assert!(f.restore(&id).is_empty());
    assert_eq!(f.repo.discards().unwrap().len(), 1);
}

#[cfg(unix)]
#[test]
fn keeps_links_and_permissions() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let f = Fixture::new();
    f.commit(&[
        ("run.sh", "old"),
        ("file", "file"),
        ("to", "to"),
        ("d/x", "x"),
    ]);
    f.write("outside/secret", "secret");
    f.write("run.sh", "new");
    fs::set_permissions(f.path("run.sh"), fs::Permissions::from_mode(0o750)).unwrap();
    fs::remove_file(f.path("file")).unwrap();
    symlink("outside", f.path("file")).unwrap();
    symlink("nowhere", f.path("dangling")).unwrap();
    // What links point to stays as it is.
    fs::remove_file(f.path("to")).unwrap();
    symlink("outside/secret", f.path("to")).unwrap();
    f.write("outside/x", "other");
    fs::remove_dir_all(f.path("d")).unwrap();
    symlink("outside", f.path("d")).unwrap();

    let id = f.discard(&["run.sh", "file", "dangling", "to", "d/x"]);
    assert_eq!((f.text("to"), f.text("d/x")), ("to".into(), "x".into()));
    assert_eq!(f.text("outside/secret"), "secret");
    assert_eq!(f.text("outside/x"), "other");
    assert_eq!(f.text("file"), "file");
    assert!(f.path("dangling").symlink_metadata().is_err());
    assert!(f.restore(&id).is_empty());

    let mode = f.path("run.sh").metadata().unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o750);
    assert_eq!(f.text("run.sh"), "new");
    let target = |name| fs::read_link(f.path(name)).unwrap();
    assert_eq!(target("file"), Path::new("outside"));
    assert_eq!(target("dangling"), Path::new("nowhere"));
    assert_eq!(target("to"), Path::new("outside/secret"));
    assert_eq!(target("d"), Path::new("outside"));
    assert_eq!(f.text("outside/secret"), "secret");
}

#[cfg(unix)]
#[test]
fn discards_nothing_that_cannot_be_saved() {
    use std::os::unix::net::UnixListener;
    let f = Fixture::new();
    f.commit(&[("a.txt", "one"), ("b", "file")]);
    f.write("a.txt", "two");
    // A folder in the place of `b`, with something in it that isn't a file.
    fs::remove_file(f.path("b")).unwrap();
    fs::create_dir(f.path("b")).unwrap();
    let _socket = UnixListener::bind(f.path("b/s")).unwrap();

    let error = f.repo.discard_files(&["a.txt", "b"]).unwrap_err();
    assert!(error.to_string().starts_with("Nothing was discarded"));
    assert_eq!(f.text("a.txt"), "two");
    assert!(f.path("b/s").symlink_metadata().is_ok());

    // Nor without a place to save it.
    let _ = fs::remove_dir_all(f.repo.repo.path().join("branchi"));
    fs::write(f.repo.repo.path().join("branchi"), "in the way").unwrap();
    assert!(f.repo.discard_files(&["a.txt"]).is_err());
    assert_eq!(f.text("a.txt"), "two");
}

#[test]
fn saves_files_that_are_in_the_way() {
    let f = Fixture::new();
    f.commit(&[("a", "file"), ("d/x", "x")]);
    // A folder took the place of a file, and the reverse.
    fs::remove_file(f.path("a")).unwrap();
    f.write("a/inner", "inner");
    fs::remove_dir_all(f.path("d")).unwrap();
    f.write("d", "now a file");

    let id = f.discard(&["a", "d/x"]);
    assert_eq!((f.text("a"), f.text("d/x")), ("file".into(), "x".into()));
    assert!(f.restore(&id).is_empty());
    assert_eq!(f.text("a/inner"), "inner");
    assert_eq!(f.text("d"), "now a file");
}

#[test]
fn a_repository_inside_is_kept_or_can_be_restored() {
    let f = Fixture::new();
    f.commit(&[("a", "a")]);
    let inner = GitRepo::init(f.path("inner")).unwrap();
    f.write("inner/file", "mine");
    let head = inner.repo.path().join("HEAD");
    if let Some(id) = f.repo.discard_files(&["inner/"]).unwrap() {
        assert!(f.restore(&id).is_empty());
    }
    assert_eq!(f.text("inner/file"), "mine");
    assert!(head.exists());
}

#[test]
fn asks_before_replacing_newer_work_and_saves_it() {
    let f = Fixture::new();
    f.commit(&[("a", "base"), ("b", "base")]);
    f.write("a", "first");
    f.write("b", "first");
    f.write("new", "first");
    let id = f.discard(&["a", "b", "new"]);
    f.write("a", "second");
    f.write("new", "second");

    assert_eq!(f.restore(&id), ["a", "new"]);
    assert_eq!((f.text("a"), f.text("b")), ("second".into(), "base".into()));

    // One file that didn't change.
    let only = ["b".to_string()];
    let restored = f.repo.restore_discard(&id, Some(&only), false).unwrap();
    assert!(restored.conflicts.is_empty());
    assert_eq!(
        (f.text("a"), f.text("b")),
        ("second".into(), "first".into())
    );

    f.repo.restore_discard(&id, None, true).unwrap();
    assert_eq!(
        (f.text("a"), f.text("new")),
        ("first".into(), "first".into())
    );
    let list = f.repo.discards().unwrap();
    assert_eq!((list.len(), list[0].files), (2, 2));
    assert_eq!(list[0].cause, Cause::Restore);

    // And back.
    let newer = list[0].id.clone();
    assert!(f.restore(&newer).is_empty());
    assert_eq!(
        (f.text("a"), f.text("new")),
        ("second".into(), "second".into())
    );
    assert!(f
        .repo
        .restore_discard(&id, Some(&["other".to_string()]), false)
        .is_err());
}

#[test]
fn a_folder_with_new_files_is_not_replaced_unasked() {
    let f = Fixture::new();
    f.commit(&[("other", "x")]);
    f.write("name", "a file");
    let id = f.discard(&["name"]);
    f.write("name/inside", "newer");
    assert_eq!(f.restore(&id), ["name"]);
    assert_eq!(f.text("name/inside"), "newer");

    f.repo.restore_discard(&id, None, true).unwrap();
    assert_eq!(f.text("name"), "a file");
    let newer = f.repo.discards().unwrap()[0].id.clone();
    assert!(f.restore(&newer).is_empty());
    assert_eq!(f.text("name/inside"), "newer");

    // The reverse: a file where the saved one had a folder.
    fs::remove_dir_all(f.path("name")).unwrap();
    f.write("dir/x", "x");
    let id = f.discard(&["dir/x"]);
    f.write("dir", "newer");
    assert_eq!(f.restore(&id), ["dir"]);
    f.repo.restore_discard(&id, None, true).unwrap();
    assert_eq!(f.text("dir/x"), "x");
}

#[test]
fn unchanged_files_make_no_discard() {
    let f = Fixture::new();
    f.commit(&[("a", "a"), ("b", "b")]);
    assert_eq!(f.repo.discard_files(&["a", "missing"]).unwrap(), None);
    f.write("b", "new");
    f.discard(&["a", "b"]);
    let list = f.repo.discards().unwrap();
    assert_eq!((list.len(), list[0].files), (1, 1));
    // Nothing else is left behind.
    assert_eq!(fs::read_dir(f.store()).unwrap().count(), 1);
}

#[test]
fn shows_what_was_discarded() {
    let f = Fixture::new();
    f.commit(&[("a", "one\ntwo\n"), ("gone", "x\n"), ("bin", "\0a")]);
    f.write("a", "one\r\nTWO\r\n");
    f.write("bin", b"\0b");
    f.write("new", "n\n");
    f.write("huge", vec![b'x'; MAX_SHOWN as usize + 1]);
    fs::remove_file(f.path("gone")).unwrap();
    let id = f.discard(&["a", "bin", "new", "huge", "gone"]);

    let files = f.repo.discard_diff(&id).unwrap();
    let of = |name: &str| files.iter().find(|file| file.path == name).unwrap();
    assert_eq!(
        of("a").patch.as_deref(),
        Some("@@ -1,2 +1,2 @@\n one\n-two\n+TWO\n")
    );
    assert_eq!((of("a").additions, of("a").deletions), (1, 1));
    assert_eq!(of("new").status, FileStatus::New);
    assert_eq!(of("new").patch.as_deref(), Some("@@ -0,0 +1 @@\n+n\n"));
    assert_eq!(of("gone").status, FileStatus::Deleted);
    assert_eq!(of("gone").deletions, 1);
    for name in ["bin", "huge"] {
        let patch = of(name).patch.as_deref().unwrap();
        assert!(patch.starts_with("Binary files"), "{patch}");
    }
    assert_eq!(
        f.repo.discard_file_patch(&id, "new").unwrap(),
        "@@ -0,0 +1 @@\n+n\n"
    );

    let image = f
        .repo
        .image_diff(&ImageDiffQuery {
            file: "bin".into(),
            old_file: None,
            change: Change::Discard { id },
        })
        .unwrap();
    assert!(matches!(image.old, Side::Content { size: 2, .. }));
    assert!(matches!(image.new, Side::Content { size: 2, .. }));
}

#[test]
fn old_discards_are_deleted_and_others_kept() {
    let f = Fixture::new();
    f.commit(&[("a", "a")]);
    f.write("a", "b");
    let recent = f.discard(&["a"]);
    let old = Utc::now().timestamp_millis() - (KEPT_DAYS * DAY + 1000);
    for name in [format!("{old}-old"), format!("{UNFINISHED}{old}-x")] {
        fs::create_dir(f.store().join(&name)).unwrap();
        let manifest = f.store().join(&recent).join(MANIFEST);
        fs::copy(manifest, f.store().join(&name).join(MANIFEST)).unwrap();
    }
    fs::create_dir(f.store().join("broken")).unwrap();
    assert_eq!(f.repo.discards().unwrap().len(), 1);

    f.repo.delete_old_discards().unwrap();
    let left = discard_ids(&f.store()).unwrap();
    assert_eq!(left.len(), 2);
    assert!(left.contains(&recent));
    assert_eq!(fs::read_dir(f.store()).unwrap().count(), 2);

    f.repo.delete_discard(&recent).unwrap();
    assert!(f.repo.discards().unwrap().is_empty());
    for id in ["", "..", "../..", &recent] {
        assert!(f.repo.delete_discard(id).is_err());
    }
}

#[test]
fn git_does_not_see_or_collect_them() {
    let f = Fixture::new();
    f.commit(&[("a", "a")]);
    f.write("a", "work");
    let id = f.discard(&["a"]);
    let refs = f.repo.repo.references().unwrap().count();
    assert_eq!(refs, 1);
    assert!(f.repo.stashes().unwrap().is_empty());
    let output = crate::credentials::git(&f.path(""))
        .args(["gc", "-q", "--prune=now"])
        .output()
        .unwrap();
    assert!(output.status.success());
    assert!(f.restore(&id).is_empty());
    assert_eq!(f.text("a"), "work");
}

#[test]
fn each_worktree_has_its_own() {
    let f = Fixture::new();
    f.commit(&[("a", "a")]);
    let folder = f.dir.path().join("linked");
    f.repo
        .add_worktree(folder.to_str().unwrap(), "side", Some("main"))
        .unwrap();
    let linked = GitRepo::open(&folder).unwrap();
    fs::write(folder.join("a"), "linked").unwrap();
    let id = linked.discard_files(&["a"]).unwrap().unwrap();
    assert!(f.repo.discards().unwrap().is_empty());
    assert_eq!(linked.discards().unwrap().len(), 1);
    linked.restore_discard(&id, None, false).unwrap();
    assert_eq!(fs::read_to_string(folder.join("a")).unwrap(), "linked");

    // Opening one cleans up both.
    let store = linked.repo.path().join(FOLDER);
    fs::create_dir(store.join("1000-x")).unwrap();
    f.repo.delete_old_discards().unwrap();
    assert_eq!(fs::read_dir(store).unwrap().count(), 1);
}

/// `file` in conflict between `main` and `side`, which also changed `other`.
fn conflict() -> Fixture {
    let f = Fixture::new();
    f.commit(&[("file", "1\n2\n3\n"), ("other", "o"), ("mine", "m")]);
    f.repo.create_branch("side", None).unwrap();
    f.commit(&[("file", "1\nmain\n3\n")]);
    f.repo.checkout_branch("side").unwrap();
    f.commit(&[("file", "1\nside\n3\n"), ("other", "side")]);
    f.repo.checkout_branch("main").unwrap();
    let outcome = f.repo.merge("side", MergeMode::Merge, "m").unwrap();
    assert!(matches!(outcome.result, MergeResult::Conflicts));
    f
}

#[test]
fn aborting_a_merge_keeps_what_was_edited() {
    // Nothing that git can't make again.
    let f = conflict();
    f.repo.abort_merge().unwrap();
    assert!(f.repo.discards().unwrap().is_empty());

    let f = conflict();
    f.write("file", "1\nresolved\n3\n");
    f.repo.stage("file").unwrap();
    f.write("mine", "edited");
    f.repo.abort_merge().unwrap();
    assert_eq!(
        (f.text("file"), f.text("mine")),
        ("1\nmain\n3\n".into(), "m".into())
    );
    let list = f.repo.discards().unwrap();
    assert_eq!((list.len(), list[0].cause), (1, Cause::Abort));
    assert_eq!(list[0].names, ["file", "mine"]);
    assert!(f.restore(&list[0].id).is_empty());
    assert_eq!(f.text("file"), "1\nresolved\n3\n");
}

#[test]
fn taking_one_side_keeps_what_was_edited() {
    let f = conflict();
    f.repo.resolve_conflict("file", "ours").unwrap();
    assert!(f.repo.discards().unwrap().is_empty());

    let f = conflict();
    let half = f.text("file").replace("1\n", "edited\n");
    f.write("file", &half);
    f.repo.resolve_conflict("file", "theirs").unwrap();
    assert_eq!(f.text("file"), "1\nside\n3\n");
    let list = f.repo.discards().unwrap();
    assert_eq!((list.len(), list[0].cause), (1, Cause::Resolve));
    f.restore(&list[0].id);
    assert_eq!(f.text("file"), half);
}

#[test]
fn skipping_a_rebased_commit_keeps_what_was_edited() {
    let f = conflict();
    f.repo.abort_merge().unwrap();
    f.repo.checkout_branch("side").unwrap();
    let outcome = f.repo.rebase("main").unwrap();
    assert!(matches!(outcome.result, MergeResult::Conflicts));
    f.write("file", "resolved");
    f.repo.skip_rebase_commit().unwrap();
    assert_eq!(f.text("file"), "1\nmain\n3\n");
    let list = f.repo.discards().unwrap();
    assert_eq!((list.len(), list[0].files), (1, 1));
    f.restore(&list[0].id);
    assert_eq!(f.text("file"), "resolved");
}

#[test]
fn stashing_makes_no_discard() {
    let f = Fixture::new();
    f.commit(&[("a", "a")]);
    f.write("a", "b");
    f.repo
        .stash_save(&crate::stash::StashOptions {
            message: String::new(),
            paths: None,
            include_untracked: true,
            keep_index: false,
        })
        .unwrap();
    assert!(f.repo.discards().unwrap().is_empty());
}

/// Needs no `git lfs`: the content is copied, not made a pointer.
#[test]
fn saves_the_content_of_lfs_files() {
    let f = Fixture::new();
    f.commit(&[(
        ".gitattributes",
        "*.bin filter=lfs diff=lfs merge=lfs -text\n",
    )]);
    let pointer = format!(
        "version https://git-lfs.github.com/spec/v1\noid sha256:{}\nsize 5\n",
        "0".repeat(64)
    );
    // As git has it, past the filter.
    let id = f.repo.repo.blob(pointer.as_bytes()).unwrap();
    let mut index = f.repo.repo.index().unwrap();
    index
        .add(&git2::IndexEntry {
            ctime: git2::IndexTime::new(0, 0),
            mtime: git2::IndexTime::new(0, 0),
            dev: 0,
            ino: 0,
            mode: 0o100644,
            uid: 0,
            gid: 0,
            file_size: 0,
            id,
            flags: 0,
            flags_extended: 0,
            path: b"a.bin".to_vec(),
        })
        .unwrap();
    index.write().unwrap();
    let video = vec![7; 3_000_000];
    f.write("a.bin", &video);
    f.write("new.bin", &video);

    let id = f.discard(&["a.bin", "new.bin"]);
    assert_eq!(f.text("a.bin"), pointer);
    assert!(!f.path("new.bin").exists());
    assert_eq!(f.repo.discards().unwrap()[0].size, 6_000_000);
    assert!(f.restore(&id).is_empty());
    assert!(f.read("a.bin").unwrap() == video && f.read("new.bin").unwrap() == video);
}

#[test]
fn never_leaves_the_repository_for_a_forged_list() {
    let f = Fixture::new();
    f.commit(&[("a.txt", "one")]);
    f.write("a.txt", "two");
    let id = f.discard(&["a.txt"]);
    let list = f.store().join(&id).join(MANIFEST);
    let original = fs::read_to_string(&list).unwrap();
    let outside = f.dir.path().join("outside.txt");
    fs::write(&outside, "mine").unwrap();

    let absolute = outside.to_str().unwrap().replace('\\', "/");
    let paths = [
        "../outside.txt",
        "x/../../outside.txt",
        ".git/hooks/a",
        ".GIT/a",
        "",
        &absolute,
    ];
    let forged = paths
        .map(|path| original.replace("\"a.txt\"", &format!("{path:?}")))
        .into_iter()
        .chain([original.replace("\"content\":\"0\"", "\"content\":\"../../../config\"")]);
    for text in forged {
        assert_ne!(text, original);
        fs::write(&list, &text).unwrap();
        assert!(f.repo.restore_discard(&id, None, true).is_err(), "{text}");
        assert!(f.repo.discard_diff(&id).is_err(), "{text}");
        assert!(f.repo.discards().unwrap().is_empty());
    }
    assert_eq!(fs::read_to_string(outside).unwrap(), "mine");
    assert!(!f.path(".git/hooks/a").exists());

    fs::write(&list, original).unwrap();
    assert!(f.restore(&id).is_empty());
    assert_eq!(f.text("a.txt"), "two");
}
