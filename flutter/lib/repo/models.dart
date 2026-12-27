/// Data models mirroring `core/src/git.rs`'s JSON-serialized types, as
/// returned by the `branchi_log`, `branchi_branches`, and
/// `branchi_commit_diff` FFI calls.

enum FileChangeStatus { new_, modified, deleted, renamed, typechange, conflicted }

FileChangeStatus _statusFromJson(String value) {
  switch (value) {
    case 'new':
      return FileChangeStatus.new_;
    case 'modified':
      return FileChangeStatus.modified;
    case 'deleted':
      return FileChangeStatus.deleted;
    case 'renamed':
      return FileChangeStatus.renamed;
    case 'typechange':
      return FileChangeStatus.typechange;
    case 'conflicted':
      return FileChangeStatus.conflicted;
    default:
      return FileChangeStatus.modified;
  }
}

class CommitEntry {
  const CommitEntry({
    required this.id,
    required this.summary,
    required this.author,
    required this.email,
    required this.time,
    required this.parentIds,
    this.signed = false,
  });

  factory CommitEntry.fromJson(Map<String, dynamic> json) {
    return CommitEntry(
      id: json['id'] as String,
      summary: json['summary'] as String,
      author: json['author'] as String,
      email: json['email'] as String,
      time: DateTime.parse(json['time'] as String),
      parentIds: (json['parent_ids'] as List).cast<String>(),
      signed: json['signed'] as bool? ?? false,
    );
  }

  final String id;
  final String summary;
  final String author;
  final String email;
  final DateTime time;
  final List<String> parentIds;

  /// Only that it has a signature, not that it is good.
  final bool signed;

  bool get isMergeCommit => parentIds.length > 1;

  String get shortId => id.length > 7 ? id.substring(0, 7) : id;
}

/// A commit that changed one file, as in the core's `FileCommit`.
class FileCommit {
  FileCommit.fromJson(Map<String, dynamic> json)
    : commit = CommitEntry.fromJson(json),
      file = json['file'] as String,
      oldFile = json['old_file'] as String?;

  final CommitEntry commit;

  /// The file's path in this commit.
  final String file;

  /// Its path before, if this commit renamed it.
  final String? oldFile;
}

/// Part of a file's history, as returned by `branchi_file_history`.
class FileHistoryPage {
  FileHistoryPage.fromJson(Map<String, dynamic> json)
    : commits = [
        for (final commit in json['commits'] as List)
          FileCommit.fromJson(commit as Map<String, dynamic>),
      ],
      next = json['next'] as List;

  /// May be empty before the end of history.
  final List<FileCommit> commits;

  /// Where the next page continues; empty at the end of history.
  final List<dynamic> next;
}

/// Part of the commit log, as returned by `branchi_log_page`.
class LogPage {
  LogPage.fromJson(Map<String, dynamic> json)
      : commits = [
          for (final commit in json['commits'] as List)
            CommitEntry.fromJson(commit as Map<String, dynamic>),
        ],
        tip = json['tip'] as String?,
        next = json['next'] as int?;

  /// Newest first.
  final List<CommitEntry> commits;

  /// The commit the log started at; the next pages start there too.
  final String? tip;

  /// Where the next page starts; null at the end of history.
  final int? next;
}

class BranchEntry {
  const BranchEntry({
    required this.name,
    required this.isHead,
    required this.isRemote,
    this.mergedInto,
    this.lastCommitTime,
    this.remoteCounterpart,
    this.hasUpstream = true,
    this.upstreamBranch,
    this.ahead = 0,
    this.behind = 0,
    this.base,
    this.baseAhead = 0,
    this.baseBehind = 0,
  });

  factory BranchEntry.fromJson(Map<String, dynamic> json) {
    final time = json['last_commit_time'] as String?;
    return BranchEntry(
      name: json['name'] as String,
      isHead: json['is_head'] as bool,
      isRemote: json['is_remote'] as bool,
      mergedInto: json['merged_into'] as String?,
      lastCommitTime: time == null ? null : DateTime.parse(time),
      remoteCounterpart: json['remote_counterpart'] as String?,
      hasUpstream: json['has_upstream'] as bool? ?? true,
      upstreamBranch: json['upstream_branch'] as String?,
      ahead: json['ahead'] as int? ?? 0,
      behind: json['behind'] as int? ?? 0,
      base: json['base'] as String?,
      baseAhead: json['base_ahead'] as int? ?? 0,
      baseBehind: json['base_behind'] as int? ?? 0,
    );
  }

  final String name;
  final bool isHead;
  final bool isRemote;

  /// The default branch (e.g. `origin/main`) this branch is already fully
  /// merged into, or null when it isn't merged.
  final String? mergedInto;

  /// When the branch's latest commit was made; used to sort by activity.
  final DateTime? lastCommitTime;

