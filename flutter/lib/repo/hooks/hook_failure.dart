import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../git_actions.dart';
import '../git_ffi.dart';

/// Runs [action]. When a git hook refuses it, shows what the hook printed
/// and offers to run it again without hooks. Null when a hook refused it and
/// the user left it at that.
Future<GitActionResult?> runWithHooks(
  BuildContext context,
  Future<GitActionResult> Function(bool skipHooks) action,
) async {
  final result = await action(false);
  final hook = result.hook;
  if (hook == null) return result;
  if (!context.mounted || !await showHookFailure(context, hook)) return null;
  return action(true);
}

/// Shows why [hook] refused something; true to go on without hooks.
Future<bool> showHookFailure(BuildContext context, HookFailure hook) async {
  final skip = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      final b = dialogContext.branchi;
      return AlertDialog(
        title: Text(
          translate('hook_failed_title').replaceAll('{hook}', hook.name),
        ),
        content: Container(
          width: 560,
          constraints: const BoxConstraints(maxHeight: 360),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            border: Border.all(color: b.line),
            borderRadius: BorderRadius.circular(8),
          ),
          child: hook.output.isEmpty
              ? Text(
                  translate('hook_failed_no_output'),
                  style: TextStyle(color: b.muted),
                )
              : SingleChildScrollView(
                  // What went wrong is usually at the end.
                  reverse: true,
                  child: SelectableText(
                    hook.output,
                    textDirection: TextDirection.ltr,
                    style: b.mono(fontSize: 12, color: b.fg),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(translate('hook_skip')),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(translate('close')),
          ),
        ],
      );
    },
  );
  return skip ?? false;
}
