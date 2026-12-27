//! C ABI surface for the core crate, so the Flutter UI can call straight
//! into `git2`-backed logic via `dart:ffi` instead of shelling out to a
//! `git` binary.
//!
//! Every fallible entry point returns a heap-allocated, NUL-terminated
//! UTF-8 error string on failure, or a null pointer on success. Callers
//! MUST pass any non-null returned string to [`branchi_free_string`]
//! exactly once to release it.

use crate::credentials;
use crate::git::{self, GitRepo, ProxyMode};
use crate::ssh;
use serde::Serialize;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;

/// Initializes the rotating file logger (`logs/branchi-core.log`, 30 days
/// of history). Safe to call more than once and from either side of the
/// FFI boundary; every other function in this module also lazily
/// initializes it, so calling this explicitly is optional but recommended
/// as early as possible during app startup.
#[no_mangle]
pub extern "C" fn branchi_init_logging() {
    crate::logging::init();
}

/// Converts a `Result` into the null-on-success / error-string-on-failure
/// convention used across this FFI surface.
fn result_to_c_string<T>(result: anyhow::Result<T>) -> *mut c_char {
    crate::logging::init();
    match result {
        Ok(_) => std::ptr::null_mut(),
        Err(err) => {
            log::error!("{}", hide_logins(&format!("{err:?}")));
            CString::new(error_text(&err))
                .unwrap_or_else(|_| CString::new("unknown error").unwrap())
                .into_raw()
        }
    }
}

/// The message for `err` with what caused it, on one line unless a part has
/// several: "failed to push branch: main: failed to resolve address …".
fn error_text(err: &anyhow::Error) -> String {
    let mut text = String::new();
    for cause in err.chain() {
        let part = match cause.downcast_ref::<git2::Error>() {
            // Without "; class=Net (12)".
            Some(error) => error.message().to_string(),
            None => cause.to_string(),
        };
        // Some messages already repeat their cause.
        if text.contains(part.trim()) {
            continue;
        }
        if !text.is_empty() {
            text.push_str(": ");
        }
        text.push_str(part.trim());
        // A full sentence was written for the user and needs no cause.
        if text.ends_with('.') {
            break;
        }
    }
    hide_logins(&text)
}

/// `text` without the user names and passwords (or tokens) in its URLs.
fn hide_logins(text: &str) -> String {
    let mut shown = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("://") {
        let (before, url) = rest.split_at(start + 3);
        shown.push_str(before);
        let url_end = url.find(char::is_whitespace).unwrap_or(url.len());
        let host_end = url[..url_end].find('/').unwrap_or(url_end);
        let login_end = url[..host_end].rfind('@').or_else(|| {
            // A `/` in a password that should have been encoded.
            let (_, port) = url[..host_end].split_once(':')?;
            let is_port = !port.contains(|c: char| !c.is_ascii_digit());
            url[..url_end].rfind('@').filter(|_| !is_port)
        });
        rest = &url[login_end.map_or(0, |at| at + 1)..];
    }
    shown + rest
}

/// Converts a `Result` into a JSON string of the shape
/// `{"ok": <value>}` or `{"error": "<message>", "hook": HookFailed | null,
/// "rejected": PushRejected | null, "signing": SigningFailed | null}`, where
/// `hook` is the git hook that stopped it, if one did, `rejected` is set for
/// a push that the server's branch is in the way of, and `signing` when a
/// commit or tag couldn't be signed. Unlike [`result_to_c_string`] this always returns a non-null pointer, which
/// callers must still free with [`branchi_free_string`].
fn result_to_json_c_string<T: Serialize>(result: anyhow::Result<T>) -> *mut c_char {
    let payload = match result {
        Ok(value) => serde_json::json!({ "ok": value }),
        Err(err) => {
            log::error!("{}", hide_logins(&format!("{err:?}")));
            let hook = err.downcast_ref::<crate::hooks::HookFailed>();
            let rejected = err.downcast_ref::<crate::force_push::PushRejected>();
            let signing = err.downcast_ref::<crate::signing::SigningFailed>();
            serde_json::json!({
                "error": error_text(&err),
                "hook": hook,
                "rejected": rejected,
                "signing": signing,
            })
        }
    };
    let text = serde_json::to_string(&payload)
        .unwrap_or_else(|_| "{\"error\":\"failed to serialize response\"}".to_string());
    CString::new(text)
        .unwrap_or_else(|_| CString::new("{\"error\":\"invalid utf8 in response\"}").unwrap())
        .into_raw()
}

/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
unsafe fn c_str_to_string(ptr: *const c_char) -> String {
    CStr::from_ptr(ptr).to_string_lossy().into_owned()
}

/// Initializes a new git repository at `path`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_init(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_c_string(GitRepo::init(&path))
}

/// Clones `url` into `path`.
///
/// # Safety
/// `url` and `path` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_clone(url: *const c_char, path: *const c_char) -> *mut c_char {
    let url = c_str_to_string(url);
    let path = c_str_to_string(path);
    result_to_c_string(GitRepo::clone(&url, &path))
}

/// Returns `true` if `path` is the root of a git repository that can be
/// opened.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_is_repository(path: *const c_char) -> bool {
    let path = c_str_to_string(path);
    GitRepo::open(&path).is_ok()
}

/// Returns the commit history reachable from HEAD (newest first, at most
/// `limit` entries) as a JSON string: `{"ok": [CommitInfo, ...]}` or
/// `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_log(path: *const c_char, limit: usize) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.log(limit));
    result_to_json_c_string(result)
}

/// Returns local and remote-tracking branches as a JSON string:
/// `{"ok": [BranchInfo, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_branches(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.branches());
    result_to_json_c_string(result)
}

/// Like [`branchi_branches`], with local branches' `base_ahead` /
/// `base_behind` counted against `compare_base` (a branch name) instead of
/// the default branch. `compare_base` may be null for the default.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string; `compare_base`
/// must be null or one. Both must outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_branches_compared_with(
    path: *const c_char,
    compare_base: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let compare_base = (!compare_base.is_null()).then(|| c_str_to_string(compare_base));
    let result =
        GitRepo::open(&path).and_then(|repo| repo.branches_compared_with(compare_base.as_deref()));
    result_to_json_c_string(result)
}

/// Returns the file-level diff of `commit_id` against its first parent (or
/// the empty tree, for a root commit) as a JSON string:
/// `{"ok": [DiffFileEntry, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `commit_id` must be valid, NUL-terminated UTF-8 C strings
/// that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_diff(
    path: *const c_char,
    commit_id: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let commit_id = c_str_to_string(commit_id);
    let result = GitRepo::open(&path).and_then(|repo| repo.commit_diff(&commit_id));
    result_to_json_c_string(result)
}

