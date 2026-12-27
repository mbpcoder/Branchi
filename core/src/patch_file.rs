//! Reading patch files: the diffs `git diff` and `git format-patch` write,
//! and the mails around the latter. They come from anywhere, so nothing in
//! them is trusted: see [`check_path`] for the paths they may name.

use std::fs;
use std::io::Read;
use std::path::Path;

use anyhow::{bail, Context, Result};
use chrono::DateTime;
use git2::{ObjectType, Oid};
use serde::Serialize;

use crate::git::{DiffFileEntry, FileStatus};

/// Larger patch files are refused, as are larger files made by them.
const MAX_PATCH: u64 = 200 * 1024 * 1024;
const MAX_CONTENT: usize = 512 * 1024 * 1024;

/// What a preview shows of the diffs, together.
const MAX_SHOWN: usize = 4 * 1024 * 1024;

/// Comparisons of lines after which looking for a hunk's place is given up.
const MAX_SEARCH: usize = 200_000_000;

pub(crate) const LINK: u32 = 0o120000;
pub(crate) const SUBMODULE: u32 = 0o160000;
const FILE: u32 = 0o100644;

/// A patch file: one part for each mail in it, or a single one.
#[derive(Debug)]
pub(crate) struct PatchFile {
    pub parts: Vec<Part>,
    /// By which a change to the file is noticed.
    pub digest: String,
}

#[derive(Debug)]
pub(crate) struct Part {
    /// `None` for a plain diff.
    pub mail: Option<Mail>,
    /// The mail as it was, for `git am` to go on with.
    pub raw: Vec<u8>,
    /// Without the mail's headers and message.
    pub text: Vec<u8>,
    pub files: Vec<FilePatch>,
}

/// The commit a mail stands for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Mail {
    pub name: String,
    pub email: String,
    /// Seconds, and the offset from UTC in minutes.
    pub date: Option<(i64, i32)>,
    pub message: String,
}

impl Mail {
    pub fn summary(&self) -> &str {
        self.message.lines().next().unwrap_or_default()
    }

    pub fn author(&self) -> Result<git2::Signature<'static>> {
        let name = match self.name.is_empty() {
            true => &self.email,
            false => &self.name,
        };
        match self.date {
            Some((seconds, offset)) => {
                git2::Signature::new(name, &self.email, &git2::Time::new(seconds, offset))
            }
            None => git2::Signature::now(name, &self.email),
        }
        .context("the patch has no usable author")
    }
}

/// What a patch does to one file.
#[derive(Debug, Default)]
pub(crate) struct FilePatch {
    /// `None` for a new file.
    pub old: Option<String>,
    /// `None` for a deleted one.
    pub new: Option<String>,
    /// `old` stays.
    pub copy: bool,
    pub old_mode: Option<u32>,
    pub new_mode: Option<u32>,
    /// The start of the blob's id before and after, in hex.
    pub old_id: String,
    pub new_id: String,
    pub change: Change,
}

#[derive(Debug)]
pub(crate) enum Change {
    /// Without any for a new name or mode only.
    Lines(Vec<Hunk>),
    Binary {
        /// As the difference to the old content, not as a whole.
        delta: bool,
        size: usize,
        /// Where the encoded lines are.
        data: Span,
    },
}

impl Default for Change {
    fn default() -> Self {
        Self::Lines(Vec::new())
    }
}

/// A place in [`Part::text`]. Small, as there is one for each line.
type Span = (u32, u32);

#[derive(Debug)]
pub(crate) struct Hunk {
    old_start: usize,
    old_count: usize,
    /// With the header.
    span: Span,
    /// Each with its `+`, `-` or space.
    lines: Vec<Span>,
}

fn at(text: &[u8], span: Span) -> &[u8] {
    &text[span.0 as usize..span.1 as usize]
}

impl Hunk {
    fn lines<'a>(&'a self, text: &'a [u8]) -> impl Iterator<Item = (u8, &'a [u8])> {
        self.lines.iter().map(|span| {
            let line = at(text, *span);
            match line[0] {
                // Some programs leave out the space of an empty line.
                b'\n' => (b' ', line),
                kind => (kind, &line[1..]),
            }
        })
    }
}

impl FilePatch {
    /// The name to show.
    pub fn path(&self) -> &str {
        let path = self.new.as_ref().or(self.old.as_ref());
        path.map(String::as_str).unwrap_or_default()
    }

    pub fn is_submodule(&self) -> bool {
        self.old_mode == Some(SUBMODULE) || self.new_mode == Some(SUBMODULE)
    }

    /// Whether only its name or mode changes.
    pub fn keeps_content(&self) -> bool {
        matches!(&self.change, Change::Lines(hunks) if hunks.is_empty())
    }

    /// The new content, or `None` if this doesn't fit `old`.
    pub fn apply(&self, text: &[u8], old: &[u8]) -> Result<Option<Vec<u8>>> {
        let (delta, size, data) = match &self.change {
            Change::Lines(hunks) => return Ok(apply_hunks(text, hunks, old)),
            Change::Binary { delta, size, data } => (*delta, *size, *data),
        };
        let is = |content: &[u8], id: &str| -> Result<bool> {
            let found = Oid::hash_object(ObjectType::Blob, content)?;
            Ok(found.to_string().starts_with(id))
        };
        if self.old.is_some() && !is(old, &self.old_id)? {
            return Ok(None);
        }
        let broken = || format!("the content of {} in the patch is damaged", self.path());
        let data = base85(at(text, data)).with_context(broken)?;
        let data = inflate(&data, size).with_context(broken)?;
        let new = match delta {
            true => apply_delta(old, &data).with_context(broken)?,
            false => data,
        };
        if self.new.is_some() && !is(&new, &self.new_id)? {
            bail!("{}", broken());
        }
        Ok(Some(new))
    }
}

