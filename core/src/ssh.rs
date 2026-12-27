//! SSH remotes through the system's `ssh`, as git does it, so that
//! `~/.ssh/config`, default keys, jump hosts and hardware keys work the way
//! they do in the terminal. libgit2's own SSH only knows keys in ssh-agent;
//! it's still used when there is no `ssh`.
//!
//! There is no terminal for `ssh` to ask in. An askpass script notes what it
//! wants to know, the connection fails, the app asks the user, and `ssh` runs
//! again with the answer. Passphrases stay in memory until the app closes.

use crate::hooks::login_path;
use anyhow::{bail, Context, Result};
use git2::transport::{Service, SmartSubtransport, SmartSubtransportStream, Transport};
use serde::Serialize;
use std::cell::RefCell;
use std::collections::HashMap;
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{Condvar, Mutex, MutexGuard, Once, OnceLock, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Something `ssh` asks the user.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Prompt {
    pub kind: PromptKind,
    /// In ssh's words.
    pub text: String,
    /// The last answer was wrong.
    pub retry: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptKind {
    /// Of a key. The answer is remembered.
    Passphrase,
    /// A yes or no, e.g. for a host that isn't known yet.
    Confirm,
    /// A password or one-time code.
    Secret,
}

impl PromptKind {
    fn of(text: &str) -> Self {
        if text.contains("(yes/no") {
            Self::Confirm
        } else if text.contains("passphrase for") {
            Self::Passphrase
        } else {
            Self::Secret
        }
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

// Asking the user ---------------------------------------------------------

type Handler = Box<dyn Fn(u64, &Prompt) + Send>;

/// Shows prompts; it returns at once and [`answer`] follows.
static HANDLER: Mutex<Option<Handler>> = Mutex::new(None);

/// The prompt that is on screen, with its answer once there is one.
struct Asked {
    id: u64,
    answer: Option<Option<String>>,
}

static ASKED: Mutex<Option<Asked>> = Mutex::new(None);
static ANSWERED: Condvar = Condvar::new();

/// Only one prompt at a time.
static ASKING: Mutex<u64> = Mutex::new(0);

/// Held by the tests that set [`HANDLER`].
#[cfg(test)]
pub(crate) static USING_HANDLER: Mutex<()> = Mutex::new(());

/// How long a prompt may stay on screen.
const PATIENCE: Duration = Duration::from_secs(600);

fn passphrases() -> MutexGuard<'static, HashMap<String, String>> {
    static PASSPHRASES: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    lock(PASSPHRASES.get_or_init(Mutex::default))
}

/// Sets what shows prompts to the user.
pub fn set_prompt_handler(handler: impl Fn(u64, &Prompt) + Send + 'static) {
    *lock(&HANDLER) = Some(Box::new(handler));
}

/// Answers prompt `id`; `None` cancels it.
pub fn answer(id: u64, text: Option<String>) {
    if let Some(asked) = lock(&ASKED).as_mut().filter(|asked| asked.id == id) {
        asked.answer = Some(text);
        ANSWERED.notify_all();
    }
}

/// Asks the user. `known` is the remembered answer that was wrong, if any.
fn ask(prompt: &Prompt, known: Option<&str>) -> Option<String> {
    let mut last_id = lock(&ASKING);
    // Another connection may have asked the same in the meantime.
    let remembered = passphrases().get(&prompt.text).cloned();
    if remembered.is_some() && remembered.as_deref() != known {
        return remembered;
    }

    *last_id += 1;
    let id = *last_id;
    *lock(&ASKED) = Some(Asked { id, answer: None });
    lock(&HANDLER).as_ref()?(id, prompt);
    let (mut asked, _) = ANSWERED
        .wait_timeout_while(lock(&ASKED), PATIENCE, |asked| {
            asked.as_ref().is_some_and(|asked| asked.answer.is_none())
        })
        .unwrap_or_else(PoisonError::into_inner);
    asked.take()?.answer.flatten()
}

// Running ssh -------------------------------------------------------------

/// What connections made on this thread use; see [`Session`].
#[derive(Clone)]
struct Connect {
    dir: PathBuf,
    /// `core.sshCommand`.
    command: Option<String>,
    interactive: bool,
    error: Option<String>,
}

thread_local! {
    /// libgit2 connects on the thread that fetches or pushes, but doesn't
    /// tell a transport which repository it's for.
    static CURRENT: RefCell<Option<Connect>> = const { RefCell::new(None) };
}

/// While it lives, SSH connections of this thread are made for one
/// repository.
pub(crate) struct Session {
    before: Option<Connect>,
}

impl Session {
    pub(crate) fn new(dir: &Path, config: Option<&git2::Config>, interactive: bool) -> Self {
        register();
        let command = config.and_then(|config| config.get_string(SSH_COMMAND).ok());
        let current = Connect {
            dir: dir.to_path_buf(),
            command: command.filter(|command| !command.trim().is_empty()),
            interactive,
            error: None,
        };
        Self {
            before: CURRENT.replace(Some(current)),
        }
    }

    /// What ssh said about a connection that failed.
    pub(crate) fn take_error(&self) -> Option<String> {
        CURRENT.with_borrow_mut(|current| current.as_mut()?.error.take())
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        CURRENT.set(self.before.take());
    }
}

/// Makes libgit2 use this module for SSH, if there is an `ssh`.
fn register() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let found = std::env::var_os("GIT_SSH_COMMAND").is_some()
            || std::env::var_os("GIT_SSH").is_some()
            || shell("ssh -V", &std::env::temp_dir())
                .and_then(|mut command| command.stdin(Stdio::null()).output())
                .is_ok_and(|output| output.status.success());
        if !found {
            log::warn!("ssh was not found, using the built-in one");
            return;
        }
        for scheme in ["ssh", "ssh+git", "git+ssh"] {
            // SAFETY: every connection starts with a `Session`, which waits
            // for this, so no transport is being created now.
            let result = unsafe {
                git2::transport::register(scheme, |remote| {
                    Transport::smart(remote, false, SystemSsh)
                })
            };
            if let Err(e) = result {
                log::error!("failed to set up {scheme}://: {e}");
            }
        }
    });
}

