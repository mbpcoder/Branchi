import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../settings/settings_widgets.dart';
import '../../theme/app_theme.dart';
import '../confirm_dialog.dart';
import '../git_actions.dart';
import 'hooks.dart';

/// Lists the repository's git hooks, to add, edit, turn off and delete them.
/// [onChanged] runs after each change: the hooks may be tracked files.
Future<void> showHooksDialog(
  BuildContext context, {
  required String repo,
  required VoidCallback onChanged,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _HooksDialog(repo: repo, onChanged: onChanged),
  );
}

class _HooksDialog extends StatefulWidget {
  const _HooksDialog({required this.repo, required this.onChanged});

  final String repo;
  final VoidCallback onChanged;

  @override
  State<_HooksDialog> createState() => _HooksDialogState();
}

class _HooksDialogState extends State<_HooksDialog> {
  GitHooks? _hooks;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final hooks = await HookActions.list(widget.repo);
      if (mounted) setState(() => _hooks = hooks);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _run(Future<GitActionResult> action) async {
    final result = await action;
    widget.onChanged();
    if (!mounted) return;
    setState(() => _error = result.error);
    await _load();
  }

  /// Opens [hook] in the editor, or a new one with [isNew].
  Future<void> _edit(GitHook hook, {bool isNew = false}) async {
    var text = '#!/bin/sh\n\n';
    if (!isNew) {
      try {
        text = await HookActions.read(widget.repo, hook.name);
      } catch (e) {
        if (mounted) setState(() => _error = '$e');
        return;
      }
    }
    if (!mounted) return;
    final saved = await showDialog<bool>(
      context: context,
      // A click outside would lose the text.
      barrierDismissible: false,
      builder: (_) => _HookEditor(repo: widget.repo, hook: hook, text: text),
    );
    if (saved != true) return;
    widget.onChanged();
    if (!mounted) return;
    setState(() => _error = null);
    await _load();
  }

  Future<void> _delete(GitHook hook) async {
    final confirmed = await confirmDanger(
      context,
      title: translate('hook_delete'),
      body: translate('hook_delete_body')
          .replaceAll('{hook}', hook.name)
          .replaceAll('{path}', _hooks!.folder),
      action: translate('remove'),
    );
    if (confirmed) await _run(HookActions.delete(widget.repo, hook.name));
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final hooks = _hooks;
    return AlertDialog(
      title: Text(translate('hooks')),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: SelectableText(
                    _error!,
                    style: TextStyle(color: b.del, fontSize: 12),
                  ),
                ),
              if (hooks != null) ...[
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SelectableText(
                            hooks.folder,
                            textDirection: TextDirection.ltr,
                            style: b.mono(fontSize: 12, color: b.muted),
                          ),
                          if (hooks.customFolder)
                            Text(
                              translate('hooks_folder_custom'),
                              style: TextStyle(color: b.muted, fontSize: 12),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    _addButton(b, hooks),
                  ],
                ),
                const SizedBox(height: 12),
                if (hooks.hooks.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      translate('hooks_empty'),
                      style: TextStyle(color: b.muted),
                    ),
                  )
                else
                  HairlineList(
                    children: [for (final hook in hooks.hooks) _row(b, hook)],
                  ),
              ] else if (_error == null)
                const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(translate('close')),
        ),
      ],
    );
  }

  Widget _addButton(BranchiColors b, GitHooks hooks) => MenuAnchor(
        style: const MenuStyle(
          maximumSize: WidgetStatePropertyAll(Size(double.infinity, 360)),
        ),
        menuChildren: [
          for (final hook in hooks.available)
            MenuItemButton(
              onPressed: () => _edit(hook, isNew: true),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: _name(b, hook),
              ),
            ),
        ],
        builder: (context, menu, _) => TextButton.icon(
          onPressed: () => menu.isOpen ? menu.close() : menu.open(),
          icon: const Icon(Icons.add, size: 14),
          label: Text(translate('hook_add')),
        ),
      );

  Widget _name(BranchiColors b, GitHook hook) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(hook.name, style: b.mono(fontSize: 13, color: b.fg)),
          if (!hook.runsHere)
            Text(
              translate('hooks_terminal_only'),
              style: TextStyle(color: b.muted, fontSize: 11),
            ),
        ],
      );

  Widget _row(BranchiColors b, GitHook hook) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Expanded(child: _name(b, hook)),
            MiniSwitch(
              value: hook.enabled,
              onChanged: (enabled) =>
                  _run(HookActions.enable(widget.repo, hook.name, enabled)),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: const Icon(Icons.edit_outlined),
              tooltip: translate('hook_edit'),
              onPressed: () => _edit(hook),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: translate('hook_delete'),
              onPressed: () => _delete(hook),
            ),
          ],
        ),
      );
}

/// Edits a hook's script; pops with true when it was saved.
class _HookEditor extends StatefulWidget {
  const _HookEditor({
    required this.repo,
    required this.hook,
    required this.text,
  });

  final String repo;
  final GitHook hook;
  final String text;

  @override
  State<_HookEditor> createState() => _HookEditorState();
}

class _HookEditorState extends State<_HookEditor> {
  late final _text = TextEditingController(text: widget.text);
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final result =
        await HookActions.save(widget.repo, widget.hook.name, _text.text);
    if (!mounted) return;
    if (result.isSuccess) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _busy = false;
        _error = result.error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return AlertDialog(
      title: Text(widget.hook.name, textDirection: TextDirection.ltr),
      content: SizedBox(
        width: 640,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: TextField(
                controller: _text,
                autofocus: true,
                minLines: 14,
                maxLines: 22,
                textDirection: TextDirection.ltr,
                style: b.mono(fontSize: 12, color: b.fg),
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.all(12),
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, style: TextStyle(color: b.del, fontSize: 12)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: Text(translate('save')),
        ),
      ],
    );
  }
}
