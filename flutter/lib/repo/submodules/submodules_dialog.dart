import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../settings/settings_widgets.dart';
import '../../theme/app_theme.dart';
import '../confirm_dialog.dart';
import '../git_actions.dart';
import '../models.dart';
import 'submodules.dart';

/// Lists the repository's submodules, to clone, update, add, edit and remove
/// them. [onOpen] opens one in its own tab; [onChanged] runs after each
/// change.
Future<void> showSubmodulesDialog(
  BuildContext context, {
  required String repo,
  required ValueChanged<String> onOpen,
  required VoidCallback onChanged,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _SubmodulesDialog(
      repo: repo,
      onOpen: onOpen,
      onChanged: onChanged,
    ),
  );
}

class _SubmodulesDialog extends StatefulWidget {
  const _SubmodulesDialog({
    required this.repo,
    required this.onOpen,
    required this.onChanged,
  });

  final String repo;
  final ValueChanged<String> onOpen;
  final VoidCallback onChanged;

  @override
  State<_SubmodulesDialog> createState() => _SubmodulesDialogState();
}

class _SubmodulesDialogState extends State<_SubmodulesDialog> {
  List<Submodule>? _submodules;
  String? _error;
  String? _note;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final submodules = await SubmoduleActions.list(widget.repo);
      if (mounted) setState(() => _submodules = submodules);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  /// Runs one action at a time; [note] is shown when it worked.
  Future<void> _run(
    Future<GitActionResult> Function() action, {
    String? note,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _note = null;
    });
    final result = await action();
    widget.onChanged();
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result.isSuccess) {
        _note = note;
      } else {
        _error = result.error;
      }
    });
  }

  Future<void> _add() async {
    final form = await showDialog<_FormResult>(
      context: context,
      builder: (_) => const _SubmoduleForm(),
    );
    if (form == null) return;
    await _run(
      () => SubmoduleActions.add(
        widget.repo,
        url: form.url,
        path: form.path,
        branch: form.branch,
      ),
      note: translate('submodule_staged'),
    );
  }

  Future<void> _edit(Submodule submodule) async {
    final form = await showDialog<_FormResult>(
      context: context,
      builder: (_) => _SubmoduleForm(existing: submodule),
    );
    if (form == null) return;
    await _run(
      () => SubmoduleActions.edit(
        widget.repo,
        submodule.name,
        url: form.url,
        branch: form.branch,
      ),
    );
  }

  Future<void> _remove(Submodule submodule) async {
    final body = [
      translate('submodule_remove_body').replaceAll('{path}', submodule.path),
      if (submodule.hasLocalWork)
        translate('submodule_remove_local')
            .replaceAll('{files}', '${submodule.changedFiles}')
            .replaceAll('{commits}', '${submodule.unpushedCommits}')
            .replaceAll('{stashes}', '${submodule.stashes}'),
    ].join('\n\n');
    final confirmed = await confirmDanger(
      context,
      title: translate('submodule_remove'),
      body: body,
      action: translate('remove'),
    );
    if (!confirmed) return;
    await _run(
      () => SubmoduleActions.remove(
        widget.repo,
        submodule.name,
        force: submodule.hasLocalWork,
      ),
      note: translate('submodule_staged'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final submodules = _submodules;
    return AlertDialog(
      title: Text(translate('submodules')),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error != null || _note != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: SelectableText(
                    _error ?? _note!,
                    style: TextStyle(
                      color: _error != null ? b.del : b.muted,
                      fontSize: 12,
                    ),
                  ),
                ),
              if (submodules != null) ...[
                Row(
                  children: [
                    if (_busy)
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    const Spacer(),
                    if (submodules.isNotEmpty)
                      Tooltip(
                        message: translate('submodule_update_hint'),
                        child: TextButton.icon(
                          onPressed: _busy
                              ? null
                              : () => _run(
                                    () => SubmoduleActions.update(widget.repo),
                                  ),
                          icon: const Icon(Icons.download, size: 14),
                          label: Text(translate('submodule_update_all')),
                        ),
                      ),
                    TextButton.icon(
                      onPressed: _busy ? null : _add,
                      icon: const Icon(Icons.add, size: 14),
                      label: Text(translate('submodule_add')),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (submodules.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      translate('submodules_empty'),
                      style: TextStyle(color: b.muted),
                    ),
                  )
                else
                  HairlineList(
                    children: [for (final s in submodules) _row(b, s)],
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

  static String _short(String? id) =>
      id == null ? '–' : id.substring(0, id.length < 7 ? id.length : 7);

  Widget _row(BranchiColors b, Submodule submodule) {
    final cloned = submodule.state != SubmoduleState.notCloned;
    final state = switch (submodule.state) {
      SubmoduleState.notCloned => translate('submodule_not_cloned'),
      SubmoduleState.moved => translate('submodule_moved')
          .replaceAll('{current}', _short(submodule.currentId))
          .replaceAll('{wanted}', _short(submodule.commitId)),
      SubmoduleState.current => null,
    };
    final warnings = [
      ?state,
      if (submodule.changedFiles > 0)
        translate('worktree_changes')
            .replaceAll('{count}', '${submodule.changedFiles}'),
      if (submodule.urlChanged) translate('submodule_url_changed'),
    ];
    final details = [
      if (submodule.url != null) proxyDisplayUrl(submodule.url!),
      ?submodule.branch,
      if (submodule.state == SubmoduleState.current)
        _short(submodule.commitId),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  submodule.path,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 2),
                Text(
                  details.join(' · '),
                  textDirection: TextDirection.ltr,
                  overflow: TextOverflow.ellipsis,
                  style: b.mono(fontSize: 12, color: b.muted),
                ),
                if (warnings.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    warnings.join(' · '),
                    style: TextStyle(color: b.mod, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
          if (submodule.state != SubmoduleState.current &&
              submodule.commitId != null)
            IconButton(
              icon: const Icon(Icons.download),
              tooltip: translate('submodule_update_hint'),
              onPressed: _busy
                  ? null
                  : () => _run(
                        () =>
                            SubmoduleActions.update(widget.repo, submodule.name),
                      ),
            ),
          if (submodule.urlChanged)
            IconButton(
              icon: const Icon(Icons.sync),
              tooltip: translate('submodule_sync'),
              onPressed: _busy
                  ? null
                  : () => _run(
                        () =>
                            SubmoduleActions.sync(widget.repo, submodule.name),
                      ),
            ),
          if (cloned)
            IconButton(
              icon: const Icon(Icons.open_in_new),
              tooltip: translate('worktree_open_after'),
              onPressed: _busy
                  ? null
                  : () {
                      Navigator.of(context).pop();
                      widget.onOpen(submodule.folder);
                    },
            ),
          if (submodule.url != null)
            IconButton(
              icon: const Icon(Icons.edit_outlined),
              tooltip: translate('submodule_edit'),
              onPressed: _busy ? null : () => _edit(submodule),
            ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: translate('submodule_remove'),
            onPressed: _busy ? null : () => _remove(submodule),
          ),
        ],
      ),
    );
  }
}

typedef _FormResult = ({String url, String path, String branch});

/// Asks for a new submodule, or for changes to [existing].
class _SubmoduleForm extends StatefulWidget {
  const _SubmoduleForm({this.existing});

  final Submodule? existing;

  @override
  State<_SubmoduleForm> createState() => _SubmoduleFormState();
}

class _SubmoduleFormState extends State<_SubmoduleForm> {
  final _formKey = GlobalKey<FormState>();
  late final _url = TextEditingController(text: widget.existing?.url);
  late final _path = TextEditingController(text: widget.existing?.path);
  late final _branch = TextEditingController(text: widget.existing?.branch);

  /// The folder follows the address until it's edited.
  late bool _pathEdited = widget.existing != null;

  @override
  void dispose() {
    _url.dispose();
    _path.dispose();
    _branch.dispose();
    super.dispose();
  }

  void _submit() {
    if (_formKey.currentState?.validate() != true) return;
    Navigator.pop<_FormResult>(context, (
      url: _url.text.trim(),
      path: _path.text.trim(),
      branch: _branch.text.trim(),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.existing != null;
    Widget field(
      TextEditingController controller,
      String label, {
      bool enabled = true,
      bool required = true,
      bool autofocus = false,
      ValueChanged<String>? onChanged,
    }) =>
        TextFormField(
          controller: controller,
          enabled: enabled,
          autofocus: autofocus,
          textDirection: TextDirection.ltr,
          decoration: InputDecoration(labelText: translate(label)),
          onChanged: onChanged,
          onFieldSubmitted: (_) => _submit(),
          validator: (value) => required && (value ?? '').trim().isEmpty
              ? translate('submodule_required')
              : null,
        );
    return AlertDialog(
      title: Text(translate(isEdit ? 'submodule_edit' : 'submodule_add')),
      content: SizedBox(
        width: 420,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              field(
                _url,
                'submodule_url',
                autofocus: true,
                onChanged: (url) {
                  if (!_pathEdited) _path.text = suggestSubmoduleFolder(url);
                },
              ),
              field(
                _path,
                'submodule_path',
                enabled: !isEdit,
                onChanged: (_) => _pathEdited = true,
              ),
              field(_branch, 'submodule_branch', required: false),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(translate(isEdit ? 'save' : 'add')),
        ),
      ],
    );
  }
}
