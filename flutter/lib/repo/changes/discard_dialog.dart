import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../models.dart';

/// Asks before discarding the unstaged changes of [entries]. Returns the
/// paths to discard, or null when cancelled.
///
/// New files would be deleted for good, so they are left out unless the
/// user ticks them.
Future<List<String>?> showDiscardDialog(
  BuildContext context,
  List<StatusEntry> entries,
) {
  bool isNew(StatusEntry e) => e.unstaged == FileChangeStatus.new_;
  final newCount = entries.where(isNew).length;
  final changedCount = entries.length - newCount;
  var deleteNew = false;

  return showDialog<List<String>>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(translate('changes_discard_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(translate('changes_discard_changed')
                .replaceAll('{count}', '$changedCount')),
            if (newCount > 0)
              CheckboxListTile(
                value: deleteNew,
                onChanged: (v) => setState(() => deleteNew = v ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                title: Text(translate('changes_discard_new')
                    .replaceAll('{count}', '$newCount')),
              ),
            const SizedBox(height: 8),
            Text(translate('changes_discard_warning')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(translate('cancel')),
          ),
          FilledButton(
            onPressed: changedCount == 0 && !deleteNew
                ? null
                : () => Navigator.of(context).pop([
                      for (final e in entries)
                        if (deleteNew || !isNew(e)) e.path,
                    ]),
            child: Text(translate('changes_discard_confirm')),
          ),
        ],
      ),
    ),
  );
}