/// `script` in the shell git uses, so commands mean the same. On Windows
/// that's the one of Git for Windows, which comes with an `ssh`.
pub(crate) fn shell(script: &str, dir: &Path) -> io::Result<Command> {
    #[cfg(not(windows))]
    let mut command = Command::new("/bin/sh");
    #[cfg(windows)]
    let mut command = {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let shell = crate::hooks::git_shell().ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, "Git for Windows was not found")
        })?;
        let mut command = Command::new(shell);
        command.creation_flags(CREATE_NO_WINDOW);
        command
    };
    command.args(["-c", script, "sh"]).current_dir(dir);
    if let Some(path) = login_path() {
        command.env("PATH", path);
    }
    for inherited in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX"] {
        command.env_remove(inherited);
    }
    Ok(command)
}

/// Gives the answers in its environment, or notes the question.
const ASKPASS: &str = r#"#!/bin/sh
# Only tells the user something, e.g. to touch a security key.
[ "$SSH_ASKPASS_PROMPT" = none ] && exit 0
# ssh-keygen doesn't say for which key, or since OpenSSH 10 in other words than
# ssh. In ssh's, as it's the same one.
if [ -n "$BRANCHI_ASK_KEY" ]; then
  case $1 in
  "Enter passphrase: " | "Enter passphrase for \"$BRANCHI_ASK_KEY\": ")
    set -- "Enter passphrase for key '$BRANCHI_ASK_KEY': " ;;
  esac
fi
i=1
while [ "$i" -le "${BRANCHI_ASK_COUNT:-0}" ]; do
  eval "p=\$BRANCHI_ASK_P$i a=\$BRANCHI_ASK_A$i"
  if [ "$p" = "$1" ]; then
    # Asked again: it was wrong.
    [ -e "$BRANCHI_ASK_FILE.$i" ] && break
    : > "$BRANCHI_ASK_FILE.$i"
    printf '%s\n' "$a"
    exit 0
  fi
  i=$((i + 1))
done
[ -e "$BRANCHI_ASK_FILE" ] || printf '%s' "$1" > "$BRANCHI_ASK_FILE"
exit 1
"#;

/// The script and its notes, in a folder only the user can read.
pub(crate) struct Askpass(tempfile::TempDir);

impl Askpass {
    fn new() -> io::Result<Self> {
        let folder = tempfile::Builder::new().prefix("branchi-ssh").tempdir()?;
        let script = folder.path().join("askpass");
        fs::write(&script, ASKPASS)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&script, fs::Permissions::from_mode(0o700))?;
        }
        Ok(Self(folder))
    }

    /// Has `command` ask through the script, which knows `answers`.
    pub(crate) fn prepare(&self, command: &mut Command, answers: &[(String, String)]) {
        let _ = fs::remove_file(self.question_file());
        command
            .env("SSH_ASKPASS", slashes(&self.0.path().join("askpass")))
            .env("SSH_ASKPASS_REQUIRE", "force")
            .env("BRANCHI_ASK_FILE", slashes(&self.question_file()))
            .env("BRANCHI_ASK_COUNT", answers.len().to_string());
        if std::env::var_os("DISPLAY").is_none() {
            // Older versions only run it with one.
            command.env("DISPLAY", ":0");
        }
        for (i, (prompt, answer)) in answers.iter().enumerate() {
            let n = i + 1;
            let _ = fs::remove_file(self.used_file(n));
            command
                .env(format!("BRANCHI_ASK_P{n}"), prompt)
                .env(format!("BRANCHI_ASK_A{n}"), answer);
        }
    }

    fn question_file(&self) -> PathBuf {
        self.0.path().join("question")
    }

    fn used_file(&self, n: usize) -> PathBuf {
        self.0.path().join(format!("question.{n}"))
    }

    /// Notes that the passphrase given was wrong, for a program that doesn't
    /// ask again by itself.
    pub(crate) fn ask_again(&self, answers: &[(String, String)]) -> io::Result<()> {
        let used = (0..answers.len()).rfind(|n| self.used_file(n + 1).exists());
        match used {
            Some(n) if self.question().is_none() => fs::write(self.question_file(), &answers[n].0),
            _ => Ok(()),
        }
    }

    /// What was asked and not answered.
    fn question(&self) -> Option<String> {
        fs::read_to_string(self.question_file()).ok()
    }
}

/// With `/`, which both Windows and its shell understand.
pub(crate) fn slashes(path: &Path) -> String {
    let path = path.to_string_lossy();
    if cfg!(windows) {
        path.replace('\\', "/")
    } else {
        path.into_owned()
    }
}

/// The address of an SSH remote.
#[derive(Debug, PartialEq, Eq)]
struct Address {
    /// With the user name, if there is one.
    host: String,
    port: Option<String>,
    path: String,
}

impl Address {
    /// `ssh://[user@]host[:port]/path` or `[user@]host:path`.
    fn parse(url: &str) -> Option<Self> {
        let (host, port, path) = match url.split_once("://") {
            Some((_, rest)) => {
                let (authority, path) = rest.split_once('/')?;
                let (host, port) = split_port(authority);
                let path = percent_decode(&format!("/{path}"))?;
                (percent_decode(host)?, port, path)
            }
            None => {
                // `[host:port]:path` or `[::1]:path`.
                let (host, path) = match url.split_once("]:") {
                    Some((host, path)) => (host.replacen('[', "", 1), path),
                    None => {
                        let (host, path) = url.split_once(':')?;
                        (host.to_string(), path)
                    }
                };
                let (host, port) = if host.matches(':').count() == 1 {
                    split_port(&host)
                } else {
                    (host.as_str(), None)
                };
                (host.to_string(), port, path.to_string())
            }
        };
        // The brackets of an IPv6 address are only for the URL.
        let host = host.replace(['[', ']'], "");
        // `/~user/repo` is in that user's home folder.
        let path = match path.strip_prefix('/') {
            Some(home) if home.starts_with('~') => home.to_string(),
            _ => path,
        };
        let address = Self { host, port, path };
        // They would be options for ssh, which can run commands.
        let name = address.host.rsplit('@').next().unwrap_or_default();
        let unsafe_part = [&address.host, name, &address.path]
            .iter()
            .any(|part| part.is_empty() || part.starts_with('-'));
        (!unsafe_part).then_some(address)
    }
}

