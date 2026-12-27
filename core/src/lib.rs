//! Branchi core library.
//!
//! This crate holds the Rust logic for the Branchi client. It is kept
//! separate from the Flutter UI so the same core can later be bridged
//! into the app (e.g. via `flutter_rust_bridge`), the same way RustDesk
//! splits its `libs/` core from its `flutter/` UI.

pub mod checkout;
pub mod commit_suggestions;
pub mod content_search;
pub mod credentials;
pub mod db;
pub mod discards;
pub mod ffi;
pub mod file_history;
pub mod file_search;
pub mod force_push;
pub mod fs_ops;
pub mod git;
pub mod history;
pub mod hooks;
pub mod image_diff;
pub mod interactive_rebase;
pub mod lfs;
pub mod line_stage;
pub mod logging;
pub mod merge;
pub mod patch_apply;
pub mod patch_file;
pub mod patch_save;
pub mod rewrite;
pub mod signing;
mod socks;
pub mod ssh;
pub mod stash;
pub mod submodules;
pub mod tags;
pub mod verify;
pub mod worktree;

pub fn welcome_message() -> String {
    "Welcome to Branchi".to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn welcome_message_is_correct() {
        assert_eq!(welcome_message(), "Welcome to Branchi");
    }
}
