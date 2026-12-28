//! Signing in to `https://` remotes through git's credential helpers, with
//! settings for [Git Credential Manager] (GCM), which can sign in to GitHub
//! and GitLab with the browser.
//!
//! Passwords and tokens are only passed between libgit2 and `git credential`;
//! the helper is what stores them.
//!
//! [Git Credential Manager]: https://github.com/git-ecosystem/git-credential-manager

use crate::git::{optional, GitRepo, Proxy};
use crate::hooks::login_path;
use crate::ssh;
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

/// How GCM signs in to one host, from `credential.https://<host>.*` in git's
/// global config.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CredentialHost {
    /// With the port when it isn't 443, e.g. `gitlab.example.com:8443`.
    pub host: String,
    /// `github` or `gitlab`.
    pub provider: String,
    /// GCM's list of sign-in methods (`browser`, `pat`, `basic`, …), or
    /// empty to let it ask.
    #[serde(default)]
    pub methods: String,
    /// The OAuth application GCM signs in with on a self-hosted GitLab.
    #[serde(default)]
    pub client_id: String,
    #[serde(default)]
    pub client_secret: String,
}

/// The account a repository uses on the host of one of its remotes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RepoAccount {
    pub host: String,
    /// The repository's own account, or `None` to use the default one.
    pub account: Option<String>,
    /// The user name in the remote's URL, which wins over `account`.
    pub url_username: Option<String>,
}

/// Whether GCM can be used.
#[derive(Debug, Clone, Serialize)]
pub struct GcmStatus {
    pub installed: bool,
    pub version: Option<String>,
}

/// GCM keeps logins apart by namespace; `git` is its default one.
const NAMESPACE_PREFIX: &str = "git-";

/// Matches no value in a multi-valued key, so `set_multivar` adds one.
const NO_VALUE: &str = "^.$";

/// The login used by one clone, fetch or push. [`credentials`](Self::credentials)
/// is libgit2's callback; [`finish`](Self::finish) has to follow, as helpers
/// only store a new login once it's known to work.
pub(crate) struct Login {
    /// Where `git credential` runs, so it sees the repository's config.
    dir: PathBuf,
    config: Option<git2::Config>,
    interactive: bool,
    /// See [`use_proxy`].
    proxy: Option<String>,
    ssh: ssh::Session,
    state: RefCell<LoginState>,
}

#[derive(Default)]
struct LoginState {
    /// What was last given to libgit2.
    used: Option<Credential>,
    refused: u8,
    error: Option<String>,
}

impl Login {
    /// Without `interactive` a helper may only use a stored login. `proxy`
    /// is the [`Proxy::bridge_url`] of the operation, for the helper.
    pub(crate) fn new(
        dir: &Path,
        config: Option<git2::Config>,
        interactive: bool,
        proxy: Option<String>,
    ) -> Self {
        Self {
            dir: dir.to_path_buf(),
            ssh: ssh::Session::new(dir, config.as_ref(), interactive),
            config,
            interactive,
            proxy,
            state: RefCell::default(),
        }
    }

    /// Supplies an SSH key from a running ssh-agent for SSH remotes (only
    /// asked for without [`ssh`], which signs in by itself), a login
    /// from git's credential helpers for HTTPS ones, or the platform's
    /// default credentials (e.g. Windows SSPI) as a last resort.
    pub(crate) fn credentials(
        &self,
        url: &str,
        username_from_url: Option<&str>,
        allowed: git2::CredentialType,
    ) -> std::result::Result<git2::Cred, git2::Error> {
        if allowed.contains(git2::CredentialType::SSH_KEY) {
            if let Some(username) = username_from_url {
                if let Ok(cred) = git2::Cred::ssh_key_from_agent(username) {
                    return Ok(cred);
                }
            }
        }
        if allowed.contains(git2::CredentialType::USER_PASS_PLAINTEXT) {
            if let Some(cred) = self.helper_login(url, username_from_url)? {
                return Ok(cred);
            }
        }
        git2::Cred::default()
    }