fn split_port(authority: &str) -> (&str, Option<String>) {
    match authority.rsplit_once(':') {
        Some((host, port)) if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) => {
            (host, Some(port.to_string()))
        }
        Some((host, "")) => (host, None),
        _ => (authority, None),
    }
}

fn percent_decode(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.as_bytes();
    while let Some((&first, tail)) = rest.split_first() {
        let hex = tail.get(..2).filter(|_| first == b'%');
        let decoded = hex
            .and_then(|hex| std::str::from_utf8(hex).ok())
            .and_then(|hex| u8::from_str_radix(hex, 16).ok());
        match decoded {
            Some(byte) => {
                bytes.push(byte);
                rest = &tail[2..];
            }
            None => {
                bytes.push(first);
                rest = tail;
            }
        }
    }
    String::from_utf8(bytes).ok()
}

/// `text` as one word for a shell.
fn quote(text: &str) -> String {
    // `!` too, for servers whose shell is csh.
    let text = text.replace('\'', r"'\''").replace('!', r"'\!'");
    format!("'{text}'")
}

/// The script that runs the configured `ssh`, and its option for a port.
fn ssh_script(command: Option<&str>) -> (String, &'static str) {
    let from_env = std::env::var("GIT_SSH_COMMAND").ok();
    let command = from_env.as_deref().or(command);
    let (script, program) = match (command, std::env::var("GIT_SSH")) {
        (Some(command), _) => {
            let program = command.split_whitespace().next().unwrap_or_default();
            (format!("{command} \"$@\""), program.to_string())
        }
        (None, Ok(program)) => ("exec \"$GIT_SSH\" \"$@\"".to_string(), program),
        (None, Err(_)) => ("exec ssh \"$@\"".to_string(), "ssh".to_string()),
    };
    let name = program
        .trim_matches(['"', '\''])
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    let name = name.strip_suffix(".exe").unwrap_or(&name);
    let port = match name {
        "plink" | "putty" | "tortoiseplink" => "-P",
        _ => "-p",
    };
    (script, port)
}

struct SystemSsh;

impl SmartSubtransport for SystemSsh {
    fn action(
        &self,
        url: &str,
        action: Service,
    ) -> std::result::Result<Box<dyn SmartSubtransportStream>, git2::Error> {
        let program = match action {
            Service::UploadPackLs | Service::UploadPack => "git-upload-pack",
            Service::ReceivePackLs | Service::ReceivePack => "git-receive-pack",
        };
        let current = CURRENT.with_borrow(Clone::clone).unwrap_or(Connect {
            dir: std::env::temp_dir(),
            command: None,
            interactive: false,
            error: None,
        });
        match connect(url, program, &current) {
            Ok(connection) => Ok(Box::new(connection)),
            Err(e) => {
                let message = format!("{e:#}");
                CURRENT.with_borrow_mut(|current| {
                    if let Some(current) = current {
                        current.error = Some(message.clone());
                    }
                });
                Err(git2::Error::new(
                    git2::ErrorCode::GenericError,
                    git2::ErrorClass::Ssh,
                    message.replace('\0', ""),
                ))
            }
        }
    }

    fn close(&self) -> std::result::Result<(), git2::Error> {
        Ok(())
    }
}

/// Runs `program` for `url` on its host, asking the user what ssh needs.
fn connect(url: &str, program: &str, current: &Connect) -> Result<Connection> {
    let address = Address::parse(url).context("invalid SSH address")?;
    let (script, port_option) = ssh_script(current.command.as_deref());
    run_asking(
        current.interactive,
        || format!("the connection to {} was cancelled", address.host),
        |askpass, answers| {
            let mut command = shell(&script, &current.dir)?;
            if let Some(port) = &address.port {
                command.args([port_option, port]);
            }
            command
                .arg(&address.host)
                .arg(format!("{program} {}", quote(&address.path)));
            askpass.prepare(&mut command, answers);
            Connection::start(command).context("failed to run ssh")
        },
        |error| explain(error, &address.host),
    )
}

/// Calls `run`, whose inner error is what the program printed, until it has
/// the answers of the user it needs. `cancelled` is the error when there is
/// no answer, and `explain` makes the one when nothing was asked.
pub(crate) fn run_asking<T>(
    interactive: bool,
    cancelled: impl Fn() -> String,
    run: impl Fn(&Askpass, &[(String, String)]) -> Result<std::result::Result<T, String>>,
    explain: impl Fn(&str) -> String,
) -> Result<T> {
    let askpass = Askpass::new().context("failed to prepare ssh")?;
    let mut answers: Vec<(String, String)> = passphrases()
        .iter()
        .map(|(prompt, answer)| (prompt.clone(), answer.clone()))
        .collect();

    // Each round answers one more question.
    for _ in 0..20 {
        let error = match run(&askpass, &answers)? {
            Ok(value) => {
                // They worked, unless another key did.
                let mut passphrases = passphrases();
                for (n, (prompt, answer)) in answers.iter().enumerate() {
                    if PromptKind::of(prompt) == PromptKind::Passphrase
                        && askpass.used_file(n + 1).exists()
                        && askpass.question().as_ref() != Some(prompt)
                    {
                        passphrases.insert(prompt.clone(), answer.clone());
                    }
                }
                return Ok(value);
            }
            Err(error) => error,
        };

        let Some(text) = askpass.question() else {
            bail!("{}", explain(&error));
        };
        let wrong = answers.iter().position(|(prompt, _)| *prompt == text);
        let wrong = wrong.map(|i| answers.remove(i).1);
        if !interactive {
            bail!("ssh needs an answer from you first: {}", text.trim());
        }
        let prompt = Prompt {
            kind: PromptKind::of(&text),
            text: text.clone(),
            retry: wrong.is_some(),
        };
        let Some(answer) = ask(&prompt, wrong.as_deref()) else {
            bail!("{}", cancelled());
        };
        passphrases().remove(&text);
        answers.push((text, answer));
    }
    bail!("ssh keeps asking for more")
}

