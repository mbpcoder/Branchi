//! Patches both ways between Branchi and the real `git`.

use super::*;
use crate::patch_file::{check_path, patch_info};
use crate::patch_save::{ChangesToSave, CommitsToSave};
use std::process::Command;

struct Fixture {
    dir: tempfile::TempDir,
}

const LINES: &str = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n";

impl Fixture {
    /// Repositories `a` and `b` with the same first commit.
    fn new() -> Self {
        let f = Self {
            dir: tempfile::tempdir().unwrap(),
        };
        f.git(".", &["init", "-q", "-b", "main", "a"]);
        f.set_up("a");
        f.write("a", "lines.txt", LINES);
        f.write("a", "dir/other.txt", "other\n");
        f.write("a", "data.bin", noise(5000, 1));
        f.commit("a", "first");
        f.git(".", &["clone", "-q", "a", "b"]);
        f.set_up("b");
        f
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
    }

    fn try_git(&self, repo: &str, args: &[&str]) -> std::result::Result<String, String> {
        let output = Command::new("git")
            .current_dir(self.dir.path().join(repo))
            .args(args)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .output()
            .unwrap();
        let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).trim_end().to_string();
        match output.status.success() {
            true => Ok(text(&output.stdout)),
            false => Err(text(&output.stderr) + &text(&output.stdout)),
        }
    }

    fn git(&self, repo: &str, args: &[&str]) -> String {
        self.try_git(repo, args)
            .unwrap_or_else(|e| panic!("{args:?}: {e}"))
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn write(&self, repo: &str, name: &str, content: impl AsRef<[u8]>) {
        let path = self.path(repo).join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, content).unwrap();
    }

    fn read(&self, repo: &str, name: &str) -> String {
        fs::read_to_string(self.path(repo).join(name)).unwrap()
    }

    fn commit(&self, repo: &str, message: &str) -> String {
        self.git(repo, &["add", "-A"]);
        self.git(repo, &["commit", "-qm", message]);
        self.git(repo, &["rev-parse", "HEAD"])
    }

    fn repo(&self, name: &str) -> GitRepo {
        GitRepo::open(self.path(name)).unwrap()
    }

    fn patch(&self) -> String {
        self.path("p.patch").to_string_lossy().into_owned()
    }

    /// Saves the commits of `a` after the first one.
    fn save(&self) -> String {
        let log = self.git("a", &["rev-list", "HEAD", "--not", ":/first"]);
        let commits = log.lines().map(str::to_string).collect();
        let file = self.patch();
        let options = CommitsToSave {
            commits,
            file: file.clone(),
        };
        self.repo("a").save_commits_as_patch(&options).unwrap();
        file
    }

    fn apply(&self, as_commits: bool) -> Result<MergeOutcome> {
        let file = self.patch();
        let info = patch_info(Path::new(&file))?;
        self.repo("b").apply_patch(&PatchToApply {
            file,
            digest: info.digest,
            as_commits,
        })
    }

    fn apply_text(&self, patch: impl AsRef<[u8]>, as_commits: bool) -> Result<MergeOutcome> {
        fs::write(self.patch(), patch).unwrap();
        self.apply(as_commits)
    }

    /// The branch, the index and every file, to see that nothing changed.
    fn everything(&self, repo: &str) -> (String, String, String, BTreeMap<PathBuf, Vec<u8>>) {
        let mut files = BTreeMap::new();
        let mut folders = vec![self.path(repo)];
        while let Some(folder) = folders.pop() {
            for entry in fs::read_dir(folder).unwrap() {
                let path = entry.unwrap().path();
                if path.ends_with(".git") {
                } else if path.is_dir() && !path.is_symlink() {
                    folders.push(path);
                } else {
                    let content = fs::read(&path).unwrap_or_default();
                    files.insert(path, content);
                }
            }
        }
        (
            self.git(repo, &["rev-parse", "HEAD", "--abbrev-ref", "HEAD"]),
            self.git(repo, &["ls-files", "-s"]),
            self.git(repo, &["status", "--porcelain"]),
            files,
        )
    }
}

fn noise(length: usize, seed: u32) -> Vec<u8> {
    let mut state = seed;
    let next = || {
        state = state.wrapping_mul(1_103_515_245).wrapping_add(12_345);
        (state >> 16) as u8
    };
    std::iter::repeat_with(next).take(length).collect()
}

fn is_conflict(outcome: &MergeOutcome) -> bool {
    matches!(outcome.result, MergeResult::Conflicts)
}

fn is_done(outcome: &MergeOutcome) -> bool {
    matches!(outcome.result, MergeResult::Committed)
}

#[cfg(unix)]
const AS_SAVED: &str = "--format=%T|%an|%ae|%ad|%B";

/// Commits of every kind in `a`.
#[cfg(unix)]
fn all_kinds(f: &Fixture) {
    let commit = |message: &str, author: &str, date: &str| {
        f.git("a", &["add", "-A"]);
        f.git(
            "a",
            &[
                "commit", "-q", "-m", message, "--author", author, "--date", date,
            ],
        );
    };
    f.write(
        "a",
        "lines.txt",
        LINES.replace("2\n", "two\n").replace("12\n", "twelve"),
    );
    f.write("a", "new file.txt", "a\n\n b\n");
    f.write("a", "empty", "");
    commit(
        "[core] Change lines\n\nWhy: because.\n\n  - indented",
        "Ali \"A.\" Reza, Jr. <ali@example.com>",
        "2020-02-29T12:30:00 +0330",
    );
    let mut data = noise(5000, 1);
    data[2500] ^= 1;
    f.write("a", "data.bin", &data);
    f.write("a", "more.bin", noise(70_000, 2));
    f.write("a", "zeros.bin", vec![0u8; 300_000]);
    f.write("a", "repeated.bin", b"\0abcabcabc".repeat(999));
    f.write("a", "latin.txt", b"caf\xe9\ncr\xe8me\n");
    f.write("a", "dos.txt", "one\r\ntwo\r\n");
    f.write("a", "نام.txt", "سلام\n");
    commit(
        "تغییر فایل‌ها، با یک عنوان طولانی که در یک سطر جا نمی‌شود = ?",
        "سارا محمدی <sara@example.com>",
        "2021-07-01T00:00:00 -0800",
    );
    fs::remove_file(f.path("a/empty")).unwrap();
    fs::remove_file(f.path("a/more.bin")).unwrap();
    f.git("a", &["mv", "dir/other.txt", "moved.txt"]);
    f.write("a", "dos.txt", "one\r\n2\r\nthree\r\n");
    f.write("a", "latin.txt", b"caf\xe9\ncr\xeame\n");
    let mode = fs::Permissions::from(std::os::unix::fs::PermissionsExt::from_mode(0o755));
    fs::set_permissions(f.path("a/lines.txt"), mode).unwrap();
    std::os::unix::fs::symlink("lines.txt", f.path("a/link")).unwrap();
    commit("Move", "Me <me@example.com>", "2022-01-01T10:00:00 +0000");
}