    fn helper_login(
        &self,
        url: &str,
        username: Option<&str>,
    ) -> std::result::Result<Option<git2::Cred>, git2::Error> {
        let mut state = self.state.borrow_mut();
        let Some(mut request) = Credential::for_url(url) else {
            return Ok(None);
        };
        // libgit2 has decoded it.
        if let Some(username) = username {
            request.set("username", username);
        }

        // Being asked again means the server refused the last login. A
        // stored one may just be outdated, so forget it and get another.
        if let Some(used) = state.used.take() {
            if used.get("host") == request.get("host") {
                let _ = self.run("reject", &used);
                state.refused += 1;
                if state.refused > 1 {
                    let host = request.get("host").unwrap_or_default();
                    let error = format!("{host} refused the login");
                    state.error = Some(error.clone());
                    return Err(git2::Error::from_str(&error));
                }
            }
        }

        match self.run("fill", &request) {
            Ok(Ok(login)) => {
                let cred = git2::Cred::userpass_plaintext(
                    login.get("username").unwrap_or_default(),
                    login.get("password").unwrap_or_default(),
                )?;
                state.used = Some(login);
                Ok(Some(cred))
            }
            Ok(Err(message)) => {
                let host = request.get("host").unwrap_or_default();
                state.error = Some(if self.interactive {
                    format!("could not sign in to {host}: {message}")
                } else {
                    format!("not signed in to {host}")
                });
                Ok(None)
            }
            // No git here: run the helper without it.
            Err(_) => Ok(self
                .config
                .as_ref()
                .and_then(|config| without_git(config, url, username))),
        }
    }

    /// Runs `git credential <action>` for this operation.
    fn run(
        &self,
        action: &str,
        credential: &Credential,
    ) -> std::io::Result<std::result::Result<Credential, String>> {
        let proxy = self.proxy.as_deref();
        git_credential(&self.dir, action, credential, self.interactive, proxy)
    }

    /// Passes on the operation's `result`: stores the login when it worked,
    /// or puts what went wrong with it in front of the error.
    pub(crate) fn finish<T>(&self, result: Result<T>) -> Result<T> {
        let mut state = self.state.borrow_mut();
        match result {
            Ok(value) => {
                if let Some(used) = state.used.take() {
                    let _ = self.run("approve", &used);
                }
                Ok(value)
            }
            Err(e) => Err(match state.error.take().or(self.ssh.take_error()) {
                Some(error) => e.context(error),
                None => e,
            }),
        }
    }
}

#[cfg(windows)]
fn without_git(config: &git2::Config, url: &str, username: Option<&str>) -> Option<git2::Cred> {
    let (username, password) = crate::git::windows_credential_helper(config, url, username)?;
    git2::Cred::userpass_plaintext(&username, &password).ok()
}

#[cfg(not(windows))]
fn without_git(config: &git2::Config, url: &str, username: Option<&str>) -> Option<git2::Cred> {
    git2::Cred::credential_helper(config, url, username).ok()
}

/// The `key=value` lines `git credential` reads and writes. All of them are
/// kept, as helpers may need them back (e.g. when a token expires).
/// Not `Debug`: it holds passwords.
struct Credential(Vec<(String, String)>);

impl Credential {
    /// The request for `url`, or `None` when it isn't `http(s)://`.
    fn for_url(url: &str) -> Option<Self> {
        let (protocol, _, host, path) = split_url(url)?;
        let mut request = Self(Vec::new());
        request.set("protocol", &protocol);
        request.set("host", &host);
        if !path.is_empty() {
            // Only used with `credential.useHttpPath`.
            request.set("path", path);
        }
        Some(request)
    }

    fn get(&self, key: &str) -> Option<&str> {
        let found = self.0.iter().find(|(k, _)| k == key);
        found.map(|(_, value)| value.as_str())
    }

    fn set(&mut self, key: &str, value: &str) {
        self.0.retain(|(k, _)| k != key);
        self.0.push((key.to_string(), value.to_string()));
    }

    fn parse(text: &str) -> Self {
        let pairs = text.lines().filter_map(|line| line.split_once('='));
        Self(pairs.map(|(k, v)| (k.into(), v.into())).collect())
    }

    /// Fails on a line break in a value, which could name another host.
    fn to_input(&self) -> std::io::Result<String> {
        let mut text = String::new();
        for (key, value) in &self.0 {
            if value.contains(['\n', '\r', '\0']) {
                return Err(std::io::Error::other("invalid character in the address"));
            }
            text.push_str(&format!("{key}={value}\n"));
        }
        text.push('\n');
        Ok(text)
    }
}

/// Splits an `http(s)://` address into protocol, user name (as written),
/// host with port, and path.
pub(crate) fn split_url(url: &str) -> Option<(String, Option<&str>, String, &str)> {
    let (protocol, rest) = url.split_once("://")?;
    let protocol = protocol.to_ascii_lowercase();
    if protocol != "https" && protocol != "http" {
        return None;
    }
    let (authority, path) = rest.split_once('/').unwrap_or((rest, ""));
    let (user, host) = match authority.rsplit_once('@') {
        Some((user, host)) => (user.split(':').next().filter(|u| !u.is_empty()), host),
        None => (None, authority),
    };
    let default_port = if protocol == "https" { ":443" } else { ":80" };
    let host = host.strip_suffix(default_port).unwrap_or(host);
    (!host.is_empty()).then(|| (protocol, user, host.to_ascii_lowercase(), path))
}