/// Returns the net file-level diff of the commits `oldest` through `newest`
/// (the first parent of `oldest` against `newest`) as a JSON string:
/// `{"ok": [DiffFileEntry, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path`, `oldest` and `newest` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_range_diff(
    path: *const c_char,
    oldest: *const c_char,
    newest: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let oldest = c_str_to_string(oldest);
    let newest = c_str_to_string(newest);
    let result = GitRepo::open(&path).and_then(|repo| repo.commit_range_diff(&oldest, &newest));
    result_to_json_c_string(result)
}

/// The patch of `file` in the diff of `oldest` through `newest`, for one
/// that [`branchi_commit_diff`] or [`branchi_commit_range_diff`] left out.
/// Returns `{"ok": "<patch>"}` or `{"error": "..."}`.
///
/// # Safety
/// All four must be valid, NUL-terminated UTF-8 C strings that outlive the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_file_patch(
    path: *const c_char,
    oldest: *const c_char,
    newest: *const c_char,
    file: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let oldest = c_str_to_string(oldest);
    let newest = c_str_to_string(newest);
    let file = c_str_to_string(file);
    let result =
        GitRepo::open(&path).and_then(|repo| repo.commit_file_patch(&oldest, &newest, &file));
    result_to_json_c_string(result)
}

/// Returns the Report section's commit data as a JSON string:
/// `{"ok": CommitStatsReport}` or `{"error": "..."}`. `since`, `until`
/// and `previous_since` are Unix seconds (see `GitRepo::commit_stats`).
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_stats(
    path: *const c_char,
    since: i64,
    until: i64,
    previous_since: i64,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let result =
        GitRepo::open(&path).and_then(|repo| repo.commit_stats(since, until, previous_since));
    result_to_json_c_string(result)
}

/// Returns the commit id `rev` resolves to as a JSON string:
/// `{"ok": "<id>"}`, or `{"ok": null}` if it doesn't resolve.
///
/// # Safety
/// `path` and `rev` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_resolve_commit(
    path: *const c_char,
    rev: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let rev = c_str_to_string(rev);
    let result = GitRepo::open(&path).map(|repo| repo.resolve_commit(&rev));
    result_to_json_c_string(result)
}

/// Returns what `to` adds on top of `from` (see `GitRepo::change_stats`)
/// as a JSON string: `{"ok": ChangeStats}` or `{"error": "..."}`. A null
/// `from` counts everything reachable from `to`.
///
/// # Safety
/// `path` and `to` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call; `from` must be null or such a string.
#[no_mangle]
pub unsafe extern "C" fn branchi_change_stats(
    path: *const c_char,
    from: *const c_char,
    to: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let from = if from.is_null() {
        None
    } else {
        Some(c_str_to_string(from))
    };
    let to = c_str_to_string(to);
    let result = GitRepo::open(&path).and_then(|repo| repo.change_stats(from.as_deref(), &to));
    result_to_json_c_string(result)
}

/// Returns every local branch compared with the base branch as a JSON
/// string: `{"ok": BranchReport}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_branch_report(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.branch_report());
    result_to_json_c_string(result)
}

/// Checks out an existing local branch `name` in the repository at `path`.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_checkout_branch(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let result = GitRepo::open(&path).and_then(|repo| repo.checkout_branch(&name));
    result_to_c_string(result)
}

/// Creates a new local branch `name` in the repository at `path`. If `from`
/// is a non-empty string, it must name an existing remote-tracking branch
/// (e.g. `origin/feature`) that the new branch starts at and tracks;
/// otherwise the new branch starts at HEAD. Does not check out the branch.
///
/// # Safety
/// `path`, `name`, and `from` must be valid, NUL-terminated UTF-8 C strings
/// that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_create_branch(
    path: *const c_char,
    name: *const c_char,
    from: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let from = c_str_to_string(from);
    let from = if from.is_empty() {
        None
    } else {
        Some(from.as_str())
    };
    let result = GitRepo::open(&path).and_then(|repo| repo.create_branch(&name, from));
    result_to_c_string(result)
}

/// Deletes branch `name` in the repository at `path`. When `is_remote` is
/// true, `name` must be a remote-tracking branch (e.g. `origin/feature`) and
/// only the local tracking ref is removed, not the branch on the server.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_delete_branch(
    path: *const c_char,
    name: *const c_char,
    is_remote: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let result = GitRepo::open(&path).and_then(|repo| repo.delete_branch(&name, is_remote));
    result_to_c_string(result)
}

/// Counts the commits on local branch `name` that `base` (a branch name,
/// or null for the default branch) lacks, i.e. what deleting `name` would
/// lose. Returns `{"ok": {"commits": n, "base": "origin/master"}}` or
/// `{"error": "..."}`.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call; `base` must be one too, or null.
#[no_mangle]
pub unsafe extern "C" fn branchi_unmerged_commits(
    path: *const c_char,
    name: *const c_char,
    base: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let base = (!base.is_null()).then(|| c_str_to_string(base));
    let result =
        GitRepo::open(&path).and_then(|repo| repo.unmerged_commits(&name, base.as_deref()));
    result_to_json_c_string(result)
}

/// Updates branch `name` in the repository at `path`. When `is_remote` is
/// true, `name` must be a remote-tracking branch (e.g. `origin/feature`) and
/// this just fetches its remote. Otherwise `name` is a local branch that is
/// fast-forwarded to its upstream (fetching first); it fails rather than
/// merging if the branch has diverged from its upstream. In the `background`
/// it never asks the user to sign in.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_update_branch(
    path: *const c_char,
    name: *const c_char,
    is_remote: bool,
    background: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let result = GitRepo::open(&path).and_then(|repo| {
        let repo = repo.without_prompts(background);
        if is_remote {
            repo.fetch_remote_for_branch(&name)
        } else {
            repo.update_branch(&name)
        }
    });
    result_to_c_string(result)
}

/// Returns the working-tree/index status of every changed file as a JSON
/// string: `{"ok": [StatusEntry, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_status(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.status());
    result_to_json_c_string(result)
}

/// Returns the unified-diff patch of the uncommitted changes to `file_path`
/// in the repository at `path` as a JSON string: `{"ok": "<patch>"}` or
/// `{"error": "..."}`. With `staged`, diffs the index against HEAD;
/// otherwise the working tree against the index.
///
/// # Safety
/// `path` and `file_path` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_working_diff(
    path: *const c_char,
    file_path: *const c_char,
    staged: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let file_path = c_str_to_string(file_path);
    let result = GitRepo::open(&path).and_then(|repo| repo.working_file_diff(&file_path, staged));
    result_to_json_c_string(result)
}

/// Stages `file_path` (equivalent to `git add <file_path>`) in the
/// repository at `path`.
///
/// # Safety
/// `path` and `file_path` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_stage(
    path: *const c_char,
    file_path: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let file_path = c_str_to_string(file_path);
    let result = GitRepo::open(&path).and_then(|repo| repo.stage(&file_path));
    result_to_c_string(result)
}