#[test]
#[cfg(unix)]
fn git_takes_saved_commits() {
    let f = Fixture::new();
    all_kinds(&f);
    let file = f.save();
    f.git("b", &["am", "-q", "--keep-non-patch", &file]);
    assert_eq!(
        f.git("b", &["log", AS_SAVED]),
        f.git("a", &["log", AS_SAVED])
    );
}

#[test]
#[cfg(unix)]
fn saved_commits_can_be_applied() {
    let f = Fixture::new();
    all_kinds(&f);
    f.save();
    assert!(is_done(&f.apply(true).unwrap()));
    assert_eq!(
        f.git("b", &["log", AS_SAVED]),
        f.git("a", &["log", AS_SAVED])
    );
    assert_eq!(f.git("b", &["status", "--porcelain"]), "");
    assert_eq!(f.git("b", &["log", "-1", "--format=%cn"]), "Me");
    // Once more there is nothing left to do.
    f.write("a", "lines.txt", "the end\n");
    let last = f.commit("a", "End");
    let options = CommitsToSave {
        commits: vec![last],
        file: f.patch(),
    };
    f.repo("a").save_commits_as_patch(&options).unwrap();
    assert!(is_done(&f.apply(true).unwrap()));
    let again = f.apply(true).unwrap();
    assert!(matches!(again.result, MergeResult::UpToDate), "{again:?}");
}

#[test]
#[cfg(unix)]
fn mails_of_git_can_be_applied() {
    let f = Fixture::new();
    all_kinds(&f);
    for option in ["--no-attach", "--attach", "--inline", "--cover-letter"] {
        let mails = Command::new("git")
            .current_dir(f.path("a"))
            .args(["format-patch", "--stdout", option, "HEAD~3"])
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .output()
            .unwrap();
        // The carriage returns in it are content.
        assert!(is_done(&f.apply_text(&mails.stdout, true).unwrap()));
        assert_eq!(
            f.git("b", &["log", AS_SAVED]),
            f.git("a", &["log", AS_SAVED]),
            "{option}"
        );
        f.git("b", &["reset", "-q", "--hard", "HEAD~3"]);
    }
}

#[test]
#[cfg(unix)]
fn a_series_becomes_uncommitted_changes() {
    let f = Fixture::new();
    all_kinds(&f);
    f.save();
    let head = f.git("b", &["rev-parse", "HEAD"]);
    assert!(is_done(&f.apply(false).unwrap()));
    assert_eq!(f.git("b", &["rev-parse", "HEAD"]), head);
    assert_eq!(f.git("b", &["diff", "--cached", "--name-only"]), "");
    f.git("b", &["add", "-A"]);
    assert_eq!(
        f.git("b", &["write-tree"]),
        f.git("a", &["rev-parse", "HEAD^{tree}"])
    );
}

#[test]
fn a_file_turned_into_windows_lines_is_read() {
    let f = Fixture::new();
    f.write("a", "lines.txt", LINES.replace("5\n", "five\n"));
    f.commit("a", "Five");
    let file = f.save();
    let text = fs::read_to_string(&file).unwrap().replace('\n', "\r\n");
    assert!(is_done(&f.apply_text(text, true).unwrap()));
    assert!(f.read("b", "lines.txt").contains("4\nfive\n6\n"));
    assert_eq!(f.git("b", &["log", "-1", "--format=%B"]), "Five");
}

#[test]
fn messages_survive_what_looks_like_a_patch() {
    let f = Fixture::new();
    f.write("a", "lines.txt", "x\n");
    let message = "Subject\n\nDate: a word\n\n---\ndiff --git a/x b/x\n\
                   From here Mon Sep 17 00:00:00 2001\nend";
    f.commit("a", message);
    f.write("a", "lines.txt", "y\n");
    f.commit("a", "Next");
    let file = f.save();
    assert!(is_done(&f.apply(true).unwrap()));
    let expected = "Subject\n\n Date: a word\n\n ---\n diff --git a/x b/x\n \
                    From here Mon Sep 17 00:00:00 2001\nend";
    assert_eq!(
        f.git("b", &["log", "-1", "--skip=1", "--format=%B"]),
        expected
    );
    f.git("b", &["reset", "-q", "--hard", "HEAD~2"]);
    f.git("b", &["am", "-q", &file]);
    assert_eq!(
        f.git("b", &["log", "-1", "--skip=1", "--format=%B"]),
        expected
    );
}

#[test]
fn merges_and_empty_commits_are_left_out() {
    let f = Fixture::new();
    let first = f.git("a", &["rev-parse", "HEAD"]);
    f.git("a", &["switch", "-qc", "side"]);
    f.write("a", "side.txt", "side\n");
    f.commit("a", "Side");
    f.git("a", &["switch", "-q", "main"]);
    f.git("a", &["commit", "-q", "--allow-empty", "-m", "Empty"]);
    f.git("a", &["merge", "-q", "side", "-m", "Merge"]);
    let log = f.git("a", &["rev-list", "HEAD", "--not", &first]);
    let mut options = CommitsToSave {
        commits: log.lines().map(str::to_string).collect(),
        file: f.patch(),
    };
    let saved = f.repo("a").save_commits_as_patch(&options).unwrap();
    assert_eq!((saved.saved, saved.left_out), (1, 2));
    assert!(is_done(&f.apply(true).unwrap()));
    assert_eq!(f.git("b", &["log", "-1", "--format=%s"]), "Side");
    options.commits.truncate(1);
    assert!(f.repo("a").save_commits_as_patch(&options).is_err());
}

