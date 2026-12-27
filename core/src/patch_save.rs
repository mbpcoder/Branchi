//! Saving commits and uncommitted changes as patch files that `git am` and
//! `git apply` take, and [`crate::patch_apply`] too.

use std::fs;
use std::path::Path;

use anyhow::{bail, Context, Result};
use chrono::{DateTime, FixedOffset};
use git2::{Diff, DiffOptions, Oid};
use serde::{Deserialize, Serialize};

use crate::git::GitRepo;

#[derive(Debug, Deserialize)]
pub struct CommitsToSave {
    /// Newest first, as in the history.
    pub commits: Vec<String>,
    /// The file to write.
    pub file: String,
}

#[derive(Debug, Serialize)]
pub struct SavedCommits {
    pub saved: usize,
    /// Merges and commits without changes, which no patch can hold.
    pub left_out: usize,
}

#[derive(Debug, Deserialize)]
pub struct ChangesToSave {
    /// Files whose staged version is saved, as in
    /// [`GitRepo::commit_selected`].
    #[serde(default)]
    pub staged: Vec<String>,
    /// Files saved as they are on disk.
    #[serde(default)]
    pub worktree: Vec<String>,
    /// Only what isn't staged, as `git diff` shows it, instead of everything
    /// since the last commit.
    #[serde(default)]
    pub unstaged_only: bool,
    /// The file to write.
    pub file: String,
}

impl GitRepo {
    /// Writes commits to one file with a mail for each, oldest first, like
    /// `git format-patch --stdout`.
    pub fn save_commits_as_patch(&self, options: &CommitsToSave) -> Result<SavedCommits> {
        let mut commits = Vec::new();
        for id in options.commits.iter().rev() {
            let commit = self
                .repo
                .find_commit(Oid::from_str(id)?)
                .with_context(|| format!("commit not found: {id}"))?;
            if commit.parent_count() > 1 {
                continue;
            }
            let parent = commit.parents().next().map(|p| p.tree()).transpose()?;
            let diff = self.patch_diff(parent.as_ref(), &commit.tree()?)?;
            if diff.deltas().len() > 0 {
                commits.push((commit, diff));
            }
        }
        if commits.is_empty() {
            bail!("There is nothing to save: merges and empty commits have no patch.");
        }
        let mut mailbox = Vec::new();
        for (i, (commit, diff)) in commits.iter().enumerate() {
            mailbox.extend(mail(commit, diff, i + 1, commits.len())?);
        }
        write(&options.file, &mailbox)?;
        Ok(SavedCommits {
            saved: commits.len(),
            left_out: options.commits.len() - commits.len(),
        })
    }

    /// Writes uncommitted changes to a file, like `git diff --binary`.
    /// Changes nothing in the repository.
    pub fn save_changes_as_patch(&self, options: &ChangesToSave) -> Result<()> {
        let mut index = self.repo.index()?;
        // The one in memory is only borrowed.
        let result = self.changes_as_patch(&mut index, options);
        index.read(true)?;
        write(&options.file, &result?)
    }

    fn changes_as_patch(
        &self,
        index: &mut git2::Index,
        options: &ChangesToSave,
    ) -> Result<Vec<u8>> {
        if index.has_conflicts() {
            bail!("Resolve all conflicts before saving a patch.");
        }
        let (old, new) = if options.unstaged_only {
            let old = self.repo.find_tree(index.write_tree()?)?;
            for path in &options.worktree {
                self.add_to_index(index, path)?;
            }
            (Some(old), self.repo.find_tree(index.write_tree()?)?)
        } else {
            let head = self.repo.head().ok().and_then(|h| h.peel_to_commit().ok());
            let new =
                self.selected_tree(index, head.as_ref(), &options.staged, &options.worktree)?;
            (head.map(|head| head.tree()).transpose()?, new)
        };
        let diff = self.patch_diff(old.as_ref(), &new)?;
        if diff.deltas().len() == 0 {
            bail!("These files have no changes to save.");
        }
        diff_bytes(&diff)
    }

    /// A diff with everything needed to apply it.
    fn patch_diff(&self, old: Option<&git2::Tree>, new: &git2::Tree) -> Result<Diff<'_>> {
        let mut options = DiffOptions::new();
        options
            .show_binary(true)
            .id_abbrev(40)
            // Whatever `diff.noprefix` and the like say.
            .old_prefix("a/")
            .new_prefix("b/");
        let mut diff = self
            .repo
            .diff_tree_to_tree(old, Some(new), Some(&mut options))?;
        diff.find_similar(Some(git2::DiffFindOptions::new().renames(true)))?;
        Ok(diff)
    }
}

fn write(file: &str, content: &[u8]) -> Result<()> {
    fs::write(Path::new(file), content).with_context(|| format!("cannot write {file}"))
}