/// Unstages `file_path` (equivalent to `git reset <file_path>`) in the
/// repository at `path`, leaving the working tree unchanged.
///
/// # Safety
/// `path` and `file_path` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_unstage(
    path: *const c_char,
    file_path: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let file_path = c_str_to_string(file_path);
    let result = GitRepo::open(&path).and_then(|repo| repo.unstage(&file_path));
    result_to_c_string(result)
}

/// Discards working-tree changes to several files at once. `paths` is a
/// JSON array; see [`GitRepo::discard_files`]. Returns `{"ok": id}`, null if
/// nothing changed, or `{"error": "..."}`.
///
/// # Safety
/// `path` and `paths` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_discard_files(
    path: *const c_char,
    paths: *const c_char,
) -> *mut c_char {
    let paths = c_str_to_string(paths);
    json_result(path, |repo| {
        repo.discard_files(&parse_json::<Vec<String>>(&paths)?)
    })
}

/// The recent discards, newest first: `{"ok": [Discard]}` or
/// `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_discards(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.discards())
}

/// The files of discard `id`, like [`branchi_commit_diff`].
///
/// # Safety
/// `path` and `id` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_discard_diff(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let id = c_str_to_string(id);
    json_result(path, |repo| repo.discard_diff(&id))
}

/// A patch that [`branchi_discard_diff`] left out: `{"ok": text}` or
/// `{"error": "..."}`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_discard_file_patch(
    path: *const c_char,
    id: *const c_char,
    file: *const c_char,
) -> *mut c_char {
    let (id, file) = (c_str_to_string(id), c_str_to_string(file));
    json_result(path, |repo| repo.discard_file_patch(&id, &file))
}

/// Restores discard `id`; `files` is a JSON array, or null for all. Returns
/// `{"ok": RestoredDiscard}` or `{"error": "..."}`; see
/// [`GitRepo::restore_discard`].
///
/// # Safety
/// `path`, `id` and `files` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_restore_discard(
    path: *const c_char,
    id: *const c_char,
    files: *const c_char,
    overwrite: bool,
) -> *mut c_char {
    let (id, files) = (c_str_to_string(id), c_str_to_string(files));
    json_result(path, |repo| {
        let files: Option<Vec<String>> = parse_json(&files)?;
        repo.restore_discard(&id, files.as_deref(), overwrite)
    })
}

/// Deletes discard `id`.
///
/// # Safety
/// `path` and `id` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_delete_discard(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.delete_discard(&id)))
}

/// Deletes the discards that are too old to keep.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_delete_old_discards(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.delete_old_discards()))
}

/// Commits the current index in the repository at `path` with `message`,
/// using the repository's configured `user.name`/`user.email` as both
/// author and committer. Returns the new commit's id as a JSON string:
/// `{"ok": "<commit id>"}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `message` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit(
    path: *const c_char,
    message: *const c_char,
    skip_hooks: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let message = c_str_to_string(message);
    let result = GitRepo::open(&path).and_then(|repo| {
        repo.without_hooks(skip_hooks)
            .commit_with_configured_identity(&message)
    });
    result_to_json_c_string(result)
}

/// The files to commit; see [`GitRepo::commit_selected`].
#[derive(serde::Deserialize)]
struct CommitPaths {
    staged: Vec<String>,
    worktree: Vec<String>,
}

/// Commits only some files. `paths` is JSON:
/// `{"staged": [...], "worktree": [...]}`, see
/// [`GitRepo::commit_selected`]. Returns the new commit's id:
/// `{"ok": "<commit id>"}` or `{"error": "..."}`.
///
/// # Safety
/// `path`, `message` and `paths` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_selected(
    path: *const c_char,
    message: *const c_char,
    paths: *const c_char,
    skip_hooks: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let message = c_str_to_string(message);
    let paths = c_str_to_string(paths);
    let result = serde_json::from_str::<CommitPaths>(&paths)
        .map_err(anyhow::Error::from)
        .and_then(|paths| {
            GitRepo::open(&path)?
                .without_hooks(skip_hooks)
                .commit_selected(&message, &paths.staged, &paths.worktree)
        });
    result_to_json_c_string(result)
}

/// Lists ignored files: all of them (whole folders as one entry ending in
/// `/`) when `folder` is empty, else what is directly inside that folder.
/// Returns `{"ok": ["path", ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `folder` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_ignored(
    path: *const c_char,
    folder: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let folder = c_str_to_string(folder);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.ignored(&folder)))
}

/// Pushes local branch `name` to `remote`, or to its upstream's remote when
/// that is null. Without an upstream it is published: it tracks `remote` (or
/// the default remote) from then on.
/// Returns `{"ok": null}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call; `remote` must be one too, or null.
#[no_mangle]
pub unsafe extern "C" fn branchi_push(
    path: *const c_char,
    name: *const c_char,
    remote: *const c_char,
    skip_hooks: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let remote = (!remote.is_null()).then(|| c_str_to_string(remote));
    let result = GitRepo::open(&path).and_then(|repo| {
        repo.without_hooks(skip_hooks)
            .push(&name, remote.as_deref())
    });
    result_to_json_c_string(result)
}

/// What force pushing local branch `name` would do:
/// `{"ok": ForcePushPreview}` or `{"error": "..."}`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_force_push_preview(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    json_result(path, |repo| repo.force_push_preview(&name))
}

/// Force pushes local branch `name`, only if the server's is still on commit
/// `lease` (from [`branchi_force_push_preview`]).
/// Returns `{"ok": null}` or `{"error": "..."}`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_force_push(
    path: *const c_char,
    name: *const c_char,
    lease: *const c_char,
    skip_hooks: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let lease = c_str_to_string(lease);
    let result = GitRepo::open(&path)
        .and_then(|repo| repo.without_hooks(skip_hooks).force_push(&name, &lease));
    result_to_json_c_string(result)
}

/// Returns the repository's configured remotes as a JSON string:
/// `{"ok": [RemoteInfo, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_remotes(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.remotes());
    result_to_json_c_string(result)
}

/// Adds a new remote `name` pointing at `url` in the repository at `path`.
///
/// # Safety
/// `path`, `name`, and `url` must be valid, NUL-terminated UTF-8 C strings
/// that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_add_remote(
    path: *const c_char,
    name: *const c_char,
    url: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let url = c_str_to_string(url);
    let result = GitRepo::open(&path).and_then(|repo| repo.add_remote(&name, &url));
    result_to_c_string(result)
}

/// Changes the URL of existing remote `name` in the repository at `path`.
///
/// # Safety
/// `path`, `name`, and `url` must be valid, NUL-terminated UTF-8 C strings
/// that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_set_remote_url(
    path: *const c_char,
    name: *const c_char,
    url: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let url = c_str_to_string(url);
    let result = GitRepo::open(&path).and_then(|repo| repo.set_remote_url(&name, &url));
    result_to_c_string(result)
}

/// Renames remote `name` to `new_name` in the repository at `path`.
///
/// # Safety
/// `path`, `name`, and `new_name` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_rename_remote(
    path: *const c_char,
    name: *const c_char,
    new_name: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let new_name = c_str_to_string(new_name);
    let result = GitRepo::open(&path).and_then(|repo| repo.rename_remote(&name, &new_name));
    result_to_c_string(result)
}

