import 'dart:isolate';

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'confirm_dialog.dart';
import 'git_actions.dart';
import 'git_ffi.dart';
import 'hooks/hook_failure.dart';
import 'merge.dart';
import 'models.dart';

/// What force pushing a branch would do, as far as known from the last fetch.
class ForcePushPreview {
  ForcePushPreview.fromJson(Map<String, dynamic> json)
      : remote = json['remote'] as String,
        tracking = json['tracking'] as String,
        lease = json['lease'] as String,
        dropped = json['dropped'] as int,
        added = json['added'] as int,
        isDefault = json['is_default'] as bool;

  /// It goes to the branch of the same name on this remote...
  final String remote;

  /// ...which is stored here as this, e.g. `origin/main`.
  final String tracking;

  /// The commit it's on; only this one is replaced.
  final String lease;

  /// Commits only the server's branch has, and only the local one.
  final int dropped;
  final int added;

  /// Whether it's the remote's default branch.
  final bool isDefault;
}

/// Force pushing (`git push --force-with-lease`), backed by
/// `core/src/force_push.rs`.
class ForcePushActions {
  ForcePushActions._();

  /// Throws a [GitFfiException] when it can't be force pushed.
  static Future<ForcePushPreview> preview(String repo, String branch) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError('The core library is missing.');
    return ForcePushPreview.fromJson(
      await Isolate.run(() => ffi.forcePushPreview(repo, branch)),
    );
  }

  /// Replaces [branch] on the server, only if it's still as in [preview].
  static Future<GitActionResult> run(
    String repo,
    String branch,
    ForcePushPreview preview, {
    bool skipHooks = false,
  }) {
    final lease = preview.lease;
    return GitActions.run('force push $branch to ${preview.remote}', (ffi) {
      ffi.forcePush(repo, branch, lease, skipHooks: skipHooks);
      return null;
    });
  }
}

/// Force pushes local [branch] after confirming. Null when cancelled, or when
/// a hook refused it.
Future<GitActionResult?> forcePush(
  BuildContext context,
  String repo,
  String branch,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final ForcePushPreview preview;
  try {
    preview = await ForcePushActions.preview(repo, branch);
  } catch (error) {
    return GitActionResult.failure('$error');
  }
  if (!context.mounted) return null;
  String t(String key) => _fill(key, branch, preview);

  final confirmed = await confirmDanger(
    context,
    title: t(preview.isDefault ? 'force_push_title_default' : 'force_push_title'),
    body: [
      if (preview.isDefault) t('force_push_default_warning'),
      t(preview.dropped == 0 ? 'force_push_body_none' : 'force_push_body'),
      t('force_push_lease'),
    ].join('\n\n'),
    action: t(preview.isDefault ? 'force_push_anyway' : 'force_push_action'),
  );
  if (!confirmed || !context.mounted) return null;
  final result = await runWithHooks(
    context,
    (skipHooks) => ForcePushActions.run(
      repo,
      branch,
      preview,
      skipHooks: skipHooks,
    ),
  );
  if (result != null && result.isSuccess) {
    messenger?.showSnackBar(SnackBar(content: Text(t('force_push_done'))));
  }
  return result;
}

enum _Next { fetch, pull, merge, force }

/// Shows why the server refused an ordinary push of [branch] to its upstream
/// and what to do about it: first of all getting its commits, else a force
/// push. Returns what failed in doing so, null if nothing did.
Future<GitActionResult?> showPushRejected(
  BuildContext context,
  String repo,
  BranchEntry branch,
  GitActionResult result, {
  VoidCallback? onChanged,
  VoidCallback? onConflicts,
}) async {
  var fetchFirst = result.rejected == PushRejected.fetchFirst;
  while (true) {
    final ForcePushPreview preview;
    try {
      preview = await ForcePushActions.preview(repo, branch.name);
    } catch (_) {
      return result;
    }
    if (!context.mounted) return null;

    final _Next? first;
    if (fetchFirst) {
      first = _Next.fetch;
    } else if (preview.added == 0 &&
        // Pulling takes from the upstream, which can be another branch.
        preview.tracking == branch.remoteCounterpart) {
      first = _Next.pull;
    } else {
      // Only the checked-out branch can be merged into.
      first = branch.isHead ? _Next.merge : null;
    }
    final next = await showDialog<_Next>(
      context: context,
      builder: (_) => _RejectedDialog(
        branch: branch.name,
        preview: preview,
        first: first,
      ),
    );
    if (next == null || !context.mounted) return null;

    final GitActionResult? done;
    switch (next) {
      case _Next.fetch:
        done = await GitActions.fetch(repo);
        onChanged?.call();
        if (done.isSuccess && context.mounted) {
          // Now it's known what is there.
          fetchFirst = false;
          continue;
        }
      case _Next.pull:
        done = await GitActions.updateBranch(repo, branch.name, isRemote: false);
        onChanged?.call();
      case _Next.merge:
        final outcome = await showMergeDialog(
          context,
          repo: repo,
          source: preview.tracking,
        );
        if (outcome == null) return null;
        onChanged?.call();
        if (outcome.result == 'conflicts') onConflicts?.call();
        return null;
      case _Next.force:
        done = await forcePush(context, repo, branch.name);
        if (done != null) onChanged?.call();
    }
    return done == null || done.isSuccess ? null : done;
  }
}

class _RejectedDialog extends StatelessWidget {
  const _RejectedDialog({
    required this.branch,
    required this.preview,
    required this.first,
  });

  final String branch;
  final ForcePushPreview preview;

  /// The suggested way out, if there is one.
  final _Next? first;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    String t(String key) => _fill(key, branch, preview);
    final first = this.first;
    final fetchFirst = first == _Next.fetch;

    return AlertDialog(
      title: Text(t('push_rejected_title')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Text(
          fetchFirst
              ? t('push_rejected_fetch')
              : [
                  t(first == _Next.pull
                      ? 'push_rejected_behind'
                      : 'push_rejected_diverged'),
                  t('push_rejected_force_hint'),
                ].join('\n\n'),
        ),
      ),
      actions: [
        // Commits that were never seen aren't to be dropped.
        if (!fetchFirst)
          TextButton(
            style: TextButton.styleFrom(foregroundColor: b.del),
            onPressed: () => Navigator.pop(context, _Next.force),
            child: Text(t('force_push')),
          ),
        TextButton(
          autofocus: first == null,
          onPressed: () => Navigator.pop(context),
          child: Text(t('cancel')),
        ),
        if (first != null)
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, first),
            child: Text(t(switch (first) {
              _Next.fetch => 'fetch',
              _Next.pull => 'pull',
              _ => 'push_rejected_merge',
            })),
          ),
      ],
    );
  }
}

String _fill(String key, String branch, ForcePushPreview preview) =>
    translate(key)
        .replaceAll('{n}', '${preview.dropped}')
        .replaceAll('{remote}', preview.remote)
        .replaceAll('{branch}', branch);