/// `a` with one file staged, one not, one both and new ones.
fn changed(f: &Fixture) {
    f.write("a", "lines.txt", LINES.replace("1\n2\n", "1\n2 staged\n"));
    f.write("a", "dir/other.txt", "other\r\nstaged\n");
    f.git("a", &["add", "-A"]);
    let both = f.read("a", "lines.txt").replace("11\n", "11 not staged\n");
    f.write("a", "lines.txt", both);
    f.write("a", "data.bin", noise(5000, 7));
    f.write("a", "new/file one.txt", "new\n");
}

fn save_changes(f: &Fixture, staged: &[&str], worktree: &[&str], unstaged_only: bool) {
    let list = |paths: &[&str]| paths.iter().map(|path| path.to_string()).collect();
    let before = f.everything("a");
    f.repo("a")
        .save_changes_as_patch(&ChangesToSave {
            staged: list(staged),
            worktree: list(worktree),
            unstaged_only,
            file: f.patch(),
        })
        .unwrap();
    assert_eq!(f.everything("a"), before);
}

#[test]
fn saved_changes_fit_for_git_and_branchi() {
    let f = Fixture::new();
    changed(&f);
    let check = |expected: &[(&str, &str)]| {
        let start = f.everything("b");
        f.git("b", &["apply", "--check", &f.patch()]);
        f.git("b", &["apply", &f.patch()]);
        let by_git = f.everything("b");
        f.git("b", &["reset", "-q", "--hard"]);
        f.git("b", &["clean", "-qfd"]);
        assert_eq!(f.everything("b"), start);
        assert!(is_done(&f.apply(false).unwrap()));
        assert_eq!(f.everything("b"), by_git);
        let status = f.git("b", &["status", "--porcelain", "-uall"]);
        let status: Vec<_> = status.lines().map(|line| line.trim().split_at(2)).collect();
        let status: Vec<_> = status.iter().map(|(a, b)| (a.trim(), b.trim())).collect();
        assert_eq!(status, expected);
        f.git("b", &["reset", "-q", "--hard"]);
        f.git("b", &["clean", "-qfd"]);
    };
    save_changes(&f, &["lines.txt", "dir/other.txt"], &[], false);
    let patch = fs::read_to_string(f.patch()).unwrap();
    assert!(patch.contains("2 staged") && !patch.contains("not staged"));
    check(&[("M", "dir/other.txt"), ("M", "lines.txt")]);

    let all = ["lines.txt", "data.bin", "new/file one.txt"];
    save_changes(&f, &[], &all, false);
    let patch = fs::read_to_string(f.patch()).unwrap();
    assert!(patch.contains("2 staged") && patch.contains("11 not staged"));
    check(&[
        ("M", "data.bin"),
        ("M", "lines.txt"),
        ("??", "\"new/file one.txt\""),
    ]);

    save_changes(&f, &[], &all, true);
    let patch = fs::read_to_string(f.patch()).unwrap();
    assert!(!patch.contains("+2 staged") && patch.contains("11 not staged"));
    let text = f.git("a", &["diff", "--", "lines.txt"]);
    assert!(patch.contains(text.split_once("@@").unwrap().1));
}

#[test]
fn applies_next_to_and_into_changed_files() {
    let f = Fixture::new();
    f.write("a", "lines.txt", LINES.replace("11\n", "eleven\n"));
    f.commit("a", "Eleven");
    f.save();
    f.write("b", "lines.txt", format!("0\n{LINES}"));
    f.write("b", "dir/other.txt", "mine\n");
    f.git("b", &["add", "dir/other.txt"]);
    let before = f.git("b", &["ls-files", "-s"]);
    let error = f.apply(true).unwrap_err().to_string();
    assert!(error.contains("stash"), "{error}");
    assert!(is_done(&f.apply(false).unwrap()));
    assert_eq!(
        f.read("b", "lines.txt"),
        format!("0\n{LINES}").replace("11\n", "eleven\n")
    );
    assert_eq!(f.git("b", &["ls-files", "-s"]), before);
}

/// Three commits in `a`, of which the second conflicts with `b`.
fn conflicting(f: &Fixture) {
    f.write("a", "one.txt", "one\n");
    f.commit("a", "One");
    f.write("a", "lines.txt", LINES.replace("5\n", "five\n"));
    f.write("a", "two.txt", "two\n");
    f.commit("a", "Two");
    f.write("a", "three.txt", "three\n");
    f.commit("a", "Three");
    f.write("b", "lines.txt", LINES.replace("5\n", "FIVE\n"));
    f.commit("b", "Mine");
    f.save();
}

fn subjects(f: &Fixture, repo: &str) -> String {
    f.git(repo, &["log", "--format=%s"]).replace('\n', " ")
}

#[test]
fn commits_with_conflicts_are_continued() {
    let f = Fixture::new();
    conflicting(&f);
    f.write("b", "untracked.txt", "mine\n");
    let outcome = f.apply(true).unwrap();
    assert!(is_conflict(&outcome));
    assert_eq!(outcome.conflicts, ["lines.txt"]);
    let state = f.repo("b").merge_state().unwrap().unwrap();
    assert!(matches!(state.kind, MergeKind::PatchCommits));
    assert_eq!((state.step, state.total), (2, 3));
    assert_eq!(state.message, "Two");
    assert_eq!(state.conflicts, ["lines.txt"]);
    assert!(!state.unapplied);
    assert_eq!(subjects(&f, "b"), "One Mine first");
    assert!(f.read("b", "lines.txt").contains("<<<<<<<"));
    assert!(f
        .git("b", &["status"])
        .contains("in the middle of an am session"));
    // Neither a second one nor going on with the conflict works.
    assert!(f.apply(true).is_err());
    assert!(f.repo("b").continue_rebase(None).is_err());

    f.repo("b").resolve_conflict("lines.txt", "theirs").unwrap();
    f.repo("b").continue_rebase(Some("Two, changed")).unwrap();
    assert!(f.repo("b").merge_state().unwrap().is_none());
    assert_eq!(subjects(&f, "b"), "Three Two, changed One Mine first");
    assert_eq!(f.read("b", "lines.txt"), LINES.replace("5\n", "five\n"));
    assert_eq!(f.git("b", &["status", "--porcelain"]), "?? untracked.txt");
    assert_eq!(
        f.git("b", &["log", "-1", "--format=%s", "ORIG_HEAD"]),
        "Mine"
    );
}