/// Removes remote `name` from the repository at `path`.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_remove_remote(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let result = GitRepo::open(&path).and_then(|repo| repo.remove_remote(&name));
    result_to_c_string(result)
}

/// Returns the `user.name`/`user.email` identity from git's global config
/// as a JSON string: `{"ok": GlobalIdentity}` or `{"error": "..."}`.
#[no_mangle]
pub extern "C" fn branchi_global_config_get() -> *mut c_char {
    result_to_json_c_string(git::global_identity())
}

/// Writes `name`/`email` into git's global config. Either may be an empty
/// string to leave that field unset.
///
/// # Safety
/// `name` and `email` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_global_config_set(
    name: *const c_char,
    email: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    let email = c_str_to_string(email);
    result_to_c_string(git::set_global_identity(&name, &email))
}

/// Leaves the commits and tags that this thread makes unsigned, or not.
#[no_mangle]
pub extern "C" fn branchi_skip_signing(skip: bool) {
    crate::signing::skip_signing(skip);
}

/// Signing in git's global config, as `{"ok": SigningSettings}`.
#[no_mangle]
pub extern "C" fn branchi_global_signing_get() -> *mut c_char {
    result_to_json_c_string(crate::signing::global_signing())
}

/// Changes signing in git's global config; `settings` is JSON
/// `SigningSettings`.
///
/// # Safety
/// `settings` must be a valid, NUL-terminated UTF-8 C string that outlives
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_global_signing_set(settings: *const c_char) -> *mut c_char {
    let settings = c_str_to_string(settings);
    result_to_c_string(
        parse_json(&settings).and_then(|settings| crate::signing::set_global_signing(&settings)),
    )
}

/// The user's GPG keys that can sign, as `{"ok": [GpgKey]}`.
#[no_mangle]
pub extern "C" fn branchi_gpg_keys() -> *mut c_char {
    result_to_json_c_string(crate::signing::gpg_keys())
}

/// Checks the signature of commit `id`, as `{"ok": CommitSignature}`, null
/// without one. Runs a program, which can take some seconds.
///
/// # Safety
/// `path` and `id` must be valid, NUL-terminated UTF-8 C strings that outlive
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_signature(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    let result = GitRepo::open(&path).and_then(|repo| repo.commit_signature(&id));
    result_to_json_c_string(result)
}

/// Returns the `http.proxy` from git's global config:
/// `{"ok": {"url": "<url>" | null}}` or `{"error": "..."}`.
#[no_mangle]
pub extern "C" fn branchi_global_proxy_get() -> *mut c_char {
    result_to_json_c_string(git::global_proxy().map(|url| serde_json::json!({ "url": url })))
}

/// Writes `http.proxy` into git's global config; an empty `url` removes it.
///
/// # Safety
/// `url` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_global_proxy_set(url: *const c_char) -> *mut c_char {
    let url = c_str_to_string(url);
    result_to_c_string(git::set_global_proxy(&url))
}

/// Returns the proxy setting of the repository at `path` itself, or of its
/// `remote` alone if that isn't empty: `{"ok": RepoProxy}` or
/// `{"error": "..."}`.
///
/// # Safety
/// `path` and `remote` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_repo_proxy_get(
    path: *const c_char,
    remote: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let remote = c_str_to_string(remote);
    let remote = Some(remote.as_str()).filter(|name| !name.is_empty());
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.proxy(remote)))
}

/// Changes the proxy setting of the repository at `path`, or of its `remote`
/// alone if that isn't empty. `mode` is `inherit`, `custom` or `none`; `url`
/// is only used with `custom`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings that outlive
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_repo_proxy_set(
    path: *const c_char,
    remote: *const c_char,
    mode: *const c_char,
    url: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let remote = c_str_to_string(remote);
    let remote = Some(remote.as_str()).filter(|name| !name.is_empty());
    let mode = c_str_to_string(mode);
    let url = c_str_to_string(url);
    let result = match mode.as_str() {
        "inherit" => Ok(ProxyMode::Inherit),
        "custom" => Ok(ProxyMode::Custom),
        "none" => Ok(ProxyMode::None),
        _ => Err(anyhow::anyhow!("unknown proxy mode: {mode}")),
    }
    .and_then(|mode| GitRepo::open(&path)?.set_proxy(remote, mode, &url));
    result_to_c_string(result)
}

/// Whether Git Credential Manager is installed: `{"ok": GcmStatus}`.
#[no_mangle]
pub extern "C" fn branchi_gcm_status() -> *mut c_char {
    result_to_json_c_string(Ok(credentials::gcm_status()))
}

/// Returns the hosts whose sign-in is set up in git's global config:
/// `{"ok": [CredentialHost, ...]}` or `{"error": "..."}`.
#[no_mangle]
pub extern "C" fn branchi_credential_hosts() -> *mut c_char {
    result_to_json_c_string(credentials::credential_hosts())
}

/// Saves a `CredentialHost`, given as JSON, in git's global config, in place
/// of the settings of the host `replaces` if that isn't empty.
///
/// # Safety
/// `settings` and `replaces` must be valid, NUL-terminated UTF-8 C strings
/// that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_credential_host_set(
    settings: *const c_char,
    replaces: *const c_char,
) -> *mut c_char {
    let settings = c_str_to_string(settings);
    let replaces = c_str_to_string(replaces);
    let replaces = (!replaces.is_empty()).then_some(replaces.as_str());
    let result = serde_json::from_str(&settings)
        .map_err(anyhow::Error::from)
        .and_then(|settings| credentials::set_credential_host(&settings, replaces));
    result_to_c_string(result)
}

/// Removes the settings of `host` from git's global config.
///
/// # Safety
/// `host` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_credential_host_remove(host: *const c_char) -> *mut c_char {
    result_to_c_string(credentials::remove_credential_host(&c_str_to_string(host)))
}

/// Signs in to `host`, waiting for the user, and returns the user name:
/// `{"ok": "<name>"}` or `{"error": "..."}`. A non-empty `path` signs in to
/// the account the repository there uses.
///
/// # Safety
/// `host` and `path` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_sign_in(host: *const c_char, path: *const c_char) -> *mut c_char {
    let host = c_str_to_string(host);
    let path = c_str_to_string(path);
    let repo = (!path.is_empty()).then(|| Path::new(&path));
    result_to_json_c_string(credentials::sign_in(&host, repo))
}

/// Removes the stored logins for `host`; `path` is as for
/// [`branchi_sign_in`].
///
/// # Safety
/// `host` and `path` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_sign_out(host: *const c_char, path: *const c_char) -> *mut c_char {
    let host = c_str_to_string(host);
    let path = c_str_to_string(path);
    let repo = (!path.is_empty()).then(|| Path::new(&path));
    result_to_c_string(credentials::sign_out(&host, repo))
}