/// `git apply` allows no difference in the lines, but other line numbers;
/// so does this.
fn apply_hunks(text: &[u8], hunks: &[Hunk], old: &[u8]) -> Option<Vec<u8>> {
    if hunks.is_empty() {
        return Some(old.to_vec());
    }
    let image: Vec<&[u8]> = old.split_inclusive(|byte| *byte == b'\n').collect();
    let mut new = Vec::with_capacity(old.len());
    // Up to where `image` is dealt with, and how far off the hunks are.
    let mut done = 0;
    let mut shift = 0isize;
    let mut budget = MAX_SEARCH;
    for hunk in hunks {
        let before: Vec<&[u8]> = hunk
            .lines(text)
            .filter(|(kind, _)| *kind != b'+')
            .map(|(_, line)| line)
            .collect();
        let from_start = hunk.old_start <= 1;
        // Without lines after the change, it was at the end.
        let to_end = hunk
            .lines
            .last()
            .is_none_or(|line| matches!(at(text, *line)[0], b'+' | b'-'));
        let start = match hunk.old_count {
            0 => hunk.old_start,
            _ => hunk.old_start.saturating_sub(1),
        };
        let last = image.len().checked_sub(before.len())?;
        let mut fits = |place: usize| {
            if place < done
                || place > last
                || from_start && place != 0
                || to_end && place != last
                || budget == 0
            {
                return false;
            }
            let same = image[place..]
                .iter()
                .zip(&before)
                .take_while(|(a, b)| a == b)
                .count();
            budget = budget.saturating_sub(same + 1);
            same == before.len()
        };
        let guess = start
            .saturating_add_signed(shift)
            .clamp(done.min(last), last);
        let place = (0..=image.len()).find_map(|away| {
            let after = Some(guess + away).filter(|place| *place <= last);
            let before = guess.checked_sub(away);
            [after, before]
                .into_iter()
                .flatten()
                .find(|place| fits(*place))
        })?;
        shift = place as isize - start as isize;
        new.extend(image[done..place].iter().copied().flatten());
        for (kind, line) in hunk.lines(text) {
            if kind != b'-' {
                new.extend(line);
            }
        }
        done = place + before.len();
    }
    new.extend(image[done..].iter().copied().flatten());
    Some(new)
}

// ---- The file ----

/// One part of a patch file, for the UI.
#[derive(Debug, Serialize)]
pub struct PatchPart {
    /// Set for the mail of a commit.
    pub commit: Option<PatchCommit>,
    pub files: Vec<PatchedFile>,
}

#[derive(Debug, Serialize)]
pub struct PatchCommit {
    pub message: String,
    pub author: String,
    pub email: String,
    /// Unix seconds; `None` without a date that can be read.
    pub time: Option<i64>,
}

#[derive(Debug, Serialize)]
pub struct PatchedFile {
    #[serde(flatten)]
    pub entry: DiffFileEntry,
    /// The name before, of a renamed or copied file.
    pub old_path: Option<String>,
    pub binary: bool,
}

/// What a patch file holds, before anything is done with it.
#[derive(Debug, Serialize)]
pub struct PatchInfo {
    /// To be passed on when applying it.
    pub digest: String,
    pub parts: Vec<PatchPart>,
}

/// Reads patch file `file`. Fails if it isn't one, is damaged, or names a
/// file it has no business with.
pub fn patch_info(file: &Path) -> Result<PatchInfo> {
    let patch = PatchFile::open(file)?;
    let mut room = MAX_SHOWN;
    let parts = patch
        .parts
        .iter()
        .map(|part| PatchPart {
            commit: part.mail.as_ref().map(|mail| PatchCommit {
                message: mail.message.trim_end().to_string(),
                author: mail.name.clone(),
                email: mail.email.clone(),
                time: mail.date.map(|(seconds, _)| seconds),
            }),
            files: part
                .files
                .iter()
                .map(|file| shown(&part.text, file, &mut room))
                .collect(),
        })
        .collect();
    Ok(PatchInfo {
        digest: patch.digest,
        parts,
    })
}

fn shown(text: &[u8], file: &FilePatch, room: &mut usize) -> PatchedFile {
    let mut entry = DiffFileEntry {
        path: file.path().to_string(),
        status: match (&file.old, &file.new) {
            (None, _) => FileStatus::New,
            (_, None) => FileStatus::Deleted,
            (old, new) if old != new && file.copy => FileStatus::New,
            (old, new) if old != new => FileStatus::Renamed,
            _ => FileStatus::Modified,
        },
        additions: 0,
        deletions: 0,
        patch: Some(String::new()),
    };
    let hunks = match &file.change {
        Change::Lines(hunks) => hunks.as_slice(),
        Change::Binary { .. } => &[],
    };
    for hunk in hunks {
        for (kind, _) in hunk.lines(text) {
            entry.additions += usize::from(kind == b'+');
            entry.deletions += usize::from(kind == b'-');
        }
        let hunk = at(text, hunk.span);
        entry.patch = entry
            .patch
            .filter(|_| hunk.len() <= *room)
            .map(|mut so_far| {
                *room -= hunk.len();
                so_far.push_str(&String::from_utf8_lossy(hunk));
                so_far
            });
    }
    PatchedFile {
        entry,
        old_path: file
            .old
            .clone()
            .filter(|old| file.new.as_ref().is_some_and(|new| new != old)),
        binary: matches!(file.change, Change::Binary { .. }),
    }
}

impl PatchFile {
    pub fn open(file: &Path) -> Result<Self> {
        let cannot = || format!("cannot read {}", file.display());
        // Not a pipe or a device, which may never end.
        if !fs::metadata(file).with_context(cannot)?.is_file() {
            bail!("{} is not a file.", file.display());
        }
        let mut content = Vec::new();
        fs::File::open(file)
            .and_then(|file| file.take(MAX_PATCH + 1).read_to_end(&mut content))
            .with_context(cannot)?;
        if content.len() as u64 > MAX_PATCH {
            bail!("This file is too large for a patch.");
        }
        Self::parse(content)
    }

    pub fn parse(content: Vec<u8>) -> Result<Self> {
        use sha2::Digest;
        let digest = sha2::Sha256::digest(&content);
        let digest = digest.iter().map(|byte| format!("{byte:02x}")).collect();
        let content = without_carriage_returns(content);

        let mut parts = Vec::new();
        if is_mailbox(&content) {
            for mail in split_mails(&content) {
                let part = Part::of_mail(mail)?;
                // Such as the letter that introduces a series.
                if !part.files.is_empty() {
                    parts.push(part);
                }
            }
        } else {
            let files = parse_diffs(&content)?;
            if !files.is_empty() {
                parts.push(Part {
                    mail: None,
                    raw: Vec::new(),
                    text: content,
                    files,
                });
            }
        }
        if parts.is_empty() {
            bail!("There are no changes in this file. Is it a patch?");
        }
        Ok(Self { parts, digest })
    }

