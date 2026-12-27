import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../l10n/app_locale.dart';
import '../../settings/settings_widgets.dart';
import '../../theme/app_theme.dart';
import '../git_actions.dart';
import 'lfs.dart';

/// Chooses which files are kept in Git LFS, starting from [file] if there is
/// one. [onChanged] runs after each change: `.gitattributes` is a file too.
Future<void> showLfsDialog(
  BuildContext context, {
  required String repo,
  required VoidCallback onChanged,
  String? file,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _LfsDialog(repo: repo, onChanged: onChanged, file: file),
  );
}

class _LfsDialog extends StatefulWidget {
  const _LfsDialog({required this.repo, required this.onChanged, this.file});

  final String repo;
  final VoidCallback onChanged;
  final String? file;

  @override
  State<_LfsDialog> createState() => _LfsDialogState();
}

class _LfsDialogState extends State<_LfsDialog> {
  final _text = TextEditingController();
  List<LfsPattern>? _patterns;
  String? _error;
  String? _note;
  bool _busy = false;

  /// All files of the type of the chosen one, or only that one.
  late final List<String> _suggestions = [
    if (widget.file case final file?) ...[
      if (p.posix.extension(file).length > 1) '*${p.posix.extension(file)}',
      file,
    ],
  ];

  @override
  void initState() {
    super.initState();
    _text.text = _suggestions.firstOrNull ?? '';
    _load();
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final patterns = await LfsActions.patterns(widget.repo);
      if (mounted) setState(() => _patterns = patterns);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _run(Future<GitActionResult> action, {String? note}) async {
    setState(() {
      _busy = true;
      _error = null;
      _note = null;
    });
    final result = await action;
    widget.onChanged();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = result.error;
      if (result.isSuccess) _note = note;
    });
    if (result.isSuccess && note != null) _text.clear();
    await _load();
  }

  Future<void> _track() async {
    final pattern = _text.text.trim();
    if (_busy || pattern.isEmpty) return;
    await _run(
      LfsActions.track(widget.repo, pattern, exact: pattern == widget.file),
      note: translate('lfs_tracked'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final patterns = _patterns;
    return AlertDialog(
      title: const Text('Git LFS'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                translate('lfs_description'),
                style: TextStyle(color: b.muted, fontSize: 12),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _text,
                      autofocus: true,
                      textDirection: TextDirection.ltr,
                      decoration: InputDecoration(
                        hintText: '*.psd',
                        labelText: translate('lfs_pattern'),
                      ),
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) => _track(),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: _busy || _text.text.trim().isEmpty
                        ? null
                        : _track,
                    child: Text(translate('lfs_track')),
                  ),
                ],
              ),
              if (_suggestions.length > 1) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final suggestion in _suggestions)
                      ActionChip(
                        label: Text(
                          suggestion,
                          textDirection: TextDirection.ltr,
                        ),
                        onPressed: () =>
                            setState(() => _text.text = suggestion),
                      ),
                  ],
                ),
              ],
              if (_error != null || _note != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: SelectableText(
                    _error ?? _note!,
                    style: TextStyle(
                      color: _error != null ? b.del : b.muted,
                      fontSize: 12,
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              if (patterns != null && patterns.isEmpty)
                Text(
                  translate('lfs_empty'),
                  style: TextStyle(color: b.muted),
                )
              else if (patterns != null)
                HairlineList(
                  children: [for (final pattern in patterns) _row(b, pattern)],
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

  Widget _row(BranchiColors b, LfsPattern pattern) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              pattern.pattern,
              textDirection: TextDirection.ltr,
              style: b.mono(fontSize: 13, color: b.fg),
            ),
            // Only for that folder.
            if (pattern.file != '.gitattributes')
              Text(
                pattern.file,
                textDirection: TextDirection.ltr,
                style: TextStyle(color: b.muted, fontSize: 12),
              ),
          ],
        ),
      ),
      IconButton(
        icon: const Icon(Icons.delete_outline),
        tooltip: translate('remove'),
        onPressed: _busy
            ? null
            : () => _run(LfsActions.untrack(widget.repo, pattern)),
      ),
    ],
  );
}