/// Returns the accounts the repository at `path` uses on the hosts of its
/// remotes: `{"ok": [RepoAccount, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_repo_accounts(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.accounts()))
}

/// Changes the account the repository at `path` uses on `host`; an empty
/// `account` goes back to the default one.
///
/// # Safety
/// `path`, `host` and `account` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_repo_account_set(
    path: *const c_char,
    host: *const c_char,
    account: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let host = c_str_to_string(host);
    let account = c_str_to_string(account);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.set_account(&host, &account)))
}

/// Has `show` called with an id and a `ssh::Prompt` as JSON whenever ssh asks
/// something, from any thread. It must return at once, free the string with
/// [`branchi_free_string`], and have [`branchi_ssh_answer`] called later.
#[no_mangle]
pub extern "C" fn branchi_set_ssh_prompt_handler(show: extern "C" fn(u64, *mut c_char)) {
    ssh::set_prompt_handler(move |id, prompt| {
        show(id, result_to_json_c_string(Ok(prompt)));
    });
}

/// Answers the prompt `id`; a null `answer` cancels it.
///
/// # Safety
/// `answer` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call, or null.
#[no_mangle]
pub unsafe extern "C" fn branchi_ssh_answer(id: u64, answer: *const c_char) {
    ssh::answer(id, (!answer.is_null()).then(|| c_str_to_string(answer)));
}

/// Returns the key pairs in `~/.ssh`: `{"ok": [SshKey, ...]}` or
/// `{"error": "..."}`.
#[no_mangle]
pub extern "C" fn branchi_ssh_keys() -> *mut c_char {
    result_to_json_c_string(ssh::keys())
}

/// Creates a key pair in `~/.ssh`, see [`ssh::create_key`]:
/// `{"ok": SshKey}` or `{"error": "..."}`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings that outlive
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_ssh_create_key(
    name: *const c_char,
    kind: *const c_char,
    comment: *const c_char,
    passphrase: *const c_char,
) -> *mut c_char {
    result_to_json_c_string(ssh::create_key(
        &c_str_to_string(name),
        &c_str_to_string(kind),
        &c_str_to_string(comment),
        &c_str_to_string(passphrase),
    ))
}

/// Returns the hosts with a key of their own in `~/.ssh/config`:
/// `{"ok": [HostKey, ...]}` or `{"error": "..."}`.
#[no_mangle]
pub extern "C" fn branchi_ssh_host_keys() -> *mut c_char {
    result_to_json_c_string(ssh::host_keys())
}

/// Has `host` use the key file `key`; an empty one removes its key.
///
/// # Safety
/// `host` and `key` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_ssh_set_host_key(
    host: *const c_char,
    key: *const c_char,
) -> *mut c_char {
    result_to_c_string(ssh::set_host_key(
        &c_str_to_string(host),
        &c_str_to_string(key),
    ))
}

/// Returns the key the repository at `path` uses: `{"ok": RepoSshKey}` or
/// `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_repo_ssh_key(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.ssh_key()))
}

/// Has the repository at `path` use the key file `key`; an empty one goes
/// back to the default.
///
/// # Safety
/// `path` and `key` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_repo_ssh_key_set(
    path: *const c_char,
    key: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let key = c_str_to_string(key);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.set_ssh_key(&key)))
}

/// Moves `path` (a file or directory) to the OS trash / Recycle Bin.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_move_to_trash(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_c_string(crate::fs_ops::move_to_trash(&path))
}

/// Fuzzy-finds files under `root` matching `query` (`.gitignore`d files
/// and `.git` skipped), best first, at most `limit`. With `refresh` the
/// cached file list for `root` is rebuilt first. Returns
/// `{"ok": [FileMatch, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `root` and `query` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_find_files(
    root: *const c_char,
    query: *const c_char,
    limit: usize,
    refresh: bool,
) -> *mut c_char {
    let root = c_str_to_string(root);
    let query = c_str_to_string(query);
    result_to_json_c_string(crate::file_search::find_files(
        &root, &query, limit, refresh,
    ))
}

/// Searches the contents of every non-ignored text file under `root` for
/// `query` (literal text unless `regex`). Returns
/// `{"ok": {"matches": [ContentMatch, ...], "truncated": bool}}` or
/// `{"error": "..."}` (e.g. for an invalid regex).
///
/// # Safety
/// `root` and `query` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_search_content(
    root: *const c_char,
    query: *const c_char,
    regex: bool,
    case_sensitive: bool,
    whole_word: bool,
    max_matches: usize,
) -> *mut c_char {
    let root = c_str_to_string(root);
    let query = c_str_to_string(query);
    let options = crate::content_search::ContentSearchOptions {
        regex,
        case_sensitive,
        whole_word,
        max_matches,
    };
    result_to_json_c_string(crate::content_search::search_content(
        &root, &query, &options,
    ))
}

/// Blames `rel_path` (relative to the repo at `path`, `/`-separated).
/// `contents` may be null to blame the committed file, or the editor's
/// text so uncommitted lines show as such. Returns
/// `{"ok": [BlameHunk, ...]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `rel_path` must be valid, NUL-terminated UTF-8 C strings,
/// and `contents` null or one, all outliving the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_blame(
    path: *const c_char,
    rel_path: *const c_char,
    contents: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let rel_path = c_str_to_string(rel_path);
    let contents = (!contents.is_null()).then(|| c_str_to_string(contents));
    let result = GitRepo::open(&path).and_then(|repo| repo.blame(&rel_path, contents.as_deref()));
    result_to_json_c_string(result)
}

/// Sets whether fetches (Fetch, Pull, auto-pull) remove remote-tracking
/// branches that were deleted on the remote. On by default.
#[no_mangle]
pub extern "C" fn branchi_set_prune_on_fetch(enabled: bool) {
    git::set_prune_on_fetch(enabled);
}

