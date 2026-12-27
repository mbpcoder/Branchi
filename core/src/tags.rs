//! Tags: listing, creating, deleting and pushing them.

use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use serde::Serialize;

use crate::git::GitRepo;
use crate::signing::without_signature;

#[derive(Debug, Clone, Serialize)]
pub struct TagInfo {
    pub name: String,
    /// The commit it marks.
    pub commit_id: String,
    /// An annotated tag's message; `None` for a lightweight tag.
    pub message: Option<String>,
    /// When it was made, or for a lightweight tag its commit's time.
    pub time: DateTime<Utc>,
}

impl GitRepo {
    /// Every tag on a commit, newest first.
    pub fn tags(&self) -> Result<Vec<TagInfo>> {
        let mut tags = Vec::new();
        for reference in self.repo.references_glob("refs/tags/*")? {
            let reference = reference?;
            let Some(name) = reference.shorthand().map(str::to_string) else {
                continue;
            };
            // A tag can also mark a file or a tree.
            let Ok(commit) = reference.peel_to_commit() else {
                continue;
            };
            let annotated = reference.peel_to_tag().ok();
            let seconds = annotated
                .as_ref()
                .and_then(|tag| tag.tagger().map(|t| t.when().seconds()))
                .unwrap_or_else(|| commit.time().seconds());
            tags.push(TagInfo {
                name,
                commit_id: commit.id().to_string(),
                message: annotated.map(|tag| {
                    let message = tag.message().unwrap_or_default();
                    without_signature(message).trim().to_string()
                }),
                time: DateTime::<Utc>::from_timestamp(seconds, 0).unwrap_or_default(),
            });
        }
        tags.sort_by(|a, b| b.time.cmp(&a.time).then_with(|| b.name.cmp(&a.name)));
        Ok(tags)
    }

    /// Tags commit `commit_id`: annotated with a `message`, else
    /// lightweight. Never moves an existing tag.
    pub fn create_tag(&self, name: &str, commit_id: &str, message: &str) -> Result<()> {
        let refname = tag_ref(name)?;
        if self.repo.find_reference(&refname).is_ok() {
            bail!("Tag '{name}' already exists.");
        }
        let commit = self
            .repo
            .find_commit(git2::Oid::from_str(commit_id)?)
            .with_context(|| format!("commit not found: {commit_id}"))?;
        if message.trim().is_empty() {
            self.repo.tag_lightweight(name, commit.as_object(), false)?;
        } else {
            let tagger = self
                .repo
                .signature()
                .context("no user.name/user.email configured for this repository")?;
            self.new_tag(name, commit.as_object(), &tagger, message.trim())?;
        }
        Ok(())
    }

    /// Deletes tag `name` here, or on `remote` when given.
    pub fn delete_tag(&self, name: &str, remote: Option<&str>) -> Result<()> {
        let refname = tag_ref(name)?;
        match remote {
            Some(remote) => self.push_refspec(
                remote,
                &format!(":{refname}"),
                &format!("delete tag: {name}"),
            ),
            None => self
                .repo
                .find_reference(&refname)
                .and_then(|mut reference| reference.delete())
                .with_context(|| format!("failed to delete tag: {name}")),
        }
    }

    /// Runs the `pre-push` hook first, like pushing a branch.
    pub fn push_tag(&self, name: &str, remote: &str) -> Result<()> {
        let refname = tag_ref(name)?;
        self.before_push(remote, &refname)?;
        self.push_refspec(
            remote,
            &format!("{refname}:{refname}"),
            &format!("push tag: {name}"),
        )
    }
}

fn tag_ref(name: &str) -> Result<String> {
    if !git2::Tag::is_valid_name(name) {
        bail!("'{name}' is not a valid tag name.");
    }
    Ok(format!("refs/tags/{name}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn create_list_push_and_delete() {
        let dir = tempfile::tempdir().unwrap();
        let repo = GitRepo::init(dir.path()).unwrap();
        let mut config = repo.repo.config().unwrap();
        config.set_str("user.name", "T").unwrap();
        config.set_str("user.email", "t@example.com").unwrap();
        let id = repo.commit("one", "T", "t@example.com").unwrap();

        repo.create_tag("v1", &id, "").unwrap();
        repo.create_tag("v2", &id, "Second\n").unwrap();
        assert!(repo.create_tag("v1", &id, "").is_err());
        assert!(repo.create_tag("bad name", &id, "").is_err());
        let tags = repo.tags().unwrap();
        assert_eq!(tags.len(), 2);
        let find = |name: &str| tags.iter().find(|t| t.name == name).unwrap();
        assert_eq!(find("v1").message, None);
        assert_eq!(find("v2").message.as_deref(), Some("Second"));
        assert_eq!(find("v2").commit_id, id);

        let server_dir = tempfile::tempdir().unwrap();
        let server = git2::Repository::init_bare(server_dir.path()).unwrap();
        repo.add_remote("origin", server_dir.path().to_str().unwrap())
            .unwrap();
        repo.push_tag("v2", "origin").unwrap();
        assert!(server.find_reference("refs/tags/v2").is_ok());

        repo.delete_tag("v2", None).unwrap();
        assert!(server.find_reference("refs/tags/v2").is_ok());
        repo.delete_tag("v2", Some("origin")).unwrap();
        assert!(server.find_reference("refs/tags/v2").is_err());
        assert_eq!(repo.tags().unwrap().len(), 1);
        assert!(repo.delete_tag("v2", None).is_err());
    }
}
