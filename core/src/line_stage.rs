//! Staging and unstaging some lines of a file, picked from its diff.

use anyhow::{bail, Context, Result};
use serde::Deserialize;
use std::collections::HashSet;
use std::path::Path;

use crate::git::GitRepo;

/// Lines picked from the diff of one file.
#[derive(Debug, Clone, Deserialize)]
pub struct LineSelection {
    /// Picked from the staged diff, to unstage them; else from the unstaged
    /// one, to stage them.
    pub staged: bool,
    /// The diff they were picked from, as `working_file_diff` returned it.
    pub patch: String,
    /// Added lines, by line number in the new version.
    pub added: HashSet<u32>,
    /// Deleted lines, by line number in the old version.
    pub deleted: HashSet<u32>,
}

impl GitRepo {
    /// Stages (or unstages) only the picked lines of `path`. The file on
    /// disk isn't touched.
    pub fn stage_lines(&self, path: &str, selection: &LineSelection) -> Result<()> {
        let diff = self.working_diff(path, selection.staged)?;
        // Line numbers only mean something in the diff that was on screen.
        if Self::diff_to_patch(&diff)? != selection.patch {
            bail!("{path} has changed since. Refresh and try again.");
        }
        let delta = diff.get_delta(0).context("The file has no changes.")?;
        if delta.status() == git2::Delta::Conflicted {
            bail!("Resolve the conflicts in {path} first.");
        }
        let (old_mode, new_mode) = (delta.old_file().mode(), delta.new_file().mode());
        if [old_mode, new_mode]
            .iter()
            .any(|m| matches!(m, git2::FileMode::Link | git2::FileMode::Commit))
        {
            bail!("{path} can only be staged as a whole.");
        }
        if self.is_lfs(path)? {
            bail!("{path} is kept in Git LFS and can only be staged as a whole.");
        }
        let patch = git2::Patch::from_diff(&diff, 0)?
            .context("A binary file can only be staged as a whole.")?;

        let mut index = self.repo.index()?;
        let entry = index.get_path(Path::new(path), 0);
        // Both ways start from the index: it's the old side of the unstaged
        // diff and the new side of the staged one.
        let base = match &entry {
            Some(entry) => self.repo.find_blob(entry.id)?.content().to_vec(),
            None => Vec::new(),
        };
        let base: Vec<&[u8]> = base.split_inclusive(|byte| *byte == b'\n').collect();

        let mut out = Vec::new();
        let mut position = 0;
        let mut picked = 0;
        let mut changes = 0;
        for hunk_index in 0..patch.num_hunks() {
            let (hunk, lines) = patch.hunk(hunk_index)?;
            let (start, count) = if selection.staged {
                (hunk.new_start(), hunk.new_lines())
            } else {
                (hunk.old_start(), hunk.old_lines())
            };
            // Without lines on this side, `start` is the line before.
            let start = if count == 0 { start } else { start - 1 } as usize;
            for line in base.get(position..start).context("unexpected diff")? {
                push_line(&mut out, line);
            }
            position = start + count as usize;

            for line_index in 0..lines {
                let line = patch.line_in_hunk(hunk_index, line_index)?;
                let keep = match line.origin() {
                    ' ' => true,
                    '+' | '-' => {
                        let is_added = line.origin() == '+';
                        let is_picked = if is_added {
                            line.new_lineno()
                                .is_some_and(|n| selection.added.contains(&n))
                        } else {
                            line.old_lineno()
                                .is_some_and(|n| selection.deleted.contains(&n))
                        };
                        changes += 1;
                        picked += usize::from(is_picked);
                        // Staging takes over picked additions and drops
                        // picked deletions; unstaging is the reverse.
                        (is_added == is_picked) != selection.staged
                    }
                    // "\ No newline at end of file"
                    _ => continue,
                };
                if keep {
                    push_line(&mut out, line.content());
                }
            }
        }
        for line in base.get(position..).context("unexpected diff")? {
            push_line(&mut out, line);
        }

        if picked == 0 {
            bail!("No changed lines are selected.");
        }
        if picked == changes {
            // Also covers what isn't a line: the file being new, deleted or
            // made executable.
            return if selection.staged {
                self.unstage(path)
            } else {
                self.stage(path)
            };
        }

        let id = self.repo.blob(&out)?;
        let mode = match &entry {
            Some(entry) => entry.mode,
            None if selection.staged => u32::from(old_mode),
            None => u32::from(new_mode),
        };
        // No timestamps or size: git then compares the content itself.
        index.add(&git2::IndexEntry {
            ctime: git2::IndexTime::new(0, 0),
            mtime: git2::IndexTime::new(0, 0),
            dev: 0,
            ino: 0,
            mode,
            uid: 0,
            gid: 0,
            file_size: 0,
            id,
            flags: 0,
            flags_extended: 0,
            path: path.as_bytes().to_vec(),
        })?;
        index.write()?;
        Ok(())
    }
}