/// Whether [`git`] can run without macOS offering to install it: without
/// Apple's command line tools, `/usr/bin/git` only opens that dialog.
#[cfg(target_os = "macos")]
pub(crate) fn git_is_installed() -> bool {
    static INSTALLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *INSTALLED.get_or_init(|| {
        let path = login_path()
            .map(Into::into)
            .or_else(|| std::env::var_os("PATH"))
            .unwrap_or_default();
        let found = std::env::split_paths(&path)
            .map(|folder| folder.join("git"))
            .find(|git| git.is_file());
        match found {
            Some(git) if git == Path::new("/usr/bin/git") => Command::new("/usr/bin/xcode-select")
                .arg("-p")
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|status| status.success()),
            found => found.is_some(),
        }
    })
}

/// Elsewhere, running it just fails.
#[cfg(not(target_os = "macos"))]
pub(crate) fn git_is_installed() -> bool {
    true
}

/// `git` as it's found in the user's terminal, without a console window.
pub(crate) fn git(dir: &Path) -> Command {
    let mut command = Command::new("git");
    command.current_dir(dir);
    if let Some(path) = login_path() {
        command.env("PATH", path);
    }
    for inherited in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX"] {
        command.env_remove(inherited);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    command
}

/// Runs `git credential <action>`. The outer error means git couldn't be
/// run, the inner one is what it or the helper reported.
fn git_credential(
    dir: &Path,
    action: &str,
    credential: &Credential,
    interactive: bool,
    proxy: Option<&str>,
) -> std::io::Result<std::result::Result<Credential, String>> {
    let mut command = git(dir);
    if let Some(proxy) = proxy {
        let get = |key| credential.get(key).unwrap_or_default();
        use_proxy(&mut command, get("protocol"), get("host"), proxy);
    }
    run_credential(command, action, credential, interactive)
}

/// Makes the credential helpers that the git `command` runs reach `host`
/// through `proxy`, whatever is configured: GCM connects to the host by
/// itself, and doesn't support SOCKS proxies on Windows.
pub(crate) fn use_proxy(command: &mut Command, protocol: &str, host: &str, proxy: &str) {
    command.args(["-c", &format!("http.proxy={proxy}")]);
    // Wins over a setting for this host, which wins over the one above.
    if !host.is_empty() {
        command.args(["-c", &format!("http.{protocol}://{host}.proxy={proxy}")]);
    }
}

fn run_credential(
    mut command: Command,
    action: &str,
    credential: &Credential,
    interactive: bool,
) -> std::io::Result<std::result::Result<Credential, String>> {
    let input = match credential.to_input() {
        Ok(input) => input,
        Err(e) => return Ok(Err(e.to_string())),
    };
    if !interactive {
        command
            .args(["-c", "core.askPass="])
            .env("GCM_INTERACTIVE", "0");
    }
    command
        .args(["credential", action])
        // There is no terminal to ask in; helpers have windows of their own.
        .env("GIT_TERMINAL_PROMPT", "0")
        .env_remove("GIT_ASKPASS")
        .env_remove("SSH_ASKPASS")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command.spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        match stdin.write_all(input.as_bytes()) {
            Err(e) if e.kind() != ErrorKind::BrokenPipe => return Err(e),
            _ => {}
        }
    }
    let output = child.wait_with_output()?;
    if !output.status.success() {
        return Ok(Err(first_error(&output)));
    }
    Ok(Ok(Credential::parse(&String::from_utf8_lossy(
        &output.stdout,
    ))))
}

/// The helper's own message, which comes before git's.
fn first_error(output: &Output) -> String {
    let text = String::from_utf8_lossy(&output.stderr);
    let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
    let first = lines.clone().next();
    let line = lines.find(|l| l.starts_with("fatal:")).or(first);
    let line = line.unwrap_or("no login was given");
    line.strip_prefix("fatal:").unwrap_or(line).trim().into()
}

/// Whether GCM is installed.
pub fn gcm_status() -> GcmStatus {
    let version = find_gcm().map(|(_, version)| version);
    GcmStatus {
        installed: version.is_some(),
        version,
    }
}

