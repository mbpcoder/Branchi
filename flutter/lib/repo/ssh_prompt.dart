import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'git_ffi.dart';

/// What ssh wants to know; names match the core's `PromptKind`.
enum SshPromptKind { passphrase, confirm, secret }

/// A question of ssh, as in the core's `Prompt`.
class SshPrompt {
  const SshPrompt({required this.kind, required this.text, this.retry = false});

  factory SshPrompt.fromJson(Map<String, dynamic> json) => SshPrompt(
    kind: SshPromptKind.values.byName(json['kind'] as String),
    text: json['text'] as String,
    retry: json['retry'] as bool,
  );

  final SshPromptKind kind;
  final String text;

  /// The last answer was wrong.
  final bool retry;
}

/// Shows the questions of ssh over whatever is on screen in [navigator].
void showSshPrompts(GlobalKey<NavigatorState> navigator) {
  final ffi = GitFfi.instanceOrNull;
  if (ffi == null) return;
  ffi.onSshPrompt((id, json) async {
    String? answer;
    try {
      final context = navigator.currentContext;
      if (context != null && context.mounted) {
        answer = await showDialog<String>(
          context: context,
          barrierDismissible: false,
          builder: (_) => SshPromptDialog(prompt: SshPrompt.fromJson(json)),
        );
      }
    } finally {
      // Always, or the connection keeps waiting.
      ffi.sshAnswer(id, answer);
    }
  });
}

/// Pops the answer, or null to cancel the connection.
class SshPromptDialog extends StatefulWidget {
  const SshPromptDialog({super.key, required this.prompt});

  final SshPrompt prompt;

  @override
  State<SshPromptDialog> createState() => _SshPromptDialogState();
}

class _SshPromptDialogState extends State<SshPromptDialog> {
  final _answer = TextEditingController();

  @override
  void dispose() {
    _answer.dispose();
    super.dispose();
  }

  bool get _isConfirm => widget.prompt.kind == SshPromptKind.confirm;

  void _submit() {
    if (!_isConfirm && _answer.text.isEmpty) return;
    Navigator.of(context).pop(_isConfirm ? 'yes' : _answer.text);
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final prompt = widget.prompt;
    return AlertDialog(
      title: Text(translate('ssh_prompt_${prompt.kind.name}')),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(
                prompt.text.trim(),
                textDirection: TextDirection.ltr,
                style: b.mono(fontSize: 12, color: b.fg),
              ),
              if (!_isConfirm) ...[
                const SizedBox(height: 16),
                TextField(
                  controller: _answer,
                  autofocus: true,
                  obscureText: true,
                  textDirection: TextDirection.ltr,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _submit(),
                ),
              ],
              if (prompt.retry) ...[
                const SizedBox(height: 8),
                Text(
                  translate('ssh_prompt_wrong'),
                  style: TextStyle(fontSize: 12, color: b.del),
                ),
              ],
              if (prompt.kind == SshPromptKind.passphrase) ...[
                const SizedBox(height: 8),
                Text(
                  translate('ssh_prompt_remembered'),
                  style: TextStyle(fontSize: 12, color: b.muted),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: _isConfirm || _answer.text.isNotEmpty ? _submit : null,
          child: Text(translate('ssh_connect')),
        ),
      ],
    );
  }
}