/// Appends `line`, first ending a line before it that had no newline (the
/// last one of its version, which isn't the last one any more).
fn push_line(out: &mut Vec<u8>, line: &[u8]) {
    if out.last().is_some_and(|byte| *byte != b'\n') {
        out.push(b'\n');
    }
    out.extend_from_slice(line);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo_with(text: &str) -> (tempfile::TempDir, GitRepo) {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        std::fs::write(dir.path().join("a.txt"), text).unwrap();
        repo.stage("a.txt").unwrap();
        repo.commit("init", "T", "t@example.com").unwrap();
        (dir, repo)
    }

    fn staged(repo: &GitRepo, path: &str) -> Option<String> {
        let mut index = repo.repo.index().unwrap();
        index.read(true).unwrap();
        let entry = index.get_path(Path::new(path), 0)?;
        let blob = repo.repo.find_blob(entry.id).unwrap();
        Some(String::from_utf8(blob.content().to_vec()).unwrap())
    }

    fn pick(repo: &GitRepo, path: &str, staged: bool, added: &[u32], deleted: &[u32]) {
        let selection = LineSelection {
            staged,
            patch: repo.working_file_diff(path, staged).unwrap(),
            added: added.iter().copied().collect(),
            deleted: deleted.iter().copied().collect(),
        };
        repo.stage_lines(path, &selection).unwrap();
    }

    #[test]
    fn stages_and_unstages_single_lines_across_hunks() {
        let old: String = (1..=20).map(|n| format!("{n}\n")).collect();
        let (dir, repo) = repo_with(&old);
        let new = old
            .replacen("2\n", "two\n", 1)
            .replace("15\n", "15\nextra a\nextra b\n")
            .replace("19\n", "");
        std::fs::write(dir.path().join("a.txt"), &new).unwrap();

        // "extra b" is line 17 of the new version.
        pick(&repo, "a.txt", false, &[17], &[]);
        let one = old.replace("15\n", "15\nextra b\n");
        assert_eq!(staged(&repo, "a.txt").unwrap(), one);

        // The rest of the second hunk: "extra a", and dropping 19.
        pick(&repo, "a.txt", false, &[16], &[20]);
        assert_eq!(
            staged(&repo, "a.txt").unwrap(),
            new.replacen("two\n", "2\n", 1)
        );

        // Unstage just "extra a" (line 16) again.
        pick(&repo, "a.txt", true, &[16], &[]);
        assert_eq!(staged(&repo, "a.txt").unwrap(), one.replace("19\n", ""));
        // Bring the deleted 19 back.
        pick(&repo, "a.txt", true, &[], &[19]);
        assert_eq!(staged(&repo, "a.txt").unwrap(), one);
        assert_eq!(
            std::fs::read_to_string(dir.path().join("a.txt")).unwrap(),
            new
        );
    }

    #[test]
    fn a_last_line_without_newline_is_not_joined() {
        let (dir, repo) = repo_with("a\nb");
        std::fs::write(dir.path().join("a.txt"), "a\nb\nc").unwrap();
        pick(&repo, "a.txt", false, &[3], &[]);
        assert_eq!(staged(&repo, "a.txt").unwrap(), "a\nb\nc");
    }

    #[test]
    fn new_and_deleted_files() {
        let (dir, repo) = repo_with("a\nb\n");
        std::fs::write(dir.path().join("new.txt"), "x\ny\n").unwrap();
        pick(&repo, "new.txt", false, &[2], &[]);
        assert_eq!(staged(&repo, "new.txt").unwrap(), "y\n");
        pick(&repo, "new.txt", true, &[1], &[]);
        assert_eq!(staged(&repo, "new.txt"), None);

        std::fs::remove_file(dir.path().join("a.txt")).unwrap();
        pick(&repo, "a.txt", false, &[], &[1]);
        assert_eq!(staged(&repo, "a.txt").unwrap(), "b\n");
        pick(&repo, "a.txt", false, &[], &[1]);
        assert_eq!(staged(&repo, "a.txt"), None);
        pick(&repo, "a.txt", true, &[], &[2]);
        assert_eq!(staged(&repo, "a.txt").unwrap(), "b\n");
    }

    #[test]
    fn refuses_a_diff_that_is_out_of_date() {
        let (dir, repo) = repo_with("a\n");
        std::fs::write(dir.path().join("a.txt"), "a\nb\nc\n").unwrap();
        let selection = LineSelection {
            staged: false,
            patch: repo.working_file_diff("a.txt", false).unwrap(),
            added: [2].into(),
            deleted: HashSet::new(),
        };
        std::fs::write(dir.path().join("a.txt"), "a\nz\nb\nc\n").unwrap();
        assert!(repo.stage_lines("a.txt", &selection).is_err());
        assert_eq!(staged(&repo, "a.txt").unwrap(), "a\n");
    }
}
