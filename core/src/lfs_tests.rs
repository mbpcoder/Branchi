//! Against the real `git lfs`, without which most of these do nothing.

use super::*;
use crate::git::FileStatus;
use crate::merge::MergeMode;

thread_local! {
    pub(super) static PRETEND_MISSING: Cell<bool> = const { Cell::new(false) };
}

struct Fixture {
    dir: tempfile::TempDir,
}

impl Fixture {
    /// A repository `r` with `a.bin` in Git LFS, committed by git as `one`,
    /// and its remote. `None` without `git lfs`.
    fn new() -> Option<Self> {
        if !is_installed() {
            eprintln!("skipped: git lfs isn't installed");
            return None;
        }
        let f = Self {
            dir: tempfile::tempdir().unwrap(),
        };
        f.git(".", &["init", "-q", "--bare", "-b", "main", "remote"]);
        f.git(".", &["init", "-q", "-b", "main", "r"]);
        f.set_up("r");
        let remote = f.dir.path().join("remote");
        f.git("r", &["remote", "add", "origin", &remote.to_string_lossy()]);
        f.git("r", &["lfs", "track", "*.bin"]);
        f.write("a.bin", "one");
        f.git("r", &["add", "-A"]);
        f.git("r", &["commit", "-qm", "one"]);
        Some(f)
    }

    fn set_up(&self, repo: &str) {
        for (name, value) in [
            ("user.name", "Me"),
            ("user.email", "me@example.com"),
            ("commit.gpgsign", "false"),
            ("core.autocrlf", "false"),
        ] {
            self.git(repo, &["config", name, value]);
        }
        self.git(repo, &["lfs", "install", "--local"]);
    }

    fn git(&self, dir: &str, args: &[&str]) -> String {
        let output = git(&self.dir.path().join(dir))
            .args(args)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .output()
            .unwrap();
        let said = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{args:?}: {said}");
        String::from_utf8_lossy(&output.stdout).trim().to_string()
    }

    fn repo(&self) -> GitRepo {
        GitRepo::open(self.dir.path().join("r")).unwrap()
    }

    fn write(&self, name: &str, text: &str) {
        fs::write(self.dir.path().join("r").join(name), text).unwrap();
    }

    fn read(&self, repo: &str, name: &str) -> String {
        fs::read_to_string(self.dir.path().join(repo).join(name)).unwrap()
    }

    fn commit(&self, name: &str, text: &str) {
        self.write(name, text);
        let repo = self.repo();
        repo.stage(name).unwrap();
        repo.commit_with_configured_identity(text).unwrap();
    }

    /// Fails if a file is in the commits as it is, or lost.
    fn check(&self) {
        self.git("r", &["lfs", "fsck"]);
        assert_eq!(self.git("r", &["status", "--porcelain"]), "");
        assert!(self.repo().status().unwrap().is_empty());
    }

    /// Removes the contents, as if they were never downloaded.
    fn forget(&self) {
        fs::remove_dir_all(self.dir.path().join("r/.git/lfs/objects")).unwrap();
    }
}

