import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import 'confirm_dialog.dart';
import 'force_push.dart';
import 'git_actions.dart';
import 'hooks/hook_failure.dart';
import 'models.dart';

/// The remote to push to: the only one, or the one the user picks. With
/// [alwaysAsk] the only one is shown to pick too. Null when cancelled or
/// when there is none, which is shown.
Future<String?> chooseRemote(
  BuildContext context,
  String repo, {
  bool alwaysAsk = false,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  void show(String text) =>
      messenger?.showSnackBar(SnackBar(content: Text(text)));

  final List<RemoteEntry> remotes;
  try {
    remotes = await GitActions.remotes(repo);
  } catch (error) {
    show('$error');
    return null;
  }
  if (remotes.isEmpty) {
    show(translate('choose_remote_none'));
    return null;
  }
  if (remotes.length == 1 && !alwaysAsk) return remotes.single.name;
  if (!context.mounted) return null;
  return showDialog<String>(
    context: context,
    builder: (dialogContext) => SimpleDialog(
      title: Text(translate('choose_remote_title')),
      children: [
        for (final remote in remotes)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, remote.name),
            child: ListTile(
              dense: true,
              title: Text(remote.name),
              subtitle: Text(
                proxyDisplayUrl(remote.url),
                textDirection: TextDirection.ltr,
              ),
            ),
          ),
      ],
    ),
  );
}

/// Pushes [branch] with [push], first asking for a remote when it's new
/// and has to be published, or always with [chooseTarget]. A branch is
/// pushed under its own name, so when it tracks one of another name (it was
/// renamed, or started from `origin/main`) that is explained first. Null
/// when cancelled, or when a hook refused it. When the upstream has other
/// commits it offers ways out ([showPushRejected]), calling [onChanged] and
/// [onConflicts] for what they did.
Future<GitActionResult?> pushBranch(
  BuildContext context,
  String repo,
  BranchEntry? branch,
  Future<GitActionResult> Function(String? remote, bool skipHooks) push, {
  bool chooseTarget = false,
  VoidCallback? onChanged,
  VoidCallback? onConflicts,
}) async {
  String? remote;
  if (chooseTarget || (branch != null && !branch.hasUpstream)) {
    remote = await chooseRemote(context, repo, alwaysAsk: chooseTarget);
    if (remote == null || !context.mounted) return null;
  } else if (branch case BranchEntry(:final name, :final upstreamBranch?)
      when upstreamBranch != name) {
    final confirmed = await confirmAction(
      context,
      title: translate('push_own_name_title').replaceAll('{branch}', name),
      body: translate('push_own_name_body')
          .replaceAll('{branch}', name)
          .replaceAll('{upstream}', branch.remoteCounterpart ?? upstreamBranch),
      action: translate('bs_push'),
    );
    if (!confirmed || !context.mounted) return null;
  }
  final result =
      await runWithHooks(context, (skipHooks) => push(remote, skipHooks));
  if (result?.rejected == null ||
      branch == null ||
      remote != null ||
      !context.mounted) {
    return result;
  }
  return showPushRejected(
    context,
    repo,
    branch,
    result!,
    onChanged: onChanged,
    onConflicts: onConflicts,
  );
}