/// What ssh printed, without the frames it draws around warnings.
fn explain(error: &str, host: &str) -> String {
    let lines: Vec<&str> = error
        .lines()
        .map(str::trim)
        .filter(|line| !line.trim_matches('@').is_empty())
        .filter(|line| !line.starts_with("Warning: Permanently added"))
        .collect();
    if lines.is_empty() {
        return format!("ssh could not connect to {host}");
    }
    lines.join("\n")
}

/// The most of ssh's messages that is kept.
const MAX_ERROR: usize = 4096;

/// A running `ssh`.
struct Connection {
    child: Child,
    input: Option<ChildStdin>,
    output: ChildStdout,
    /// Read to see whether it's connected.
    first: Option<u8>,
}

impl Connection {
    /// Waits until the server answers. The inner error is what ssh printed
    /// when it ended before that.
    fn start(mut command: Command) -> io::Result<std::result::Result<Self, String>> {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let missing = || io::Error::other("no pipe");
        let input = child.stdin.take();
        let mut output = child.stdout.take().ok_or_else(missing)?;
        let mut errors = child.stderr.take().ok_or_else(missing)?;
        // Has to be read all the time, or ssh stops once the pipe is full.
        let messages: JoinHandle<Vec<u8>> = std::thread::spawn(move || {
            let mut kept = Vec::new();
            let mut buffer = [0; 1024];
            while let Ok(count @ 1..) = errors.read(&mut buffer) {
                let room = MAX_ERROR.saturating_sub(kept.len());
                kept.extend_from_slice(&buffer[..count.min(room)]);
            }
            kept
        });

        let mut first = [0];
        if output.read(&mut first)? == 0 {
            drop(input);
            child.wait()?;
            let messages = messages.join().unwrap_or_default();
            return Ok(Err(String::from_utf8_lossy(&messages).into_owned()));
        }
        Ok(Ok(Self {
            child,
            input,
            output,
            first: Some(first[0]),
        }))
    }
}

impl Read for Connection {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            return Ok(0);
        }
        if let Some(first) = self.first.take() {
            buffer[0] = first;
            return Ok(1);
        }
        self.output.read(buffer)
    }
}

impl Write for Connection {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        match &mut self.input {
            Some(input) => input.write(buffer),
            None => Err(io::ErrorKind::BrokenPipe.into()),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        self.input.as_mut().map_or(Ok(()), Write::flush)
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        // The server ends the connection when there is no more input.
        self.input = None;
        let end = Instant::now() + Duration::from_secs(2);
        while matches!(self.child.try_wait(), Ok(None)) {
            if Instant::now() > end {
                let _ = self.child.kill();
                let _ = self.child.wait();
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}

// Keys --------------------------------------------------------------------

const SSH_COMMAND: &str = "core.sshCommand";

/// A key pair in `~/.ssh`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SshKey {
    /// Of the private key.
    pub path: String,
    /// E.g. `ED25519`.
    pub kind: String,
    /// `SHA256:…`
    pub fingerprint: String,
    pub comment: String,
    /// The line to add to a server.
    pub public_key: String,
}

/// The key a repository uses.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct RepoSshKey {
    /// Its own key, or `None` for what `~/.ssh/config` says.
    pub path: Option<String>,
    /// A `core.sshCommand` that does more than choose a key.
    pub command: Option<String>,
    /// Whether any of its remotes uses SSH.
    pub has_ssh_remote: bool,
}

/// A `Host` in `~/.ssh/config` with a key of its own.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HostKey {
    pub host: String,
    pub path: String,
}

fn ssh_folder() -> Result<PathBuf> {
    let home = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    let home = std::env::var_os(home).context("no home folder")?;
    Ok(Path::new(&home).join(".ssh"))
}

/// The key pairs in `~/.ssh`.
pub fn keys() -> Result<Vec<SshKey>> {
    keys_in(&ssh_folder()?)
}

fn keys_in(folder: &Path) -> Result<Vec<SshKey>> {
    let entries = match fs::read_dir(folder) {
        Ok(entries) => entries,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e).context("failed to read the .ssh folder"),
    };
    let mut keys: Vec<SshKey> = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|e| e == "pub"))
        .filter_map(|public| read_key(&public.with_extension("")))
        .collect();
    keys.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(keys)
}

fn read_key(path: &Path) -> Option<SshKey> {
    if !path.is_file() {
        return None;
    }
    let mut public = path.as_os_str().to_owned();
    public.push(".pub");
    let text = fs::read_to_string(&public).ok()?;
    let public_key = text.lines().find(|l| !l.trim().is_empty())?.trim();

    let mut command = shell("exec ssh-keygen -l -f \"$1\"", &std::env::temp_dir()).ok()?;
    let output = command
        .arg(slashes(Path::new(&public)))
        .stdin(Stdio::null())
        .output()
        .ok()?;
    // "256 SHA256:… comment (ED25519)"
    let line = String::from_utf8_lossy(&output.stdout).trim().to_string();
    let mut words = line.split(' ');
    let fingerprint = words.nth(1)?.to_string();
    let kind = words.next_back()?.trim_matches(['(', ')']).to_string();
    Some(SshKey {
        path: slashes(path),
        kind,
        fingerprint,
        comment: public_key.splitn(3, ' ').nth(2).unwrap_or_default().into(),
        public_key: public_key.to_string(),
    })
}

