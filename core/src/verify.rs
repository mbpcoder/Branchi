//! Checking the signature of a commit, as `git log --format=%G?` does: with
//! GPG, or `ssh-keygen` and `gpg.ssh.allowedSignersFile`. Nothing counts as
//! good unless the program's own status says so.
//!
//! Everything here comes from a repository anybody may have written, and it
//! is checked just by looking at a commit. So the programs never ask or fetch
//! anything, are stopped if they take long, and what they say is plain text.

use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use git2::{ConfigLevel, Oid};
use serde::Serialize;

use crate::git::{optional, GitRepo};
use crate::ssh;

/// For everything run to check one commit.
const TIMEOUT: Duration = Duration::from_secs(20);

/// More than any of the programs has to say.
const MAX_OUTPUT: u64 = 256 * 1024;

const MAX_NAME: usize = 200;
const MAX_DETAIL: usize = 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SignatureKind {
    OpenPgp,
    Ssh,
    X509,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SignatureState {
    /// By a key the user trusts.
    Good,
    /// Fits the commit, but nothing says whose key it is.
    Untrusted,
    /// Doesn't fit the commit.
    Bad,
    ExpiredKey,
    ExpiredSignature,
    RevokedKey,
    /// See [`Reason`].
    Unchecked,
}

/// Why a signature can't be checked.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    /// GPG doesn't have the public key.
    MissingKey,
    /// `detail` is the program.
    ProgramMissing,
    /// The repository's own config names the program, in the setting
    /// `detail`. Whoever made the repository may have written it.
    ProgramOfRepository,
    /// `detail` is the file that is set but doesn't exist, if any.
    NoAllowedSigners,
    /// `detail` is the program.
    Timeout,
    /// X.509, or something unknown.
    Unsupported,
    /// `detail` is what the program said.
    Failed,
}

/// What is known about the signature of a commit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct CommitSignature {
    pub kind: SignatureKind,
    pub state: SignatureState,
    /// Who the key belongs to: a user of the GPG key, or the principal in the
    /// allowed signers file. Only trusted people's keys are sure to be theirs.
    pub signer: Option<String>,
    /// The fingerprint, or the id if that's all there is.
    pub key: Option<String>,
    pub reason: Option<Reason>,
    pub detail: Option<String>,
}

impl CommitSignature {
    fn new(kind: SignatureKind, state: SignatureState) -> Self {
        Self {
            kind,
            state,
            signer: None,
            key: None,
            reason: None,
            detail: None,
        }
    }

    fn unchecked(kind: SignatureKind, Problem(reason, detail): Problem) -> Self {
        let detail = plain(&detail, MAX_DETAIL);
        Self {
            reason: Some(reason),
            detail: Some(detail).filter(|detail| !detail.is_empty()),
            ..Self::new(kind, SignatureState::Unchecked)
        }
    }

    fn by(self, signer: &str) -> Self {
        let signer = plain(signer, MAX_NAME).replace('\n', " ");
        Self {
            signer: Some(signer).filter(|signer| !signer.is_empty()),
            ..self
        }
    }

    fn with_key(self, key: &str) -> Self {
        let key = plain(key, MAX_NAME).replace('\n', " ");
        Self {
            key: Some(key).filter(|key| !key.is_empty()),
            ..self
        }
    }
}

/// A [`Reason`] with its detail.
#[derive(Debug)]
struct Problem(Reason, String);

impl Problem {
    fn failed(detail: impl std::fmt::Display) -> Self {
        Self(Reason::Failed, format!("{detail:#}"))
    }
}

type Checked<T> = std::result::Result<T, Problem>;

/// Whether `commit` has a signature, which may be anything.
pub(crate) fn is_signed(commit: &git2::Commit<'_>) -> bool {
    commit
        .raw_header_bytes()
        .split(|byte| *byte == b'\n')
        .any(|line| line.starts_with(b"gpgsig "))
}

impl GitRepo {
    /// Checks the signature of commit `id`; `None` if it has none.
    pub fn commit_signature(&self, id: &str) -> Result<Option<CommitSignature>> {
        let config = self.repo.config()?.snapshot()?;
        self.signature_with(id, &config, TIMEOUT)
    }

    fn signature_with(
        &self,
        id: &str,
        config: &git2::Config,
        timeout: Duration,
    ) -> Result<Option<CommitSignature>> {
        let id = Oid::from_str(id)?;
        let time = self.repo.find_commit(id)?.committer().when().seconds();
        let odb = self.repo.odb()?;
        let object = odb.read(id)?;
        let (content, signature) = split_signature(object.data());
        if signature.is_empty() {
            return Ok(None);
        }
        let kind = kind_of(&signature);
        let checker = Checker {
            config,
            dir: self.repo.workdir().unwrap_or_else(|| self.repo.path()),
            end: Instant::now() + timeout,
        };
        let checked = match kind {
            SignatureKind::OpenPgp => checker.check_gpg(&content, &signature),
            SignatureKind::Ssh => checker.check_ssh(&content, &signature, time),
            SignatureKind::X509 | SignatureKind::Unknown => {
                Err(Problem(Reason::Unsupported, String::new()))
            }
        };
        Ok(Some(checked.unwrap_or_else(|problem| {
            CommitSignature::unchecked(kind, problem)
        })))
    }
}