    pub fn is_mailbox(&self) -> bool {
        self.parts.iter().all(|part| part.mail.is_some())
    }
}

fn lines(text: &[u8]) -> impl Iterator<Item = &[u8]> {
    text.split_inclusive(|byte| *byte == b'\n')
}

fn trim_end(line: &[u8]) -> &[u8] {
    line.strip_suffix(b"\n").unwrap_or(line)
}

/// Undoes what a program did that turned every line end of the file into a
/// Windows one. Else a carriage return belongs to the content.
fn without_carriage_returns(content: Vec<u8>) -> Vec<u8> {
    let marks: [&[u8]; 4] = [b"From ", b"From: ", b"diff --git ", b"@@ -"];
    let converted = lines(&content)
        .find(|line| marks.iter().any(|mark| line.starts_with(mark)))
        .is_some_and(|line| line.ends_with(b"\r\n"));
    if !converted {
        return content;
    }
    let mut changed = Vec::with_capacity(content.len());
    for line in lines(&content) {
        match line.strip_suffix(b"\r\n") {
            Some(line) => {
                changed.extend(line);
                changed.push(b'\n');
            }
            None => changed.extend(line),
        }
    }
    changed
}

// ---- Mails ----

/// The line between mails: `From <anything> Mon Sep 17 00:00:00 2001`.
fn is_separator(line: &[u8]) -> bool {
    let Some(rest) = line.strip_prefix(b"From ") else {
        return false;
    };
    let rest = String::from_utf8_lossy(rest);
    let Some((before, after)) = rest.rsplit_once(':') else {
        return false;
    };
    let is_digit = |c: Option<char>| c.is_some_and(|c| c.is_ascii_digit());
    let year = after.split_whitespace().nth(1);
    is_digit(before.chars().last())
        && is_digit(after.chars().next())
        && year.is_some_and(|year| year.parse::<u32>().is_ok_and(|year| year > 90))
}

fn is_mailbox(content: &[u8]) -> bool {
    let mut found = (false, false);
    for line in lines(content).skip_while(|line| line.trim_ascii().is_empty()) {
        if is_separator(line) {
            return true;
        }
        if line.trim_ascii().is_empty() {
            break;
        }
        if matches!(line[0], b' ' | b'\t') {
            continue;
        }
        let Some(name) = header_name(line) else {
            return false;
        };
        found.0 |= name.eq_ignore_ascii_case(b"from");
        found.1 |= name.eq_ignore_ascii_case(b"subject") || name.eq_ignore_ascii_case(b"date");
    }
    found == (true, true)
}

fn header_name(line: &[u8]) -> Option<&[u8]> {
    let end = line.iter().position(|byte| *byte == b':')?;
    let name = &line[..end];
    let allowed = |byte: &u8| byte.is_ascii_alphanumeric() || *byte == b'-';
    (!name.is_empty() && name.iter().all(allowed)).then_some(name)
}

fn split_mails(content: &[u8]) -> Vec<&[u8]> {
    let mut mails = Vec::new();
    let (mut start, mut position) = (0, 0);
    for line in lines(content) {
        if is_separator(line) {
            mails.push(&content[start..position]);
            start = position;
        }
        position += line.len();
    }
    mails.push(&content[start..]);
    mails.retain(|mail| !mail.trim_ascii().is_empty());
    mails
}

/// The headers that matter, by name in lower case, and the rest.
fn split_headers(mail: &[u8]) -> (Vec<(String, Vec<u8>)>, &[u8]) {
    let mut headers: Vec<(String, Vec<u8>)> = Vec::new();
    let mut position = 0;
    for line in lines(mail) {
        if line.trim_ascii().is_empty() {
            if headers.is_empty() {
                position += line.len();
                continue;
            }
            return (headers, &mail[position + line.len()..]);
        }
        position += line.len();
        if let (b' ' | b'\t', Some((_, value))) = (line[0], headers.last_mut()) {
            value.push(b' ');
            value.extend(line.trim_ascii());
        } else if let Some(name) = header_name(line) {
            let value = line[name.len() + 1..].trim_ascii().to_vec();
            headers.push((String::from_utf8_lossy(name).to_lowercase(), value));
        }
    }
    (headers, &[])
}

fn header<'a>(headers: &'a [(String, Vec<u8>)], name: &str) -> &'a [u8] {
    let found = headers.iter().find(|(found, _)| found == name);
    found.map(|(_, value)| value.as_slice()).unwrap_or_default()
}

/// `name` in a value like `text/plain; charset=UTF-8`.
fn parameter(value: &str, name: &str) -> Option<String> {
    value.split(';').skip(1).find_map(|part| {
        let (found, value) = part.split_once('=')?;
        found
            .trim()
            .eq_ignore_ascii_case(name)
            .then(|| value.trim().trim_matches('"').to_string())
    })
}

/// The text of a mail or of a part of one, with the encoding undone, and
/// the charset it's in.
fn decode_body(headers: &[(String, Vec<u8>)], body: &[u8], depth: usize) -> (Vec<u8>, String) {
    let kind = String::from_utf8_lossy(header(headers, "content-type")).into_owned();
    if kind.to_lowercase().starts_with("multipart/") {
        let boundary = parameter(&kind, "boundary").filter(|b| !b.is_empty() && depth < 4);
        let mut text = Vec::new();
        let mut charset = String::new();
        if let Some(boundary) = boundary {
            let mark = format!("--{boundary}");
            let mut start = None;
            let mut position = 0;
            for line in lines(body) {
                if line.starts_with(mark.as_bytes()) {
                    if let Some(start) = start {
                        let (headers, body) = split_headers(&body[start..position]);
                        let (part, found) = decode_body(&headers, body, depth + 1);
                        text.extend(part);
                        if charset.is_empty() {
                            charset = found;
                        }
                    }
                    start = Some(position + line.len());
                }
                position += line.len();
            }
        }
        return (text, charset);
    }
    let encoding = header(headers, "content-transfer-encoding").to_ascii_lowercase();
    let text = match encoding.as_slice() {
        b"quoted-printable" => quoted_printable(body, false),
        b"base64" => base64(body),
        _ => body.to_vec(),
    };
    (text, parameter(&kind, "charset").unwrap_or_default())
}