  /// For a local branch: the matching remote branch (its upstream, else a
  /// same-named one, e.g. `origin/main`), or null if it's only local.
  final String? remoteCounterpart;

  /// Whether a local branch tracks a remote one. Pushing one that doesn't
  /// publishes it.
  final bool hasUpstream;

  /// What the tracked branch is called on its remote, usually [name].
  final String? upstreamBranch;

  /// Commits to push to / pull from [remoteCounterpart].
  final int ahead;
  final int behind;

  /// For a local branch other than the base: the branch it's compared with
  /// (e.g. `origin/main`) and how many commits it has that the base doesn't
  /// ([baseAhead]) and the reverse ([baseBehind]). Null base = no counts.
  final String? base;
  final int baseAhead;
  final int baseBehind;

  bool get isMerged => mergedInto != null;
}

/// A single configured remote, as returned by `branchi_remotes`.
class RemoteEntry {
  const RemoteEntry({required this.name, required this.url});

  factory RemoteEntry.fromJson(Map<String, dynamic> json) {
    return RemoteEntry(
      name: json['name'] as String,
      url: json['url'] as String,
    );
  }

  final String name;
  final String url;
}

/// The `user.name`/`user.email` identity read from git's global config, as
/// returned by `branchi_global_config_get`.
class GlobalGitIdentity {
  const GlobalGitIdentity({this.name, this.email});

  final String? name;
  final String? email;
}

/// Where a repository's proxy comes from; names match the core's
/// `ProxyMode`.
enum RepoProxyMode { inherit, custom, none }

/// A repository's own proxy setting, as returned by
/// `branchi_repo_proxy_get`.
class RepoProxy {
  const RepoProxy({required this.mode, this.url});

  factory RepoProxy.fromJson(Map<String, dynamic> json) {
    return RepoProxy(
      mode: RepoProxyMode.values.byName(json['mode'] as String),
      url: json['url'] as String?,
    );
  }

  final RepoProxyMode mode;

  /// Set when [mode] is [RepoProxyMode.custom].
  final String? url;
}

/// Whether Git Credential Manager is installed, from `branchi_gcm_status`.
class GcmStatus {
  const GcmStatus({required this.installed, this.version});

  factory GcmStatus.fromJson(Map<String, dynamic> json) => GcmStatus(
    installed: json['installed'] as bool,
    version: json['version'] as String?,
  );

  final bool installed;
  final String? version;
}

/// Names match the core's `CredentialHost.provider`.
enum CredentialProvider {
  github('GitHub'),
  gitlab('GitLab');

  const CredentialProvider(this.label);

  final String label;
}

/// How Git Credential Manager signs in; [gcmName] is its own name for it.
enum SignInMethod {
  ask(''),
  browser('browser'),
  token('pat'),
  password('basic');

  const SignInMethod(this.gcmName);

  final String gcmName;

  /// Null for a list of methods, which only the git config can hold.
  static SignInMethod? of(String gcmName) =>
      values.where((method) => method.gcmName == gcmName).firstOrNull;
}

/// How to sign in to one host, as in the core's `CredentialHost`.
class CredentialHost {
  const CredentialHost({
    required this.host,
    required this.provider,
    this.methods = '',
    this.clientId = '',
    this.clientSecret = '',
  });

  factory CredentialHost.fromJson(Map<String, dynamic> json) => CredentialHost(
    host: json['host'] as String,
    provider: CredentialProvider.values.byName(json['provider'] as String),
    methods: json['methods'] as String,
    clientId: json['client_id'] as String,
    clientSecret: json['client_secret'] as String,
  );

  Map<String, dynamic> toJson() => {
    'host': host,
    'provider': provider.name,
    'methods': methods,
    'client_id': clientId,
    'client_secret': clientSecret,
  };

  final String host;
  final CredentialProvider provider;

  /// See [SignInMethod.gcmName].
  final String methods;

  /// The OAuth application of a self-hosted GitLab.
  final String clientId;
  final String clientSecret;
}

/// The account a repository uses on one host, as returned by
/// `branchi_repo_accounts`.
class RepoAccount {
  const RepoAccount({required this.host, this.account, this.urlUsername});

  factory RepoAccount.fromJson(Map<String, dynamic> json) => RepoAccount(
    host: json['host'] as String,
    account: json['account'] as String?,
    urlUsername: json['url_username'] as String?,
  );

  final String host;

  /// Null for the default one.
  final String? account;

  /// The user name in the remote's URL, which wins over [account].
  final String? urlUsername;
}

/// Shown as a hint in the proxy address fields.
const String kProxyUrlExample = 'http://user:password@host:8080';

/// [url] without the user name and password it may contain.
String proxyDisplayUrl(String url) =>
    url.replaceFirst(RegExp(r'//[^/]*@'), '//');