#[test]
fn commits_with_conflicts_are_skipped_or_aborted() {
    let f = Fixture::new();
    conflicting(&f);
    let before = f.everything("b");
    f.apply(true).unwrap();
    f.repo("b").abort_merge().unwrap();
    assert_eq!(f.everything("b"), before);
    assert!(f.repo("b").merge_state().unwrap().is_none());

    f.apply(true).unwrap();
    f.repo("b").skip_rebase_commit().unwrap();
    assert_eq!(subjects(&f, "b"), "Three One Mine first");
    assert_eq!(f.git("b", &["status", "--porcelain"]), "");
    assert_eq!(f.read("b", "lines.txt"), LINES.replace("5\n", "FIVE\n"));
}

#[test]
fn git_can_go_on_with_the_commits() {
    let f = Fixture::new();
    conflicting(&f);
    let before = f.everything("b");
    f.apply(true).unwrap();
    f.git("b", &["am", "--abort"]);
    assert_eq!(f.everything("b"), before);

    f.apply(true).unwrap();
    f.write("b", "lines.txt", "resolved\n");
    f.git("b", &["add", "-A"]);
    f.git("b", &["am", "--continue"]);
    assert_eq!(subjects(&f, "b"), "Three Two One Mine first");
    assert!(f.repo("b").merge_state().unwrap().is_none());
    f.git("b", &["reset", "-q", "--hard", "HEAD~3"]);

    f.apply(true).unwrap();
    f.git("b", &["am", "--skip"]);
    assert_eq!(subjects(&f, "b"), "Three One Mine first");
}

#[test]
fn branchi_goes_on_where_git_stopped() {
    let f = Fixture::new();
    conflicting(&f);
    f.write("a", "lines.txt", LINES.replace("5\n", "six\n"));
    f.commit("a", "Four");
    f.save();
    f.apply(true).unwrap();
    let error = f.try_git("b", &["am", "--skip"]).unwrap_err();
    assert!(error.contains("Four"), "{error}");
    let state = f.repo("b").merge_state().unwrap().unwrap();
    assert_eq!((state.step, state.message.as_str()), (4, "Four"));
    f.repo("b").resolve_conflict("lines.txt", "theirs").unwrap();
    f.repo("b").continue_rebase(None).unwrap();
    assert_eq!(subjects(&f, "b"), "Four Three One Mine first");
}

#[test]
fn an_am_of_git_is_shown_but_not_touched() {
    let f = Fixture::new();
    conflicting(&f);
    f.try_git("b", &["am", "-3", &f.patch()]).unwrap_err();
    let state = f.repo("b").merge_state().unwrap().unwrap();
    assert!(matches!(state.kind, MergeKind::PatchCommits));
    let before = f.everything("b");
    for result in [
        f.repo("b").abort_merge().map(|_| ()),
        f.repo("b").skip_rebase_commit().map(|_| ()),
    ] {
        assert!(result.unwrap_err().to_string().contains("outside Branchi"));
    }
    assert_eq!(f.everything("b"), before);
}

#[test]
fn commits_made_meanwhile_are_not_lost() {
    let f = Fixture::new();
    conflicting(&f);
    f.apply(true).unwrap();
    f.write("b", "lines.txt", "by hand\n");
    f.commit("b", "By hand");
    assert!(f.repo("b").abort_merge().is_err());
    f.repo("b").continue_rebase(None).unwrap();
    assert_eq!(subjects(&f, "b"), "Three By hand One Mine first");
}

#[test]
fn aborting_and_skipping_keep_only_what_was_edited() {
    let f = Fixture::new();
    conflicting_change(&f);
    let discards = || f.repo("b").discards().unwrap();
    f.apply(false).unwrap();
    f.repo("b").abort_merge().unwrap();
    assert!(discards().is_empty(), "{:?}", discards());

    f.apply(false).unwrap();
    f.write("b", "lines.txt", "by hand\n");
    // Not staged any more, but aborting deletes it.
    f.git("b", &["rm", "-q", "--cached", "new/two.txt"]);
    f.write("b", "new/two.txt", "mine\n");
    f.repo("b").abort_merge().unwrap();
    assert!(!f.path("b/new").exists());
    let list = discards();
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].names, ["lines.txt", "new/two.txt"]);
    f.git("b", &["reset", "-q", "--hard"]);

    for skip in [true, false] {
        f.apply(true).unwrap();
        let finish = || match skip {
            true => f.repo("b").skip_rebase_commit().map(|_| ()),
            false => f.repo("b").abort_merge(),
        };
        finish().unwrap();
        assert_eq!(discards().len(), 1);
    }
    f.apply(true).unwrap();
    f.write("b", "lines.txt", "by hand\n");
    f.repo("b").skip_rebase_commit().unwrap();
    assert_eq!(discards().len(), 2);
    assert_eq!(discards()[0].names, ["lines.txt"]);
}

/// Another repository with other lines, so nothing can be merged.
fn unrelated(f: &Fixture) {
    fs::remove_dir_all(f.path("b")).unwrap();
    f.git(".", &["init", "-q", "-b", "main", "b"]);
    f.set_up("b");
    f.write("b", "lines.txt", "something\nelse\n");
    f.commit("b", "Mine");
}

#[test]
fn what_does_not_fit_changes_nothing() {
    let f = Fixture::new();
    conflicting(&f);
    unrelated(&f);
    let before = f.everything("b");
    for as_commits in [true, false] {
        let error = f.apply(as_commits).unwrap_err().to_string();
        assert!(
            error.contains("lines.txt") && !error.contains("two.txt"),
            "{error}"
        );
        assert_eq!(f.everything("b"), before);
        assert!(f.repo("b").merge_state().unwrap().is_none());
    }
}