fn hex_pair(pair: &[u8]) -> Option<u8> {
    let digits = std::str::from_utf8(pair.get(..2)?).ok()?;
    u8::from_str_radix(digits, 16).ok()
}

/// In headers, `_` is a space.
fn quoted_printable(text: &[u8], in_header: bool) -> Vec<u8> {
    let mut decoded = Vec::with_capacity(text.len());
    let mut rest = text;
    while let Some((byte, after)) = rest.split_first() {
        rest = after;
        match byte {
            b'=' => {
                if let Some(byte) = hex_pair(after) {
                    decoded.push(byte);
                    rest = &after[2..];
                } else if let Some(after) = after.strip_prefix(b"\n") {
                    rest = after;
                } else {
                    decoded.push(b'=');
                }
            }
            b'_' if in_header => decoded.push(b' '),
            byte => decoded.push(*byte),
        }
    }
    decoded
}

fn base64(text: &[u8]) -> Vec<u8> {
    let mut decoded = Vec::with_capacity(text.len() / 4 * 3);
    let (mut bits, mut count) = (0u32, 0);
    for byte in text {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => continue,
        };
        bits = bits << 6 | u32::from(value);
        count += 6;
        if count >= 8 {
            count -= 8;
            decoded.push((bits >> count) as u8);
        }
    }
    decoded
}

fn to_text(bytes: &[u8], charset: &str) -> Result<String> {
    let latin = ["iso-8859-1", "iso-8859-15", "latin1", "windows-1252"];
    let unicode = ["", "utf-8", "utf8", "us-ascii", "ascii"];
    let charset = charset.to_lowercase();
    if latin.contains(&charset.as_str()) {
        return Ok(bytes.iter().map(|byte| *byte as char).collect());
    }
    if !unicode.contains(&charset.as_str()) && !(bytes.is_ascii() && !bytes.contains(&0x1b)) {
        bail!("The mail in this patch uses the charset {charset}, which Branchi can't read.");
    }
    Ok(match std::str::from_utf8(bytes) {
        Ok(text) => text.to_string(),
        // Of an old program; nothing else is as likely.
        Err(_) => bytes.iter().map(|byte| *byte as char).collect(),
    })
}

/// A header with its `=?UTF-8?q?…?=` words.
fn header_text(value: &[u8]) -> Result<String> {
    let mut text = String::new();
    let raw = to_text(value, "")?;
    let mut rest = raw.as_str();
    // The bytes of the words so far: a character may be split between two.
    let mut words: (String, Vec<u8>) = Default::default();
    while let Some(start) = rest.find("=?") {
        let word = &rest[start + 2..];
        let mut parts = word.splitn(3, '?');
        let (charset, kind, tail) = (parts.next(), parts.next(), parts.next());
        let (Some(charset), Some(kind), Some((data, after))) =
            (charset, kind, tail.and_then(|tail| tail.split_once("?=")))
        else {
            break;
        };
        let data = match kind {
            "q" | "Q" => quoted_printable(data.as_bytes(), true),
            "b" | "B" => base64(data.as_bytes()),
            _ => break,
        };
        // Spaces between two words only separate them.
        let between = &rest[..start];
        if !between.trim().is_empty() || words.1.is_empty() || words.0 != charset {
            text += &to_text(&words.1, &words.0)?;
            if !between.trim().is_empty() || words.1.is_empty() {
                text += between;
            }
            words = (charset.to_string(), Vec::new());
        }
        words.1.extend(data);
        rest = after;
    }
    text += &to_text(&words.1, &words.0)?;
    Ok(text + rest)
}

/// The name and address in a `From:` header.
fn parse_author(value: &str) -> (String, String) {
    let (name, email) = match value.rsplit_once('<') {
        Some((name, email)) => (name, email.split('>').next().unwrap_or_default()),
        // `address (Name)`
        None => match value.split_once('(') {
            Some((email, name)) => (name.trim_end_matches(')'), email),
            None => ("", value),
        },
    };
    let name = name.trim();
    let quoted = name
        .strip_prefix('"')
        .and_then(|name| name.strip_suffix('"'));
    let name = match quoted {
        Some(name) => {
            let mut plain = String::new();
            let mut chars = name.chars();
            while let Some(c) = chars.next() {
                plain.extend(match c {
                    '\\' => chars.next(),
                    c => Some(c),
                });
            }
            plain
        }
        None => name.to_string(),
    };
    (name, email.trim().to_string())
}

fn parse_date(value: &str) -> Option<(i64, i32)> {
    let date = DateTime::parse_from_rfc2822(value.trim()).ok()?;
    Some((date.timestamp(), date.offset().local_minus_utc() / 60))
}

/// The subject without `[PATCH 1/2]` and `Re:`. Other words in brackets
/// stay: they were part of the commit's message.
fn clean_subject(subject: &str) -> String {
    let mut kept = String::new();
    let mut rest = subject.trim();
    loop {
        rest = rest.trim_start_matches([' ', '\t', ':']);
        if rest
            .get(..3)
            .is_some_and(|re| re.eq_ignore_ascii_case("re:"))
        {
            rest = &rest[3..];
        } else if let (true, Some(end)) = (rest.starts_with('['), rest.find(']')) {
            let word = &rest[..=end];
            if !word.contains("PATCH") {
                kept += word;
                kept.push(' ');
            }
            rest = &rest[end + 1..];
        } else {
            break;
        }
    }
    format!("{kept}{rest}").trim_end().to_string()
}

/// Whether the message ends before `line`, as for git.
fn is_patch_start(line: &[u8]) -> bool {
    if line.starts_with(b"diff -") || line.starts_with(b"Index: ") {
        return true;
    }
    let Some(rest) = line.strip_prefix(b"---") else {
        return false;
    };
    rest.trim_ascii().is_empty()
        || rest[0] == b' ' && rest.get(1).is_some_and(|byte| !byte.is_ascii_whitespace())
}

