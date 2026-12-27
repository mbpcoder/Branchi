//! What the commit form offers to pick from: people to name as co-authors,
//! and the scopes this repository uses in `type(scope): …` summaries.

use std::collections::{HashMap, HashSet};

use anyhow::Result;
use serde::Serialize;

use crate::git::GitRepo;

/// How far back to look, so that a long history doesn't slow this down.
const PEOPLE_COMMITS: usize = 10_000;
const SCOPE_COMMITS: usize = 1_000;
const MAX_SCOPES: usize = 20;

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Person {
    pub name: String,
    pub email: String,
}

#[derive(Debug, Default, Serialize)]
pub struct CommitSuggestions {
    /// Authors other than the user, who committed last first.
    pub people: Vec<Person>,
    /// Most used first.
    pub scopes: Vec<String>,
}

impl GitRepo {
    /// Read from the newest commits of the checked-out branch, with
    /// `.mailmap` applied. An email counts as one person, whatever its case.
    pub fn commit_suggestions(&self) -> Result<CommitSuggestions> {
        let mut found = CommitSuggestions::default();
        // Newest first as it is. Asking for `Sort::TIME` would read the whole
        // history before the first commit.
        let mut walk = self.repo.revwalk()?;
        if walk.push_head().is_err() {
            // No commit yet.
            return Ok(found);
        }

        let mailmap = self.repo.mailmap().ok();
        let mut seen = HashSet::new();
        // The user, under the configured email and the one it's mapped to.
        if let Ok(me) = self.repo.signature() {
            seen.insert(email_key(&me));
            if let Some(Ok(me)) = mailmap.as_ref().map(|m| m.resolve_signature(&me)) {
                seen.insert(email_key(&me));
            }
        }

        // How often each scope is used, and where it was seen first.
        let mut scopes: HashMap<String, (usize, usize)> = HashMap::new();
        for (index, id) in walk.take(PEOPLE_COMMITS).enumerate() {
            // The rest of a history that isn't all here is just not offered.
            let Ok(commit) = id.and_then(|id| self.repo.find_commit(id)) else {
                break;
            };
            let author = match &mailmap {
                Some(mailmap) => commit.author_with_mailmap(mailmap)?,
                None => commit.author().to_owned(),
            };
            let person = Person {
                name: text(author.name_bytes()),
                email: text(author.email_bytes()),
            };
            if !person.name.is_empty()
                && !person.email.is_empty()
                && seen.insert(email_key(&author))
            {
                found.people.push(person);
            }
            if index < SCOPE_COMMITS {
                if let Some(scope) = commit.summary().and_then(scope_of) {
                    scopes.entry(scope.to_string()).or_insert((0, index)).0 += 1;
                }
            }
        }

        let mut scopes: Vec<_> = scopes.into_iter().collect();
        scopes.sort_by_key(|(_, (count, first))| (std::cmp::Reverse(*count), *first));
        found.scopes = scopes.into_iter().map(|(scope, _)| scope).collect();
        found.scopes.truncate(MAX_SCOPES);
        Ok(found)
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).trim().to_string()
}

fn email_key(signature: &git2::Signature) -> String {
    text(signature.email_bytes()).to_lowercase()
}

/// `ui` in `feat(ui)!: …`.
fn scope_of(summary: &str) -> Option<&str> {
    let (kind, rest) = summary.split_once('(')?;
    let (scope, rest) = rest.split_once(')')?;
    let scope = scope.trim();
    let is_type = !kind.is_empty() && kind.bytes().all(|b| b.is_ascii_alphabetic());
    let ends = rest.strip_prefix('!').unwrap_or(rest).starts_with(':');
    (is_type && ends && !scope.is_empty() && !scope.contains('(')).then_some(scope)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo(dir: &std::path::Path) -> GitRepo {
        let repo = GitRepo::init(dir).unwrap();
        let mut config = repo.repo.config().unwrap();
        config.set_str("user.name", "Me").unwrap();
        config.set_str("user.email", "me@example.com").unwrap();
        repo
    }

    /// Commits `message` at second `time`.
    fn commit(repo: &GitRepo, message: &str, name: &str, email: &str, time: i64) {
        let who = git2::Signature::new(name, email, &git2::Time::new(time, 0)).unwrap();
        let tree = repo.repo.index().unwrap().write_tree().unwrap();
        let tree = repo.repo.find_tree(tree).unwrap();
        let parent = repo.repo.head().ok().map(|h| h.peel_to_commit().unwrap());
        let parents: Vec<_> = parent.iter().collect();
        repo.repo
            .commit(Some("HEAD"), &who, &who, message, &tree, &parents)
            .unwrap();
    }

    #[test]
    fn people_are_merged_by_email_without_the_user() {
        let dir = tempfile::tempdir().unwrap();
        let repo = repo(dir.path());
        assert!(repo.commit_suggestions().unwrap().people.is_empty());

        commit(&repo, "a", "Sara Old", "sara@example.com", 1);
        commit(&repo, "b", "Me", "ME@example.com", 2);
        commit(&repo, "c", "Ali", "ali@example.com", 3);
        commit(&repo, "d", "Sara", "Sara@Example.com", 4);
        commit(&repo, "e", "Me", "me@old.example", 5);
        commit(&repo, "f", "Ali", "ali@home.example", 6);
        std::fs::write(
            dir.path().join(".mailmap"),
            "Me <me@example.com> <me@old.example>\nAli R <ali@example.com> <ali@home.example>\n",
        )
        .unwrap();

        let people = repo.commit_suggestions().unwrap().people;
        let people: Vec<_> = people
            .iter()
            .map(|p| (p.name.as_str(), p.email.as_str()))
            .collect();
        assert_eq!(
            people,
            [("Ali R", "ali@example.com"), ("Sara", "Sara@Example.com")]
        );
    }

    #[test]
    fn scopes_are_sorted_by_use() {
        let dir = tempfile::tempdir().unwrap();
        let repo = repo(dir.path());
        for (time, message) in [
            "feat(core): a",
            "fix(ui)!: b",
            "Merge (x) y",
            "chore(ui): c",
            "call main(args): d",
            "docs: e",
            "fix(): f",
        ]
        .iter()
        .enumerate()
        {
            commit(&repo, message, "Me", "me@example.com", time as i64);
        }
        assert_eq!(repo.commit_suggestions().unwrap().scopes, ["ui", "core"]);
    }

    /// `cargo test --release -- --ignored --nocapture suggestions_speed`,
    /// with BRANCHI_BENCH_REPO set to a repository.
    #[test]
    #[ignore = "a measurement"]
    fn suggestions_speed() {
        let path = std::env::var("BRANCHI_BENCH_REPO").unwrap();
        let start = std::time::Instant::now();
        let found = GitRepo::open(&path).unwrap().commit_suggestions().unwrap();
        println!("{} people in {:?}", found.people.len(), start.elapsed());
    }
}
