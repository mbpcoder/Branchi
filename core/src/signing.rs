//! Signing commits and tags with GPG or SSH, set up as for git itself:
//! `commit.gpgSign`, `tag.gpgSign`, `gpg.format` and `user.signingKey`.
//! libgit2 can't sign, so this runs the programs git would.

use std::cell::Cell;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use anyhow::{bail, Context, Result};
use git2::{ObjectType, Oid};
use serde::{Deserialize, Serialize};

use crate::git::{optional, GitRepo};
use crate::ssh;

const SIGN_COMMITS: &str = "commit.gpgSign";
const SIGN_TAGS: &str = "tag.gpgSign";
const FORMAT: &str = "gpg.format";
const KEY: &str = "user.signingKey";

/// How the signatures in a tag's message start.
const SIGNATURES: [&str; 4] = [
    "-----BEGIN PGP SIGNATURE-----",
    "-----BEGIN PGP MESSAGE-----",
    "-----BEGIN SSH SIGNATURE-----",
    "-----BEGIN SIGNED MESSAGE-----",
];

/// Something was to be signed and could not be.
#[derive(Debug, Clone, Serialize)]
pub struct SigningFailed {
    /// What the program said, or what is missing.
    pub output: String,
    /// A rebase went on until here. It is to be continued, without a
    /// message, instead of doing the same again.
    pub rebase_stopped: bool,
}

impl SigningFailed {
    fn new(output: impl Into<String>) -> Self {
        Self {
            output: output.into(),
            rebase_stopped: false,
        }
    }

    /// Notes in `error` that the rebase stopped there.
    pub(crate) fn in_rebase(error: anyhow::Error) -> anyhow::Error {
        match error.downcast::<Self>() {
            Ok(failed) => Self {
                rebase_stopped: true,
                ..failed
            }
            .into(),
            Err(error) => error,
        }
    }
}

impl std::fmt::Display for SigningFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Signing failed.\n{}", self.output)
    }
}

impl std::error::Error for SigningFailed {}

thread_local! {
    static SKIP: Cell<bool> = const { Cell::new(false) };
}