impl Part {
    /// Reads one mail.
    pub fn of_mail(raw: &[u8]) -> Result<Self> {
        let mail = match lines(raw).next() {
            Some(first) if is_separator(first) => &raw[first.len()..],
            _ => raw,
        };
        let (headers, body) = split_headers(mail);
        let (body, charset) = decode_body(&headers, body, 0);
        let mut author = parse_author(&header_text(header(&headers, "from"))?);
        let mut date = header_text(header(&headers, "date"))?;
        let mut subject = clean_subject(&header_text(header(&headers, "subject"))?);

        let mut start = 0;
        let mut message = Vec::new();
        for line in lines(&body) {
            if is_patch_start(line) {
                break;
            }
            start += line.len();
            // A forwarded mail names the author and others above its text.
            if message.iter().all(u8::is_ascii_whitespace) {
                let value = header_name(line).map(|name| {
                    let value = line[name.len() + 1..].trim_ascii();
                    (name.to_ascii_lowercase(), value)
                });
                match value {
                    Some((name, value)) if name == b"from" => {
                        author = parse_author(&header_text(value)?);
                        continue;
                    }
                    Some((name, value)) if name == b"date" => {
                        date = header_text(value)?;
                        continue;
                    }
                    Some((name, value)) if name == b"subject" => {
                        subject = clean_subject(&header_text(value)?);
                        continue;
                    }
                    _ => {}
                }
            }
            message.extend(line);
        }
        let text = body[start..].to_vec();
        let files = parse_diffs(&text)?;

        let body = to_text(&message, &charset)?;
        let mut message = subject;
        let body: Vec<&str> = body.lines().map(str::trim_end).collect();
        let body = body.join("\n");
        if !body.trim().is_empty() {
            message += "\n\n";
            message += body.trim_matches('\n');
        }
        message.push('\n');
        Ok(Self {
            mail: Some(Mail {
                name: author.0,
                email: author.1,
                date: parse_date(&date),
                message: message.replace('\0', ""),
            }),
            raw: raw.to_vec(),
            text,
            files,
        })
    }
}

// ---- Diffs ----

struct Reader<'a> {
    text: &'a [u8],
    position: usize,
}

impl<'a> Reader<'a> {
    fn peek(&self) -> Option<&'a [u8]> {
        lines(&self.text[self.position..]).next()
    }

    fn skip(&mut self, line: &[u8]) {
        self.position += line.len();
    }

    fn next(&mut self) -> Option<&'a [u8]> {
        let line = self.peek()?;
        self.skip(line);
        Some(line)
    }

    fn broken<T>(&self, why: &str) -> Result<T> {
        let line = lines(&self.text[..self.position]).count() + 1;
        bail!("The patch is damaged: {why} (line {line}).")
    }
}

fn parse_diffs(text: &[u8]) -> Result<Vec<FilePatch>> {
    let mut reader = Reader { text, position: 0 };
    let mut files = Vec::new();
    while let Some(line) = reader.peek() {
        let file = if line.starts_with(b"diff --git ") {
            parse_git_diff(&mut reader)?
        } else if line.starts_with(b"diff --cc ") || line.starts_with(b"diff --combined ") {
            bail!("This is the diff of a merge, which can't be applied.");
        } else if line.starts_with(b"--- ") && {
            let mut next = lines(&text[reader.position..]).skip(1);
            next.next().is_some_and(|line| line.starts_with(b"+++ "))
                && next.next().is_some_and(|line| line.starts_with(b"@@ -"))
        } {
            parse_plain_diff(&mut reader)?
        } else if line.starts_with(b"@@ -") {
            return reader.broken("changes without a file name");
        } else {
            reader.skip(line);
            continue;
        };
        files.push(checked(file)?);
    }
    Ok(files)
}

/// Refuses what no version of git would write.
fn checked(file: FilePatch) -> Result<FilePatch> {
    for path in file.old.iter().chain(&file.new) {
        check_path(path)?;
    }
    if file.old.is_none() && file.new.is_none() {
        bail!("The patch is damaged: a file without a name.");
    }
    let new_name = file.path().rsplit('/').next().unwrap_or_default();
    if file.new_mode == Some(LINK) && names(new_name, "gitmodules", "gitmod~1") {
        bail!(
            "The patch makes {} a link, which git doesn't allow.",
            file.path()
        );
    }
    Ok(file)
}

/// `diff --git a/old b/new` and all that belongs to it.
fn parse_git_diff(reader: &mut Reader<'_>) -> Result<FilePatch> {
    let first = trim_end(reader.next().unwrap_or_default());
    let mut file = FilePatch::default();
    let (mut old, mut new) = (None, None);
    let (mut created, mut deleted) = (false, false);
    let mut renamed = false;
    let mut hunks = Vec::new();
    while let Some(line) = reader.peek() {
        let trimmed = trim_end(line);
        let after = |prefix: &str| trimmed.strip_prefix(prefix.as_bytes());
        if let Some(value) = after("old mode ") {
            file.old_mode = Some(parse_mode(value)?);
        } else if let Some(value) = after("new mode ") {
            file.new_mode = Some(parse_mode(value)?);
        } else if let Some(value) = after("deleted file mode ") {
            file.old_mode = Some(parse_mode(value)?);
            deleted = true;
        } else if let Some(value) = after("new file mode ") {
            file.new_mode = Some(parse_mode(value)?);
            created = true;
        } else if let Some(value) = after("rename from ").or(after("copy from ")) {
            old = Some(whole_name(value)?);
            renamed = true;
            file.copy = trimmed.starts_with(b"copy");
        } else if let Some(value) = after("rename to ").or(after("copy to ")) {
            new = Some(whole_name(value)?);
            renamed = true;
        } else if let Some(value) = after("index ") {
            parse_ids(value, &mut file)?;
        } else if trimmed.starts_with(b"--- ") {
            reader.skip(line);
            let Some(next) = reader.peek().filter(|line| line.starts_with(b"+++ ")) else {
                return reader.broken("the new name of a file is missing");
            };
            let names = (diff_name(&trimmed[4..])?, diff_name(&trim_end(next)[4..])?);
            created |= names.0.is_none();
            deleted |= names.1.is_none();
            old = old.or(names.0);
            new = new.or(names.1);
            reader.skip(next);
            continue;
        } else if trimmed.starts_with(b"@@ -") {
            hunks.push(parse_hunk(reader)?);
            continue;
        } else if trimmed == b"GIT binary patch" {
            reader.skip(line);
            file.change = parse_binary(reader)?;
            break;
        } else if trimmed.starts_with(b"Binary files ") || trimmed.starts_with(b"Files ") {
            let name = same_name(first)?.unwrap_or_default();
            bail!(
                "The patch only says that {name} differs, a binary file. Its content is missing."
            );
        } else if !trimmed.starts_with(b"similarity index ")
            && !trimmed.starts_with(b"dissimilarity index ")
        {
            break;
        }
        reader.skip(line);
    }
    if !hunks.is_empty() {
        file.change = Change::Lines(hunks);
    }
    // Only in the first line if the content stays the same.
    if old.is_none() && new.is_none() {
        old = same_name(first)?;
        new = old.clone();
    }
    let name = old.clone().or_else(|| new.clone());
    file.old = old.or_else(|| name.clone()).filter(|_| !created);
    file.new = new.or(name).filter(|_| !deleted);
    if let (Some(old), Some(new)) = (&file.old, &file.new) {
        if old != new && !renamed {
            return reader.broken("a file has two names");
        }
    }
    if matches!(file.change, Change::Binary { .. })
        && (file.old_id.len() != 40 || file.new_id.len() != 40)
    {
        return reader.broken("a binary file without its full ids");
    }
    Ok(file)
}