/// GCM as a value for `credential.helper`, and its version.
fn find_gcm() -> Option<(String, String)> {
    let version = |command: &mut Command| {
        let output = command
            .arg("--version")
            .stdin(Stdio::null())
            .output()
            .ok()?;
        let text = String::from_utf8_lossy(&output.stdout);
        // Without the commit: "2.6.1+786ab03440".
        let version = text.trim().split('+').next()?.to_string();
        (output.status.success() && !version.is_empty()).then_some(version)
    };

    let dir = std::env::temp_dir();
    if let Some(version) = version(git(&dir).arg("credential-manager")) {
        return Some(("manager".to_string(), version));
    }
    // Installed, but in a folder git doesn't search.
    let mut folders: Vec<PathBuf> = Vec::new();
    if cfg!(windows) {
        for name in ["ProgramFiles(x86)", "ProgramFiles"] {
            folders.extend(std::env::var_os(name).map(PathBuf::from));
        }
        folders.extend(
            std::env::var_os("LOCALAPPDATA").map(|folder| Path::new(&folder).join("Programs")),
        );
        for folder in &mut folders {
            folder.push("Git Credential Manager");
        }
    } else {
        folders.push("/usr/local/bin".into());
        folders.push("/usr/local/share/gcm-core".into());
        folders.push("/opt/homebrew/bin".into());
        folders.extend(std::env::var_os("HOME").map(|home| Path::new(&home).join(".dotnet/tools")));
    }
    folders.into_iter().find_map(|folder| {
        let program = folder.join(format!(
            "git-credential-manager{}",
            std::env::consts::EXE_SUFFIX
        ));
        if !program.is_file() {
            return None;
        }
        let mut command = git(&dir);
        // Through git, which gives the program its own environment.
        let helper = shell_path(&program);
        command.args(["-c", &format!("alias.branchi-gcm=!{helper}"), "branchi-gcm"]);
        Some((helper, version(&mut command)?))
    })
}

/// `path` for a config value that git passes to its shell.
fn shell_path(path: &Path) -> String {
    let mut text = String::new();
    for c in path.to_string_lossy().chars() {
        match c {
            '\\' if cfg!(windows) => text.push('/'),
            c if c.is_alphanumeric() || "/:._-".contains(c) => text.push(c),
            c => text.extend(['\\', c]),
        }
    }
    text
}

fn is_gcm(helper: &str) -> bool {
    helper == "manager" || helper == "manager-core" || helper.contains("git-credential-manager")
}

/// The hosts set up in git's global config.
pub fn credential_hosts() -> Result<Vec<CredentialHost>> {
    hosts_in(&git2::Config::open_default()?)
}

/// Saves how to sign in to `settings.host` in git's global config, replacing
/// what was saved for it. GCM is used for this host even when another helper
/// is the default one. The settings of the host `replaces` are removed.
pub fn set_credential_host(settings: &CredentialHost, replaces: Option<&str>) -> Result<()> {
    let mut config = git2::Config::open_default()?;
    let gcm = find_gcm().map(|(helper, _)| helper);
    write_host(&mut config, settings, gcm.as_deref())?;
    if let Some(old) = replaces {
        let old = normalize_host(old)?;
        if old != normalize_host(&settings.host)? {
            clear_host(&mut config, &old)?;
        }
    }
    Ok(())
}

/// Removes what [`set_credential_host`] saved for `host`.
pub fn remove_credential_host(host: &str) -> Result<()> {
    clear_host(&mut git2::Config::open_default()?, &normalize_host(host)?)
}

/// Signs in to `host`, in the browser or however it's set up, and returns the
/// user name. `repo` signs in to the account that repository uses.
pub fn sign_in(host: &str, repo: Option<&Path>) -> Result<String> {
    let (dir, request, proxy) = host_request(host, repo)?;
    let url = proxy.bridge_url();
    let login = git_credential(&dir, "fill", &request, true, url.as_deref())
        .context("git was not found")?
        .map_err(|message| proxy.explain(anyhow::Error::msg(message)))?;
    // The helper only stores it now.
    git_credential(&dir, "approve", &login, true, url.as_deref())?.map_err(anyhow::Error::msg)?;
    Ok(login.get("username").unwrap_or_default().to_string())
}

/// Removes the stored logins for `host`; with `repo`, the ones that
/// repository uses.
pub fn sign_out(host: &str, repo: Option<&Path>) -> Result<()> {
    let (dir, request, proxy) = host_request(host, repo)?;
    let url = proxy.bridge_url();
    let run = |action, credential: &Credential| {
        git_credential(&dir, action, credential, false, url.as_deref())
    };
    // There may be several accounts, given out one at a time.
    for _ in 0..20 {
        match run("fill", &request).context("git was not found")? {
            Ok(login) => {
                run("reject", &login)?.map_err(anyhow::Error::msg)?;
            }
            Err(_) => {
                forget_refresh_token(&dir, &request);
                return Ok(());
            }
        }
    }
    bail!("the login for {host} could not be removed");
}