/// A single file's working-tree/index status, as returned by
/// `branchi_status`.
class StatusEntry {
  const StatusEntry({
    required this.path,
    required this.staged,
    required this.unstaged,
  });

  factory StatusEntry.fromJson(Map<String, dynamic> json) {
    return StatusEntry(
      path: json['path'] as String,
      staged: json['staged'] == null
          ? null
          : _statusFromJson(json['staged'] as String),
      unstaged: json['unstaged'] == null
          ? null
          : _statusFromJson(json['unstaged'] as String),
    );
  }

  final String path;
  final FileChangeStatus? staged;
  final FileChangeStatus? unstaged;

  bool get isStaged => staged != null;
}

/// The files to commit, out of everything that changed.
class CommitPaths {
  const CommitPaths({required this.staged, required this.worktree});

  /// Committed as staged.
  final List<String> staged;

  /// Committed as they are on disk; whole folders end in `/`.
  final List<String> worktree;

  bool get isEmpty => staged.isEmpty && worktree.isEmpty;
  int get length => staged.length + worktree.length;

  Map<String, dynamic> toJson() => {'staged': staged, 'worktree': worktree};
}

class DiffFileEntry {
  const DiffFileEntry({
    required this.path,
    required this.status,
    required this.additions,
    required this.deletions,
    required this.patch,
  });

  factory DiffFileEntry.fromJson(Map<String, dynamic> json) {
    return DiffFileEntry(
      path: json['path'] as String,
      status: _statusFromJson(json['status'] as String),
      additions: json['additions'] as int,
      deletions: json['deletions'] as int,
      patch: json['patch'] as String?,
    );
  }

  final String path;
  final FileChangeStatus status;
  final int additions;
  final int deletions;

  /// Null if it was left out of a large diff, see [GitActions.filePatch].
  final String? patch;
}

/// A key pair in `~/.ssh`, as in the core's `SshKey`.
class SshKey {
  const SshKey({
    required this.path,
    required this.kind,
    required this.fingerprint,
    required this.comment,
    required this.publicKey,
  });

  factory SshKey.fromJson(Map<String, dynamic> json) => SshKey(
    path: json['path'] as String,
    kind: json['kind'] as String,
    fingerprint: json['fingerprint'] as String,
    comment: json['comment'] as String,
    publicKey: json['public_key'] as String,
  );

  /// Of the private key, with `/` on every platform.
  final String path;
  final String kind;
  final String fingerprint;
  final String comment;

  /// The line to add to a server.
  final String publicKey;

  String get name => path.substring(path.lastIndexOf('/') + 1);
}

/// A GPG key to sign with, as in the core's `GpgKey`.
class GpgKey {
  const GpgKey({required this.id, required this.user});

  factory GpgKey.fromJson(Map<String, dynamic> json) =>
      GpgKey(id: json['id'] as String, user: json['user'] as String);

  /// Its fingerprint.
  final String id;

  /// Usually `Name <email>`.
  final String user;
}

/// How commits and tags are signed, as in the core's `SigningSettings`.
class SigningSettings {
  const SigningSettings({
    required this.commits,
    required this.tags,
    required this.format,
    required this.key,
  });

  factory SigningSettings.fromJson(Map<String, dynamic> json) =>
      SigningSettings(
        commits: json['commits'] as bool,
        tags: json['tags'] as bool,
        format: json['format'] as String,
        key: json['key'] as String?,
      );

  static const openpgp = 'openpgp';
  static const ssh = 'ssh';

  final bool commits;
  final bool tags;

  /// [openpgp], [ssh], or something Branchi can't sign with.
  final String format;

  /// For GPG an id, or null for the key of the commit's email; for SSH a
  /// file.
  final String? key;

  Map<String, dynamic> toJson() => {
    'commits': commits,
    'tags': tags,
    'format': format,
    'key': key,
  };
}

/// A host with a key of its own, as in the core's `HostKey`.
class SshHostKey {
  const SshHostKey({required this.host, required this.path});

  factory SshHostKey.fromJson(Map<String, dynamic> json) => SshHostKey(
    host: json['host'] as String,
    path: json['path'] as String,
  );

  final String host;
  final String path;
}

/// The key a repository uses for SSH, as in the core's `RepoSshKey`.
class RepoSshKey {
  const RepoSshKey({this.path, this.command, required this.hasSshRemote});

  factory RepoSshKey.fromJson(Map<String, dynamic> json) => RepoSshKey(
    path: json['path'] as String?,
    command: json['command'] as String?,
    hasSshRemote: json['has_ssh_remote'] as bool,
  );

  /// Its own key, if it has one.
  final String? path;

  /// A `core.sshCommand` that does more than choose a key.
  final String? command;
  final bool hasSshRemote;

  /// Whether there is anything to choose.
  bool get isShown => hasSshRemote || path != null || command != null;
}