/// A diff that isn't git's: just `---`, `+++` and the changes.
fn parse_plain_diff(reader: &mut Reader<'_>) -> Result<FilePatch> {
    let mut name = || diff_name(&trim_end(reader.next().unwrap_or_default())[4..]);
    let (mut old, new) = (name()?, name()?);
    let mut hunks = Vec::new();
    while reader.peek().is_some_and(|line| line.starts_with(b"@@ -")) {
        hunks.push(parse_hunk(reader)?);
    }
    if hunks
        .first()
        .is_some_and(|h| h.old_start == 0 && h.old_count == 0)
    {
        old = None;
    } else if new.is_some() {
        // One of them may be `file.orig`.
        old = new.clone();
    }
    Ok(FilePatch {
        old,
        new,
        change: Change::Lines(hunks),
        ..Default::default()
    })
}

fn parse_mode(value: &[u8]) -> Result<u32> {
    let mode = std::str::from_utf8(value.trim_ascii())
        .ok()
        .and_then(|value| u32::from_str_radix(value, 8).ok());
    Ok(match mode {
        Some(LINK) => LINK,
        Some(SUBMODULE) => SUBMODULE,
        Some(mode) if mode & 0o170000 == 0o100000 => match mode & 0o100 {
            0 => FILE,
            _ => 0o100755,
        },
        _ => bail!("The patch is damaged: an unknown kind of file."),
    })
}

/// `1234567..89abcde 100644`
fn parse_ids(value: &[u8], file: &mut FilePatch) -> Result<()> {
    let value = String::from_utf8_lossy(value);
    let (ids, mode) = value.split_once(' ').unwrap_or((&value, ""));
    let (old, new) = ids.split_once("..").unwrap_or_default();
    let is_id =
        |id: &str| (4..=40).contains(&id.len()) && id.bytes().all(|byte| byte.is_ascii_hexdigit());
    if is_id(old) && is_id(new) {
        (file.old_id, file.new_id) = (old.to_lowercase(), new.to_lowercase());
    }
    if !mode.trim().is_empty() {
        let mode = parse_mode(mode.as_bytes())?;
        file.old_mode.get_or_insert(mode);
        file.new_mode.get_or_insert(mode);
    }
    Ok(())
}

/// Reads a name in quotes, as git writes unusual ones; also what follows.
fn unquote(text: &[u8]) -> Option<(Vec<u8>, &[u8])> {
    let mut rest = text.strip_prefix(b"\"")?;
    let mut name = Vec::new();
    loop {
        let (byte, after) = rest.split_first()?;
        rest = after;
        match byte {
            b'"' => return Some((name, rest)),
            b'\\' => {
                let (byte, after) = rest.split_first()?;
                rest = after;
                name.push(match byte {
                    b'a' => 7,
                    b'b' => 8,
                    b't' => b'\t',
                    b'n' => b'\n',
                    b'v' => 11,
                    b'f' => 12,
                    b'r' => b'\r',
                    b'0'..=b'3' => {
                        let digits = std::str::from_utf8(rest.get(..2)?).ok()?;
                        let low = u8::from_str_radix(digits, 8).ok()?;
                        rest = &rest[2..];
                        (byte - b'0') << 6 | low
                    }
                    byte => *byte,
                });
            }
            byte => name.push(*byte),
        }
    }
}

fn utf8_name(name: Vec<u8>) -> Result<String> {
    String::from_utf8(name)
        .ok()
        .context("The patch has a file name that isn't valid UTF-8.")
}

fn whole_name(value: &[u8]) -> Result<String> {
    utf8_name(match unquote(value) {
        Some((name, _)) => name,
        None => value.to_vec(),
    })
}

/// The name in a `---` or `+++` line, or `None` for `/dev/null`.
fn diff_name(value: &[u8]) -> Result<Option<String>> {
    let name = match unquote(value) {
        Some((name, _)) => name,
        // A date may follow.
        None => value
            .split(|byte| *byte == b'\t')
            .next()
            .unwrap_or_default()
            .to_vec(),
    };
    if name == b"/dev/null" {
        return Ok(None);
    }
    let name = utf8_name(name)?;
    if name.starts_with('/') {
        return Err(outside(&name));
    }
    Ok(Some(match name.split_once('/') {
        Some((_, name)) => name.to_string(),
        None => name,
    }))
}

/// The name in `diff --git a/name b/name`, if it is the same twice.
fn same_name(line: &[u8]) -> Result<Option<String>> {
    let line = line.strip_prefix(b"diff --git ").unwrap_or(line);
    let strip = |name: &[u8]| {
        let slash = name.iter().position(|byte| *byte == b'/')?;
        Some(name[slash + 1..].to_vec())
    };
    if let Some((name, _)) = unquote(line) {
        return strip(&name).map(utf8_name).transpose();
    }
    if line.len() > 64 * 1024 {
        return Ok(None);
    }
    for (space, _) in line.iter().enumerate().filter(|(_, byte)| **byte == b' ') {
        let (left, right) = (&line[..space], &line[space + 1..]);
        let right = unquote(right)
            .map(|(name, _)| name)
            .unwrap_or(right.to_vec());
        let name = strip(left);
        if name.is_some() && name == strip(&right) {
            return name.map(utf8_name).transpose();
        }
    }
    Ok(None)
}