/// Creates a key pair named `name` in `~/.ssh`. `kind` is `ed25519` or
/// `rsa`; an empty `passphrase` leaves the key unprotected.
pub fn create_key(name: &str, kind: &str, comment: &str, passphrase: &str) -> Result<SshKey> {
    create_key_in(&ssh_folder()?, name, kind, comment, passphrase)
}

fn create_key_in(
    folder: &Path,
    name: &str,
    kind: &str,
    comment: &str,
    passphrase: &str,
) -> Result<SshKey> {
    let name = name.trim();
    let valid = |c: char| c.is_alphanumeric() || "-._@+".contains(c);
    if name.is_empty() || name.starts_with(['-', '.']) || !name.chars().all(valid) {
        bail!("invalid file name");
    }
    if matches!(name, "config" | "known_hosts" | "authorized_keys") || name.ends_with(".pub") {
        bail!("invalid file name");
    }
    let bits: &[&str] = match kind {
        "ed25519" => &[],
        "rsa" => &["-b", "4096"],
        _ => bail!("unknown kind of key: {kind}"),
    };
    // As ssh-keygen does.
    if !passphrase.is_empty() && passphrase.chars().count() < 5 {
        bail!("the passphrase is too short, it needs at least 5 characters");
    }
    if passphrase.contains(['\n', '\r', '\0']) || comment.contains(['\n', '\r', '\0']) {
        bail!("line breaks are not allowed");
    }
    let path = folder.join(name);
    if path.exists() || folder.join(format!("{name}.pub")).exists() {
        bail!("{name} already exists");
    }
    if !folder.exists() {
        fs::create_dir_all(folder)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(folder, fs::Permissions::from_mode(0o700))?;
        }
    }

    // On the command line, other users could see the passphrase. Asked for
    // it, ssh-keygen would read it from a terminal, so it's given here only
    // when there is one.
    let askpass = Askpass::new()?;
    let file = slashes(&path);
    let mut command = shell("exec ssh-keygen \"$@\"", folder)?;
    command.args(["-q", "-t", kind]).args(bits);
    command.args(["-C", comment.trim(), "-f", &file]);
    if passphrase.is_empty() {
        command.args(["-N", ""]);
    }
    let prompts = [
        format!("Enter passphrase for \"{file}\" (empty for no passphrase): "),
        "Enter passphrase (empty for no passphrase): ".to_string(),
        "Enter same passphrase again: ".to_string(),
    ];
    let answers = prompts.map(|prompt| (prompt, passphrase.to_string()));
    askpass.prepare(&mut command, &answers);
    let output = command.stdin(Stdio::null()).output()?;
    let made = output.status.success().then(|| read_key(&path)).flatten();
    match made {
        Some(key) if passphrase.is_empty() || is_protected(&path) => Ok(key),
        _ => {
            // Never leave a key without the passphrase the user wanted.
            let _ = fs::remove_file(&path);
            let _ = fs::remove_file(folder.join(format!("{name}.pub")));
            let error = String::from_utf8_lossy(&output.stderr);
            bail!("failed to create the key: {}", error.trim());
        }
    }
}

/// Whether the private key can't be read without a passphrase.
fn is_protected(path: &Path) -> bool {
    shell("exec ssh-keygen -y -P '' -f \"$1\"", &std::env::temp_dir())
        .and_then(|mut command| {
            let command = command.arg(slashes(path)).stdin(Stdio::null());
            command.output()
        })
        .is_ok_and(|output| !output.status.success())
}

/// The `core.sshCommand` that uses only the key at `path`.
fn key_command(path: &str) -> String {
    format!("ssh -i {} -o IdentitiesOnly=yes", quote(path))
}

/// The key in a command made by [`key_command`].
fn key_of_command(command: &str) -> Option<String> {
    let quoted = command
        .trim()
        .strip_prefix("ssh -i ")?
        .strip_suffix(" -o IdentitiesOnly=yes")?;
    let inner = quoted.strip_prefix('\'').and_then(|q| q.strip_suffix('\''));
    let path = match inner {
        Some(inner) => inner.replace(r"'\''", "'").replace(r"'\!'", "!"),
        None => quoted.to_string(),
    };
    (inner.is_some() || !path.contains([' ', '\'', '"', '\\', '$'])).then_some(path)
}

/// A key file the user picked, checked.
fn check_key_file(path: &str) -> Result<String> {
    let path = path.trim();
    let path = path.strip_suffix(".pub").unwrap_or(path);
    if path.contains(['\n', '\r', '\0', '"']) {
        bail!("invalid file name");
    }
    if !expand_home(path).is_file() {
        bail!("{path} does not exist");
    }
    Ok(slashes(Path::new(path)))
}

fn expand_home(path: &str) -> PathBuf {
    match (path.strip_prefix("~/"), ssh_folder()) {
        (Some(rest), Ok(folder)) => folder.with_file_name(rest),
        _ => PathBuf::from(path),
    }
}

impl crate::git::GitRepo {
    /// The key this repository uses.
    pub fn ssh_key(&self) -> Result<RepoSshKey> {
        let mut has_ssh_remote = false;
        for name in self.repo.remotes()?.iter().flatten() {
            let remote = self.repo.find_remote(name)?;
            for url in [remote.url(), remote.pushurl()].into_iter().flatten() {
                has_ssh_remote |= is_ssh_url(url);
            }
        }
        let command = crate::git::optional(self.local_config()?.get_string(SSH_COMMAND))?;
        let command = command.filter(|command| !command.trim().is_empty());
        let path = command.as_deref().and_then(key_of_command);
        Ok(RepoSshKey {
            command: command.filter(|_| path.is_none()),
            path,
            has_ssh_remote,
        })
    }

