import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';

/// Asks before something that can't be undone, with a red [action] button.
Future<bool> confirmDanger(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
}) =>
    _confirm(context, title: title, body: body, action: action, danger: true);

/// Asks before something harmless that needs explaining first.
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
}) =>
    _confirm(context, title: title, body: body, action: action, danger: false);

Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
  required bool danger,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Text(body),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          style: danger
              ? FilledButton.styleFrom(
                  backgroundColor: dialogContext.branchi.del,
                  foregroundColor: Colors.white,
                )
              : null,
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(action),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Asks for the name of a new branch, or with another [action] a branch's
/// new name; null when cancelled. [note] is shown below the field.
Future<String?> askBranchName(
  BuildContext context, {
  required String title,
  String suggested = '',
  String? note,
  String? action,
}) {
  final controller = TextEditingController(text: suggested);
  return showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        decoration: InputDecoration(
          labelText: translate('bs_new_branch_name'),
          helperText: note,
          helperMaxLines: 4,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: () {
            final name = controller.text.trim();
            if (name.isNotEmpty) Navigator.pop(dialogContext, name);
          },
          child: Text(action ?? translate('bs_create')),
        ),
      ],
    ),
  );
}