#[test]
fn a_later_mail_that_does_not_fit_can_be_skipped() {
    let f = Fixture::new();
    conflicting(&f);
    let mails = fs::read_to_string(f.patch()).unwrap();
    let last = mails.rfind("From ").unwrap();
    let bad = "From: X <x@x>\nDate: Mon, 1 Jan 2024 00:00:00 +0000\nSubject: Bad\n\n---\n\
               --- a/lines.txt\n+++ b/lines.txt\n@@ -1 +1 @@\n-no\n+yes\n";
    let separator = "From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001\n";
    let mails = format!("{}{separator}{bad}{}", &mails[..last], &mails[last..]);
    assert!(is_conflict(&f.apply_text(mails, true).unwrap()));
    f.repo("b").resolve_conflict("lines.txt", "ours").unwrap();
    let error = f.repo("b").continue_rebase(None).unwrap_err().to_string();
    assert!(
        error.contains("\"Bad\"") && error.contains("lines.txt"),
        "{error}"
    );
    assert_eq!(subjects(&f, "b"), "Two One Mine first");
    let state = f.repo("b").merge_state().unwrap().unwrap();
    assert_eq!((state.step, state.message.as_str()), (3, "Bad"));
    assert!(state.unapplied);
    // Trying again isn't skipping.
    assert!(f.repo("b").continue_rebase(None).is_err());
    f.repo("b").skip_rebase_commit().unwrap();
    assert_eq!(subjects(&f, "b"), "Three Two One Mine first");
}

#[test]
fn untracked_files_are_not_overwritten() {
    let f = Fixture::new();
    conflicting(&f);
    for (name, as_commits, ignored) in [
        ("one.txt", true, true),
        ("two.txt", true, true),
        ("two.txt", false, true),
        ("two.txt", true, false),
        ("two.txt", false, false),
    ] {
        f.write("b", name, "precious\n");
        let ignore = if ignored { "one.txt\ntwo.txt\n" } else { "" };
        f.write("b", ".git/info/exclude", ignore);
        let before = f.everything("b");
        let result = f.apply(as_commits);
        assert!(result.is_err(), "{name} {as_commits} {}", f.read("b", name));
        assert_eq!(f.everything("b"), before, "{name}");
        assert!(f.repo("b").merge_state().unwrap().is_none());
        fs::remove_file(f.path("b").join(name)).unwrap();
    }
}

/// A change with a conflict, a new, a deleted and a renamed file.
fn conflicting_change(f: &Fixture) {
    f.write("a", "lines.txt", LINES.replace("5\n", "five\n"));
    f.write("a", "new/two.txt", "two\n");
    f.git("a", &["rm", "-q", "data.bin"]);
    f.git("a", &["mv", "dir/other.txt", "moved.txt"]);
    f.commit("a", "Two");
    f.save();
    f.write("b", "lines.txt", LINES.replace("5\n", "FIVE\n"));
    f.write("b", "staged.txt", "1\n");
    f.commit("b", "Mine");
    f.write("b", "staged.txt", "2\n");
    f.git("b", &["add", "-A"]);
    f.write("b", "staged.txt", "3\n");
    f.write("b", "untracked.txt", "mine\n");
}

#[test]
fn changes_with_conflicts_are_aborted_or_kept() {
    let f = Fixture::new();
    conflicting_change(&f);
    let before = f.everything("b");
    let outcome = f.apply(false).unwrap();
    assert!(is_conflict(&outcome));
    assert_eq!(outcome.conflicts, ["lines.txt"]);
    let state = f.repo("b").merge_state().unwrap().unwrap();
    assert!(matches!(state.kind, MergeKind::Patch));
    assert_eq!(state.message, "Two");
    let text = f.read("b", "lines.txt");
    assert!(text.contains("<<<<<<<") && text.contains("FIVE\n=======\nfive\n"));
    assert!(f.path("b/moved.txt").exists() && !f.path("b/data.bin").exists());
    f.write("b", "lines.txt", "half resolved\n");
    f.repo("b").abort_merge().unwrap();
    assert_eq!(f.everything("b"), before);
    assert!(!f.path("b/new").exists());
    assert!(f.repo("b").merge_state().unwrap().is_none());

    f.apply(false).unwrap();
    assert!(f.repo("b").continue_rebase(None).is_err());
    f.repo("b").resolve_conflict("lines.txt", "theirs").unwrap();
    assert!(f.repo("b").merge_state().unwrap().is_some());
    f.repo("b").continue_rebase(None).unwrap();
    assert!(f.repo("b").merge_state().unwrap().is_none());
    assert_eq!(subjects(&f, "b"), "Mine first");
    assert_eq!(f.read("b", "staged.txt"), "3\n");
    assert_eq!(f.git("b", &["show", ":staged.txt"]), "2");
    assert_eq!(f.read("b", "lines.txt"), LINES.replace("5\n", "five\n"));
}

#[test]
fn a_commit_ends_changes_with_conflicts() {
    let f = Fixture::new();
    conflicting_change(&f);
    f.apply(false).unwrap();
    f.repo("b").resolve_conflict("lines.txt", "theirs").unwrap();
    f.repo("b").commit_with_configured_identity("Done").unwrap();
    assert!(f.repo("b").merge_state().unwrap().is_none());
    assert_eq!(
        f.git("b", &["log", "-1", "--format=%s %P"])
            .split(' ')
            .count(),
        2
    );

    // Or one in a terminal.
    f.git("b", &["reset", "-q", "--hard", "HEAD~"]);
    f.apply(false).unwrap();
    f.commit("b", "In a terminal");
    assert!(f.repo("b").merge_state().unwrap().is_none());
}

#[test]
fn does_not_merge_into_files_with_changes() {
    let f = Fixture::new();
    conflicting_change(&f);
    f.write("b", "lines.txt", LINES.replace("5\n", "mine\n"));
    let before = f.everything("b");
    let error = f.apply(false).unwrap_err().to_string();
    assert!(
        error.contains("lines.txt") && !error.contains("staged"),
        "{error}"
    );
    assert_eq!(f.everything("b"), before);
}