/// Whether what this thread makes from now on is left unsigned, like git's
/// `--no-gpg-sign`. For the thread, as nearly everything can make a commit.
pub fn skip_signing(skip: bool) {
    SKIP.set(skip);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Format {
    OpenPgp,
    Ssh,
}

/// How to sign, from git's config.
pub(crate) struct Signer {
    format: Format,
    program: String,
    /// For GPG, empty for the key of the committer.
    key: String,
    /// Relative paths start here.
    dir: PathBuf,
}

impl Signer {
    fn from_config(config: &git2::Config, dir: &Path) -> Result<Self> {
        let get = |name: &str| -> Result<Option<String>> {
            Ok(optional(config.get_string(name))?.filter(|value| !value.trim().is_empty()))
        };
        // With `~` for the home folder.
        let get_path = |name: &str| -> Result<Option<String>> {
            Ok(match get(name)? {
                Some(_) => Some(config.get_path(name)?.to_string_lossy().into_owned()),
                None => None,
            })
        };
        let format = match get(FORMAT)?.as_deref() {
            None | Some("openpgp") => Format::OpenPgp,
            Some("ssh") => Format::Ssh,
            Some(other) => bail!(SigningFailed::new(format!(
                "Branchi can't make signatures of the kind \"{other}\" ({FORMAT})."
            ))),
        };
        let mut signer = match format {
            Format::OpenPgp => Self {
                format,
                program: match get_path("gpg.openpgp.program")? {
                    Some(program) => program,
                    None => get_path("gpg.program")?.unwrap_or_else(|| "gpg".into()),
                },
                key: get(KEY)?.unwrap_or_default(),
                dir: dir.to_path_buf(),
            },
            Format::Ssh => Self {
                format,
                program: get_path("gpg.ssh.program")?.unwrap_or_else(|| "ssh-keygen".into()),
                key: match get(KEY)? {
                    Some(key) if literal_key(&key).is_some() => key,
                    Some(_) => get_path(KEY)?.unwrap_or_default(),
                    None => String::new(),
                },
                dir: dir.to_path_buf(),
            },
        };
        if format == Format::Ssh && signer.key.is_empty() {
            if let Some(command) = get("gpg.ssh.defaultKeyCommand")? {
                signer.key = signer.default_key(&command)?;
            }
            if signer.key.is_empty() {
                bail!(SigningFailed::new(format!(
                    "No SSH key to sign with is set ({KEY})."
                )));
            }
        }
        Ok(signer)
    }

    /// The first key `gpg.ssh.defaultKeyCommand` prints.
    fn default_key(&self, command: &str) -> Result<String> {
        let output = ssh::shell(command, &self.dir)?
            .stdin(Stdio::null())
            .output()?;
        if !output.status.success() {
            bail!(SigningFailed::new(text(&output.stderr)));
        }
        let line = text(&output.stdout);
        let line = line.lines().next().unwrap_or_default().trim();
        Ok(literal_key(line).map(|_| line).unwrap_or_default().into())
    }

    /// The signature of `content`, without the last line break. `committer`
    /// is as in the commit: `Name <email>`.
    fn sign(&self, content: &[u8], committer: &str) -> Result<String> {
        let signature = match self.format {
            Format::OpenPgp => self.sign_with_gpg(content, committer),
            Format::Ssh => self.sign_with_ssh(content),
        }
        .map_err(|e| SigningFailed::new(format!("{e:#}")))?;
        Ok(signature.replace('\r', "").trim_end().to_string())
    }

    fn sign_with_gpg(&self, content: &[u8], committer: &str) -> Result<String> {
        let key = match self.key.as_str() {
            "" => committer,
            key => key,
        };
        let mut child = ssh::shell("exec \"$@\"", &self.dir)?
            .args([&self.program, "--status-fd=2", "-bsau", key])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        if let Some(mut stdin) = child.stdin.take() {
            // It may have failed without reading it.
            let _ = stdin.write_all(content);
        }
        let output = child.wait_with_output()?;
        let said = text(&output.stderr);
        let created = said
            .lines()
            .any(|line| line.starts_with("[GNUPG:] SIG_CREATED "));
        if !output.status.success() || !created {
            bail!("{}", self.explain(&said));
        }
        Ok(text(&output.stdout))
    }

    fn sign_with_ssh(&self, content: &[u8]) -> Result<String> {
        let folder = tempfile::Builder::new().prefix("branchi-sign").tempdir()?;
        let file = folder.path().join("content");
        fs::write(&file, content)?;
        let (key, in_agent) = match literal_key(&self.key) {
            Some(key) => {
                let path = folder.path().join("key.pub");
                fs::write(&path, format!("{key}\n"))?;
                (path, true)
            }
            None => (PathBuf::from(&self.key), false),
        };
        ssh::run_asking(
            true,
            || "signing was cancelled".into(),
            |askpass, answers| {
                let mut command = ssh::shell("exec \"$@\"", &self.dir)?;
                command
                    .args([&self.program, "-Y", "sign", "-n", "git", "-f"])
                    .arg(ssh::slashes(&key));
                if in_agent {
                    command.arg("-U");
                }
                command.arg(ssh::slashes(&file)).stdin(Stdio::null());
                command.env("BRANCHI_ASK_KEY", ssh::slashes(&key));
                askpass.prepare(&mut command, answers);
                let output = command.output()?;
                Ok(match output.status.success() {
                    true => Ok(()),
                    false => {
                        let error = text(&output.stderr);
                        if error.contains("incorrect passphrase") {
                            askpass.ask_again(answers)?;
                        }
                        Err(error)
                    }
                })
            },
            |error| self.explain(error),
        )?;
        let signature = folder.path().join("content.sig");
        fs::read_to_string(signature).context("there is no signature")
    }

    /// What the program printed, for the user.
    fn explain(&self, said: &str) -> String {
        let said: Vec<&str> = said
            .lines()
            .filter(|line| !line.starts_with("[GNUPG:]"))
            .collect();
        match said.join("\n").trim() {
            "" => format!("{} failed without saying why.", self.program),
            said => said.to_string(),
        }
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

/// The public key in a `user.signingKey` that isn't the path of a file.
fn literal_key(key: &str) -> Option<&str> {
    key.strip_prefix("key::")
        .or_else(|| key.starts_with("ssh-").then_some(key))
}

/// The commit `content` with `signature` as its last header.
fn signed_commit(content: &[u8], signature: &str) -> Result<Vec<u8>> {
    let end = content
        .windows(2)
        .position(|two| two == b"\n\n")
        .context("the commit has no message")?;
    let mut signed = content[..=end].to_vec();
    signed.extend(b"gpgsig ");
    signed.extend(signature.replace('\n', "\n ").bytes());
    signed.push(b'\n');
    signed.extend(&content[end + 1..]);
    Ok(signed)
}

/// The message of a tag without the signature at its end.
pub(crate) fn without_signature(message: &str) -> &str {
    let mut start = 0;
    for line in message.split_inclusive('\n') {
        if SIGNATURES.contains(&line.trim_end()) {
            return &message[..start];
        }
        start += line.len();
    }
    message
}

impl GitRepo {
    /// How to sign, if `setting` says to.
    fn signer(&self, setting: &str) -> Result<Option<Signer>> {
        if SKIP.get() {
            return Ok(None);
        }
        // Tests don't sign with the keys of whoever runs them.
        #[cfg(test)]
        let mut config = self.local_config()?;
        #[cfg(not(test))]
        let mut config = self.repo.config()?;
        let config = config.snapshot()?;
        if optional(config.get_bool(setting))? != Some(true) {
            return Ok(None);
        }
        let dir = self.repo.workdir().unwrap_or_else(|| self.repo.path());
        match Signer::from_config(&config, dir) {
            Ok(signer) => Ok(Some(signer)),
            Err(e) if e.is::<SigningFailed>() => Err(e),
            Err(e) => Err(SigningFailed::new(format!("{e:#}")).into()),
        }
    }

    pub(crate) fn commit_signer(&self) -> Result<Option<Signer>> {
        self.signer(SIGN_COMMITS)
    }

    /// Makes a commit that no branch has yet, signed if that is turned on.
    pub(crate) fn new_commit(
        &self,
        author: &git2::Signature<'_>,
        committer: &git2::Signature<'_>,
        message: &str,
        tree: &git2::Tree<'_>,
        parents: &[&git2::Commit<'_>],
    ) -> Result<Oid> {
        let signer = self.commit_signer()?;
        let id = self
            .repo
            .commit(None, author, committer, message, tree, parents)?;
        self.signed(signer.as_ref(), id)
    }

    /// Like [`new_commit`](Self::new_commit), one to take the place of
    /// `commit`, with its author and parents.
    pub(crate) fn new_amended_commit(
        &self,
        commit: &git2::Commit<'_>,
        committer: &git2::Signature<'_>,
        message: &str,
        tree: &git2::Tree<'_>,
    ) -> Result<Oid> {
        let signer = self.commit_signer()?;
        let id = commit.amend(None, None, Some(committer), None, Some(message), Some(tree))?;
        self.signed(signer.as_ref(), id)
    }

    /// The signed version of commit `id`; the same one without a `signer`.
    pub(crate) fn signed(&self, signer: Option<&Signer>, id: Oid) -> Result<Oid> {
        let Some(signer) = signer else {
            return Ok(id);
        };
        let odb = self.repo.odb()?;
        let object = odb.read(id)?;
        let commit = self.repo.find_commit(id)?;
        let signature = signer.sign(object.data(), &commit.committer().to_string())?;
        let signed = signed_commit(object.data(), &signature)?;
        Ok(odb.write(ObjectType::Commit, &signed)?)
    }

    /// Moves HEAD, or the branch it is on, from commit `before` to `id`.
    /// Fails when something else has moved it. `action` is for the reflog.
    pub(crate) fn move_head(&self, before: Option<Oid>, id: Oid, action: &str) -> Result<()> {
        let commit = self.repo.find_commit(id)?;
        let summary = String::from_utf8_lossy(commit.summary_bytes().unwrap_or_default());
        let log = format!("{action}: {summary}");
        let head = self.repo.find_reference("HEAD")?;
        let name = head.symbolic_target().unwrap_or("HEAD");
        match before {
            Some(before) => self.repo.reference_matching(name, id, true, before, &log),
            None => self.repo.reference(name, id, false, &log),
        }
        .context("the branch was changed meanwhile")?;
        Ok(())
    }

    /// Makes annotated tag `name`, signed if that is turned on.
    pub(crate) fn new_tag(
        &self,
        name: &str,
        target: &git2::Object<'_>,
        tagger: &git2::Signature<'_>,
        message: &str,
    ) -> Result<()> {
        let Some(signer) = self.signer(SIGN_TAGS)? else {
            self.repo.tag(name, target, tagger, message, false)?;
            return Ok(());
        };
        let id = self
            .repo
            .tag_annotation_create(name, target, tagger, message)?;
        let odb = self.repo.odb()?;
        let mut content = odb.read(id)?.data().to_vec();
        if !content.ends_with(b"\n") {
            content.push(b'\n');
        }
        let signature = signer.sign(&content, &tagger.to_string())?;
        content.extend(signature.bytes());
        content.push(b'\n');
        let id = odb.write(ObjectType::Tag, &content)?;
        self.repo
            .reference(&format!("refs/tags/{name}"), id, false, "")?;
        Ok(())
    }
}

// Settings ----------------------------------------------------------------

/// Signing in git's global config.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SigningSettings {
    pub commits: bool,
    pub tags: bool,
    /// `openpgp`, `ssh` or something Branchi can't do.
    pub format: String,
    /// For GPG, `None` for the key of the committer.
    pub key: Option<String>,
}

/// A GPG key to sign with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct GpgKey {
    /// Its fingerprint.
    pub id: String,
    /// Usually `Name <email>`.
    pub user: String,
}

pub fn global_signing() -> Result<SigningSettings> {
    signing_in(&git2::Config::open_default()?.snapshot()?)
}

fn signing_in(config: &git2::Config) -> Result<SigningSettings> {
    let flag =
        |name: &str| -> Result<bool> { Ok(optional(config.get_bool(name))?.unwrap_or_default()) };
    Ok(SigningSettings {
        commits: flag(SIGN_COMMITS)?,
        tags: flag(SIGN_TAGS)?,
        format: optional(config.get_string(FORMAT))?.unwrap_or_else(|| "openpgp".into()),
        key: optional(config.get_string(KEY))?.filter(|key| !key.is_empty()),
    })
}

pub fn set_global_signing(settings: &SigningSettings) -> Result<()> {
    set_signing_in(&mut git2::Config::open_default()?, settings)
}

fn set_signing_in(config: &mut git2::Config, settings: &SigningSettings) -> Result<()> {
    let key = settings.key.as_deref().unwrap_or_default().trim();
    if !["openpgp", "ssh"].contains(&settings.format.as_str()) {
        bail!("unknown kind of signature: {}", settings.format);
    }
    let on = settings.commits || settings.tags;
    let finds_key = optional(config.get_string("gpg.ssh.defaultKeyCommand"))?.is_some();
    if on && settings.format == "ssh" && key.is_empty() && !finds_key {
        bail!("Choose the SSH key to sign with.");
    }
    let now = signing_in(&config.snapshot()?)?;
    // Only what is different, so that nothing else ends up in the file.
    let mut set = |name: &str, changed: bool, value: &str| -> Result<()> {
        if changed {
            // It may be listed more than once, which `set_str` refuses.
            optional(config.remove_multivar(name, ".*"))?;
            if !value.is_empty() {
                config.set_str(name, value)?;
            }
        }
        Ok(())
    };
    let commits = settings.commits.to_string();
    let tags = settings.tags.to_string();
    set(FORMAT, now.format != settings.format, &settings.format)?;
    set(KEY, now.key.as_deref().unwrap_or_default() != key, key)?;
    set(SIGN_COMMITS, now.commits != settings.commits, &commits)?;
    set(SIGN_TAGS, now.tags != settings.tags, &tags)
}

/// The user's own GPG keys that can sign.
pub fn gpg_keys() -> Result<Vec<GpgKey>> {
    let mut config = git2::Config::open_default()?;
    let config = config.snapshot()?;
    let mut program = "gpg".to_string();
    for name in ["gpg.program", "gpg.openpgp.program"] {
        if let Some(path) = optional(config.get_path(name))? {
            program = path.to_string_lossy().into_owned();
        }
    }
    let output = ssh::shell("exec \"$@\"", &std::env::temp_dir())?
        .args([&program, "--batch", "--with-colons", "--list-secret-keys"])
        .stdin(Stdio::null())
        .output()?;
    match output.status.code() {
        Some(0) => Ok(parse_gpg_keys(&text(&output.stdout))),
        // From the shell.
        Some(126 | 127) => bail!("GPG was not found ({program})."),
        _ => bail!("{}", text(&output.stderr).trim()),
    }
}

/// Reads what `gpg --with-colons` lists.
fn parse_gpg_keys(list: &str) -> Vec<GpgKey> {
    let mut keys: Vec<GpgKey> = Vec::new();
    // Whether the lines are about a key that can sign.
    let mut usable = false;
    for line in list.lines() {
        let fields: Vec<&str> = line.split(':').collect();
        let field = |i: usize| fields.get(i).copied().unwrap_or_default();
        match field(0) {
            "sec" => {
                // Not expired, revoked, invalid or disabled; `S` stands for
                // the key with all its subkeys.
                let good = !matches!(field(1), "e" | "r" | "i" | "d" | "n");
                usable = good && field(11).contains('S') && !field(11).contains('D');
                if usable {
                    keys.push(GpgKey {
                        id: field(4).to_string(),
                        user: String::new(),
                    });
                }
            }
            "fpr" if usable => {
                // The first is the key's, others are of its subkeys.
                if let Some(key) = keys.last_mut().filter(|key| key.id.len() <= 16) {
                    key.id = field(9).to_string();
                }
            }
            "uid" if usable && field(1) != "r" => {
                if let Some(key) = keys.last_mut().filter(|key| key.user.is_empty()) {
                    key.user = field(9).replace("\\x3a", ":");
                }
            }
            _ => {}
        }
    }
    keys
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn puts_the_signature_in_the_header() {
        let commit = b"tree 1\nencoding latin1\n\nCaf\xe9\n\nMore\n";
        assert_eq!(
            signed_commit(commit, "a\nb").unwrap(),
            b"tree 1\nencoding latin1\ngpgsig a\n b\n\nCaf\xe9\n\nMore\n"
        );
    }

    #[test]
    fn tells_messages_from_signatures() {
        let signed = "One\n\nTwo\n-----BEGIN SSH SIGNATURE-----\nabc\n";
        assert_eq!(without_signature(signed), "One\n\nTwo\n");
        assert_eq!(without_signature("a -----BEGIN"), "a -----BEGIN");
    }

    #[test]
    fn lists_gpg_keys_that_can_sign() {
        let list = "\
sec:u:255:22:AAAAAAAAAAAAAAAA:1:::u:::scESC:::+::ed25519:::0:
fpr:::::::::1111111111111111111111111111111111111111:
grp:::::::::2:
uid:r::::1::3::Old <old@example.com>::::::::::0:
uid:u::::1::3::Me\\x3a <me@example.com>::::::::::0:
uid:u::::1::3::Other <other@example.com>::::::::::0:
ssb:u:255:18:BBBBBBBBBBBBBBBB:1::::::e:::+::cv25519::
fpr:::::::::4444444444444444444444444444444444444444:
sec:e:255:22:CCCCCCCCCCCCCCCC:1:::u:::sc:::+::ed25519:::0:
fpr:::::::::5555555555555555555555555555555555555555:
uid:e::::1::3::Expired <me@example.com>::::::::::0:
";
        assert_eq!(
            parse_gpg_keys(list),
            [GpgKey {
                id: "1111111111111111111111111111111111111111".into(),
                user: "Me: <me@example.com>".into(),
            }]
        );
    }

    #[test]
    fn settings_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("config");
        fs::write(&file, "[user]\n\tname = Me\n").unwrap();
        let mut config = git2::Config::open(&file).unwrap();
        let read = |config: &mut git2::Config| signing_in(&config.snapshot().unwrap()).unwrap();
        let before = read(&mut config);
        assert_eq!(
            before,
            SigningSettings {
                commits: false,
                tags: false,
                format: "openpgp".into(),
                key: None,
            }
        );
        // Nothing changed, so nothing is written.
        set_signing_in(&mut config, &before).unwrap();
        let text = fs::read_to_string(&file).unwrap();
        assert_eq!(text, "[user]\n\tname = Me\n");

        let mut ssh = SigningSettings {
            commits: true,
            tags: true,
            format: "ssh".into(),
            key: None,
        };
        assert!(set_signing_in(&mut config, &ssh).is_err());
        ssh.key = Some("/home/me/.ssh/key".into());
        set_signing_in(&mut config, &ssh).unwrap();
        assert_eq!(read(&mut config), ssh);
        set_signing_in(&mut config, &before).unwrap();
        assert_eq!(read(&mut config), before);
        ssh.format = "x509".into();
        assert!(set_signing_in(&mut config, &ssh).is_err());
    }
}

/// With the real programs; skipped where one is missing.
#[cfg(all(test, unix))]
pub(crate) mod program_tests {
    use super::*;
    use crate::interactive_rebase::InteractiveRebase;
    use crate::merge::{MergeMode, MergeResult};
    use crate::rewrite::AmendOptions;
    use std::os::unix::fs::PermissionsExt;
    use std::process::Command;
    use std::sync::{Arc, Mutex};

    pub(crate) struct Fixture {
        // Files besides the repository, e.g. keys.
        pub(crate) side: tempfile::TempDir,
        dir: tempfile::TempDir,
        pub(crate) repo: GitRepo,
        gpg: bool,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            if self.gpg {
                let _ = Command::new("gpgconf")
                    .arg("--homedir")
                    .arg(self.side.path())
                    .args(["--kill", "all"])
                    .output();
            }
        }
    }

    fn runs(program: &str, args: &[&str]) -> bool {
        Command::new(program).args(args).output().is_ok()
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let repo = GitRepo::init(dir.path()).unwrap();
            let fixture = Self {
                side: tempfile::tempdir().unwrap(),
                dir,
                repo,
                gpg: false,
            };
            fixture.set("user.name", "Me");
            fixture.set("user.email", "me@example.com");
            fixture.set("commit.gpgsign", "true");
            fixture.set("tag.gpgsign", "true");
            fixture
        }

        pub(crate) fn ssh(passphrase: &str) -> Option<Self> {
            if !runs("ssh-keygen", &["-?"]) || !runs("git", &["--version"]) {
                return None;
            }
            let fixture = Self::new();
            let key = fixture.key();
            assert!(Command::new("ssh-keygen")
                .args(["-q", "-t", "ed25519", "-N", passphrase, "-f", &key])
                .status()
                .unwrap()
                .success());
            let public = fs::read_to_string(format!("{key}.pub")).unwrap();
            let allowed = fixture.side.path().join("allowed");
            fs::write(&allowed, format!("me@example.com {public}")).unwrap();
            fixture.set("gpg.ssh.allowedSignersFile", allowed.to_str().unwrap());
            fixture.set("gpg.format", "ssh");
            fixture.mend();
            fixture.set("user.signingkey", &key);
            Some(fixture)
        }

        pub(crate) fn gpg() -> Option<Self> {
            if !runs("gpg", &["--version"]) || !runs("git", &["--version"]) {
                return None;
            }
            let mut fixture = Self::new();
            fixture.gpg = true;
            let home = fixture.side.path().to_owned();
            fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
            let script = home.join("gpg script");
            fs::write(
                &script,
                format!(
                    "#!/bin/sh\nexec gpg --homedir '{}' \"$@\"\n",
                    home.display()
                ),
            )
            .unwrap();
            fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
            let made = Command::new("gpg")
                .arg("--homedir")
                .arg(&home)
                .args(["--batch", "--passphrase", "", "--quick-gen-key"])
                .args(["Me <me@example.com>", "ed25519", "sign", "never"])
                .output()
                .unwrap();
            assert!(made.status.success(), "{}", text(&made.stderr));
            fixture.set("gpg.program", script.to_str().unwrap());
            Some(fixture)
        }

        pub(crate) fn key(&self) -> String {
            self.side.path().join("key").to_str().unwrap().to_string()
        }

        pub(crate) fn set(&self, name: &str, value: &str) {
            let mut config = self.repo.local_config().unwrap();
            config.set_str(name, value).unwrap();
        }

        /// Signing fails until [`mend`](Self::mend).
        fn break_signing(&self) {
            self.set("gpg.ssh.program", "/nowhere/ssh-keygen");
        }

        fn mend(&self) {
            self.set("gpg.ssh.program", "ssh-keygen");
        }

        fn write(&self, name: &str, text: &str) {
            fs::write(self.dir.path().join(name), text).unwrap();
        }

        pub(crate) fn commit(&self, name: &str, text: &str) -> String {
            self.write(name, text);
            self.repo.stage(name).unwrap();
            self.repo.commit_with_configured_identity(name).unwrap()
        }

        fn head(&self) -> String {
            self.repo.resolve_commit("HEAD").unwrap()
        }

        pub(crate) fn git(&self, args: &[&str]) -> (bool, String) {
            let output = Command::new("git")
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .args(args)
                .current_dir(self.dir.path())
                .output()
                .unwrap();
            let said = match output.status.success() {
                true => &output.stdout,
                false => &output.stderr,
            };
            (output.status.success(), text(said))
        }

        /// How git finds the signatures of all commits from HEAD: `G` is good,
        /// `U` too, of someone unknown, and `N` is for none.
        fn signatures(&self) -> String {
            let (ok, log) = self.git(&["log", "--format=%G?"]);
            assert!(ok, "{log}");
            log.split_whitespace().collect()
        }

        fn branch(&self, name: &str) {
            self.repo.create_branch(name, None).unwrap();
            self.repo.checkout_branch(name).unwrap();
        }

        /// A branch `side` with commits `s` and `t`, and `main` with `m`,
        /// checked out: `side`.
        fn diverged(&self) -> String {
            self.commit("a", "a");
            let main = self.repo.current_branch_name().unwrap();
            self.branch("side");
            self.commit("s", "s");
            self.commit("t", "t");
            self.repo.checkout_branch(&main).unwrap();
            self.commit("m", "m");
            self.repo.checkout_branch("side").unwrap();
            main
        }
    }

    fn failed<T: std::fmt::Debug>(result: Result<T>) -> SigningFailed {
        result.unwrap_err().downcast().unwrap()
    }

    /// Runs `action` like the user going on without a signature.
    fn unsigned<T>(action: impl FnOnce() -> T) -> T {
        skip_signing(true);
        let result = action();
        skip_signing(false);
        result
    }

    fn signs_what_git_accepts(f: &Fixture) {
        f.commit("a", "a");
        f.write("b", "b");
        let paths = ["b".to_string()];
        f.repo.commit_selected("Bé\n\nMore", &[], &paths).unwrap();
        f.write("c", "c");
        f.repo
            .amend(&AmendOptions {
                commit_id: f.head(),
                message: "Amended".into(),
                staged: vec![],
                worktree: vec!["c".into()],
                skip_hooks: false,
            })
            .unwrap();
        assert!(f.repo.status().unwrap().is_empty());
        let signatures = f.signatures();
        assert_eq!(signatures.len(), 2);
        assert!(signatures.chars().all(|s| s == 'G' || s == 'U'));
        assert!(f.git(&["fsck", "--strict"]).0);
        assert_eq!(f.git(&["log", "-1", "--format=%B"]).1.trim(), "Amended");
        let reflog = f.git(&["reflog", "--format=%gs"]).1;
        assert_eq!(
            reflog.trim(),
            "commit (amend): Amended\ncommit: Bé\ncommit (initial): a"
        );

        f.repo.create_tag("v1", &f.head(), "One\n\nMore").unwrap();
        f.repo.create_tag("light", &f.head(), "").unwrap();
        let (ok, said) = f.git(&["verify-tag", "v1"]);
        assert!(ok, "{said}");
        let tags = f.repo.tags().unwrap();
        let v1 = tags.iter().find(|tag| tag.name == "v1").unwrap();
        assert_eq!(v1.message.as_deref(), Some("One\n\nMore"));
        assert_eq!(v1.commit_id, f.head());
    }

    #[test]
    fn signs_with_ssh() {
        let Some(f) = Fixture::ssh("") else { return };
        signs_what_git_accepts(&f);
    }

    #[test]
    fn signs_with_gpg() {
        let Some(f) = Fixture::gpg() else { return };
        // First with the key of the committer.
        signs_what_git_accepts(&f);
        f.set("user.signingkey", "me@example.com");
        f.commit("d", "d");
        assert_ne!(f.signatures().chars().next(), Some('N'));

        f.set("user.signingkey", "nobody@example.com");
        f.write("e", "e");
        f.repo.stage("e").unwrap();
        let error = failed(f.repo.commit_with_configured_identity("e"));
        assert!(error.output.contains("nobody"), "{}", error.output);
        assert!(!error.output.contains("[GNUPG:]"));
    }

    #[test]
    fn signs_with_a_protected_key() {
        let Some(f) = Fixture::ssh("a passphrase") else {
            return;
        };
        let _guard = ssh::USING_HANDLER.lock();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let answers = Arc::new(Mutex::new(vec!["a passphrase", "wrong"]));
        let log = seen.clone();
        ssh::set_prompt_handler(move |id, prompt| {
            log.lock()
                .unwrap()
                .push((prompt.text.clone(), prompt.retry));
            let next = answers.lock().unwrap().pop().map(str::to_string);
            std::thread::spawn(move || ssh::answer(id, next));
        });
        f.commit("a", "a");
        // Remembered from now on.
        f.commit("b", "b");
        assert_eq!(f.signatures(), "GG");
        let text = format!("Enter passphrase for key '{}': ", f.key());
        assert_eq!(*seen.lock().unwrap(), [(text.clone(), false), (text, true)]);
    }

    #[test]
    fn uses_the_default_key_command() {
        let Some(f) = Fixture::ssh("") else { return };
        let public = fs::read_to_string(format!("{}.pub", f.key())).unwrap();
        f.set("user.signingkey", "");
        let dir = f.dir.path();
        let config = f.repo.repo.config().unwrap();
        let key = |config: git2::Config| Signer::from_config(&config, dir).map(|s| s.key);
        assert!(failed(key(config)).output.contains("No SSH key"));
        f.set(
            "gpg.ssh.defaultKeyCommand",
            &format!("cat '{}.pub'", f.key()),
        );
        let config = f.repo.repo.config().unwrap();
        assert_eq!(key(config).unwrap(), public.trim());
    }

    #[test]
    fn leaves_commits_alone_unless_it_is_turned_on() {
        let Some(f) = Fixture::ssh("") else { return };
        f.set("commit.gpgsign", "false");
        f.set("tag.gpgsign", "false");
        f.commit("a", "a");
        f.repo.create_tag("v1", &f.head(), "One").unwrap();
        assert_eq!(f.signatures(), "N");
        assert!(!f.git(&["verify-tag", "v1"]).0);
    }

    #[test]
    fn a_failure_changes_nothing() {
        let Some(f) = Fixture::ssh("") else { return };
        let first = f.commit("a", "a");
        f.write("b", "b");
        f.write("c", "c");
        f.repo.stage("c").unwrap();
        f.break_signing();
        let status = || {
            let repo = GitRepo::open(f.dir.path()).unwrap();
            format!("{:?}", repo.status().unwrap())
        };
        let before = status();
        let paths = ["b".to_string()];
        let commit = || f.repo.commit_selected("b", &[], &paths);
        assert!(!failed(commit()).output.is_empty());
        assert!(!failed(f.repo.create_tag("v1", &first, "One")).rebase_stopped);
        assert_eq!(f.head(), first);
        assert!(f.repo.tags().unwrap().is_empty());
        assert_eq!(status(), before);

        unsigned(commit).unwrap();
        f.mend();
        assert_eq!(f.signatures(), "NG");

        f.set("gpg.format", "x509");
        assert!(failed(f.repo.create_tag("v1", &first, "One"))
            .output
            .contains("x509"));
    }

    #[test]
    fn signs_merges_reverts_and_picks() {
        let Some(f) = Fixture::ssh("") else { return };
        let main = f.diverged();
        let tip = f.head();
        f.break_signing();
        let merge = || f.repo.merge(&main, MergeMode::Merge, "Merge");
        failed(merge());
        assert!(f.repo.merge_state().unwrap().is_none());
        assert!(f.repo.status().unwrap().is_empty());
        failed(f.repo.revert_commit(&tip));
        assert!(f.repo.merge_state().unwrap().is_none());
        assert!(f.repo.status().unwrap().is_empty());
        assert_eq!(f.head(), tip);

        f.mend();
        merge().unwrap();
        f.repo.revert_commit(&tip).unwrap();
        f.repo.cherry_pick(&tip).unwrap();
        assert_eq!(f.signatures(), "GGGGGGG");
        assert_eq!(f.git(&["log", "--merges", "--format=%s"]).1.trim(), "Merge");
    }

    /// Commits on `side`, newest first.
    fn log(f: &Fixture) -> String {
        f.git(&["log", "--format=%s"]).1.replace('\n', "")
    }

    #[test]
    fn signs_rebased_commits() {
        let Some(f) = Fixture::ssh("") else { return };
        let main = f.diverged();
        let tip = f.head();
        f.break_signing();
        assert!(!failed(f.repo.rebase(&main)).rebase_stopped);
        assert_eq!(f.head(), tip);
        assert_eq!(f.repo.current_branch_name().as_deref(), Some("side"));
        assert!(f.repo.merge_state().unwrap().is_none());

        f.mend();
        f.git(&["notes", "add", "-m", "note", "HEAD"]);
        f.git(&["config", "notes.rewriteRef", "refs/notes/commits"]);
        f.git(&["config", "notes.rewrite.rebase", "true"]);
        f.repo.rebase(&main).unwrap();
        assert_eq!(log(&f), "tsma");
        assert_eq!(f.signatures(), "GGGG");
        // libgit2 copies notes to the commits it thinks it made.
        assert_eq!(f.git(&["notes", "show", "HEAD"]).1.trim(), "note");
        assert!(f.git(&["fsck", "--strict"]).0);
    }

    #[test]
    fn a_rebase_waits_where_signing_failed() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        let main = f.repo.current_branch_name().unwrap();
        f.branch("side");
        f.commit("x", "side");
        f.commit("t", "t");
        f.repo.checkout_branch(&main).unwrap();
        f.commit("x", "main");
        f.repo.checkout_branch("side").unwrap();
        let outcome = f.repo.rebase(&main).unwrap();
        assert!(matches!(outcome.result, MergeResult::Conflicts));
        f.repo.resolve_conflict("x", "theirs").unwrap();

        // At the commit that had conflicts: the same again, with a message.
        f.break_signing();
        let next = || f.repo.continue_rebase(Some("Resolved"));
        assert!(!failed(next()).rebase_stopped);
        assert!(!failed(next()).rebase_stopped);
        // At the one after it.
        let script = f.side.path().join("once");
        let used = f.side.path().join("used");
        fs::write(
            &script,
            format!(
                "#!/bin/sh\n[ -e '{0}' ] && exit 1\n: > '{0}'\nexec ssh-keygen \"$@\"\n",
                used.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
        f.set("gpg.ssh.program", script.to_str().unwrap());
        assert!(failed(next()).rebase_stopped);
        let state = f.repo.merge_state().unwrap().unwrap();
        assert!(state.conflicts.is_empty());
        unsigned(|| f.repo.continue_rebase(None)).unwrap();

        f.mend();
        assert!(f.repo.merge_state().unwrap().is_none());
        assert_eq!(log(&f), "tResolvedxa");
        assert_eq!(f.signatures(), "NGGG");
    }

    #[test]
    fn signs_in_an_interactive_rebase() {
        let Some(f) = Fixture::ssh("") else { return };
        f.commit("a", "a");
        let s = f.commit("s", "s");
        let t = f.commit("t", "t");
        let u = f.commit("u", "u");
        let plan: InteractiveRebase = serde_json::from_value(serde_json::json!({
            "head": u,
            "steps": [
                { "id": s, "action": "edit" },
                { "id": u, "action": "pick" },
                { "id": t, "action": "fixup" },
            ],
        }))
        .unwrap();
        let outcome = f.repo.interactive_rebase(&plan).unwrap();
        assert!(matches!(outcome.result, MergeResult::Stopped));
        f.break_signing();
        assert!(failed(f.repo.continue_rebase(None)).rebase_stopped);
        assert!(failed(f.repo.continue_rebase(None)).rebase_stopped);
        f.mend();
        f.repo.continue_rebase(None).unwrap();
        assert_eq!(log(&f), "usa");
        assert_eq!(f.signatures(), "GGG");
    }
}