/// Releases a string previously returned by one of this module's
/// functions. Safe to call with a null pointer (no-op).
///
/// # Safety
/// `ptr` must either be null or a pointer previously returned by a
/// function in this module, not already freed.
#[no_mangle]
pub unsafe extern "C" fn branchi_free_string(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    drop(CString::from_raw(ptr));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn init_reports_success_as_null() {
        let dir = tempfile::tempdir().unwrap();
        let path = CString::new(dir.path().to_str().unwrap()).unwrap();

        let err = unsafe { branchi_init(path.as_ptr()) };
        assert!(err.is_null());

        let is_repo = unsafe { branchi_is_repository(path.as_ptr()) };
        assert!(is_repo);
    }

    #[test]
    fn init_reports_failure_as_error_string() {
        // A file, not a directory, is not a valid repo root.
        let dir = tempfile::tempdir().unwrap();
        let file_path = dir.path().join("not-a-dir");
        std::fs::write(&file_path, "x").unwrap();
        let path = CString::new(file_path.to_str().unwrap()).unwrap();

        let err = unsafe { branchi_init(path.as_ptr()) };
        assert!(!err.is_null());
        unsafe { branchi_free_string(err) };
    }

    #[test]
    fn errors_include_their_cause() {
        let cause = |text: &str| anyhow::Error::from(git2::Error::from_str(text));
        let text = |error: anyhow::Error| error_text(&error);

        let error = cause("connection refused").context("failed to fetch remote: origin");
        assert_eq!(
            text(error),
            "failed to fetch remote: origin: connection refused"
        );
        // Login::finish puts the text of the same error in front.
        let error = cause("host refused the login")
            .context("failed to push branch: main")
            .context("host refused the login");
        assert_eq!(
            text(error),
            "host refused the login: failed to push branch: main"
        );
        let error = cause("reference not found").context("There is no commit yet.");
        assert_eq!(text(error), "There is no commit yet.");

        let hook = crate::hooks::HookFailed {
            name: "pre-push".into(),
            output: "line 1\nline 2".into(),
        };
        let expected = hook.to_string();
        assert_eq!(text(hook.into()), expected);
    }

    #[test]
    fn errors_hide_logins() {
        for (text, shown) in [
            (
                "invalid URL: 'http://me:p@ss@host:8080'",
                "invalid URL: 'http://host:8080'",
            ),
            (
                "a https://token@h/r b http://x:y@z",
                "a https://h/r b http://z",
            ),
            ("http://me:pa/ss@host:1", "http://host:1"),
            ("https://h:8443/a@b", "https://h:8443/a@b"),
            ("ssh to git@host:team/app", "ssh to git@host:team/app"),
        ] {
            assert_eq!(hide_logins(text), shown);
        }
    }
}

/// What merging branch `source` into the current branch would bring in, as
/// `{"ok": MergePreview}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `source` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_merge_preview(
    path: *const c_char,
    source: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let source = c_str_to_string(source);
    let result = GitRepo::open(&path).and_then(|repo| repo.merge_preview(&source));
    result_to_json_c_string(result)
}

/// Merges branch `source` into the current branch. `mode` is `merge`,
/// `no_ff` or `squash`. Returns `{"ok": MergeOutcome}` or `{"error": "..."}`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings that outlive
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_merge(
    path: *const c_char,
    source: *const c_char,
    mode: *const c_char,
    message: *const c_char,
    skip_hooks: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let source = c_str_to_string(source);
    let mode = c_str_to_string(mode);
    let message = c_str_to_string(message);
    let result = crate::merge::MergeMode::parse(&mode).and_then(|mode| {
        GitRepo::open(&path)?
            .without_hooks(skip_hooks)
            .merge(&source, mode, &message)
    });
    result_to_json_c_string(result)
}

/// The merge waiting to be finished: `{"ok": MergeState}`, `{"ok": null}`
/// when there is none, or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_merge_state(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.merge_state());
    result_to_json_c_string(result)
}

/// Aborts the merge in progress. Returns null on success or an error
/// string.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_abort_merge(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.abort_merge());
    result_to_c_string(result)
}

/// Resolves the conflict in `file` by taking `side` (`ours` or `theirs`)
/// whole. Returns null on success or an error string.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings that outlive
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_resolve_conflict(
    path: *const c_char,
    file: *const c_char,
    side: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let file = c_str_to_string(file);
    let side = c_str_to_string(side);
    let result = GitRepo::open(&path).and_then(|repo| repo.resolve_conflict(&file, &side));
    result_to_c_string(result)
}

/// Rebases the current branch onto branch `onto`. Returns
/// `{"ok": MergeOutcome}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `onto` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_rebase(path: *const c_char, onto: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let onto = c_str_to_string(onto);
    let result = GitRepo::open(&path).and_then(|repo| repo.rebase(&onto));
    result_to_json_c_string(result)
}

/// Continues a stopped rebase, committing the resolved step with `message`
/// (null keeps the original). Returns `{"ok": MergeOutcome}` or an error.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string; `message` must be
/// null or one. Both must outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_continue_rebase(
    path: *const c_char,
    message: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let message = (!message.is_null()).then(|| c_str_to_string(message));
    let result = GitRepo::open(&path).and_then(|repo| repo.continue_rebase(message.as_deref()));
    result_to_json_c_string(result)
}

/// Skips the commit a rebase stopped on. Returns `{"ok": MergeOutcome}` or
/// an error.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_skip_rebase_commit(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let result = GitRepo::open(&path).and_then(|repo| repo.skip_rebase_commit());
    result_to_json_c_string(result)
}

/// The commits an interactive rebase from commit `oldest` on would go over,
/// as `{"ok": RebaseRange}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `oldest` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_rebase_range(
    path: *const c_char,
    oldest: *const c_char,
) -> *mut c_char {
    let oldest = c_str_to_string(oldest);
    json_result(path, |repo| repo.rebase_range(&oldest))
}

/// Starts an interactive rebase; `plan` is JSON `InteractiveRebase`. Once
/// stopped, it is continued, skipped and aborted like any other rebase.
/// Returns `{"ok": MergeOutcome}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `plan` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_interactive_rebase(
    path: *const c_char,
    plan: *const c_char,
) -> *mut c_char {
    let plan = c_str_to_string(plan);
    json_result(path, |repo| repo.interactive_rebase(&parse_json(&plan)?))
}

/// Writes commits to a patch file; `options` is JSON `CommitsToSave`.
/// Returns `{"ok": SavedCommits}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `options` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_save_commits_as_patch(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let options = c_str_to_string(options);
    json_result(path, |repo| {
        repo.save_commits_as_patch(&parse_json(&options)?)
    })
}

/// Writes uncommitted changes to a patch file; `options` is JSON
/// `ChangesToSave`. Returns `{"ok": null}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `options` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_save_changes_as_patch(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let options = c_str_to_string(options);
    json_result(path, |repo| {
        repo.save_changes_as_patch(&parse_json(&options)?)
    })
}

/// What patch file `file` holds: `{"ok": PatchInfo}` or `{"error": "..."}`.
///
/// # Safety
/// `file` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_patch_info(file: *const c_char) -> *mut c_char {
    let file = c_str_to_string(file);
    result_to_json_c_string(crate::patch_file::patch_info(Path::new(&file)))
}

/// Applies a patch file; `options` is JSON `PatchToApply`. Once stopped on
/// conflicts, it is continued, skipped and aborted like a rebase. Returns
/// `{"ok": MergeOutcome}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `options` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_apply_patch(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let options = c_str_to_string(options);
    json_result(path, |repo| repo.apply_patch(&parse_json(&options)?))
}

unsafe fn json_result<T: Serialize>(
    path: *const c_char,
    run: impl FnOnce(&mut GitRepo) -> anyhow::Result<T>,
) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|mut repo| run(&mut repo)))
}

/// How the repository uses Git LFS: `{"ok": LfsState}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_lfs_state(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.lfs_state())
}