#[test]
fn merges_from_the_original_without_conflicts() {
    let f = Fixture::new();
    f.write("a", "lines.txt", LINES.replace("11\n", "eleven\n"));
    f.commit("a", "Eleven");
    f.save();
    // Next to the change, so that its context doesn't fit.
    f.write("b", "lines.txt", LINES.replace("8\n", "eight\n"));
    f.commit("b", "Eight");
    let both = LINES.replace("8\n", "eight\n").replace("11\n", "eleven\n");
    assert!(is_done(&f.apply(false).unwrap()));
    assert_eq!(f.read("b", "lines.txt"), both);
    assert_eq!(f.git("b", &["status", "--porcelain"]), " M lines.txt");
    f.git("b", &["reset", "-q", "--hard"]);
    assert!(is_done(&f.apply(true).unwrap()));
    assert_eq!(f.read("b", "lines.txt"), both);
}

#[test]
fn applies_to_a_repository_without_commits() {
    let f = Fixture::new();
    f.write("a", "new.txt", "new\n");
    f.commit("a", "New");
    f.save();
    fs::remove_dir_all(f.path("b")).unwrap();
    f.git(".", &["init", "-q", "-b", "main", "b"]);
    f.set_up("b");
    assert!(is_done(&f.apply(true).unwrap()));
    assert_eq!(subjects(&f, "b"), "New");
    assert_eq!(f.git("b", &["status", "--porcelain"]), "");
}

#[test]
fn works_without_a_branch() {
    let f = Fixture::new();
    conflicting(&f);
    f.git("b", &["switch", "-q", "--detach"]);
    let before = f.everything("b");
    f.apply(true).unwrap();
    f.repo("b").abort_merge().unwrap();
    assert_eq!(f.everything("b"), before);
    f.apply(true).unwrap();
    f.repo("b").skip_rebase_commit().unwrap();
    assert_eq!(subjects(&f, "b"), "Three One Mine first");
    assert_eq!(f.git("b", &["log", "-1", "--format=%s", "main"]), "Mine");
}

#[test]
fn signing_that_fails_changes_nothing_or_waits() {
    let f = Fixture::new();
    conflicting(&f);
    for (name, value) in [
        ("commit.gpgsign", "true"),
        ("gpg.format", "ssh"),
        ("user.signingkey", "key"),
        ("gpg.ssh.program", "false"),
    ] {
        f.git("b", &["config", name, value]);
    }
    let failed = |result: Result<MergeOutcome>| {
        let error = result.unwrap_err();
        error.downcast::<SigningFailed>().unwrap().rebase_stopped
    };
    let unsigned = |run: &dyn Fn() -> Result<MergeOutcome>| {
        crate::signing::skip_signing(true);
        let result = run();
        crate::signing::skip_signing(false);
        result
    };
    let before = f.everything("b");
    assert!(!failed(f.apply(true)));
    assert_eq!(f.everything("b"), before);
    assert!(is_conflict(&unsigned(&|| f.apply(true)).unwrap()));
    // The commit that was resolved, with its message.
    f.repo("b").resolve_conflict("lines.txt", "theirs").unwrap();
    assert!(!failed(f.repo("b").continue_rebase(Some("Renamed"))));
    // A later one.
    f.git("b", &["config", "commit.gpgsign", "false"]);
    let git = f.path("b/.git/rebase-apply/0003");
    let third = fs::read(&git).unwrap();
    fs::write(
        &git,
        String::from_utf8_lossy(&third).replace("three.txt", "no/../x"),
    )
    .unwrap();
    assert!(f.repo("b").continue_rebase(None).is_err());
    fs::write(&git, third).unwrap();
    f.repo("b").skip_rebase_commit().unwrap();
    f.git("b", &["reset", "-q", "--hard", "ORIG_HEAD"]);
    f.apply(true).unwrap();
    f.git("b", &["config", "commit.gpgsign", "true"]);
    assert!(failed(f.repo("b").skip_rebase_commit()));
    let state = f.repo("b").merge_state().unwrap().unwrap();
    assert_eq!((state.step, state.message.as_str()), (3, "Three"));
    unsigned(&|| f.repo("b").continue_rebase(None)).unwrap();
    assert_eq!(subjects(&f, "b"), "Three One Mine first");
}

#[test]
fn large_files_stay_pointers() {
    let f = Fixture::new();
    if f.try_git("a", &["lfs", "version"]).is_err() {
        eprintln!("skipped: git lfs isn't installed");
        return;
    }
    for repo in ["a", "b"] {
        f.git(repo, &["lfs", "install", "--local"]);
    }
    // Made before the file was in Git LFS there.
    f.write("a", "big.psd", noise(3000, 3));
    f.commit("a", "Big");
    f.save();
    let attributes = "*.psd filter=lfs diff=lfs merge=lfs -text\n";
    f.write("b", ".gitattributes", attributes);
    f.commit("b", "Track");
    assert!(is_done(&f.apply(true).unwrap()));
    assert!(f
        .git("b", &["show", "HEAD:big.psd"])
        .starts_with("version https://git-lfs"));
    assert_eq!(fs::read(f.path("b/big.psd")).unwrap(), noise(3000, 3));
    assert_eq!(f.git("b", &["status", "--porcelain"]), "");

    // Between two that both track it, also if the patch says so itself.
    f.git("b", &["reset", "-q", "--hard", "HEAD~2"]);
    f.git("a", &["reset", "-q", "--hard", "HEAD~"]);
    f.write("a", ".gitattributes", attributes);
    f.commit("a", "Track");
    f.write("a", "big.psd", noise(4000, 4));
    f.commit("a", "Big");
    f.save();
    f.git("a", &["reset", "-q", "--hard", "HEAD~2"]);
    assert!(is_done(&f.apply(true).unwrap()));
    assert!(f
        .git("b", &["show", "HEAD:big.psd"])
        .starts_with("version https://git-lfs"));
    let mail = "From: X <x@x>\nDate: Mon, 1 Jan 2024 00:00:00 +0000\nSubject: Raw\n\n---\n\
                diff --git a/.gitattributes b/.gitattributes\n--- a/.gitattributes\n\
                +++ b/.gitattributes\n@@ -1 +1,2 @@\n *.psd filter=lfs diff=lfs merge=lfs -text\n\
                +*.raw filter=lfs\n\
                diff --git a/x.raw b/x.raw\nnew file mode 100644\n--- /dev/null\n\
                +++ b/x.raw\n@@ -0,0 +1 @@\n+raw\n";
    assert!(is_done(&f.apply_text(mail, true).unwrap()));
    assert!(f
        .git("b", &["show", "HEAD:x.raw"])
        .starts_with("version https://git-lfs"));
    assert_eq!(f.read("b", "x.raw"), "raw\n");
}