    /// Has this repository use only the key at `path`, also in the terminal;
    /// an empty one goes back to the default. Saved as `core.sshCommand`.
    pub fn set_ssh_key(&self, path: &str) -> Result<()> {
        let mut config = self.local_config()?;
        let command = match path.trim() {
            "" => None,
            path => {
                // Not `~`, which the quotes keep the shell from expanding.
                let path = expand_home(&check_key_file(path)?);
                Some(key_command(&slashes(&path)))
            }
        };
        crate::git::optional(config.remove_multivar(SSH_COMMAND, ".*"))?;
        if let Some(command) = command {
            config.set_str(SSH_COMMAND, &command)?;
        }
        Ok(())
    }
}

fn is_ssh_url(url: &str) -> bool {
    match url.split_once("://") {
        Some((scheme, _)) => ["ssh", "ssh+git", "git+ssh"].contains(&scheme),
        // `host:path`, not `C:\path` or `./a:b`.
        None => url
            .split_once(':')
            .is_some_and(|(host, _)| host.len() > 1 && !host.contains(['/', '\\'])),
    }
}

// ~/.ssh/config -----------------------------------------------------------

/// The hosts with a key of their own in `~/.ssh/config`.
pub fn host_keys() -> Result<Vec<HostKey>> {
    Ok(host_keys_in(&read_config(&ssh_folder()?.join("config"))?))
}

/// Has `host` use only the key at `path`; an empty one removes its key.
pub fn set_host_key(host: &str, path: &str) -> Result<()> {
    let host = host.trim();
    let valid = |c: char| c.is_alphanumeric() || "-._:".contains(c);
    if host.is_empty() || host.starts_with('-') || !host.chars().all(valid) {
        bail!("invalid host");
    }
    let key = match path.trim() {
        "" => None,
        path => Some(check_key_file(path)?),
    };
    let folder = ssh_folder()?;
    let file = folder.join("config");
    let text = read_config(&file)?;
    let changed = with_host_key(&text, host, key.as_deref());
    if changed == text {
        return Ok(());
    }
    if !folder.exists() {
        fs::create_dir_all(&folder)?;
    }
    write_config(&file, &changed)
}

fn read_config(file: &Path) -> Result<String> {
    match fs::read_to_string(file) {
        Ok(text) => Ok(text),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(e).with_context(|| format!("failed to read {}", file.display())),
    }
}

/// Replaces the config in one step, keeping the last one beside it.
fn write_config(file: &Path, text: &str) -> Result<()> {
    // It may be a link into a folder with all of the user's settings.
    let file = fs::canonicalize(file).unwrap_or_else(|_| file.to_path_buf());
    let folder = file.parent().context("no .ssh folder")?;
    let mut new = tempfile::NamedTempFile::new_in(folder)?;
    new.write_all(text.as_bytes())?;
    if file.exists() {
        fs::copy(&file, folder.join("config.branchi-backup"))
            .context("failed to back up ~/.ssh/config")?;
        new.as_file()
            .set_permissions(fs::metadata(&file)?.permissions())?;
    }
    new.persist(&file)
        .with_context(|| format!("failed to write {}", file.display()))?;
    Ok(())
}

/// The keyword and value of a config line, or `None` for a blank or comment.
fn directive(line: &str) -> Option<(String, &str)> {
    let line = line.trim();
    if line.is_empty() || line.starts_with('#') {
        return None;
    }
    let end = line.find(|c: char| c.is_whitespace() || c == '=');
    let (keyword, value) = line.split_at(end.unwrap_or(line.len()));
    let value = value.trim_start().trim_start_matches('=').trim();
    Some((keyword.to_ascii_lowercase(), value))
}

fn unquote(value: &str) -> &str {
    let inner = value.strip_prefix('"').and_then(|v| v.strip_suffix('"'));
    inner.unwrap_or(value)
}

fn starts_block(line: &str) -> bool {
    directive(line).is_some_and(|(keyword, _)| keyword == "host" || keyword == "match")
}

fn host_keys_in(text: &str) -> Vec<HostKey> {
    let mut found: Vec<HostKey> = Vec::new();
    let mut host = None;
    for (keyword, value) in text.lines().filter_map(directive) {
        match keyword.as_str() {
            "host" => {
                let name = unquote(value);
                let single = !name.contains(|c: char| c.is_whitespace() || "*?!".contains(c));
                host = single.then_some(name);
            }
            "match" => host = None,
            "identityfile" => {
                if let Some(host) = host.take() {
                    if !found.iter().any(|f| f.host.eq_ignore_ascii_case(host)) {
                        found.push(HostKey {
                            host: host.to_string(),
                            path: unquote(value).to_string(),
                        });
                    }
                }
            }
            _ => {}
        }
    }
    found
}