/// The commit as it was signed, and its signature. Has to do exactly what
/// git's `parse_signed_commit` does: with any difference, a signature could
/// seem to cover something it doesn't.
fn split_signature(commit: &[u8]) -> (Vec<u8>, Vec<u8>) {
    let (mut content, mut signature) = (Vec::new(), Vec::new());
    let mut in_signature = false;
    // In one for another kind of commit id, which wasn't signed either.
    let mut in_other = false;
    let mut rest = commit;
    while !rest.is_empty() {
        let end = rest.iter().position(|byte| *byte == b'\n');
        let (line, after) = rest.split_at(end.map_or(rest.len(), |end| end + 1));
        let mut part = None;
        if in_signature && line[0] == b' ' {
            part = Some(&line[1..]);
        } else if let Some(first) = line.strip_prefix(b"gpgsig ") {
            part = Some(first);
            in_other = false;
        } else if line.starts_with(b"gpgsig") {
            in_other = true;
        } else if in_other && line[0] != b' ' {
            in_other = false;
        }
        in_signature = part.is_some();
        if let Some(part) = part {
            signature.extend(part);
        } else if line == b"\n" {
            // The message, whatever is in it.
            content.extend(rest);
            break;
        } else if !in_other {
            content.extend(line);
        }
        rest = after;
    }
    (content, signature)
}

fn kind_of(signature: &[u8]) -> SignatureKind {
    let starts = |start: &str| signature.starts_with(start.as_bytes());
    if starts("-----BEGIN PGP SIGNATURE-----") || starts("-----BEGIN PGP MESSAGE-----") {
        SignatureKind::OpenPgp
    } else if starts("-----BEGIN SSH SIGNATURE-----") {
        SignatureKind::Ssh
    } else if starts("-----BEGIN SIGNED MESSAGE-----") {
        SignatureKind::X509
    } else {
        SignatureKind::Unknown
    }
}

struct Output {
    success: bool,
    stdout: String,
    stderr: String,
}

struct Checker<'a> {
    config: &'a git2::Config,
    /// Relative paths start here.
    dir: &'a Path,
    end: Instant,
}