/// `@@ -1,2 +3,4 @@` and the lines it announces.
fn parse_hunk(reader: &mut Reader<'_>) -> Result<Hunk> {
    let begin = reader.position;
    let Some(((old_start, mut old), (_, mut new))) = hunk_header(reader.peek().unwrap_or_default())
    else {
        return reader.broken("a line that starts with @@ can't be read");
    };
    let old_count = old;
    reader.next();
    let mut lines: Vec<Span> = Vec::new();
    loop {
        let line = reader.peek();
        let kind = line.map(|line| line[0]);
        // Also after the last line.
        if kind == Some(b'\\') {
            let Some(last) = lines.last_mut() else {
                return reader.broken("unexpected text");
            };
            if at(reader.text, *last).ends_with(b"\n") {
                last.1 -= 1;
            }
            reader.next();
            continue;
        }
        if old == 0 && new == 0 {
            break;
        }
        let (of_old, of_new) = match kind {
            None => return reader.broken("it ends in the middle of a change"),
            Some(b' ' | b'\n') => (1, 1),
            Some(b'-') => (1, 0),
            Some(b'+') => (0, 1),
            Some(_) => return reader.broken("unexpected text in a change"),
        };
        if of_old > old || of_new > new {
            return reader.broken("a change has more lines than it says");
        }
        old -= of_old;
        new -= of_new;
        let start = reader.position;
        reader.next();
        // Smaller than MAX_PATCH.
        lines.push((start as u32, reader.position as u32));
    }
    Ok(Hunk {
        old_start,
        old_count,
        span: (begin as u32, reader.position as u32),
        lines,
    })
}

type Range = (usize, usize);

fn hunk_header(line: &[u8]) -> Option<(Range, Range)> {
    // What follows may be any text of the file.
    let line = String::from_utf8_lossy(line.get(4..line.len().min(100))?);
    let (ranges, _) = line.split_once(" @@")?;
    let (old, new) = ranges.split_once(" +")?;
    let range = |text: &str| -> Option<Range> {
        let (start, count) = text.split_once(',').unwrap_or((text, "1"));
        let (start, count) = (start.parse::<u32>().ok()?, count.parse::<u32>().ok()?);
        Some((start as usize, count as usize))
    };
    Some((range(old)?, range(new)?))
}

/// The new content in `GIT binary patch`; the old one, which may follow, is
/// of no use.
fn parse_binary(reader: &mut Reader<'_>) -> Result<Change> {
    let mut found = None;
    while let Some(line) = reader.peek() {
        let head = String::from_utf8_lossy(trim_end(line)).into_owned();
        let (delta, size) = match (head.strip_prefix("literal "), head.strip_prefix("delta ")) {
            (Some(size), _) => (false, size),
            (_, Some(size)) => (true, size),
            _ => break,
        };
        let Some(size) = size.parse().ok().filter(|size| *size <= MAX_CONTENT) else {
            return reader.broken("a binary file is too large");
        };
        reader.next();
        let start = reader.position;
        while reader.peek().is_some_and(|line| line != b"\n") {
            reader.next();
        }
        let data = (start as u32, reader.position as u32);
        // The empty line.
        reader.next();
        found.get_or_insert(Change::Binary { delta, size, data });
    }
    match found {
        Some(change) => Ok(change),
        None => reader.broken("the content of a binary file is missing"),
    }
}

/// Git's own base 85, in lines that start with their length.
fn base85(text: &[u8]) -> Option<Vec<u8>> {
    const DIGITS: &[u8; 85] =
        b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~";
    let mut values = [None; 256];
    for (value, digit) in DIGITS.iter().enumerate() {
        values[*digit as usize] = Some(value as u32);
    }
    let mut decoded = Vec::with_capacity(text.len() / 5 * 4);
    for line in lines(text) {
        let (length, digits) = trim_end(line).split_first()?;
        let length = match length {
            b'A'..=b'Z' => length - b'A' + 1,
            b'a'..=b'z' => length - b'a' + 27,
            _ => return None,
        } as usize;
        if digits.len() != length.div_ceil(4) * 5 {
            return None;
        }
        let end = decoded.len() + length;
        for group in digits.chunks(5) {
            let mut number = 0u32;
            for digit in group {
                let value = values[*digit as usize]?;
                number = number.checked_mul(85)?.checked_add(value)?;
            }
            decoded.extend(number.to_be_bytes());
        }
        decoded.truncate(end);
    }
    Some(decoded)
}

/// Undoes git's delta: pieces of `old` and new bytes in turn.
fn apply_delta(old: &[u8], delta: &[u8]) -> Option<Vec<u8>> {
    let mut bytes = delta.iter().copied();
    let mut size = || {
        let (mut size, mut shift) = (0usize, 0);
        loop {
            let byte = bytes.next()?;
            size |= ((byte & 0x7f) as usize).checked_shl(shift)?;
            shift += 7;
            if byte & 0x80 == 0 {
                return Some(size);
            }
        }
    };
    let (old_size, new_size) = (size()?, size()?);
    if old_size != old.len() || new_size > MAX_CONTENT {
        return None;
    }
    let mut new = Vec::new();
    while let Some(op) = bytes.next() {
        if op & 0x80 != 0 {
            let mut number = |bits: std::ops::Range<u32>| {
                let mut number = 0usize;
                for (place, bit) in bits.enumerate() {
                    if op >> bit & 1 != 0 {
                        number |= (bytes.next()? as usize) << (8 * place);
                    }
                }
                Some(number)
            };
            let (offset, length) = (number(0..4)?, number(4..7)?);
            let length = if length == 0 { 0x10000 } else { length };
            new.extend(old.get(offset..offset.checked_add(length)?)?);
        } else {
            if op == 0 {
                return None;
            }
            for _ in 0..op {
                new.push(bytes.next()?);
            }
        }
        if new.len() > new_size {
            return None;
        }
    }
    (new.len() == new_size).then_some(new)
}

// ---- zlib ----
//
// Only here is it needed outside libgit2, whose own functions for patches
// check neither how much comes out nor all the paths.