fn diff_bytes(diff: &Diff<'_>) -> Result<Vec<u8>> {
    let mut patch = Vec::new();
    diff.print(git2::DiffFormat::Patch, |_, _, line| {
        if matches!(line.origin(), '+' | '-' | ' ') {
            patch.push(line.origin() as u8);
        }
        patch.extend(line.content());
        true
    })?;
    Ok(patch)
}

fn mail(
    commit: &git2::Commit<'_>,
    diff: &Diff<'_>,
    number: usize,
    total: usize,
) -> Result<Vec<u8>> {
    let message = String::from_utf8_lossy(commit.message_bytes()).into_owned();
    let mut lines = message.trim().lines();
    // Up to the first empty line, as in `git log --oneline`.
    let subject: Vec<&str> = lines
        .by_ref()
        .map(str::trim)
        .take_while(|l| !l.is_empty())
        .collect();
    let body = lines.map(str::trim_end).collect::<Vec<_>>().join("\n");
    let author = commit.author();
    let name = String::from_utf8_lossy(author.name_bytes()).into_owned();
    let email = String::from_utf8_lossy(author.email_bytes()).into_owned();
    let when = author.when();
    let date = FixedOffset::east_opt(when.offset_minutes() * 60)
        .and_then(|zone| Some(DateTime::from_timestamp(when.seconds(), 0)?.with_timezone(&zone)))
        .context("the commit has an impossible date")?;

    let mut content = Vec::new();
    let mut before = true;
    for line in body.trim_matches('\n').lines() {
        // Else `git am` would take it for the end of the message, for the
        // next mail or for a header.
        let special = line.starts_with("diff -")
            || line.starts_with("Index: ")
            || line.starts_with("---")
            || line.starts_with("From ")
            || before && is_header(line);
        before &= line.is_empty();
        content.extend(if special { " " } else { "" }.bytes());
        content.extend(line.bytes());
        content.push(b'\n');
    }
    content.extend(b"---\n");
    let stats = git2::DiffStatsFormat::FULL | git2::DiffStatsFormat::INCLUDE_SUMMARY;
    content.extend(diff.stats()?.to_buf(stats, 72)?.iter());
    content.push(b'\n');
    content.extend(diff_bytes(diff)?);
    content.extend(b"-- \nBranchi\n\n");

    let prefix = match total {
        1 => "[PATCH]".to_string(),
        _ => format!("[PATCH {number}/{total}]"),
    };
    let mut mail = format!(
        "From {} Mon Sep 17 00:00:00 2001\nFrom: {} <{email}>\nDate: {}\nSubject: {prefix} {}\n",
        commit.id(),
        header_name(&name),
        date.format("%a, %-d %b %Y %H:%M:%S %z"),
        header_text(&subject.join(" ")),
    )
    .into_bytes();
    // `git am` drops carriage returns, unless they are encoded.
    let encoded = content.windows(2).any(|two| two == b"\r\n");
    if encoded || !message.is_ascii() {
        mail.extend(b"MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n");
        mail.extend(match encoded {
            true => b"Content-Transfer-Encoding: quoted-printable\n".as_slice(),
            false => b"Content-Transfer-Encoding: 8bit\n",
        });
    }
    mail.push(b'\n');
    if encoded {
        for byte in content {
            match byte {
                b'\n' | b' '..=b'<' | b'>'..=b'~' => mail.push(byte),
                byte => mail.extend(format!("={byte:02X}").bytes()),
            }
        }
    } else {
        mail.extend(content);
    }
    Ok(mail)
}

/// Whether `git am` would read `line`, at the start of a message, as a
/// header.
fn is_header(line: &str) -> bool {
    let name = line.split(':').next().unwrap_or_default();
    line.contains(':') && ["from", "subject", "date"].contains(&name.to_lowercase().as_str())
}

/// Headers only have ASCII; the rest is encoded, a few characters at a time.
fn header_text(text: &str) -> String {
    if text.bytes().all(|byte| matches!(byte, b' '..=b'~')) && !text.contains("=?") {
        return text.to_string();
    }
    const LONGEST: usize = 60;
    let mut words = vec![String::new()];
    for c in text.chars() {
        let mut encoded = String::new();
        for byte in c.encode_utf8(&mut [0; 4]).bytes() {
            match byte {
                b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' => encoded.push(byte as char),
                _ => encoded += &format!("={byte:02X}"),
            }
        }
        if words
            .last()
            .is_some_and(|word| word.len() + encoded.len() > LONGEST)
        {
            words.push(String::new());
        }
        words.last_mut().unwrap().push_str(&encoded);
    }
    let words: Vec<String> = words.iter().map(|w| format!("=?UTF-8?q?{w}?=")).collect();
    words.join("\n ")
}

fn header_name(name: &str) -> String {
    let special = |c: char| "()<>[]:;@\\,.\"".contains(c);
    if name.is_ascii() && name.contains(special) {
        return format!("\"{}\"", name.replace('\\', "\\\\").replace('"', "\\\""));
    }
    header_text(name)
}