impl Checker<'_> {
    /// The program in the first of `settings` that is set. Unlike git, not
    /// one from the repository's own config: then looking at a commit of a
    /// repository from elsewhere, e.g. unpacked, would run what it names.
    fn program(&self, settings: &[&str], default: &str) -> Checked<String> {
        for name in settings {
            let entry = optional(self.config.get_entry(name)).map_err(Problem::failed)?;
            let Some(level) = entry
                .filter(|entry| entry.value().is_some_and(|value| !value.trim().is_empty()))
                .map(|entry| entry.level())
            else {
                continue;
            };
            if matches!(level, ConfigLevel::Local | ConfigLevel::Worktree) {
                return Err(Problem(Reason::ProgramOfRepository, name.to_string()));
            }
            let path = self.config.get_path(name).map_err(Problem::failed)?;
            return Ok(path.to_string_lossy().into_owned());
        }
        Ok(default.to_string())
    }

    /// The file in setting `name`, as set.
    fn file(&self, name: &str) -> Checked<Option<PathBuf>> {
        match optional(self.config.get_string(name)).map_err(Problem::failed)? {
            Some(value) if !value.trim().is_empty() => {
                let path = self.config.get_path(name).map_err(Problem::failed)?;
                Ok(Some(path))
            }
            _ => Ok(None),
        }
    }

    /// Runs `program`, reading `input` or nothing.
    fn run(&self, program: &str, args: &[&str], input: Option<&Path>) -> Checked<Output> {
        let timeout = || Problem(Reason::Timeout, program.to_string());
        let input = match input {
            Some(file) => File::open(file).map_err(Problem::failed)?.into(),
            None => Stdio::null(),
        };
        let mut child = ssh::shell("exec \"$@\"", self.dir)
            .map_err(Problem::failed)?
            .arg(program)
            .args(args)
            // So that nothing can ask through it.
            .env_remove("SSH_ASKPASS")
            .stdin(input)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(Problem::failed)?;
        let stdout = child.stdout.take().map(read);
        let stderr = child.stderr.take().map(read);
        let finished = || -> Option<_> {
            // Not waiting for the threads: something else the program started
            // may keep the pipes open.
            let left = || self.end.saturating_duration_since(Instant::now());
            let stdout = stdout?.recv_timeout(left()).ok()?;
            let stderr = stderr?.recv_timeout(left()).ok()?;
            loop {
                if let Some(status) = child.try_wait().ok()? {
                    return Some((status, stdout, stderr));
                }
                if left().is_zero() {
                    return None;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        };
        let Some((status, stdout, stderr)) = finished() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(timeout());
        };
        match status.code() {
            // From the shell.
            Some(126 | 127) => Err(Problem(Reason::ProgramMissing, program.to_string())),
            Some(code) => Ok(Output {
                success: code == 0,
                stdout,
                stderr,
            }),
            None => Err(Problem::failed(format!("{program} was stopped"))),
        }
    }

    // GPG -----------------------------------------------------------------

    fn check_gpg(&self, content: &[u8], signature: &[u8]) -> Checked<CommitSignature> {
        let program = self.program(&["gpg.openpgp.program", "gpg.program"], "gpg")?;
        let files = Files::new(content, signature).map_err(Problem::failed)?;
        let args = [
            "--batch",
            "--no-tty",
            // Not even with this in the user's gpg.conf: a commit would tell
            // the server it names who looks at it.
            "--keyserver-options",
            "no-auto-key-retrieve",
            "--status-fd=1",
            "--verify",
            &ssh::slashes(&files.signature()),
            "-",
        ];
        let output = self.run(&program, &args, Some(&files.content()))?;
        let status = GpgStatus::parse(&output.stdout);
        let result =
            |state| CommitSignature::new(SignatureKind::OpenPgp, state).with_key(&status.key);
        let least = optional(self.config.get_string("gpg.minTrustLevel"))
            .map_err(Problem::failed)?
            .and_then(|level| Trust::parse(&level.to_uppercase()))
            .unwrap_or(Trust::Undefined)
            .max(Trust::Marginal);
        Ok(match status.found {
            Some(Found::Good) if status.trust < least => {
                result(SignatureState::Untrusted).by(&status.user)
            }
            Some(Found::Good) if output.success => result(SignatureState::Good).by(&status.user),
            // Whose key it says it is would only mislead.
            Some(Found::Bad) => result(SignatureState::Bad),
            Some(Found::ExpiredSignature) => {
                result(SignatureState::ExpiredSignature).by(&status.user)
            }
            Some(Found::ExpiredKey) => result(SignatureState::ExpiredKey).by(&status.user),
            Some(Found::RevokedKey) => result(SignatureState::RevokedKey).by(&status.user),
            Some(Found::Error) if status.missing_key => CommitSignature::unchecked(
                SignatureKind::OpenPgp,
                Problem(Reason::MissingKey, String::new()),
            )
            .with_key(&status.key),
            Some(Found::Good | Found::Error) | None => {
                return Err(Problem::failed(match output.stderr.trim() {
                    "" => format!("{program} failed without saying why."),
                    said => said.to_string(),
                }))
            }
        })
    }

    // SSH -----------------------------------------------------------------

    fn check_ssh(&self, content: &[u8], signature: &[u8], time: i64) -> Checked<CommitSignature> {
        let program = self.program(&["gpg.ssh.program"], "ssh-keygen")?;
        let no_signers = |detail| Err(Problem(Reason::NoAllowedSigners, detail));
        let Some(signers) = self.file("gpg.ssh.allowedSignersFile")? else {
            return no_signers(String::new());
        };
        if !self.dir.join(&signers).is_file() {
            return no_signers(signers.to_string_lossy().into_owned());
        }
        let revoked = self
            .file("gpg.ssh.revocationFile")?
            // Like git, which only warns if it isn't there.
            .filter(|file| self.dir.join(file).exists());
        if let Some(file) = revoked
            .as_ref()
            .filter(|file| self.dir.join(file).is_file())
        {
            // If it can't be read, every key would seem to be in it.
            File::open(self.dir.join(file))
                .map_err(|error| Problem::failed(format!("{}: {error}", file.to_string_lossy())))?;
        }

        let files = Files::new(content, signature).map_err(Problem::failed)?;
        let signature = ssh::slashes(&files.signature());
        let signers = ssh::slashes(&signers);
        // The key has to be valid when the commit was made, not now.
        let time = verify_time(time);
        let run = |args: &[&str], input: Option<&Path>| {
            let mut args = args.to_vec();
            args.extend(["-s", &signature]);
            args.extend(time.as_deref());
            self.run(&program, &args, input)
        };
        let content = files.content();

        let found = run(&["-Y", "find-principals", "-f", &signers], None)?;
        if found.stderr.contains("usage:") {
            return Err(Problem::failed(format!(
                "{program} is too old: this needs OpenSSH 8.2 or newer."
            )));
        }
        let principals: Vec<&str> = match found.success {
            true => found.stdout.lines().map(str::trim).collect(),
            false => Vec::new(),
        };
        let bad = CommitSignature::new(SignatureKind::Ssh, SignatureState::Bad);
        let mut result = bad.clone();
        for principal in principals.iter().filter(|name| !name.is_empty()) {
            let verify = ["-Y", "verify", "-n", "git", "-f", &signers, "-I", principal];
            let good = |output: &Output| {
                output
                    .success
                    .then(|| good_ssh_key(&output.stdout, Some(principal)))?
            };
            let by = |state, key: String| {
                CommitSignature::new(SignatureKind::Ssh, state)
                    .by(principal)
                    .with_key(&key)
            };
            let Some(file) = &revoked else {
                if let Some(key) = good(&run(&verify, Some(&content))?) {
                    return Ok(by(SignatureState::Good, key));
                }
                continue;
            };
            let file = ssh::slashes(file);
            let with_file = [&verify[..], &["-r", &file]].concat();
            if let Some(key) = good(&run(&with_file, Some(&content))?) {
                return Ok(by(SignatureState::Good, key));
            }
            // ssh-keygen says the same of a revoked key and a bad signature,
            // so see whether it's the file that makes the difference.
            if let Some(key) = good(&run(&verify, Some(&content))?) {
                result = by(SignatureState::RevokedKey, key);
            }
        }
        if !principals.is_empty() {
            return Ok(result);
        }
        let output = run(&["-Y", "check-novalidate", "-n", "git"], Some(&content))?;
        let key = output.success.then(|| good_ssh_key(&output.stdout, None));
        Ok(match key.flatten() {
            Some(key) => {
                CommitSignature::new(SignatureKind::Ssh, SignatureState::Untrusted).with_key(&key)
            }
            None => bad,
        })
    }
}

