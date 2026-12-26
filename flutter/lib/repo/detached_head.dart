import 'dart:isolate';

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'confirm_dialog.dart';
import 'git_actions.dart';
import 'git_ffi.dart';

/// Where the repository is when it's on no branch.
class DetachedHead {
  const DetachedHead({required this.commitId, this.tag, this.unsaved = 0});

  DetachedHead.fromJson(Map<String, dynamic> json)
      : commitId = json['commit_id'] as String,
        tag = json['tag'] as String?,
        unsaved = json['unsaved'] as int;

  final String commitId;

  /// A tag on that commit.
  final String? tag;

  /// Commits on no branch or tag, which leaving would lose.
  final int unsaved;

  /// The tag, or else the short commit id.
  String get name => tag ?? commitId.substring(0, 7);

  /// "Detached at v1".
  String get label => translate('detached_at').replaceAll('{name}', name);
}

/// Calls into the core about commits checked out without a branch.
class HeadActions {
  HeadActions._();

  /// Null when a branch is checked out. Throws a [GitFfiException] on
  /// failure.
  static Future<DetachedHead?> detached(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return null;
    final json = await Isolate.run(() => ffi.detachedHead(repo));
    return json == null ? null : DetachedHead.fromJson(json);
  }

  /// Checks out commit id or tag ref [rev], shown as [name], without a
  /// branch.
  static Future<GitActionResult> checkout(
    String repo,
    String rev,
    String name,
  ) =>
      GitActions.run('checkout $name', (ffi) => ffi.checkoutDetached(repo, rev));
}

/// Explains what checking out a commit or tag called [name] means, and asks
/// whether to go on.
Future<bool> confirmDetachedCheckout(BuildContext context, String name) =>
    confirmAction(
      context,
      title: translate('detached_checkout_title').replaceAll('{name}', name),
      body: translate('detached_checkout_body'),
      action: translate('detached_checkout_action'),
    );

/// Asks for a name and creates a branch at the checked-out commit. False
/// when cancelled or when it failed, which is shown.
Future<bool> _createBranchHere(
  BuildContext context,
  String repo,
  DetachedHead head, {
  required bool checkout,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final name = await askBranchName(
    context,
    title:
        translate('detached_new_branch_title').replaceAll('{name}', head.name),
  );
  if (name == null) return false;
  var result = await GitActions.createBranch(repo, name);
  if (result.isSuccess && checkout) {
    result = await GitActions.checkoutBranch(repo, name);
  }
  if (!result.isSuccess) {
    messenger?.showSnackBar(SnackBar(content: Text(result.error!)));
  }
  return result.isSuccess;
}

/// Creates a branch at the checked-out commit and switches to it.
Future<bool> continueOnNewBranch(
  BuildContext context,
  String repo,
  DetachedHead head,
) =>
    _createBranchHere(context, repo, head, checkout: true);

/// To be called before checking something out: when that would leave commits
/// behind that are on no branch or tag, warns and offers to create a branch
/// for them. False to stay.
Future<bool> leaveDetachedHead(BuildContext context, String repo) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final DetachedHead? head;
  try {
    head = await HeadActions.detached(repo);
  } on GitFfiException catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text(e.message)));
    return false;
  }
  if (head == null || head.unsaved == 0) return true;
  if (!context.mounted) return false;

  final unsaved = head.unsaved;
  final keep = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(translate('detached_leave_title')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Text(
          translate('detached_leave_body').replaceAll('{n}', '$unsaved'),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: Text(translate('cancel')),
        ),
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: dialogContext.branchi.del,
          ),
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(translate('detached_leave_action')),
        ),
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(translate('detached_create_branch')),
        ),
      ],
    ),
  );
  if (keep == null || !context.mounted) return false;
  return !keep || await _createBranchHere(context, repo, head, checkout: false);
}

/// Above the history: says that no branch is checked out, and offers to
/// create one.
class DetachedHeadBar extends StatelessWidget {
  const DetachedHeadBar({
    super.key,
    required this.head,
    required this.onNewBranch,
  });

  final DetachedHead head;
  final VoidCallback onNewBranch;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 4),
      color: b.hover,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(head.label, style: TextStyle(fontSize: 12, color: b.mod)),
          const SizedBox(height: 2),
          Text(
            translate('detached_info'),
            style: TextStyle(fontSize: 12, color: b.muted),
          ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              onPressed: onNewBranch,
              child: Text(translate('detached_new_branch')),
            ),
          ),
        ],
      ),
    );
  }
}