struct Bits<'a> {
    data: &'a [u8],
    held: u32,
    count: u32,
}

impl Bits<'_> {
    fn take(&mut self, count: u32) -> Option<u32> {
        while self.count < count {
            let (byte, rest) = self.data.split_first()?;
            self.held |= u32::from(*byte) << self.count;
            self.count += 8;
            self.data = rest;
        }
        let bits = self.held & ((1 << count) - 1);
        self.held >>= count;
        self.count -= count;
        Some(bits)
    }
}

/// How many codes there are of each length, and their symbols in order.
struct Codes {
    counts: [u32; 16],
    symbols: Vec<u16>,
}

impl Codes {
    fn new(lengths: &[u8]) -> Self {
        let mut counts = [0; 16];
        for length in lengths {
            counts[*length as usize] += 1;
        }
        counts[0] = 0;
        let mut symbols: Vec<u16> = (0..lengths.len() as u16)
            .filter(|symbol| lengths[*symbol as usize] != 0)
            .collect();
        symbols.sort_by_key(|symbol| lengths[*symbol as usize]);
        Self { counts, symbols }
    }

    fn read(&self, bits: &mut Bits<'_>) -> Option<u16> {
        let (mut code, mut first, mut index) = (0u32, 0u32, 0u32);
        for count in &self.counts[1..] {
            code |= bits.take(1)?;
            if let Some(place) = code.checked_sub(first).filter(|place| place < count) {
                return self.symbols.get((index + place) as usize).copied();
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        None
    }
}

/// Decompresses `data`, which must become exactly `size` bytes. The caller
/// checks the result, so not the checksum at the end.
fn inflate(data: &[u8], size: usize) -> Option<Vec<u8>> {
    const LENGTHS: [u16; 29] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115,
        131, 163, 195, 227, 258,
    ];
    const LENGTH_BITS: [u8; 29] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ];
    const DISTANCES: [u16; 30] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
        2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ];
    const ORDER: [usize; 19] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ];
    let [method, _, rest @ ..] = data else {
        return None;
    };
    if method & 0xf != 8 {
        return None;
    }
    let mut bits = Bits {
        data: rest,
        held: 0,
        count: 0,
    };
    let mut out: Vec<u8> = Vec::new();
    loop {
        let last = bits.take(1)? == 1;
        let (literals, distances) = match bits.take(2)? {
            0 => {
                // From the next whole byte on.
                bits.held = 0;
                bits.count = 0;
                let length = bits.take(16)? as usize;
                bits.take(16)?;
                let bytes = bits.data.get(..length)?;
                bits.data = &bits.data[length..];
                out.extend(bytes);
                if out.len() > size {
                    return None;
                }
                if last {
                    break;
                }
                continue;
            }
            1 => {
                let mut lengths = [8u8; 288];
                lengths[144..256].fill(9);
                lengths[256..280].fill(7);
                (Codes::new(&lengths), Codes::new(&[5; 30]))
            }
            2 => {
                let literals = bits.take(5)? as usize + 257;
                let distances = bits.take(5)? as usize + 1;
                let count = bits.take(4)? as usize + 4;
                let mut lengths = [0u8; 19];
                for place in &ORDER[..count] {
                    lengths[*place] = bits.take(3)? as u8;
                }
                let codes = Codes::new(&lengths);
                let mut lengths: Vec<u8> = Vec::new();
                while lengths.len() < literals + distances {
                    let (value, times) = match codes.read(&mut bits)? {
                        16 => (*lengths.last()?, 3 + bits.take(2)?),
                        17 => (0, 3 + bits.take(3)?),
                        18 => (0, 11 + bits.take(7)?),
                        length => (length as u8, 1),
                    };
                    lengths.extend(std::iter::repeat_n(value, times as usize));
                }
                if lengths.len() > literals + distances {
                    return None;
                }
                let (literals, distances) = lengths.split_at(literals);
                (Codes::new(literals), Codes::new(distances))
            }
            _ => return None,
        };
        loop {
            match literals.read(&mut bits)? {
                byte @ 0..=255 => out.push(byte as u8),
                256 => break,
                symbol => {
                    let symbol = symbol as usize - 257;
                    let extra = u32::from(*LENGTH_BITS.get(symbol)?);
                    let length = LENGTHS[symbol] as usize + bits.take(extra)? as usize;
                    let symbol = distances.read(&mut bits)? as usize;
                    let extra = (symbol as u32 / 2).saturating_sub(1);
                    let distance = *DISTANCES.get(symbol)? as usize + bits.take(extra)? as usize;
                    let start = out.len().checked_sub(distance)?;
                    // It may run into what it adds.
                    for place in start..start + length {
                        out.push(out[place]);
                    }
                }
            }
            if out.len() > size {
                return None;
            }
        }
        if last {
            break;
        }
    }
    (out.len() == size).then_some(out)
}

// ---- Paths ----

fn outside(path: &str) -> anyhow::Error {
    anyhow::anyhow!("The patch wants to change {path:?}, which isn't a file of the repository.")
}

/// Refuses paths that lead out of the repository or into `.git`, on any
/// system: they may be applied elsewhere later.
pub(crate) fn check_path(path: &str) -> Result<()> {
    let bad = path.contains('\0')
        || path.split('/').any(|part| matches!(part, "" | "." | ".."))
        // Also a folder there on Windows.
        || path
            .split(['/', '\\'])
            .any(|part| part == ".." && path.contains('\\') || names(part, "git", "git~1"))
        || cfg!(windows) && path.contains(['\\', ':']);
    match bad {
        true => Err(outside(path)),
        false => Ok(()),
    }
}

/// Whether `part` is `.name` for some file system: Windows ignores case,
/// dots and spaces at the end and what follows a colon, and has a short name
/// for it; macOS ignores case and some characters that aren't visible.
fn names(part: &str, name: &str, short: &str) -> bool {
    let visible: String = part
        .chars()
        .filter(|c| {
            !matches!(c, '\u{200c}'..='\u{200f}' | '\u{202a}'..='\u{202e}'
                | '\u{206a}'..='\u{206f}' | '\u{feff}')
        })
        .collect();
    let plain = visible.split(':').next().unwrap_or_default();
    let plain = plain.trim_end_matches([' ', '.']).to_lowercase();
    plain.strip_prefix('.') == Some(name) || plain == short
}
