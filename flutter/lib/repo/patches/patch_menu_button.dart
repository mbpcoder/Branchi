import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../../widgets/context_menu.dart';
import '../models.dart';
import 'patches.dart';

/// The button above the changed files that applies a patch, or saves the
/// changes as one.
class PatchMenuButton extends StatelessWidget {
  const PatchMenuButton({
    super.key,
    required this.status,
    required this.ticked,
    required this.onApply,
    required this.onSave,
  });

  final List<StatusEntry> status;

  /// The files ticked for the next commit; null while none can be.
  final CommitPaths? ticked;

  /// Null while something else has to be finished first.
  final VoidCallback? onApply;
  final ValueChanged<ChangesToSave> onSave;

  Future<void> _open(BuildContext context) async {
    final staged = [
      for (final e in status)
        if (e.staged != null) e.path,
    ];
    final unstaged = [
      for (final e in status)
        if (e.unstaged != null) e.path,
    ];
    final ticked = this.ticked;
    final box = context.findRenderObject()! as RenderBox;
    final action = await showContextMenu<String>(
      context,
      box.localToGlobal(box.size.bottomLeft(Offset.zero)),
      items: [
        PopupMenuItem(
          value: 'apply',
          enabled: onApply != null,
          child: Text(translate('patch_apply')),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'ticked',
          enabled: ticked != null && !ticked.isEmpty,
          child: Text(translate('patch_save_ticked')),
        ),
        PopupMenuItem(
          value: 'staged',
          enabled: staged.isNotEmpty,
          child: Text(translate('patch_save_staged')),
        ),
        PopupMenuItem(
          value: 'unstaged',
          enabled: unstaged.isNotEmpty,
          child: Text(translate('patch_save_unstaged')),
        ),
      ],
    );
    switch (action) {
      case 'apply':
        onApply!();
      case 'ticked':
        onSave((paths: ticked!, unstagedOnly: false));
      case 'staged':
        onSave((
          paths: CommitPaths(staged: staged, worktree: const []),
          unstagedOnly: false,
        ));
      case 'unstaged':
        onSave((
          paths: CommitPaths(staged: const [], worktree: unstaged),
          unstagedOnly: true,
        ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Tooltip(
      message: translate('patch_menu'),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        hoverColor: b.hover,
        onTap: () => _open(context),
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(Icons.difference_outlined, size: 16, color: b.muted),
        ),
      ),
    );
  }
}