fn new_file(path: &str) -> String {
    format!("diff --git a/x b/x\nnew file mode 100644\n--- /dev/null\n+++ b/{path}\n@@ -0,0 +1 @@\n+x\n")
}

#[test]
fn refuses_paths_that_lead_elsewhere() {
    for path in [
        "/etc/passwd",
        "../x",
        "a/../../x",
        "a/./x",
        "a//x",
        "",
        ".git/config",
        "a/.git/hooks/x",
        ".GIT/config",
        ".git./config",
        ".git /config",
        "git~1/config",
        "GIT~1/x",
        ".git::$INDEX_ALLOCATION/config",
        ".g\u{200c}it/config",
        "a\\.git\\config",
        "a\\..\\..\\x",
        "x\0y",
    ] {
        assert!(check_path(path).is_err(), "{path:?}");
    }
    for path in [
        "a",
        ".gitignore",
        "a/.github/x",
        "git/x",
        "..a/b..",
        "a b/é",
        "...",
        "x~1",
    ] {
        assert!(check_path(path).is_ok(), "{path:?}");
    }
    if cfg!(not(windows)) {
        assert!(check_path("a\\b:c").is_ok());
    }

    let f = Fixture::new();
    let before = f.everything("b");
    let config = f.read("b", ".git/config");
    let renamed = |to: &str| {
        format!(
            "diff --git a/lines.txt b/x\nsimilarity index 100%\nrename from lines.txt\nrename to {to}\n"
        )
    };
    let mode_only = "diff --git a/.git/config b/.git/config\nold mode 100644\nnew mode 100755\n";
    let modules = "diff --git a/.gitmodules b/.gitmodules\nnew file mode 120000\n\
                   --- /dev/null\n+++ b/.gitmodules\n@@ -0,0 +1 @@\n+x\n\\ No newline at end of file\n";
    for patch in [
        new_file("../out.txt"),
        new_file("/tmp/out.txt"),
        new_file(".git/hooks/pre-commit"),
        new_file("\"b/.gi\\164/config\"").replace("b/\"", "\""),
        "--- /tmp/x\n+++ /tmp/x\n@@ -0,0 +1 @@\n+x\n".into(),
        renamed("../x"),
        renamed(".git/x"),
        mode_only.into(),
        modules.into(),
        // After one that is fine.
        new_file("fine.txt") + &new_file("../x"),
    ] {
        assert!(f.apply_text(&patch, false).is_err(), "{patch}");
        assert_eq!(f.everything("b"), before);
        assert_eq!(f.read("b", ".git/config"), config);
        assert!(!f.path("out.txt").exists() && !f.path("x").exists());
    }
}

#[test]
#[cfg(unix)]
fn refuses_to_go_through_links() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    fs::create_dir(f.path("outside")).unwrap();
    let mail = |patch: &str| {
        format!("From: X <x@x>\nDate: Mon, 1 Jan 2024 00:00:00 +0000\nSubject: S\n\n---\n{patch}")
    };
    let make_link = "diff --git a/link b/link\nnew file mode 120000\n--- /dev/null\n+++ b/link\n\
                     @@ -0,0 +1 @@\n+../outside\n\\ No newline at end of file\n";
    // One that git doesn't know, one made by the patch and one it knows.
    let check = |patch: &str| {
        let before = f.everything("b");
        for (patch, as_commits) in [(patch.to_string(), false), (mail(patch), true)] {
            let error = f.apply_text(&patch, as_commits).unwrap_err().to_string();
            assert!(error.contains("link"), "{error}");
            assert_eq!(f.everything("b"), before);
        }
        assert_eq!(fs::read_dir(f.path("outside")).unwrap().count(), 0);
    };
    f.write("b", ".git/info/exclude", "link\n");
    symlink("../outside", f.path("b/link")).unwrap();
    check(&new_file("link/x"));
    fs::remove_file(f.path("b/link")).unwrap();
    check(&(make_link.to_string() + &new_file("link/x")));
    // In two mails.
    let separator = "From 0 Mon Sep 17 00:00:00 2001\n";
    let two = format!(
        "{separator}{}{separator}{}",
        mail(make_link),
        mail(&new_file("link/x"))
    );
    for as_commits in [true, false] {
        let before = f.everything("b");
        assert!(f.apply_text(&two, as_commits).is_err());
        assert_eq!(f.everything("b"), before);
    }
    f.write("b", ".git/info/exclude", "");
    symlink("../outside", f.path("b/link")).unwrap();
    f.commit("b", "Link");
    check(&new_file("link/x"));
    // But a patch may put a folder in its place.
    let remove_link = "diff --git a/link b/link\ndeleted file mode 120000\n--- a/link\n\
                       +++ /dev/null\n@@ -1 +0,0 @@\n-../outside\n\\ No newline at end of file\n";
    f.apply_text(remove_link.to_string() + &new_file("link/x"), false)
        .unwrap();
    assert_eq!(f.read("b", "link/x"), "x\n");
    assert_eq!(fs::read_dir(f.path("outside")).unwrap().count(), 0);
}