/// GCM keeps the token that renews a GitLab login as if it was for another
/// host, and doesn't remove it with the login.
fn forget_refresh_token(dir: &Path, request: &Credential) {
    let Some((gcm, _)) = find_gcm() else { return };
    let host = request.get("host").unwrap_or_default();
    let mut token = Credential(Vec::new());
    token.set("protocol", "https");
    token.set("host", &format!("oauth-refresh-token.{host}"));
    let mut command = git(dir);
    command
        .args(["-c", "credential.helper="])
        .args(["-c", &format!("credential.helper={gcm}")])
        // Or GCM tries to connect to that host to find out what it is.
        .args(["-c", "credential.provider=generic"]);
    let _ = run_credential(command, "reject", &token, false);
}

/// Where to run `git credential` for `host`, its request, and the proxy.
fn host_request(host: &str, repo: Option<&Path>) -> Result<(PathBuf, Credential, Proxy)> {
    let host = normalize_host(host)?;
    let url = format!("https://{host}");
    let request = Credential::for_url(&url).context("invalid host")?;
    let (dir, proxy) = match repo {
        Some(repo) => {
            let repo = GitRepo::open(repo)?;
            (repo.credential_dir().to_path_buf(), repo.host_proxy(&host)?)
        }
        None => {
            let config = git2::Config::open_default().ok();
            let proxy = Proxy::find(config.as_ref(), None, &url)?;
            (std::env::temp_dir(), proxy)
        }
    };
    Ok((dir, request, proxy))
}

/// The host in what the user typed: a name, or any address on it.
fn normalize_host(text: &str) -> Result<String> {
    let text = text.trim();
    let url = if text.contains("://") {
        text.to_string()
    } else {
        format!("https://{text}")
    };
    let Some((protocol, _, host, _)) = split_url(&url) else {
        bail!("invalid host");
    };
    if protocol != "https" {
        bail!("only https:// hosts are supported");
    }
    let valid = |c: char| c.is_alphanumeric() || "-.:[]_".contains(c);
    if !host.chars().all(valid) || host.starts_with(':') {
        bail!("invalid host");
    }
    Ok(host)
}

fn key(host: &str, name: &str) -> String {
    format!("credential.https://{host}.{name}")
}

const PROVIDERS: [(&str, &str); 2] = [("github", "gitHubAuthModes"), ("gitlab", "gitLabAuthModes")];
const CLIENT_ID: &str = "gitLabDevClientId";
const CLIENT_SECRET: &str = "gitLabDevClientSecret";

fn hosts_in(config: &git2::Config) -> Result<Vec<CredentialHost>> {
    let mut names = Vec::new();
    config
        .entries(Some(r"^credential\.https://.*\.provider$"))?
        .for_each(|entry| {
            let host = entry
                .name()
                .and_then(|name| name.strip_prefix("credential.https://"))
                .and_then(|name| name.strip_suffix(".provider"));
            if let Some(host) = host.filter(|host| !host.contains('/')) {
                names.push(host.to_string());
            }
        })?;
    names.sort();
    names.dedup();

    let mut hosts = Vec::new();
    for host in names {
        let get = |name: &str| -> Result<String> {
            Ok(last_value(config, &key(&host, name))?.unwrap_or_default())
        };
        let provider = get("provider")?.to_ascii_lowercase();
        let Some((_, methods)) = PROVIDERS.iter().find(|(name, _)| *name == provider) else {
            continue;
        };
        hosts.push(CredentialHost {
            methods: get(methods)?,
            client_id: get(CLIENT_ID)?,
            client_secret: get(CLIENT_SECRET)?,
            provider,
            host,
        });
    }
    Ok(hosts)
}

/// The value of `key` that counts when it's listed more than once.
fn last_value(config: &git2::Config, key: &str) -> Result<Option<String>> {
    let mut last = None;
    if let Some(values) = optional(config.multivar(key, None))? {
        values.for_each(|entry| last = Some(entry.value().unwrap_or_default().to_string()))?;
    }
    Ok(last)
}

