import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../models.dart';
import 'worktree.dart';

/// Asks for a branch and folder and creates the worktree. Returns its
/// folder and whether to open it, or null when cancelled.
Future<({String path, bool open})?> showNewWorktreeDialog(
  BuildContext context, {
  required String repo,
  required List<Worktree> worktrees,
  required List<BranchEntry> branches,
}) =>
    showDialog(
      context: context,
      builder: (_) => NewWorktreeDialog(
        repo: repo,
        worktrees: worktrees,
        branches: branches,
      ),
    );

class NewWorktreeDialog extends StatefulWidget {
  const NewWorktreeDialog({
    super.key,
    required this.repo,
    required this.worktrees,
    required this.branches,
  });

  final String repo;
  final List<Worktree> worktrees;
  final List<BranchEntry> branches;

  @override
  State<NewWorktreeDialog> createState() => _NewWorktreeDialogState();
}

class _NewWorktreeDialogState extends State<NewWorktreeDialog> {
  final _name = TextEditingController();
  final _folder = TextEditingController();

  /// Whether the folder was typed or picked, so it stays as it is.
  bool _folderEdited = false;
  bool _newBranch = true;
  bool _open = true;
  bool _busy = false;
  String? _error;
  late String? _start = widget.branches
      .where((b) => b.isHead && !b.isRemote)
      .map((b) => b.name)
      .firstOrNull;
  String? _existing;

  /// Local branches that aren't checked out anywhere.
  late final List<String> _free = [
    for (final b in widget.branches)
      if (!b.isRemote && widget.worktrees.every((w) => w.branch != b.name))
        b.name,
  ]..sort();

  String get _main =>
      widget.worktrees.where((w) => w.isMain).firstOrNull?.path ?? widget.repo;

  String get _branch => _newBranch ? _name.text.trim() : _existing ?? '';

  @override
  void initState() {
    super.initState();
    _suggest();
  }

  @override
  void dispose() {
    _name.dispose();
    _folder.dispose();
    super.dispose();
  }

  void _suggest() {
    if (!_folderEdited) _folder.text = suggestWorktreeFolder(_main, _branch);
  }

  Future<void> _browse() async {
    final parent = await FilePicker.platform.getDirectoryPath();
    if (parent == null || !mounted) return;
    setState(() {
      _folderEdited = true;
      _folder.text =
          p.join(parent, p.basename(suggestWorktreeFolder(_main, _branch)));
    });
  }

  Future<void> _create() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final folder = _folder.text.trim();
    final error = await WorktreeActions.add(
      widget.repo,
      folder: folder,
      branch: _branch,
      start: _newBranch ? _start : null,
    );
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop((path: folder, open: _open));
    } else {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final canCreate = !_busy &&
        _branch.isNotEmpty &&
        _folder.text.trim().isNotEmpty &&
        (!_newBranch || _start != null);

    Widget label(String key) => Padding(
          padding: const EdgeInsets.only(top: 14, bottom: 6),
          child: Text(translate(key),
              style: TextStyle(color: b.muted, fontSize: 12)),
        );
    Widget branchPicker(
      String key,
      String? value,
      Iterable<String> names,
      ValueChanged<String?> onChanged,
    ) =>
        DropdownButtonFormField<String>(
          key: ValueKey(key),
          initialValue: value,
          isExpanded: true,
          items: [
            for (final name in names)
              DropdownMenuItem(
                value: name,
                child: Text(name, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: _busy ? null : onChanged,
        );

    return AlertDialog(
      title: Text(translate('worktree_new_title')),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(
                    value: true,
                    label: Text(translate('worktree_new_branch')),
                  ),
                  ButtonSegment(
                    value: false,
                    enabled: _free.isNotEmpty,
                    label: Text(translate('worktree_existing_branch')),
                  ),
                ],
                selected: {_newBranch},
                onSelectionChanged: _busy
                    ? null
                    : (v) => setState(() {
                          _newBranch = v.single;
                          _suggest();
                        }),
              ),
              if (_newBranch) ...[
                label('bs_new_branch_name'),
                TextField(
                  controller: _name,
                  autofocus: true,
                  onChanged: (_) => setState(_suggest),
                  onSubmitted: (_) {
                    if (canCreate) _create();
                  },
                ),
                label('worktree_start_from'),
                branchPicker(
                  'start',
                  _start,
                  widget.branches.map((b) => b.name).toSet(),
                  (v) => setState(() => _start = v),
                ),
              ] else ...[
                label('worktree_branch'),
                branchPicker(
                  'existing',
                  _existing,
                  _free,
                  (v) => setState(() {
                    _existing = v;
                    _suggest();
                  }),
                ),
              ],
              label('worktree_folder'),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _folder,
                      textDirection: TextDirection.ltr,
                      style: b.mono(fontSize: 12),
                      onChanged: (_) => setState(() => _folderEdited = true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _busy ? null : _browse,
                    child: Text(translate('worktree_browse')),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                value: _open,
                onChanged: (v) => setState(() => _open = v ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                title: Text(translate('worktree_open_after')),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_error!, style: TextStyle(color: b.del)),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: canCreate ? _create : null,
          child: Text(translate('worktree_create')),
        ),
      ],
    );
  }
}
