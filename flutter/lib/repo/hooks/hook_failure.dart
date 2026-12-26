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

/// Runs [action], which commits. When a git hook refuses it or it can't be
/// signed, shows why and offers to run it again without. Null when the user
/// left it at that.
Future<GitActionResult?> runCommit(
  BuildContext context,
  Future<GitActionResult> Function(bool skipHooks, bool unsigned) action,
) async {
  var skipHooks = false;
  var unsigned = false;
  while (true) {
    final result = await action(skipHooks, unsigned);
    final hook = result.hook;
    final signing = result.signing;
    if (hook != null && !skipHooks) {
      if (!context.mounted || !await showHookFailure(context, hook)) {
        return null;
      }
      skipHooks = true;
    } else if (signing != null && !unsigned) {
      if (!context.mounted || !await showSigningFailure(context, signing)) {
        return null;
      }
      unsigned = true;
    } else {
      return result;
    }
  }
}

/// Like [runCommit], for an [action] that throws a [GitFfiException]. It is
/// given what failed when it runs again, to go on unsigned.
Future<T?> runSigned<T extends Object>(
  BuildContext context,
  Future<T> Function(SigningFailure? failed) action,
) async {
  try {
    return await action(null);
  } on GitFfiException catch (e) {
    final signing = e.signing;
    if (signing == null) rethrow;
    if (!context.mounted || !await showSigningFailure(context, signing)) {
      return null;
    }
    return action(signing);
  }
}

/// Shows why [hook] refused something; true to go on without hooks.
Future<bool> showHookFailure(BuildContext context, HookFailure hook) =>
    _showFailure(
      context,
      title: translate('hook_failed_title').replaceAll('{hook}', hook.name),
      output: hook.output,
      skip: translate('hook_skip'),
    );

/// Shows why something couldn't be signed; true to go on without.
Future<bool> showSigningFailure(BuildContext context, SigningFailure failure) =>
    _showFailure(
      context,
      title: translate('signing_failed_title'),
      output: failure.output,
      skip: translate('signing_skip'),
    );

Future<bool> _showFailure(
  BuildContext context, {
  required String title,
  required String output,
  required String skip,
}) async {
  final goOn = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      final b = dialogContext.branchi;
      return AlertDialog(
        title: Text(title),
        content: Container(
          width: 560,
          constraints: const BoxConstraints(maxHeight: 360),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            border: Border.all(color: b.line),
            borderRadius: BorderRadius.circular(8),
          ),
          child: output.isEmpty
              ? Text(
                  translate('hook_failed_no_output'),
                  style: TextStyle(color: b.muted),
                )
              : SingleChildScrollView(
                  // What went wrong is usually at the end.
                  reverse: true,
                  child: SelectableText(
                    output,
                    textDirection: TextDirection.ltr,
                    style: b.mono(fontSize: 12, color: b.fg),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(skip),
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
  return goOn ?? false;
}