fn write_host(
    config: &mut git2::Config,
    settings: &CredentialHost,
    gcm: Option<&str>,
) -> Result<()> {
    let host = normalize_host(&settings.host)?;
    let Some((provider, methods_key)) = PROVIDERS
        .into_iter()
        .find(|(name, _)| *name == settings.provider)
    else {
        bail!("unknown provider: {}", settings.provider);
    };
    let (client_id, secret) = (settings.client_id.trim(), settings.client_secret.trim());
    for value in [settings.methods.as_str(), client_id, secret] {
        if value.contains(char::is_whitespace) {
            bail!("values can't contain spaces");
        }
    }

    clear_host(config, &host)?;
    config.set_str(&key(&host, "provider"), provider)?;
    if !settings.methods.is_empty() {
        config.set_str(&key(&host, methods_key), &settings.methods)?;
    }
    if provider == "gitlab" {
        for (name, value) in [(CLIENT_ID, client_id), (CLIENT_SECRET, secret)] {
            if !value.is_empty() {
                config.set_str(&key(&host, name), value)?;
            }
        }
    }

    // GCM has to be used for this host, but others may use another helper.
    let default = last_value(config, "credential.helper")?.unwrap_or_default();
    let own = last_value(config, &key(&host, "helper"))?;
    if let Some(gcm) = gcm.filter(|_| !is_gcm(own.as_deref().unwrap_or(&default))) {
        let helper = key(&host, "helper");
        optional(config.remove_multivar(&helper, ".*"))?;
        // An empty value drops the helpers listed before it.
        config.set_multivar(&helper, NO_VALUE, "")?;
        config.set_multivar(&helper, NO_VALUE, gcm)?;
    }
    Ok(())
}

fn clear_host(config: &mut git2::Config, host: &str) -> Result<()> {
    let mut names = vec!["provider", CLIENT_ID, CLIENT_SECRET];
    names.extend(PROVIDERS.map(|(_, methods)| methods));
    let helper = last_value(config, &key(host, "helper"))?;
    if helper.is_some_and(|helper| is_gcm(&helper)) {
        names.push("helper");
    }
    for name in names {
        optional(config.remove_multivar(&key(host, name), ".*"))?;
    }
    Ok(())
}

impl GitRepo {
    /// Fetches made with this never ask the user to sign in, for updates in
    /// the background.
    pub fn without_prompts(mut self, quiet: bool) -> Self {
        self.quiet = quiet;
        self
    }

    /// The login for an operation that uses `proxy`.
    pub(crate) fn login(&self, proxy: &Proxy) -> Login {
        Login::new(
            self.credential_dir(),
            self.repo.config().ok(),
            !self.quiet,
            proxy.bridge_url(),
        )
    }

    /// The proxy to reach `host` with: the one of the first remote on it, as
    /// a remote can have its own.
    fn host_proxy(&self, host: &str) -> Result<Proxy> {
        let config = self.repo.config().ok();
        for name in self.repo.remotes()?.iter().flatten() {
            let remote = self.repo.find_remote(name)?;
            let url = remote.url().unwrap_or_default();
            if split_url(url).is_some_and(|(protocol, _, h, _)| protocol == "https" && h == host) {
                return Proxy::find(config.as_ref(), Some(name), url);
            }
        }
        Proxy::find(config.as_ref(), None, &format!("https://{host}"))
    }

    fn credential_dir(&self) -> &Path {
        self.repo.workdir().unwrap_or_else(|| self.repo.path())
    }

    /// The accounts used on the `https://` hosts of the remotes.
    pub fn accounts(&self) -> Result<Vec<RepoAccount>> {
        let config = self.local_config()?;
        let mut accounts: Vec<RepoAccount> = Vec::new();
        for name in self.repo.remotes()?.iter().flatten() {
            let remote = self.repo.find_remote(name)?;
            for url in [remote.url(), remote.pushurl()].into_iter().flatten() {
                let Some((protocol, user, host, _)) = split_url(url) else {
                    continue;
                };
                if protocol != "https" {
                    continue;
                }
                let url_username = user.map(str::to_string);
                if let Some(known) = accounts.iter_mut().find(|a| a.host == host) {
                    known.url_username = known.url_username.take().or(url_username);
                    continue;
                }
                let account = match last_value(&config, &key(&host, "username"))? {
                    Some(username) => Some(username),
                    None => last_value(&config, &key(&host, "namespace"))?
                        .and_then(|n| n.strip_prefix(NAMESPACE_PREFIX).map(str::to_string)),
                };
                accounts.push(RepoAccount {
                    account: account.filter(|a| !a.is_empty()),
                    host,
                    url_username,
                });
            }
        }
        Ok(accounts)
    }