fn stash() -> crate::stash::StashOptions {
    serde_json::from_str(r#"{"message": "", "include_untracked": false, "keep_index": false}"#)
        .unwrap()
}

fn pointer(text: &str) -> String {
    Pointer {
        oid: hex(&Sha256::digest(text)),
        size: text.len() as u64,
        extended: false,
    }
    .text()
}

#[test]
fn reads_pointers() {
    let text = pointer("one");
    let parsed = Pointer::parse(text.as_bytes()).unwrap();
    assert_eq!(parsed.text(), text);
    assert_eq!(parsed.size, 3);
    let oid = parsed.oid;
    for bad in [
        "",
        "version https://git-lfs.github.com/spec/v1\n",
        &format!("oid sha256:{oid}\nsize 3\n"),
        // Would leave the folder.
        &text.replace(&oid[..6], "../../"),
        &text.replace("size 3", "size x"),
        &format!("{text}{}", "x y\n".repeat(400)),
    ] {
        assert_eq!(Pointer::parse(bad.as_bytes()), None, "{bad}");
    }
    let extended = text.replace("oid", "ext-0-foo sha256:0\noid");
    assert!(Pointer::parse(extended.as_bytes()).unwrap().extended);
}

#[test]
fn reads_attributes() {
    let text = "# *.x filter=lfs\n*.psd filter=lfs diff=lfs merge=lfs -text\n*.txt text\n\
                my[[:space:]]file.bin filter=lfs -text\r\n\"a b\" filter=lfs\n*.y filter=lfsx\n";
    assert_eq!(
        patterns_in(text.as_bytes()),
        ["*.psd", "my file.bin", "a b"]
    );
}

#[test]
fn knows_the_hook_of_lfs() {
    let Some(f) = Fixture::new() else { return };
    let hook = f.read("r", ".git/hooks/pre-push");
    assert!(is_lfs_hook(&hook), "{hook}");
    assert!(!is_lfs_hook(&format!("{hook}\nnpm test\n")));
    assert!(!is_lfs_hook("#!/bin/sh\n"));
}

#[test]
fn commits_pointers() {
    let Some(f) = Fixture::new() else { return };
    f.commit("a.bin", "two");
    f.commit("b.bin", &"big".repeat(100_000));
    f.commit("empty.bin", "");
    f.commit("c.txt", "text");
    assert_eq!(f.git("r", &["show", "HEAD~3:a.bin"]), pointer("two").trim());
    assert_eq!(f.git("r", &["show", "HEAD:c.txt"]), "text");
    f.check();
}

#[test]
fn an_untouched_file_is_no_change() {
    let Some(f) = Fixture::new() else { return };
    // Another time, so that the content is compared.
    f.write("a.bin", "one");
    assert!(f.repo().status().unwrap().is_empty());
    f.write("a.bin", "two");
    let status = f.repo().status().unwrap();
    assert_eq!(status[0].unstaged, Some(FileStatus::Modified));
    let diff = f.repo().working_file_diff("a.bin", false).unwrap();
    assert!(diff.contains("+oid sha256:"), "{diff}");
    // Looking doesn't store anything.
    let new = Pointer::parse(pointer("two").as_bytes()).unwrap();
    assert_eq!(new.find(&f.dir.path().join("r/.git/lfs")), None);
}

#[test]
fn remembers_hashes_until_the_file_changes() {
    let Some(f) = Fixture::new() else { return };
    let file = f.dir.path().join("r/a.bin");
    let set_age = |seconds| {
        let time = SystemTime::now() - Duration::from_secs(seconds);
        let file = File::options().write(true).open(&file).unwrap();
        file.set_modified(time).unwrap();
    };
    let diff = || f.repo().working_file_diff("a.bin", false).unwrap();
    let oid = |text: &str| hex(&Sha256::digest(text));
    f.write("a.bin", "two");
    set_age(100);
    assert!(diff().contains(&oid("two")));
    assert!(diff().contains(&oid("two")));
    f.write("a.bin", "six");
    set_age(50);
    assert!(diff().contains(&oid("six")));
    // Never used for a commit.
    f.write("a.bin", "ten");
    set_age(50);
    let repo = f.repo();
    repo.stage("a.bin").unwrap();
    repo.commit_with_configured_identity("ten").unwrap();
    assert_eq!(f.git("r", &["show", "HEAD:a.bin"]), pointer("ten").trim());
}

#[test]
fn checkouts_bring_the_content() {
    let Some(f) = Fixture::new() else { return };
    f.git("r", &["branch", "old"]);
    f.commit("a.bin", "two");
    f.repo().checkout_branch("old").unwrap();
    assert_eq!(f.read("r", "a.bin"), "one");
    f.check();
    f.repo().checkout_detached("main").unwrap();
    assert_eq!(f.read("r", "a.bin"), "two");
    f.write("a.bin", "changed");
    f.repo().discard_files(&["a.bin"]).unwrap();
    assert_eq!(f.read("r", "a.bin"), "two");
    f.check();
}

#[test]
fn stashes_and_merges() {
    let Some(f) = Fixture::new() else { return };
    f.git("r", &["branch", "old"]);
    f.commit("a.bin", "two");
    f.write("a.bin", "stashed");
    let id = {
        let repo = f.repo();
        repo.stash_save(&stash()).unwrap();
        assert_eq!(f.read("r", "a.bin"), "two");
        repo.stashes().unwrap()[0].id.clone()
    };
    f.repo().stash_apply(&id, true).unwrap();
    assert_eq!(f.read("r", "a.bin"), "stashed");
    f.repo().discard_files(&["a.bin"]).unwrap();

    f.repo().checkout_branch("old").unwrap();
    f.commit("b.bin", "bee");
    f.repo().merge("main", MergeMode::Merge, "merged").unwrap();
    assert_eq!(f.read("r", "a.bin"), "two");
    f.check();
}

#[test]
fn a_conflict_takes_one_side() {
    let Some(f) = Fixture::new() else { return };
    f.git("r", &["branch", "old"]);
    f.commit("a.bin", "ours");
    f.repo().checkout_branch("old").unwrap();
    f.commit("a.bin", "theirs");
    f.repo().checkout_branch("main").unwrap();
    for (side, text) in [("ours", "ours"), ("theirs", "theirs")] {
        let outcome = f.repo().merge("old", MergeMode::Merge, "m").unwrap();
        assert_eq!(outcome.conflicts, ["a.bin"]);
        f.repo().resolve_conflict("a.bin", side).unwrap();
        assert_eq!(f.read("r", "a.bin"), text);
        assert_eq!(f.git("r", &["show", ":a.bin"]), pointer(text).trim());
        f.repo().abort_merge().unwrap();
        assert_eq!(f.read("r", "a.bin"), "ours");
    }
    f.check();
}

#[test]
fn uploads_and_downloads() {
    let Some(f) = Fixture::new() else { return };
    // Works without the hook too.
    fs::remove_file(f.dir.path().join("r/.git/hooks/pre-push")).unwrap();
    f.commit("a.bin", "two");
    f.repo().push("main", Some("origin")).unwrap();
    let store = f.dir.path().join("remote/lfs");
    for text in ["one", "two"] {
        let pointer = Pointer::parse(pointer(text).as_bytes()).unwrap();
        assert!(pointer.find(&store).is_some(), "{text}");
    }

    let url = f.dir.path().join("remote");
    let to = f.dir.path().join("clone");
    let clone = GitRepo::clone(&url.to_string_lossy(), &to).unwrap();
    assert_eq!(f.read("clone", "a.bin"), pointer("two"));
    let state = clone.lfs_state().unwrap();
    assert_eq!((state.used, state.missing), (true, vec!["a.bin".into()]));
    assert!(clone.status().unwrap().is_empty());
    clone.lfs_download().unwrap();
    assert_eq!(f.read("clone", "a.bin"), "two");
    let clone = GitRepo::open(&to).unwrap();
    assert!(clone.lfs_state().unwrap().missing.is_empty());
    assert!(clone.status().unwrap().is_empty());
}

#[test]
fn a_failed_upload_stops_the_push() {
    let Some(f) = Fixture::new() else { return };
    f.forget();
    fs::remove_file(f.dir.path().join("r/a.bin")).unwrap();
    f.repo().push("main", Some("origin")).unwrap_err();
    assert_eq!(f.git("remote", &["for-each-ref"]), "");
}

#[test]
fn missing_content_is_no_change() {
    let Some(f) = Fixture::new() else { return };
    f.git("r", &["branch", "old"]);
    f.commit("a.bin", "two");
    f.forget();
    f.repo().checkout_branch("old").unwrap();
    assert_eq!(f.read("r", "a.bin"), pointer("one"));
    assert!(f.repo().status().unwrap().is_empty());
    assert_eq!(f.repo().lfs_state().unwrap().missing, ["a.bin"]);
    // Nor when it's committed again.
    f.commit("c.txt", "c");
    f.repo().stage("a.bin").unwrap();
    assert_eq!(f.git("r", &["show", ":a.bin"]), pointer("one").trim());
}

#[test]
fn without_lfs_only_changed_files_are_refused() {
    let Some(f) = Fixture::new() else { return };
    f.git("r", &["branch", "old"]);
    f.commit("a.bin", "two");
    PRETEND_MISSING.set(true);
    f.repo().checkout_branch("old").unwrap();
    assert_eq!(f.read("r", "a.bin"), "one");
    f.repo().checkout_branch("main").unwrap();
    assert!(!f.repo().lfs_state().unwrap().installed);
    f.commit("c.txt", "c");

    f.write("a.bin", "three");
    let error = format!("{:#}", f.repo().stage("a.bin").unwrap_err());
    assert!(error.contains("Git LFS isn't installed"), "{error}");
    let status = f.repo().status().unwrap();
    assert_eq!((status.len(), status[0].staged.as_ref()), (1, None));
    let repo = f.repo();
    repo.stash_save(&stash()).unwrap_err();
    assert_eq!(f.read("r", "a.bin"), "three");
    let error = format!("{:#}", f.repo().push("main", None).unwrap_err());
    assert!(error.contains("Git LFS isn't installed"), "{error}");
    f.repo().discard_files(&["a.bin"]).unwrap();
    assert_eq!(f.read("r", "a.bin"), "two");
    PRETEND_MISSING.set(false);
    f.check();
}

#[test]
fn tracks_and_untracks() {
    let Some(f) = Fixture::new() else { return };
    f.commit("d.psd", "picture");
    f.commit("my [1].txt", "text");
    let repo = f.repo();
    repo.lfs_track("*.psd", false).unwrap();
    repo.lfs_track("my [1].txt", true).unwrap();
    assert!(repo.lfs_track(" ", false).is_err());
    let names = |repo: &GitRepo| -> Vec<String> {
        let patterns = repo.lfs_patterns().unwrap();
        patterns.into_iter().map(|p| p.pattern).collect()
    };
    assert_eq!(names(&repo).len(), 3);
    assert!(f.repo().is_lfs("my [1].txt").unwrap());
    assert!(!f.repo().is_lfs("my 1.txt").unwrap());
    // Those committed before are to be committed again.
    let changed: Vec<String> = f
        .repo()
        .status()
        .unwrap()
        .into_iter()
        .map(|e| e.path)
        .collect();
    assert_eq!(changed, [".gitattributes", "d.psd", "my [1].txt"]);
    for path in &changed {
        f.repo().stage(path).unwrap();
    }
    f.repo().commit_with_configured_identity("lfs").unwrap();
    assert_eq!(
        f.git("r", &["show", "HEAD:d.psd"]),
        pointer("picture").trim()
    );
    f.check();

    // Other lines stay.
    let file = f.read("r", ".gitattributes");
    f.write(".gitattributes", &format!("# note\r\n{file}*.txt text"));
    for pattern in repo.lfs_patterns().unwrap() {
        repo.lfs_untrack(&pattern.pattern, &pattern.file).unwrap();
    }
    assert!(names(&f.repo()).is_empty());
    assert_eq!(f.read("r", ".gitattributes"), "# note\r\n*.txt text");
    assert!(!f.repo().lfs_state().unwrap().used);
}

#[test]
fn lines_of_a_pointer_are_not_staged() {
    let Some(f) = Fixture::new() else { return };
    f.write("a.bin", "two");
    let patch = f.repo().working_file_diff("a.bin", false).unwrap();
    let selection = serde_json::json!({
        "staged": false, "patch": patch, "added": [2], "deleted": []
    });
    let selection = serde_json::from_value(selection).unwrap();
    let error = f.repo().stage_lines("a.bin", &selection).unwrap_err();
    assert!(error.to_string().contains("Git LFS"), "{error}");
}
