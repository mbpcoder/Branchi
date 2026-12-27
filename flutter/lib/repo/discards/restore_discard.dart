import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../git_ffi.dart';
import 'discards.dart';

/// Puts discarded [files] back, all when null, and says so. Asks first when
/// that would replace newer changes. True if they were restored.
///
/// [context] has to outlive the view that this was started from, so better
/// be the navigator's.
Future<bool> restoreDiscard(
  BuildContext context,
  String repo,
  String id, {
  List<String>? files,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  void say(String message) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  try {
    final conflicts =
        await DiscardActions.restore(repo, id, files: files, overwrite: false);
    if (conflicts.isNotEmpty) {
      if (!context.mounted || !await confirmReplace(context, conflicts)) {
        return false;
      }
      await DiscardActions.restore(repo, id, files: files, overwrite: true);
    }
    say(translate('discards_restored'));
    return true;
  } on GitFfiException catch (e) {
    say(e.message);
    return false;
  }
}

/// Asks whether to replace [files], which have changed since the discard.
@visibleForTesting
Future<bool> confirmReplace(BuildContext context, List<String> files) async {
  const shown = 8;
  final more = files.length - shown;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) {
      final b = context.branchi;
      return AlertDialog(
        title: Text(translate('discards_replace_title')),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(translate('discards_replace_changed')),
              const SizedBox(height: 8),
              for (final file in files.take(shown))
                Text(
                  file,
                  textDirection: TextDirection.ltr,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: b.mono(fontSize: 12, color: b.fg),
                ),
              if (more > 0)
                Text(translate('discards_more').replaceAll('{count}', '$more')),
              const SizedBox(height: 8),
              Text(translate('discards_replace_saved')),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(translate('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(translate('discards_replace')),
          ),
        ],
      );
    },
  );
  return confirmed ?? false;
}

/// Says that changes were discarded, with a button to undo it.
void showDiscarded(
  ScaffoldMessengerState messenger, {
  required int files,
  required VoidCallback onUndo,
}) {
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      duration: const Duration(seconds: 10),
      // With an action it would stay until closed.
      persist: false,
      content: Text(
        translate('discards_done').replaceAll('{count}', '$files'),
      ),
      action: SnackBarAction(
        label: translate('discards_undo'),
        onPressed: onUndo,
      ),
    ));
}