    /// Changes the account this repository uses on `host`; an empty one goes
    /// back to the default.
    ///
    /// GCM saves every browser login to a GitLab host under the same user
    /// name (`oauth2`), so there the account names a namespace instead.
    pub fn set_account(&self, host: &str, account: &str) -> Result<()> {
        let host = normalize_host(host)?;
        let account = account.trim();
        // It becomes part of a file name in some of GCM's stores.
        let valid = |c: char| c.is_alphanumeric() || "-._@+".contains(c);
        if !account.chars().all(valid) {
            bail!("invalid user name");
        }
        let provider = last_value(&self.repo.config()?, &key(&host, "provider"))?;
        let gitlab = match provider {
            Some(provider) => provider.eq_ignore_ascii_case("gitlab"),
            // As GCM guesses it.
            None => host.starts_with("gitlab."),
        };

        let mut config = self.local_config()?;
        for name in ["username", "namespace"] {
            optional(config.remove_multivar(&key(&host, name), ".*"))?;
        }
        if account.is_empty() {
            return Ok(());
        }
        if gitlab {
            let namespace = format!("{NAMESPACE_PREFIX}{account}");
            config.set_str(&key(&host, "namespace"), &namespace)?;
        } else {
            config.set_str(&key(&host, "username"), account)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn config() -> (tempfile::TempDir, git2::Config) {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("config");
        fs::write(&file, "").unwrap();
        let config = git2::Config::open(&file).unwrap();
        (dir, config)
    }

    fn gitlab() -> CredentialHost {
        CredentialHost {
            host: "gitlab.example.com:8443".into(),
            provider: "gitlab".into(),
            methods: "browser".into(),
            client_id: "id".into(),
            client_secret: "secret".into(),
        }
    }

    fn values(config: &git2::Config, key: &str) -> Vec<String> {
        let mut values = Vec::new();
        if let Some(found) = optional(config.multivar(key, None)).unwrap() {
            found
                .for_each(|e| values.push(e.value().unwrap_or_default().to_string()))
                .unwrap();
        }
        values
    }

    #[test]
    fn hosts_round_trip() {
        let (_dir, mut config) = config();
        config.set_str("credential.helper", "store").unwrap();
        config
            .set_str("credential.https://other.example.provider", "generic")
            .unwrap();
        write_host(&mut config, &gitlab(), Some("manager")).unwrap();
        write_host(&mut config, &gitlab(), Some("manager")).unwrap();
        assert_eq!(hosts_in(&config).unwrap(), [gitlab()]);
        let helper = key("gitlab.example.com:8443", "helper");
        assert_eq!(values(&config, &helper), ["", "manager"]);
        assert_eq!(values(&config, "credential.helper"), ["store"]);

        // Switching providers leaves nothing of the old one.
        let github = CredentialHost {
            host: "https://GitLab.example.com:8443/group/repo".into(),
            provider: "github".into(),
            methods: String::new(),
            ..gitlab()
        };
        write_host(&mut config, &github, Some("manager")).unwrap();
        let hosts = hosts_in(&config).unwrap();
        assert_eq!(hosts.len(), 1);
        assert_eq!(hosts[0].provider, "github");
        assert_eq!(
            (hosts[0].client_id.as_str(), hosts[0].methods.as_str()),
            ("", "")
        );

        clear_host(&mut config, "gitlab.example.com:8443").unwrap();
        assert!(hosts_in(&config).unwrap().is_empty());
        assert!(values(&config, &helper).is_empty());
    }

    #[test]
    fn keeps_a_default_helper_that_is_gcm() {
        let (_dir, mut config) = config();
        let gcm = "/usr/local/share/gcm-core/git-credential-manager";
        config.set_str("credential.helper", gcm).unwrap();
        write_host(&mut config, &gitlab(), Some("manager")).unwrap();
        assert!(values(&config, &key("gitlab.example.com:8443", "helper")).is_empty());
    }

    #[test]
    fn checks_hosts() {
        for (text, host) in [
            (" GitLab.Example.com ", "gitlab.example.com"),
            ("https://me@git.example:443/a/b.git", "git.example"),
            ("git.example:8443/", "git.example:8443"),
        ] {
            assert_eq!(normalize_host(text).unwrap(), host);
        }
        for bad in [
            "",
            "http://git.example",
            "a b",
            "a\nb",
            "ssh://git.example",
            ":80",
        ] {
            assert!(normalize_host(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn repo_accounts_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        for (name, url) in [
            ("a", "https://gitlab.example/x.git"),
            ("b", "https://github.com/x/y.git"),
            ("c", "https://github.com/z/y.git"),
            ("d", "https://me@git.example/y.git"),
            ("e", "git@ssh.example:y.git"),
        ] {
            repo.add_remote(name, url).unwrap();
        }
        repo.set_account("gitlab.example", "work").unwrap();
        repo.set_account("github.com", " alice ").unwrap();
        let accounts = repo.accounts().unwrap();
        let of = |host: &str| accounts.iter().find(|a| a.host == host).unwrap();
        assert_eq!(accounts.len(), 3);
        assert_eq!(of("gitlab.example").account.as_deref(), Some("work"));
        assert_eq!(of("github.com").account.as_deref(), Some("alice"));
        assert_eq!(of("git.example").url_username.as_deref(), Some("me"));

        let config = repo.local_config().unwrap();
        assert_eq!(
            values(&config, &key("gitlab.example", "namespace")),
            ["git-work"]
        );
        assert_eq!(values(&config, &key("github.com", "username")), ["alice"]);

        assert!(repo.set_account("github.com", "a/b").is_err());
        repo.set_account("github.com", "").unwrap();
        assert!(repo
            .accounts()
            .unwrap()
            .iter()
            .all(|a| a.host != "github.com" || a.account.is_none()));
    }

    /// A repository whose helper gives out `me`/`pass` and logs its calls.
    fn repo_with_helper() -> (tempfile::TempDir, GitRepo) {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        // It runs in the repository's folder.
        let script =
            "!f() { test \"$GCM_INTERACTIVE\" = 0 && q=-quiet; echo $1$q >> calls; cat >> input; \
                      test $1 = get && echo username=me && echo password=pass; }; f";
        let mut config = repo.local_config().unwrap();
        // Without the helpers of whoever runs the tests.
        config
            .set_multivar("credential.helper", NO_VALUE, "")
            .unwrap();
        config
            .set_multivar("credential.helper", NO_VALUE, script)
            .unwrap();
        (dir, repo)
    }

    const URL: &str = "https://git.example/x.git";

    fn no_proxy() -> Proxy {
        Proxy::find(None, Some("none"), "").unwrap()
    }

    /// GCM can't use a SOCKS proxy, so helpers get an HTTP one, whichever
    /// setting the SOCKS one is from.
    #[test]
    fn helpers_get_an_http_proxy_for_a_socks_one() {
        for setting in [
            "http.proxy",
            "http.https://git.example.proxy",
            "remote.origin.proxy",
        ] {
            let (dir, repo) = repo_with_helper();
            repo.add_remote("origin", URL).unwrap();
            let mut config = repo.local_config().unwrap();
            config.set_str(setting, "socks5://127.0.0.1:9").unwrap();
            let script =
                "!f() { git config --get-urlmatch http.proxy https://git.example >> proxies; }; f";
            config
                .set_multivar("credential.helper", NO_VALUE, script)
                .unwrap();
            let check = |action: &str| {
                let used = fs::read_to_string(dir.path().join("proxies")).unwrap_or_default();
                let _ = fs::remove_file(dir.path().join("proxies"));
                assert!(
                    used.starts_with("http://127.0.0.1:"),
                    "{setting} {action}: {used}"
                );
            };

            let proxy = repo.host_proxy("git.example").unwrap();
            let login = repo.login(&proxy);
            assert!(ask(&login));
            login.finish(Ok(())).unwrap();
            check("fetch");

            assert_eq!(sign_in("git.example", Some(dir.path())).unwrap(), "me");
            check("sign in");
        }
    }

    fn ask(login: &Login) -> bool {
        login
            .credentials(URL, None, git2::CredentialType::USER_PASS_PLAINTEXT)
            .is_ok()
    }

    #[test]
    fn stores_a_login_that_worked() {
        let (dir, repo) = repo_with_helper();
        let login = repo.login(&no_proxy());
        assert!(ask(&login));
        login.finish(Ok(())).unwrap();
        let calls = fs::read_to_string(dir.path().join("calls")).unwrap();
        assert_eq!(calls, "get\nstore\n");
        let input = fs::read_to_string(dir.path().join("input")).unwrap();
        assert!(input.contains("host=git.example\n"));
        assert!(input.contains("password=pass\n"));
    }

    #[test]
    fn replaces_a_refused_login_once() {
        let (dir, repo) = repo_with_helper();
        let repo = repo.without_prompts(true);
        let login = repo.login(&no_proxy());
        assert!(ask(&login));
        assert!(ask(&login));
        assert!(!ask(&login));
        let error = login
            .finish::<()>(Err(anyhow::anyhow!("failed")))
            .unwrap_err();
        assert_eq!(error.to_string(), "git.example refused the login");
        let calls = fs::read_to_string(dir.path().join("calls")).unwrap();
        assert_eq!(calls, "get-quiet\nerase-quiet\nget-quiet\nerase-quiet\n");
    }

    #[test]
    fn line_breaks_never_reach_a_helper() {
        let (dir, repo) = repo_with_helper();
        let login = repo.login(&no_proxy());
        let url = "https://git.example/x\nhost=evil.example";
        let _ = login.credentials(url, None, git2::CredentialType::USER_PASS_PLAINTEXT);
        assert!(!dir.path().join("calls").exists());
    }
}