/// The files kept in Git LFS: `{"ok": [LfsPattern]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_lfs_patterns(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.lfs_patterns())
}

/// Keeps files like `pattern` in Git LFS, or with `exact` the file of that
/// name. Returns null on success, or an error message.
///
/// # Safety
/// All strings must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_lfs_track(
    path: *const c_char,
    pattern: *const c_char,
    exact: bool,
) -> *mut c_char {
    let (path, pattern) = (c_str_to_string(path), c_str_to_string(pattern));
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.lfs_track(&pattern, exact)))
}

/// Removes `pattern` from the `.gitattributes` `file`. Returns null on
/// success, or an error message.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_lfs_untrack(
    path: *const c_char,
    pattern: *const c_char,
    file: *const c_char,
) -> *mut c_char {
    let (path, pattern) = (c_str_to_string(path), c_str_to_string(pattern));
    let file = c_str_to_string(file);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.lfs_untrack(&pattern, &file)))
}

/// Downloads the Git LFS files that are missing. Returns null on success, or
/// an error message.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_lfs_download(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.lfs_download()))
}

/// Every stash, newest first: `{"ok": [StashEntry]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_stashes(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.stashes())
}

/// The files changed in stash `id`, like [`branchi_commit_diff`].
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_stash_files(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let id = c_str_to_string(id);
    json_result(path, |repo| repo.stash_files(&id))
}

/// Stashes changes; `options` is a JSON [`crate::stash::StashOptions`].
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_stash_save(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let options = c_str_to_string(options);
    let result = serde_json::from_str(&options)
        .map_err(anyhow::Error::from)
        .and_then(|options| GitRepo::open(&path)?.stash_save(&options));
    result_to_c_string(result)
}

/// Applies stash `id`, and drops it with `pop`. Returns the conflicted
/// files: `{"ok": ["..."]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `id` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_stash_apply(
    path: *const c_char,
    id: *const c_char,
    pop: bool,
) -> *mut c_char {
    let id = c_str_to_string(id);
    json_result(path, |repo| repo.stash_apply(&id, pop))
}

/// Deletes stash `id`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_stash_drop(path: *const c_char, id: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    result_to_c_string(GitRepo::open(&path).and_then(|mut repo| repo.stash_drop(&id)))
}

/// Moves stash `id` to a new branch `name`; see [`GitRepo::stash_branch`].
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_stash_branch(
    path: *const c_char,
    id: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    let name = c_str_to_string(name);
    result_to_c_string(GitRepo::open(&path).and_then(|mut repo| repo.stash_branch(&id, &name)))
}

/// All worktrees: `{"ok": [WorktreeInfo]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_worktrees(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.worktrees())
}

/// Creates a worktree; see [`GitRepo::add_worktree`]. An empty `start`
/// means `branch` exists already.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_add_worktree(
    path: *const c_char,
    folder: *const c_char,
    branch: *const c_char,
    start: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let folder = c_str_to_string(folder);
    let branch = c_str_to_string(branch);
    let start = c_str_to_string(start);
    let start = (!start.is_empty()).then_some(start.as_str());
    let result = GitRepo::open(&path).and_then(|repo| repo.add_worktree(&folder, &branch, start));
    result_to_c_string(result)
}

/// Locks or unlocks the worktree in `folder`.
///
/// # Safety
/// `path` and `folder` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_lock_worktree(
    path: *const c_char,
    folder: *const c_char,
    locked: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let folder = c_str_to_string(folder);
    let result = GitRepo::open(&path).and_then(|repo| repo.set_worktree_locked(&folder, locked));
    result_to_c_string(result)
}

/// Removes the worktree in `folder`; see [`GitRepo::remove_worktree`].
///
/// # Safety
/// `path` and `folder` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_remove_worktree(
    path: *const c_char,
    folder: *const c_char,
    force: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let folder = c_str_to_string(folder);
    let result = GitRepo::open(&path).and_then(|repo| repo.remove_worktree(&folder, force));
    result_to_c_string(result)
}

fn parse_json<T: serde::de::DeserializeOwned>(json: &str) -> anyhow::Result<T> {
    Ok(serde_json::from_str(json)?)
}

/// A page of the commit log, as `{"ok": LogPage}`. `options` is a JSON
/// `LogQuery`.
///
/// # Safety
/// `path`, `options` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_log_page(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let options = c_str_to_string(options);
    result_to_json_c_string(
        parse_json(&options).and_then(|options| GitRepo::open(&path)?.log_page(&options)),
    )
}

/// The commits that changed one file, as `{"ok": FileHistoryPage}`.
/// `options` is a JSON `FileHistoryQuery`.
///
/// # Safety
/// `path` and `options` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_file_history(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let options = c_str_to_string(options);
    result_to_json_c_string(
        parse_json(&options).and_then(|options| GitRepo::open(&path)?.file_history(&options)),
    )
}

/// Like [`branchi_commit_diff`], but only of `file`, which was `old_file`
/// before the commit unless that is empty.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings that outlive
/// the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_file_commit_diff(
    path: *const c_char,
    commit_id: *const c_char,
    file: *const c_char,
    old_file: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let commit_id = c_str_to_string(commit_id);
    let file = c_str_to_string(file);
    let old_file = c_str_to_string(old_file);
    let old_file = Some(old_file.as_str()).filter(|name| !name.is_empty());
    result_to_json_c_string(
        GitRepo::open(&path).and_then(|repo| repo.file_commit_diff(&commit_id, &file, old_file)),
    )
}

/// Both sides of a changed image, as `{"ok": ImageDiff}`. `options` is a
/// JSON `ImageDiffQuery`.
///
/// # Safety
/// `path` and `options` must be valid, NUL-terminated UTF-8 C strings that
/// outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_image_diff(
    path: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let options = c_str_to_string(options);
    result_to_json_c_string(
        parse_json(&options).and_then(|options| GitRepo::open(&path)?.image_diff(&options)),
    )
}

/// The checked-out commit, as `{"ok": LastCommit | null}`.
///
/// # Safety
/// `path` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_last_commit(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.last_commit()))
}

/// People and scopes to pick from while writing a commit message, as
/// `{"ok": CommitSuggestions}`.
///
/// # Safety
/// `path` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_commit_suggestions(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.commit_suggestions()))
}

/// Amends the last commit; `options` is JSON `AmendOptions`. Returns the
/// new commit's id as `{"ok": "<id>"}`.
///
/// # Safety
/// `path`, `options` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_amend(path: *const c_char, options: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    let options = c_str_to_string(options);
    let result = parse_json(&options).and_then(|options: crate::rewrite::AmendOptions| {
        GitRepo::open(&path)?
            .without_hooks(options.skip_hooks)
            .amend(&options)
    });
    result_to_json_c_string(result)
}

/// Takes back the last commit, which must be `id`, keeping its changes.
///
/// # Safety
/// `path`, `id` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_undo_commit(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.undo_commit(&id)))
}