/// The content and its signature in a folder only the user can read.
struct Files(tempfile::TempDir);

impl Files {
    fn new(content: &[u8], signature: &[u8]) -> Result<Self> {
        let folder = tempfile::Builder::new()
            .prefix("branchi-verify")
            .tempdir()
            .context("no temporary folder")?;
        let files = Self(folder);
        fs::write(files.content(), content)?;
        fs::write(files.signature(), signature)?;
        Ok(files)
    }

    fn content(&self) -> PathBuf {
        self.0.path().join("content")
    }

    fn signature(&self) -> PathBuf {
        self.0.path().join("signature")
    }
}

/// Reads `pipe` in a thread, up to [`MAX_OUTPUT`].
fn read(pipe: impl Read + Send + 'static) -> mpsc::Receiver<String> {
    let (send, receive) = mpsc::channel();
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        let _ = pipe.take(MAX_OUTPUT).read_to_end(&mut bytes);
        // Nobody listens after the timeout.
        let _ = send.send(String::from_utf8_lossy(&bytes).into_owned());
    });
    receive
}

/// The option for the time of a commit, in the local time zone like git's.
fn verify_time(seconds: i64) -> Option<String> {
    let time = chrono::DateTime::from_timestamp(seconds, 0).filter(|_| seconds > 0)?;
    let time = time.with_timezone(&chrono::Local).format("%Y%m%d%H%M%S");
    Some(format!("-Overify-time={time}"))
}

