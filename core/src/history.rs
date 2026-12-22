//! The commit log a page at a time, optionally of another branch or only
//! the commits matching a search.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::git::{CommitInfo, GitRepo};

/// Shorter searches would match commit ids by accident.
const MIN_ID_PREFIX: usize = 4;

#[derive(Debug, Clone, Default, Deserialize)]
pub struct LogQuery {
    /// A branch, tag or commit to start at; HEAD when `None`.
    pub rev: Option<String>,
    /// Matches the message, author name or email, or the start of the id.
    #[serde(default)]
    pub search: String,
    /// Commits to pass over: the previous page's `next`.
    #[serde(default)]
    pub skip: usize,
    pub limit: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct LogPage {
    /// Newest first.
    pub commits: Vec<CommitInfo>,
    /// The commit the log started at. Later pages start there too, so they
    /// still line up when the branch has moved. `None` without any commit.
    pub tip: Option<String>,
    /// `skip` of the next page, or `None` at the end of history.
    pub next: Option<usize>,
}

impl GitRepo {
    pub fn log_page(&self, query: &LogQuery) -> Result<LogPage> {
        let tip = match &query.rev {
            Some(rev) => self
                .repo
                .revparse_single(rev)
                .and_then(|object| object.peel_to_commit())
                .with_context(|| format!("not found: {rev}"))?
                .id(),
            // No commit yet.
            None => match self.repo.head() {
                Ok(head) => head.peel_to_commit()?.id(),
                Err(e)
                    if matches!(
                        e.code(),
                        git2::ErrorCode::UnbornBranch | git2::ErrorCode::NotFound
                    ) =>
                {
                    return Ok(LogPage {
                        commits: Vec::new(),
                        tip: None,
                        next: None,
                    })
                }
                Err(e) => return Err(e.into()),
            },
        };
        let search = query.search.trim().to_lowercase();

        let mut walk = self.repo.revwalk()?;
        walk.push(tip)?;
        let mut commits = Vec::new();
        let mut next = None;
        for (position, id) in walk.enumerate().skip(query.skip) {
            let id = id?;
            if commits.len() == query.limit {
                next = Some(position);
                break;
            }
            let commit = self.repo.find_commit(id)?;
            if search.is_empty() || matches(&commit, &search) {
                commits.push(CommitInfo::of(&commit));
            }
        }
        Ok(LogPage {
            commits,
            tip: Some(tip.to_string()),
            next,
        })
    }
}

fn matches(commit: &git2::Commit<'_>, search: &str) -> bool {
    let author = commit.author();
    let contains = |bytes: &[u8]| -> bool {
        String::from_utf8_lossy(bytes)
            .to_lowercase()
            .contains(search)
    };
    contains(commit.message_bytes())
        || contains(author.name_bytes())
        || contains(author.email_bytes())
        || (search.len() >= MIN_ID_PREFIX && commit.id().to_string().starts_with(search))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo_with(messages: &[&str]) -> (tempfile::TempDir, GitRepo) {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        for message in messages {
            repo.commit(message, "Sara", "sara@example.com").unwrap();
        }
        (dir, repo)
    }

    fn summaries(page: &LogPage) -> Vec<&str> {
        page.commits.iter().map(|c| c.summary.as_str()).collect()
    }

    #[test]
    fn pages_cover_history_once_even_when_the_branch_moves() {
        let (_dir, repo) = repo_with(&["1", "2", "3", "4", "5"]);
        let first = repo
            .log_page(&LogQuery {
                limit: 2,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(summaries(&first), ["5", "4"]);
        repo.commit("6", "Sara", "sara@example.com").unwrap();

        let mut seen = Vec::new();
        let (tip, mut next) = (first.tip, first.next);
        while let Some(skip) = next {
            let page = repo
                .log_page(&LogQuery {
                    rev: tip.clone(),
                    skip,
                    limit: 2,
                    ..Default::default()
                })
                .unwrap();
            seen.extend(page.commits.iter().map(|c| c.summary.clone()));
            next = page.next;
        }
        assert_eq!(seen, ["3", "2", "1"]);
    }

    #[test]
    fn search_reaches_the_whole_history() {
        let (_dir, repo) = repo_with(&["Fix login\n\nTicket ABC-7", "2", "3", "Fix logout"]);
        let search = |text: &str, skip| {
            repo.log_page(&LogQuery {
                search: text.to_string(),
                skip,
                limit: 1,
                ..Default::default()
            })
            .unwrap()
        };
        let page = search("fix LOG", 0);
        assert_eq!(summaries(&page), ["Fix logout"]);
        let page = search("fix LOG", page.next.unwrap());
        assert_eq!(summaries(&page), ["Fix login"]);
        assert_eq!(page.next, None);
        assert_eq!(summaries(&search("abc-7", 0)), ["Fix login"]);
        assert_eq!(summaries(&search("SARA@", 0)), ["Fix logout"]);
        let id = &page.commits[0].id;
        assert_eq!(summaries(&search(&id[..7], 0)), ["Fix login"]);
        assert!(search("nothing", 0).commits.is_empty());
    }

    #[test]
    fn other_branches_and_empty_repositories() {
        let (dir, repo) = repo_with(&["1"]);
        repo.create_branch("feature", None).unwrap();
        repo.commit("2", "Sara", "sara@example.com").unwrap();
        let query = |rev: &str| LogQuery {
            rev: Some(rev.to_string()),
            limit: 9,
            ..Default::default()
        };
        assert_eq!(summaries(&repo.log_page(&query("feature")).unwrap()), ["1"]);
        assert!(repo.log_page(&query("gone")).is_err());
        drop(dir);

        let (_dir, empty) = repo_with(&[]);
        let page = empty.log_page(&LogQuery {
            limit: 9,
            ..Default::default()
        });
        assert!(page.unwrap().commits.is_empty());
    }
}