/// Reverts commit `id`; returns `{"ok": MergeOutcome}`.
///
/// # Safety
/// `path`, `id` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_revert_commit(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.revert_commit(&id)))
}

/// Cherry-picks commit `id`; returns `{"ok": MergeOutcome}`.
///
/// # Safety
/// `path`, `id` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_cherry_pick(
    path: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let id = c_str_to_string(id);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.cherry_pick(&id)))
}

/// Stages or unstages some lines of `file`; `options` is a JSON
/// `LineSelection`.
///
/// # Safety
/// `path`, `file`, `options` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_stage_lines(
    path: *const c_char,
    file: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let file = c_str_to_string(file);
    let options = c_str_to_string(options);
    result_to_c_string(
        parse_json(&options).and_then(|options| GitRepo::open(&path)?.stage_lines(&file, &options)),
    )
}

/// Renames local branch `name`, which keeps tracking the same branch.
///
/// # Safety
/// Every pointer must be a valid, NUL-terminated UTF-8 C string that
/// outlives the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_rename_branch(
    path: *const c_char,
    name: *const c_char,
    new_name: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let new_name = c_str_to_string(new_name);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.rename_branch(&name, &new_name)))
}

/// Checks out commit or tag `rev` without a branch, see
/// [`GitRepo::checkout_detached`].
///
/// # Safety
/// Every pointer must be a valid, NUL-terminated UTF-8 C string that
/// outlives the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_checkout_detached(
    path: *const c_char,
    rev: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let rev = c_str_to_string(rev);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| repo.checkout_detached(&rev)))
}

/// Where HEAD is when it's on no branch, as `{"ok": DetachedHead | null}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string that outlives the
/// call.
#[no_mangle]
pub unsafe extern "C" fn branchi_detached_head(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.detached_head()))
}

/// Every tag, as `{"ok": [TagInfo, ...]}`.
///
/// # Safety
/// `path` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_tags(path: *const c_char) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_json_c_string(GitRepo::open(&path).and_then(|repo| repo.tags()))
}

/// Tags commit `commit_id`; without a `message` the tag is lightweight.
///
/// # Safety
/// `path`, `name`, `commit_id`, `message` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_create_tag(
    path: *const c_char,
    name: *const c_char,
    commit_id: *const c_char,
    message: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let commit_id = c_str_to_string(commit_id);
    let message = c_str_to_string(message);
    result_to_json_c_string(
        GitRepo::open(&path).and_then(|repo| repo.create_tag(&name, &commit_id, &message)),
    )
}

/// Deletes tag `name` here, or on `remote` when that isn't null.
///
/// # Safety
/// `path`, `name`, `remote` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call; `remote` may be null.
#[no_mangle]
pub unsafe extern "C" fn branchi_delete_tag(
    path: *const c_char,
    name: *const c_char,
    remote: *const c_char,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let remote = (!remote.is_null()).then(|| c_str_to_string(remote));
    result_to_c_string(
        GitRepo::open(&path).and_then(|repo| repo.delete_tag(&name, remote.as_deref())),
    )
}

/// Pushes tag `name` to `remote`.
///
/// # Safety
/// `path`, `name`, `remote` must be valid, NUL-terminated UTF-8 C
/// strings that outlive the call.
#[no_mangle]
pub unsafe extern "C" fn branchi_push_tag(
    path: *const c_char,
    name: *const c_char,
    remote: *const c_char,
    skip_hooks: bool,
) -> *mut c_char {
    let path = c_str_to_string(path);
    let name = c_str_to_string(name);
    let remote = c_str_to_string(remote);
    let result = GitRepo::open(&path)
        .and_then(|repo| repo.without_hooks(skip_hooks).push_tag(&name, &remote));
    result_to_json_c_string(result)
}

/// The hooks folder and the hooks in it: `{"ok": HooksInfo}` or
/// `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_hooks(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.hooks())
}

/// The script of hook `name`: `{"ok": "<text>"}` or `{"error": "..."}`.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_read_hook(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    json_result(path, |repo| repo.read_hook(&name))
}

/// Creates or changes hook `name`.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_save_hook(
    path: *const c_char,
    name: *const c_char,
    text: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    let text = c_str_to_string(text);
    error_result(path, |repo| repo.save_hook(&name, &text))
}

/// Turns hook `name` on or off.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_enable_hook(
    path: *const c_char,
    name: *const c_char,
    enabled: bool,
) -> *mut c_char {
    let name = c_str_to_string(name);
    error_result(path, |repo| repo.enable_hook(&name, enabled))
}

/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_delete_hook(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    error_result(path, |repo| repo.delete_hook(&name))
}

/// Every submodule: `{"ok": [SubmoduleInfo]}` or `{"error": "..."}`.
///
/// # Safety
/// `path` must be a valid, NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn branchi_submodules(path: *const c_char) -> *mut c_char {
    json_result(path, |repo| repo.submodules())
}

/// Clones and updates submodule `name`, or every one when it is empty; see
/// [`GitRepo::update_submodules`].
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_update_submodules(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    error_result(path, |repo| repo.update_submodules(non_empty(&name)))
}

/// Adds a submodule in `folder`; an empty `branch` means the default one.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_add_submodule(
    path: *const c_char,
    url: *const c_char,
    folder: *const c_char,
    branch: *const c_char,
) -> *mut c_char {
    let url = c_str_to_string(url);
    let folder = c_str_to_string(folder);
    let branch = c_str_to_string(branch);
    error_result(path, |repo| {
        repo.add_submodule(&url, &folder, non_empty(&branch))
    })
}

/// Changes the address and branch of submodule `name`; an empty `branch`
/// removes the setting.
///
/// # Safety
/// All arguments must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_set_submodule(
    path: *const c_char,
    name: *const c_char,
    url: *const c_char,
    branch: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    let url = c_str_to_string(url);
    let branch = c_str_to_string(branch);
    error_result(path, |repo| {
        repo.set_submodule(&name, &url, non_empty(&branch))
    })
}

/// See [`GitRepo::sync_submodule`].
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_sync_submodule(
    path: *const c_char,
    name: *const c_char,
) -> *mut c_char {
    let name = c_str_to_string(name);
    error_result(path, |repo| repo.sync_submodule(&name))
}

/// Removes submodule `name`; without `force` not when that loses work.
///
/// # Safety
/// `path` and `name` must be valid, NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn branchi_remove_submodule(
    path: *const c_char,
    name: *const c_char,
    force: bool,
) -> *mut c_char {
    let name = c_str_to_string(name);
    error_result(path, |repo| repo.remove_submodule(&name, force))
}

unsafe fn error_result(
    path: *const c_char,
    run: impl FnOnce(&GitRepo) -> anyhow::Result<()>,
) -> *mut c_char {
    let path = c_str_to_string(path);
    result_to_c_string(GitRepo::open(&path).and_then(|repo| run(&repo)))
}

fn non_empty(text: &str) -> Option<&str> {
    Some(text.trim()).filter(|text| !text.is_empty())
}
