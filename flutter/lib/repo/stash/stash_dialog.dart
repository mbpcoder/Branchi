import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../models.dart';
import 'stash.dart';

/// Asks what to stash of [status]; [ticked] are the files ticked in
/// Changes. Null when cancelled.
Future<StashRequest?> showStashDialog(
  BuildContext context, {
  required List<StatusEntry> status,
  required Set<String> ticked,
}) =>
    showDialog<StashRequest>(
      context: context,
      builder: (_) => _StashDialog(status: status, ticked: ticked),
    );

class _StashDialog extends StatefulWidget {
  const _StashDialog({required this.status, required this.ticked});

  final List<StatusEntry> status;
  final Set<String> ticked;

  @override
  State<_StashDialog> createState() => _StashDialogState();
}

class _StashDialogState extends State<_StashDialog> {
  final _message = TextEditingController();
  bool _onlyTicked = false;
  bool _includeNew = true;
  bool _keepStaged = false;

  static bool _isNew(StatusEntry e) =>
      e.staged == null && e.unstaged == FileChangeStatus.new_;

  @override
  void dispose() {
    _message.dispose();
    super.dispose();
  }

  List<StatusEntry> get _picked => [
        for (final e in widget.status)
          if (!_onlyTicked || widget.ticked.contains(e.path)) e,
      ];

  @override
  Widget build(BuildContext context) {
    final newCount = _picked.where(_isNew).length;
    final count = _picked.length - (_includeNew ? 0 : newCount);
    final tickedCount =
        widget.status.where((e) => widget.ticked.contains(e.path)).length;

    void submit() => Navigator.of(context).pop(
          StashRequest(
            message: _message.text.trim(),
            paths: _onlyTicked ? [for (final e in _picked) e.path] : null,
            includeNew: _includeNew,
            keepStaged: _keepStaged,
          ),
        );

    Widget option(String label, bool value, ValueChanged<bool> onChanged) =>
        CheckboxListTile(
          value: value,
          onChanged: (v) => setState(() => onChanged(v ?? false)),
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: EdgeInsets.zero,
          title: Text(label),
        );

    return AlertDialog(
      title: Text(translate('stash_title')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _message,
              autofocus: true,
              decoration:
                  InputDecoration(hintText: translate('stash_message')),
              onSubmitted: (_) {
                if (count > 0) submit();
              },
            ),
            const SizedBox(height: 10),
            if (tickedCount > 0 && tickedCount < widget.status.length)
              option(
                translate('stash_only_ticked')
                    .replaceAll('{count}', '$tickedCount'),
                _onlyTicked,
                (v) => _onlyTicked = v,
              ),
            if (widget.status.any(_isNew))
              option(
                translate('stash_include_new')
                    .replaceAll('{count}', '$newCount'),
                _includeNew,
                (v) => _includeNew = v,
              ),
            if (widget.status.any((e) => e.isStaged))
              option(
                translate('stash_keep_staged'),
                _keepStaged,
                (v) => _keepStaged = v,
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: count == 0 ? null : submit,
          child: Text(
            translate('stash_confirm').replaceAll('{count}', '$count'),
          ),
        ),
      ],
    );
  }
}