/// `text` with `key` as the only key of `Host host`, or without one. All
/// other lines stay as they are.
fn with_host_key(text: &str, host: &str, key: Option<&str>) -> String {
    let newline = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let mut lines: Vec<String> = text.split_inclusive('\n').map(str::to_string).collect();
    let ours = |indent: &str, key: &str| {
        [
            format!("{indent}IdentityFile \"{key}\"{newline}"),
            format!("{indent}IdentitiesOnly yes{newline}"),
        ]
    };

    let start = lines.iter().position(|line| {
        directive(line)
            .is_some_and(|(k, value)| k == "host" && unquote(value).eq_ignore_ascii_case(host))
    });
    let Some(start) = start else {
        let Some(key) = key else {
            return text.to_string();
        };
        // The first match wins, so it goes before the other blocks, but
        // after the lines that are for every host.
        let mut at = lines
            .iter()
            .position(|line| starts_block(line))
            .unwrap_or(lines.len());
        while at > 0 && lines[at - 1].trim_start().starts_with('#') {
            at -= 1;
        }
        let mut block = vec![format!("Host {host}{newline}")];
        block.extend(ours("  ", key));
        if at < lines.len() {
            block.push(newline.to_string());
        } else if let Some(last) = lines.last_mut() {
            if !last.ends_with('\n') {
                last.push_str(newline);
            }
            block.insert(0, newline.to_string());
        }
        lines.splice(at..at, block);
        return lines.concat();
    };

    if !lines[start].ends_with('\n') {
        lines[start].push_str(newline);
    }
    let mut end = lines[start + 1..]
        .iter()
        .position(|line| starts_block(line))
        .map_or(lines.len(), |i| start + 1 + i);
    // Comments right before a block are about that one.
    while end < lines.len() && end > start + 1 && lines[end - 1].trim_start().starts_with('#') {
        end -= 1;
    }
    let is_key = |line: &str| {
        directive(line).is_some_and(|(k, _)| k == "identityfile" || k == "identitiesonly")
    };
    let body = &lines[start + 1..end];
    let indent = body
        .iter()
        .find(|line| directive(line).is_some())
        .map(|line| line[..line.len() - line.trim_start().len()].to_string())
        .unwrap_or_else(|| "  ".to_string());
    let mut block: Vec<String> = body.iter().filter(|line| !is_key(line)).cloned().collect();
    match key {
        Some(key) => {
            block.splice(0..0, ours(&indent, key));
            block.insert(0, lines[start].clone());
        }
        // Nothing is left of it but blank lines.
        None if block.iter().all(|line| line.trim().is_empty()) => block.clear(),
        None => block.insert(0, lines[start].clone()),
    }
    lines.splice(start..end, block);
    lines.concat()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::git::GitRepo;

    fn address(url: &str) -> (String, Option<String>, String) {
        let a = Address::parse(url).unwrap();
        (a.host, a.port, a.path)
    }

    #[test]
    fn parses_addresses() {
        let of = |host: &str, port: Option<&str>, path: &str| {
            (host.to_string(), port.map(str::to_string), path.to_string())
        };
        for (url, expected) in [
            ("git@host:a/b.git", of("git@host", None, "a/b.git")),
            ("host:/a b", of("host", None, "/a b")),
            ("[git@host:22]:a", of("git@host", Some("22"), "a")),
            ("git@[::1]:a", of("git@::1", None, "a")),
            ("ssh://git@host/a.git", of("git@host", None, "/a.git")),
            ("ssh://host:2222/a%20b", of("host", Some("2222"), "/a b")),
            ("ssh://[::1]:22/a", of("::1", Some("22"), "/a")),
            ("ssh://host/~me/a", of("host", None, "~me/a")),
        ] {
            assert_eq!(address(url), expected, "{url}");
        }
        for bad in [
            "ssh://-oProxyCommand=x/a",
            "ssh://%2doProxyCommand=x/a",
            "-oProxyCommand=x:a",
            "git@-oProxyCommand=x:a",
            "host:-a",
            "ssh://host",
        ] {
            assert_eq!(Address::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn recognizes_ssh_urls() {
        for url in ["git@host:a", "ssh://host/a", "host:a"] {
            assert!(is_ssh_url(url), "{url}");
        }
        for url in ["https://host/a", "/a/b", r"C:\a", "./a:b", "file:///a"] {
            assert!(!is_ssh_url(url), "{url}");
        }
    }

    #[test]
    fn key_commands_round_trip() {
        for path in ["/home/me/.ssh/id", "/a b/it's!", "C:/Users/me/.ssh/id"] {
            assert_eq!(key_of_command(&key_command(path)).as_deref(), Some(path));
        }
        for other in ["ssh -v", "ssh -i a -F b -o IdentitiesOnly=yes", "plink"] {
            assert_eq!(key_of_command(other), None, "{other}");
        }
    }

    const CONFIG: &str = "\
# mine
ServerAliveInterval 60

# work
Host git.example
\tUser git
\tIdentityFile ~/.ssh/old
\tidentitiesonly=yes

Host *
  IdentityFile ~/.ssh/all
";

    #[test]
    fn reads_host_keys() {
        let text = "Host a b\nIdentityFile x\nHost one\nIdentityFile \"/a b\"\nHost *\nIdentityFile y\nMatch all\nIdentityFile z\n";
        let expected = HostKey {
            host: "one".into(),
            path: "/a b".into(),
        };
        assert_eq!(host_keys_in(text), [expected]);
    }

    #[test]
    fn changes_the_key_of_a_host() {
        let changed = with_host_key(CONFIG, "Git.Example", Some("/new"));
        let expected = CONFIG
            .replace(
                "\tUser git\n",
                "\tIdentityFile \"/new\"\n\tIdentitiesOnly yes\n\tUser git\n",
            )
            .replace("\tIdentityFile ~/.ssh/old\n\tidentitiesonly=yes\n", "");
        assert_eq!(changed, expected);

        let removed = with_host_key(CONFIG, "git.example", None);
        let expected = CONFIG.replace("\tIdentityFile ~/.ssh/old\n\tidentitiesonly=yes\n", "");
        assert_eq!(removed, expected);
    }

    #[test]
    fn adds_a_host_before_the_others() {
        let added = with_host_key(CONFIG, "new.example", Some("/key"));
        let block =
            "Host new.example\n  IdentityFile \"/key\"\n  IdentitiesOnly yes\n\n# work\nHost git";
        assert_eq!(added, CONFIG.replace("# work\nHost git", block));
        assert_eq!(with_host_key(&added, "new.example", None), CONFIG);

        let only = with_host_key("", "a", Some("/key"));
        assert_eq!(
            only,
            "Host a\n  IdentityFile \"/key\"\n  IdentitiesOnly yes\n"
        );
        assert_eq!(with_host_key(&only, "a", None), "");
        assert_eq!(with_host_key(CONFIG, "none", None), CONFIG);
        assert!(with_host_key("Port 1", "a", Some("/k")).starts_with("Port 1\n\nHost a\n"));
        assert!(with_host_key("Host b\r\n", "a", Some("/k")).starts_with("Host a\r\n"));
    }

    #[test]
    fn repo_key_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        assert_eq!(repo.ssh_key().unwrap(), RepoSshKey::default());
        repo.add_remote("origin", "git@host:a").unwrap();
        assert!(repo.ssh_key().unwrap().has_ssh_remote);

        let key = dir.path().join("my key");
        assert!(repo.set_ssh_key(key.to_str().unwrap()).is_err());
        fs::write(&key, "").unwrap();
        repo.set_ssh_key(key.to_str().unwrap()).unwrap();
        assert_eq!(repo.ssh_key().unwrap().path, Some(slashes(&key)));

        let mut config = repo.local_config().unwrap();
        config.set_str(SSH_COMMAND, "ssh -v").unwrap();
        let custom = repo.ssh_key().unwrap();
        assert_eq!(
            (custom.path, custom.command.as_deref()),
            (None, Some("ssh -v"))
        );
        repo.set_ssh_key("").unwrap();
        assert_eq!(repo.ssh_key().unwrap().command, None);
    }

    /// A stand-in for ssh that runs `script`, then the command for the server.
    #[cfg(unix)]
    fn fake_ssh(script: &str) -> (tempfile::TempDir, GitRepo, Connect) {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        fs::write(dir.path().join("a"), "a").unwrap();
        repo.stage("a").unwrap();
        repo.commit("one", "Me", "me@example.com").unwrap();
        let command = format!("f() {{ {script}\nfor last; do :; done; eval \"$last\"; }}; f");
        let context = Connect {
            dir: dir.path().to_path_buf(),
            command: Some(command),
            interactive: true,
            error: None,
        };
        (dir, repo, context)
    }

    #[cfg(unix)]
    fn try_connect(dir: &Path, context: &Connect) -> std::result::Result<(), String> {
        let url = format!("git@host:{}", dir.display());
        connect(&url, "git-upload-pack", context)
            .map(drop)
            .map_err(|e| e.to_string())
    }

    /// The handler and the passphrases are shared by all threads.
    #[test]
    #[cfg(unix)]
    fn asks_until_the_answer_is_right() {
        use std::sync::Arc;
        let _guard = lock(&USING_HANDLER);
        let question = "Enter passphrase for key '/k': ";
        let script = format!(
            "for i in 1 2; do test \"$(\"$SSH_ASKPASS\" \"{question}\")\" = right && ok=1 && break; done; \
             test \"$ok\" || {{ echo refused >&2; return 1; }}"
        );
        let (dir, _repo, mut context) = fake_ssh(&script);

        let seen = Arc::new(Mutex::new(Vec::new()));
        let answers = Arc::new(Mutex::new(vec![None, Some("right"), Some("wrong")]));
        let log = seen.clone();
        set_prompt_handler(move |id, prompt| {
            lock(&log).push(prompt.clone());
            let next = lock(&answers).pop().flatten().map(str::to_string);
            std::thread::spawn(move || answer(id, next));
        });

        try_connect(dir.path(), &context).unwrap();
        let prompt = |retry| Prompt {
            kind: PromptKind::Passphrase,
            text: question.into(),
            retry,
        };
        assert_eq!(*lock(&seen), [prompt(false), prompt(true)]);

        // Remembered, so it also works in the background.
        context.interactive = false;
        try_connect(dir.path(), &context).unwrap();
        assert_eq!(lock(&seen).len(), 2);

        passphrases().clear();
        let error = try_connect(dir.path(), &context).unwrap_err();
        assert!(error.contains("ssh needs an answer"), "{error}");
        context.interactive = true;
        let error = try_connect(dir.path(), &context).unwrap_err();
        assert!(error.contains("cancelled"), "{error}");
    }

    #[test]
    #[cfg(unix)]
    fn fetches_and_pushes_with_the_repository_command() {
        if shell("ssh -V", Path::new("/"))
            .and_then(|mut c| c.output())
            .map_or(true, |o| !o.status.success())
        {
            return;
        }
        let (server_dir, server, context) = fake_ssh("");
        let branch = server.repo.head().unwrap().shorthand().unwrap().to_string();
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let url = format!("git@host:{}", server_dir.path().display());
        repo.add_remote("origin", &url).unwrap();
        let mut config = repo.local_config().unwrap();
        config
            .set_str(SSH_COMMAND, context.command.as_deref().unwrap())
            .unwrap();
        repo.fetch_remote_for_branch("origin/HEAD").unwrap();
        repo.create_branch("new", Some(&format!("origin/{branch}")))
            .unwrap();
        repo.push("new", Some("origin")).unwrap();
        assert!(server.repo.find_reference("refs/heads/new").is_ok());

        config
            .set_str(SSH_COMMAND, "echo 'Permission denied' >&2; false")
            .unwrap();
        let error = repo.fetch_remote_for_branch("origin/HEAD").unwrap_err();
        assert!(error.to_string().contains("Permission denied"), "{error}");
    }

    #[test]
    #[cfg(unix)]
    fn creates_keys() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join(".ssh");
        if shell("command -v ssh-keygen", dir.path())
            .and_then(|mut c| c.output())
            .map_or(true, |o| !o.status.success())
        {
            return;
        }
        let key = create_key_in(&folder, "id_work", "ed25519", "me@work pc", "secret1").unwrap();
        assert_eq!(
            (key.kind.as_str(), key.comment.as_str()),
            ("ED25519", "me@work pc")
        );
        assert!(key.fingerprint.starts_with("SHA256:"));
        assert!(is_protected(&folder.join("id_work")));
        create_key_in(&folder, "open", "ed25519", "", "").unwrap();
        assert!(!is_protected(&folder.join("open")));
        assert_eq!(keys_in(&folder).unwrap().len(), 2);

        for (name, passphrase) in [("open", ""), ("../x", ""), ("config", ""), ("n", "abc")] {
            assert!(create_key_in(&folder, name, "ed25519", "", passphrase).is_err());
        }
    }
}