#[test]
fn refuses_what_is_no_patch() {
    let f = Fixture::new();
    let hunk = "--- a/lines.txt\n+++ b/lines.txt\n";
    for (patch, reason) in [
        ("".to_string(), "no changes"),
        ("just text\n".to_string(), "no changes"),
        ("\0\u{1}\u{2}".repeat(1000), "no changes"),
        (format!("{hunk}@@ -1,3 +1,3 @@\n 1\n-2\n"), "in the middle"),
        (format!("{hunk}@@ -1,3 +1,3 @@\n 1\noops\n"), "unexpected"),
        (format!("{hunk}@@ -1 +1 @@\n-1\n-2\n+1\n"), "more lines"),
        (
            format!("{hunk}@@ -1,99999999999 +1 @@\n-1\n"),
            "can't be read",
        ),
        ("@@ -1 +1 @@\n-1\n+2\n".to_string(), "without a file name"),
        ("diff --cc a\n".to_string(), "merge"),
        (
            "diff --git a/x b/x\nindex 1111111..2222222 100644\nBinary files a/x and b/x differ\n"
                .to_string(),
            "missing",
        ),
        (
            format!(
                "diff --git a/x b/x\nnew file mode 100644\nindex {}..{}\nGIT binary patch\n\
                 literal 99999999999\n",
                "0".repeat(40),
                "1".repeat(40)
            ),
            "too large",
        ),
        (
            format!(
                "diff --git a/x b/x\nnew file mode 100644\nindex {}..{}\nGIT binary patch\n\
                 literal 5\nMcmZ<<<<<<\n\n",
                "0".repeat(40),
                "1".repeat(40)
            ),
            "damaged",
        ),
    ] {
        let error = f.apply_text(&patch, false).unwrap_err().to_string();
        assert!(error.contains(reason), "{patch}: {error}");
    }
    let large = fs::File::create(f.patch()).unwrap();
    large.set_len(300 * 1024 * 1024).unwrap();
    let error = f.apply(false).unwrap_err().to_string();
    assert!(error.contains("too large"), "{error}");
    fs::remove_file(f.patch()).unwrap();
    fs::create_dir(f.patch()).unwrap();
    assert!(f.apply(false).is_err());
}

#[test]
#[cfg(unix)]
fn a_damaged_patch_never_crashes() {
    let f = Fixture::new();
    all_kinds(&f);
    // Small enough to be hit in every part.
    f.git("a", &["reset", "-q", "--hard", "HEAD~3"]);
    f.write("a", "data.bin", noise(300, 9));
    f.write("a", "lines.txt", LINES.replace("5\n", "five\r\n"));
    f.git("a", &["mv", "dir/other.txt", "نام"]);
    f.commit("a", "All");
    f.save();
    let whole = fs::read(f.patch()).unwrap();
    let random = noise(whole.len() * 12, 77);
    for (round, bytes) in random.chunks_exact(12).enumerate().take(3000) {
        let mut patch = whole.clone();
        let place = |i: usize| {
            (usize::from(bytes[i]) << 16
                | usize::from(bytes[i + 1]) << 8
                | usize::from(bytes[i + 2]))
                % whole.len()
        };
        match round % 3 {
            0 => patch.truncate(place(0)),
            1 => patch[place(0)] = bytes[3],
            _ => drop(patch.drain(place(0).min(place(4))..place(0).max(place(4)))),
        }
        let repo = f.repo("b");
        let Ok(patch) = PatchFile::parse(patch) else {
            continue;
        };
        for part in &patch.parts {
            let head = repo.repo.head().unwrap().peel_to_tree().unwrap().id();
            let _ = repo.merge_patch(std::slice::from_ref(part), head, |_| Ok(()));
        }
    }
}

#[test]
fn a_patch_that_changed_since_it_was_shown_is_refused() {
    let f = Fixture::new();
    fs::write(f.patch(), new_file("x.txt")).unwrap();
    let digest = patch_info(Path::new(&f.patch())).unwrap().digest;
    fs::write(f.patch(), new_file("y.txt")).unwrap();
    let options = PatchToApply {
        file: f.patch(),
        digest,
        as_commits: false,
    };
    assert!(f.repo("b").apply_patch(&options).is_err());
}

#[test]
#[cfg(unix)]
fn shows_what_is_in_a_patch() {
    let f = Fixture::new();
    all_kinds(&f);
    let info = patch_info(Path::new(&f.save())).unwrap();
    assert_eq!(info.parts.len(), 3);
    let commit = info.parts[0].commit.as_ref().unwrap();
    assert_eq!(commit.author, "Ali \"A.\" Reza, Jr.");
    assert_eq!(
        commit.message,
        "[core] Change lines\n\nWhy: because.\n\n  - indented"
    );
    assert_eq!(commit.time, Some(1_582_966_800));
    let files = &info.parts[2].files;
    let moved = files
        .iter()
        .find(|file| file.entry.path == "moved.txt")
        .unwrap();
    assert_eq!(moved.old_path.as_deref(), Some("dir/other.txt"));
    let dos = files
        .iter()
        .find(|file| file.entry.path == "dos.txt")
        .unwrap();
    assert_eq!((dos.entry.additions, dos.entry.deletions), (2, 1));
    assert!(dos
        .entry
        .patch
        .as_ref()
        .unwrap()
        .starts_with("@@ -1,2 +1,3 @@\n"));
    let binary = files
        .iter()
        .find(|file| file.entry.path == "more.bin")
        .unwrap();
    assert!(binary.binary);
}

#[test]
fn aborting_never_leaves_the_repository_for_a_forged_note() {
    let f = Fixture::new();
    conflicting_change(&f);
    assert!(is_conflict(&f.apply(false).unwrap()));
    let note = f.path("b/.git").join(CHANGES);
    let original: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(&note).unwrap()).unwrap();
    f.write(".", "outside/file.txt", "mine\n");
    let forge = |path: &str| {
        let mut forged = original.clone();
        forged["before"][path] = serde_json::Value::Null;
        fs::write(&note, forged.to_string()).unwrap();
    };
    for path in [
        "../outside/file.txt",
        ".git/config",
        "x/../../outside/file.txt",
    ] {
        forge(path);
        assert!(f.repo("b").merge_state().unwrap().is_none(), "{path}");
        let _ = f.repo("b").abort_merge();
        assert_eq!(f.read(".", "outside/file.txt"), "mine\n");
        assert!(f.path("b/.git/config").exists());
    }
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink("../outside", f.path("b/link")).unwrap();
        forge("link/file.txt");
        f.repo("b").abort_merge().unwrap();
        assert_eq!(f.read(".", "outside/file.txt"), "mine\n");
        assert_eq!(f.read("b", "lines.txt").matches("<<<<").count(), 0);
    }
}