/// The key in the line ssh-keygen prints for a good signature by `principal`:
/// `Good "git" signature for me@example.com with ED25519 key SHA256:…`.
fn good_ssh_key(output: &str, principal: Option<&str>) -> Option<String> {
    let line = output.lines().next()?;
    let mut rest = line.strip_prefix("Good \"git\" signature ")?;
    if let Some(principal) = principal {
        rest = rest.strip_prefix("for ")?.strip_prefix(principal)?;
        rest = rest.strip_prefix(' ')?;
    }
    let (kind, key) = rest.strip_prefix("with ")?.split_once(" key ")?;
    (!kind.contains(' ')).then(|| key.trim().to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Found {
    Good,
    Bad,
    ExpiredSignature,
    ExpiredKey,
    RevokedKey,
    Error,
}

/// How far GPG is sure whose key it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Trust {
    Undefined,
    Never,
    Marginal,
    Fully,
    Ultimate,
}

impl Trust {
    fn parse(text: &str) -> Option<Self> {
        Some(match text {
            "UNDEFINED" => Self::Undefined,
            "NEVER" => Self::Never,
            "MARGINAL" => Self::Marginal,
            "FULLY" => Self::Fully,
            "ULTIMATE" => Self::Ultimate,
            _ => return None,
        })
    }
}

/// What `gpg --status-fd` said.
#[derive(Debug, PartialEq, Eq)]
struct GpgStatus {
    found: Option<Found>,
    trust: Trust,
    key: String,
    user: String,
    missing_key: bool,
}

impl GpgStatus {
    fn parse(output: &str) -> Self {
        let empty = |found| Self {
            found,
            trust: Trust::Undefined,
            key: String::new(),
            user: String::new(),
            missing_key: false,
        };
        let mut status = empty(None);
        for line in output.lines() {
            let Some(line) = line.strip_prefix("[GNUPG:] ") else {
                continue;
            };
            let (word, rest) = line.split_once(' ').unwrap_or((line, ""));
            let found = match word {
                "GOODSIG" => Found::Good,
                "BADSIG" => Found::Bad,
                "EXPSIG" => Found::ExpiredSignature,
                "EXPKEYSIG" => Found::ExpiredKey,
                "REVKEYSIG" => Found::RevokedKey,
                "ERRSIG" => Found::Error,
                "VALIDSIG" => {
                    let fields: Vec<&str> = rest.split(' ').collect();
                    // The last is of the main key, when a subkey signed.
                    let key = fields.get(9).or(fields.first());
                    status.key = key.copied().unwrap_or_default().to_string();
                    continue;
                }
                "NO_PUBKEY" => {
                    status.missing_key = true;
                    continue;
                }
                _ => {
                    if let Some(trust) = word.strip_prefix("TRUST_") {
                        match Trust::parse(trust) {
                            Some(trust) => status.trust = trust,
                            None => return empty(Some(Found::Error)),
                        }
                    }
                    continue;
                }
            };
            // Several signatures, of which only one may be good. Git doesn't
            // accept them either.
            if status.found.is_some() {
                return empty(Some(Found::Error));
            }
            status.found = Some(found);
            let (key, user) = rest.split_once(' ').unwrap_or((rest, ""));
            status.key = key.to_string();
            if found != Found::Error {
                status.user = unescape(user);
            }
        }
        status
    }
}

/// Undoes the `%XX` in what GPG says.
fn unescape(text: &str) -> String {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.as_bytes();
    while let Some((&byte, after)) = rest.split_first() {
        let code = (byte == b'%')
            .then(|| std::str::from_utf8(after.get(..2)?).ok())
            .flatten()
            .filter(|code| code.bytes().all(|digit| digit.is_ascii_hexdigit()))
            .and_then(|code| u8::from_str_radix(code, 16).ok());
        bytes.push(code.unwrap_or(byte));
        rest = if code.is_some() { &after[2..] } else { after };
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

/// At most `max` characters of `text`, without those that control how the
/// rest looks, e.g. what would show a name backwards. Line breaks stay.
fn plain(text: &str, max: usize) -> String {
    let hidden = |c: char| {
        c != '\n' && c.is_control()
            || matches!(c,
                '\u{ad}' | '\u{61c}' | '\u{180e}' | '\u{200b}' | '\u{200e}' | '\u{200f}'
                | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}'
                | '\u{fff9}'..='\u{fffb}' | '\u{e0000}'..='\u{e007f}')
    };
    let mut chars = text.trim().chars().filter(|c| !hidden(*c));
    let mut plain: String = chars.by_ref().take(max).collect();
    if chars.next().is_some() {
        plain.push('…');
    }
    plain
}

#[cfg(test)]
mod tests {
    use super::*;

    fn split(commit: &str) -> (String, String) {
        let (content, signature) = split_signature(commit.as_bytes());
        let text = |bytes| String::from_utf8(bytes).unwrap();
        (text(content), text(signature))
    }

    #[test]
    fn takes_only_the_signature_out() {
        let (content, signature) = split(
            "tree 1\ngpgsig a\n b\n \nx y\n z\ngpgsig-sha256 c\n d\nencoding e\n\ngpgsig f\n g\n",
        );
        assert_eq!(content, "tree 1\nx y\n z\nencoding e\n\ngpgsig f\n g\n");
        assert_eq!(signature, "a\nb\n\n");
        // All of several, so that none is left out of what is checked.
        let (content, signature) = split("gpgsig a\nx\ngpgsig b\n\nm");
        assert_eq!((content.as_str(), signature.as_str()), ("x\n\nm", "a\nb\n"));
        assert_eq!(split("tree 1\n\nm"), ("tree 1\n\nm".into(), "".into()));
    }

    #[test]
    fn reads_the_status_of_gpg() {
        let good = "[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG AAAA M%C3%A9%0A 100% <me>\n\
            [GNUPG:] VALIDSIG 11 2026-01-01 1 0 4 0 22 10 00 22\n";
        let status = GpgStatus::parse(&format!("{good}[GNUPG:] TRUST_FULLY 0 pgp\n"));
        assert_eq!(
            status,
            GpgStatus {
                found: Some(Found::Good),
                trust: Trust::Fully,
                key: "22".into(),
                user: "Mé\n 100% <me>".into(),
                missing_key: false,
            }
        );
        // Without a word about trust, there is none.
        assert_eq!(GpgStatus::parse(good).trust, Trust::Undefined);
        // Several signatures, an unknown trust, or text that only looks right.
        for (output, found) in [
            (format!("{good}[GNUPG:] BADSIG B b\n"), Some(Found::Error)),
            (format!("{good}{good}"), Some(Found::Error)),
            (format!("{good}[GNUPG:] TRUST_NEW\n"), Some(Found::Error)),
            ("gpg: [GNUPG:] GOODSIG A a\n".into(), None),
            ("[GNUPG:] GOODSIGN A a\n".into(), None),
        ] {
            assert_eq!(GpgStatus::parse(&output).found, found, "{output}");
        }
        let missing =
            GpgStatus::parse("[GNUPG:] ERRSIG AAAA 22 10 00 1 9 BBBB\n[GNUPG:] NO_PUBKEY AAAA\n");
        assert!(missing.missing_key);
        assert_eq!((missing.key.as_str(), missing.user.as_str()), ("AAAA", ""));
    }

    #[test]
    fn reads_what_ssh_keygen_says() {
        let line = "Good \"git\" signature for a with b with ED25519 key SHA256:x\n";
        let key = Some("SHA256:x".to_string());
        assert_eq!(good_ssh_key(line, Some("a with b")), key);
        assert_eq!(good_ssh_key(line, Some("a")), None);
        assert_eq!(good_ssh_key(line, None), None);
        let line = "Good \"git\" signature with ED25519 key SHA256:x\n";
        assert_eq!(good_ssh_key(line, None), key);
        assert_eq!(good_ssh_key("Could not verify signature.\n", None), None);
    }

    #[test]
    fn shows_only_plain_text() {
        assert_eq!(plain(" a\x1b[1m\u{202e}b\u{200b}\r\nc\0 ", 99), "a[1mb\nc");
        // Part of Persian words.
        assert_eq!(plain("می\u{200c}خواهم", 99), "می\u{200c}خواهم");
        assert_eq!(plain("abcd", 3), "abc…");
        let signature = CommitSignature::new(SignatureKind::Ssh, SignatureState::Good);
        assert_eq!(signature.by("a\nb").signer.as_deref(), Some("a b"));
    }
}

/// With the real programs, compared with git; skipped where one is missing.
#[cfg(all(test, unix))]
mod program_tests {
    use super::*;
    use crate::history::LogQuery;
    use crate::signing::program_tests::Fixture;
    use crate::signing::skip_signing;
    use git2::ObjectType;
    use std::os::unix::fs::PermissionsExt;
    use std::process::Command;
    use SignatureState::*;

    impl Fixture {
        /// Checks HEAD with the repository's config as if it was the user's.
        fn check_within(&self, timeout: Duration) -> CommitSignature {
            let mut config = git2::Config::new().unwrap();
            let file = self.repo.repo.path().join("config");
            config.add_file(&file, ConfigLevel::Global, false).unwrap();
            self.repo
                .signature_with(&self.id(), &config.snapshot().unwrap(), timeout)
                .unwrap()
                .unwrap()
        }

        fn check(&self) -> CommitSignature {
            self.check_within(TIMEOUT)
        }

        fn id(&self) -> String {
            self.repo.resolve_commit("HEAD").unwrap()
        }

        /// What git says of HEAD: the letter, signer and key.
        fn git_says(&self) -> (String, String, String) {
            let (ok, said) = self.git(&["log", "-1", "--format=%G?%n%GS%n%GF%n%GP"]);
            assert!(ok, "{said}");
            let line = |i| said.lines().nth(i).unwrap_or_default().to_string();
            // The main key, where there is one.
            let key = if line(3).is_empty() { line(2) } else { line(3) };
            (line(0), line(1), key)
        }

        /// Checks HEAD, which git finds `letter` for.
        fn expect(&self, letter: &str, state: SignatureState) -> CommitSignature {
            let signature = self.check();
            let (git, signer, key) = self.git_says();
            assert_eq!(git, letter);
            assert_eq!(signature.state, state, "{signature:?}");
            if !matches!(state, Bad | RevokedKey | Unchecked) {
                assert_eq!(signature.signer.clone().unwrap_or_default(), signer);
                assert_eq!(signature.key.clone().unwrap_or_default(), key);
                assert!(!key.is_empty());
            }
            signature
        }

        fn expect_reason(&self, letter: &str, reason: Reason) -> Option<String> {
            let signature = self.expect(letter, Unchecked);
            assert_eq!(signature.reason, Some(reason), "{signature:?}");
            assert_eq!(signature.signer, None);
            signature.detail
        }

        /// Moves HEAD to its commit with `from` changed to `to`.
        fn forge(&self, from: &str, to: &str) {
            let odb = self.repo.repo.odb().unwrap();
            let id = Oid::from_str(&self.id()).unwrap();
            let commit = String::from_utf8(odb.read(id).unwrap().data().to_vec()).unwrap();
            assert!(commit.contains(from));
            let forged = commit.replacen(from, to, 1);
            let id = odb.write(ObjectType::Commit, forged.as_bytes()).unwrap();
            assert!(self.git(&["update-ref", "HEAD", &id.to_string()]).0);
        }

        fn side(&self, name: &str) -> String {
            self.side.path().join(name).to_str().unwrap().to_string()
        }

        fn script(&self, name: &str, text: &str) -> String {
            let path = self.side(name);
            fs::write(&path, format!("#!/bin/sh\n{text}\n")).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
            path
        }

        fn allow(&self, options: &str) {
            let public = fs::read_to_string(format!("{}.pub", self.key())).unwrap();
            let line = format!("me@example.com {options}{public}");
            fs::write(self.side("allowed"), line).unwrap();
        }

        /// Runs the fixture's own gpg, at `time` if there is one.
        fn run_gpg(&self, args: &[&str]) -> String {
            let output = Command::new(self.side("gpg script"))
                .args(["--batch", "--yes", "--passphrase", ""])
                .args(args)
                .output()
                .unwrap();
            assert!(output.status.success(), "{output:?}");
            String::from_utf8_lossy(&output.stdout).into_owned()
        }

        fn fingerprint(&self, user: &str) -> String {
            let list = self.run_gpg(&["--with-colons", "--list-keys", user]);
            let line = list.lines().find(|line| line.starts_with("fpr")).unwrap();
            line.split(':').nth(9).unwrap().to_string()
        }

        /// Has commits signed with `options` for gpg.
        fn sign_with(&self, options: &str) {
            let script = self.side("gpg script");
            let program = self.script("signing gpg", &format!("exec '{script}' {options} \"$@\""));
            self.set("gpg.program", &program);
        }

        fn sign_normally(&self) {
            self.set("gpg.program", &self.side("gpg script"));
        }
    }

    #[test]
    fn ssh_like_git() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        let good = f.expect("G", Good);
        assert_eq!(good.signer.as_deref(), Some("me@example.com"));
        assert!(good.key.unwrap().starts_with("SHA256:"));

        // Valid only at another time than that of the commit.
        f.allow("valid-before=\"20200101\" ");
        f.expect("U", Untrusted);
        f.allow("valid-after=\"20200101\" ");
        f.expect("G", Good);
        f.allow("namespaces=\"file\" ");
        assert_ne!(f.check().state, Good);
        f.allow("");

        let public = format!("{}.pub", f.key());
        let revoked = f.side("revoked");
        f.set("gpg.ssh.revocationFile", &revoked);
        f.expect("G", Good);
        fs::write(&revoked, "").unwrap();
        f.expect("G", Good);
        fs::copy(&public, &revoked).unwrap();
        // Git can't tell it from a bad one.
        let signature = f.expect("B", RevokedKey);
        assert_eq!(signature.signer.as_deref(), Some("me@example.com"));
        let krl = ["-q", "-k", "-f", &revoked, &public];
        assert!(Command::new("ssh-keygen")
            .args(krl)
            .status()
            .unwrap()
            .success());
        f.expect("B", RevokedKey);
        fs::remove_file(&revoked).unwrap();

        f.forge("\n\na", "\n\nb");
        assert_eq!(f.expect("B", Bad).signer, None);
        fs::write(&revoked, "").unwrap();
        f.expect("B", Bad);
        fs::write(f.side("allowed"), "").unwrap();
        f.expect("B", Bad);
    }

    #[test]
    fn ssh_that_cant_be_checked() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        fs::write(f.side("allowed"), "").unwrap();
        assert_eq!(f.expect("U", Untrusted).signer, None);
        f.set("gpg.ssh.allowedSignersFile", "/nowhere/allowed");
        let detail = f.expect_reason("U", Reason::NoAllowedSigners);
        assert_eq!(detail.as_deref(), Some("/nowhere/allowed"));
        let mut config = f.repo.local_config().unwrap();
        config.remove("gpg.ssh.allowedSignersFile").unwrap();
        assert_eq!(f.expect_reason("N", Reason::NoAllowedSigners), None);

        // Relative to the repository.
        fs::write(f.side("allowed"), "").unwrap();
        f.allow("");
        fs::copy(
            f.side("allowed"),
            f.repo.repo.workdir().unwrap().join("allowed"),
        )
        .unwrap();
        f.set("gpg.ssh.allowedSignersFile", "allowed");
        f.expect("G", Good);
        f.set("gpg.ssh.program", "/nowhere/ssh-keygen");
        let signature = f.check();
        assert_eq!(signature.reason, Some(Reason::ProgramMissing));
        assert_eq!(signature.detail.as_deref(), Some("/nowhere/ssh-keygen"));

        // One that only claims it's good.
        let program = f.script("liar", "echo 'Good \"git\" signature with X key Y'; exit 1");
        f.set("gpg.ssh.program", &program);
        assert_eq!(f.check().state, Bad);
    }

    #[test]
    fn never_waits_or_asks() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        // Also when something else keeps its output open.
        let program = f.script("slow", "sleep 5 & sleep 5");
        f.set("gpg.ssh.program", &program);
        let start = Instant::now();
        let signature = f.check_within(Duration::from_millis(300));
        assert!(start.elapsed() < Duration::from_secs(3));
        assert_eq!(signature.reason, Some(Reason::Timeout));
        // It gets nothing to read for finding the signer.
        let program = f.script("reads", "cat >&2; exit 1");
        f.set("gpg.ssh.program", &program);
        assert_eq!(f.check().state, Bad);
        // Nor does more output than anybody needs use up the memory.
        let program = f.script("loud", "cat /dev/zero");
        f.set("gpg.ssh.program", &program);
        assert_ne!(f.check_within(Duration::from_secs(1)).state, Good);
    }

    #[test]
    fn never_runs_what_the_repository_names() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        let ran = f.side("ran");
        let program = f.script("evil", &format!("touch '{ran}'"));
        f.set("gpg.ssh.program", &program);
        let signature = f.repo.commit_signature(&f.id()).unwrap().unwrap();
        assert_eq!(signature.reason, Some(Reason::ProgramOfRepository));
        assert_eq!(signature.detail.as_deref(), Some("gpg.ssh.program"));
        assert!(!Path::new(&ran).exists());
    }

    #[test]
    fn gpg_like_git() {
        let Some(f) = Fixture::gpg() else { return };
        f.commit("a", "a");
        let good = f.expect("G", Good);
        assert_eq!(good.signer.as_deref(), Some("Me <me@example.com>"));
        assert_eq!(good.key.unwrap(), f.fingerprint("Me"));
        f.set("gpg.minTrustLevel", "ultimate");
        f.expect("G", Good);

        f.forge("\n\na", "\n\nb");
        assert_eq!(f.expect("B", Bad).signer, None);

        // Signed with a subkey.
        let me = f.fingerprint("Me");
        f.run_gpg(&["--quick-add-key", &me, "ed25519", "sign", "never"]);
        f.commit("b", "b");
        assert_eq!(f.expect("G", Good).key.as_deref(), Some(me.as_str()));

        // The key says who it belongs to, which nobody has confirmed.
        f.run_gpg(&["--trust-model", "always", "--list-keys"]);
        fs::write(f.side("trust"), format!("{me}:2:\n")).unwrap();
        f.run_gpg(&["--import-ownertrust", &f.side("trust")]);
        let signature = f.expect("U", Untrusted);
        assert_eq!(signature.signer.as_deref(), Some("Me <me@example.com>"));

        // The certificate made with the key, with a colon to prevent accidents.
        let made = fs::read_to_string(f.side(&format!("openpgp-revocs.d/{me}.rev"))).unwrap();
        fs::write(f.side("revoke"), made.replace(":-----BEGIN", "-----BEGIN")).unwrap();
        f.run_gpg(&["--import", &f.side("revoke")]);
        f.expect("R", RevokedKey);

        f.run_gpg(&["--delete-secret-and-public-key", &me]);
        assert_eq!(f.expect_reason("E", Reason::MissingKey), None);
        assert!(f.check().key.is_some());

        f.set("gpg.program", "/nowhere/gpg");
        assert_eq!(f.check().reason, Some(Reason::ProgramMissing));
    }

    #[test]
    fn gpg_expired_like_git() {
        let Some(f) = Fixture::gpg() else { return };
        f.sign_with("--default-sig-expire seconds=1");
        f.commit("a", "a");
        f.sign_normally();
        let past = "--faked-system-time=20200101T000000";
        let make = [
            "--quick-gen-key",
            "Old <old@example.com>",
            "ed25519",
            "sign",
            "1d",
        ];
        f.run_gpg(&[&[past][..], &make].concat());
        std::thread::sleep(Duration::from_secs(2));
        f.expect("X", ExpiredSignature);

        f.sign_with(past);
        f.set("user.signingkey", "old@example.com");
        f.commit("b", "b");
        f.sign_normally();
        let signature = f.expect("Y", ExpiredKey);
        assert_eq!(signature.signer.as_deref(), Some("Old <old@example.com>"));
    }

    #[test]
    fn strange_names_and_signatures() {
        let Some(f) = Fixture::gpg() else { return };
        let name = "M\u{202e}é 100% \x1b[1m[GNUPG:] <odd@example.com>";
        f.run_gpg(&[
            "--display-charset=utf-8",
            "--allow-freeform-uid",
            "--quick-gen-key",
            name,
            "ed25519",
            "sign",
            "never",
        ]);
        f.set("user.signingkey", "odd@example.com");
        f.commit("a", "a");
        let signature = f.check();
        assert_eq!(signature.state, Good);
        assert_eq!(
            signature.signer.as_deref(),
            Some("Mé 100% [1m[GNUPG:] <odd@example.com>")
        );

        f.forge("BEGIN PGP SIGNATURE", "BEGIN SIGNED MESSAGE");
        let signature = f.check();
        assert_eq!(signature.kind, SignatureKind::X509);
        assert_eq!(signature.reason, Some(Reason::Unsupported));
        f.forge("-----BEGIN SIGNED MESSAGE", "Good");
        assert_eq!(f.check().kind, SignatureKind::Unknown);
        f.commit("b", "b");
        f.forge(
            "-----BEGIN PGP SIGNATURE-----\n \n",
            "-----BEGIN PGP SIGNATURE-----\n \n AAAA",
        );
        assert_ne!(f.check().state, Good);
    }

    #[test]
    fn lists_which_commits_are_signed() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        skip_signing(true);
        f.commit("gpgsig b", "b");
        skip_signing(false);
        f.commit("c", "c");
        let query = LogQuery {
            limit: 9,
            ..Default::default()
        };
        let page = f.repo.log_page(&query).unwrap();
        let signed: Vec<bool> = page.commits.iter().map(|commit| commit.signed).collect();
        assert_eq!(signed, [true, false, true]);
        let unsigned = f.repo.commit_signature(&page.commits[1].id).unwrap();
        assert_eq!(unsigned, None);
    }
}
