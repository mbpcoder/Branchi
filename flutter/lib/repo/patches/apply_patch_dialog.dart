import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../changes/diff_view_options.dart';
import '../changes/unified_diff_view.dart';
import '../commit_list.dart' show formatCommitDate;
import '../git_ffi.dart';
import '../hooks/hook_failure.dart';
import '../merge.dart';
import '../models.dart';
import 'patches.dart';

/// Asks for a patch file, shows what is in it and applies it. Null when
/// cancelled.
Future<MergeOutcome?> pickAndApplyPatch(
  BuildContext context, {
  required String repo,
  required String? branch,
}) async {
  final picked = await FilePicker.platform.pickFiles();
  final file = picked?.files.singleOrNull?.path;
  if (file == null || !context.mounted) return null;
  return showDialog<MergeOutcome>(
    context: context,
    builder: (_) => ApplyPatchDialog(repo: repo, branch: branch, file: file),
  );
}

class ApplyPatchDialog extends StatefulWidget {
  const ApplyPatchDialog({
    super.key,
    required this.repo,
    required this.branch,
    required this.file,
  });

  final String repo;

  /// Where commits are added; null without a branch.
  final String? branch;
  final String file;

  @override
  State<ApplyPatchDialog> createState() => _ApplyPatchDialogState();
}

class _ApplyPatchDialogState extends State<ApplyPatchDialog> {
  PatchInfo? _info;
  String? _error;
  bool _asCommits = false;
  bool _busy = false;
  PatchedFile? _selected;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  Future<void> _read() async {
    try {
      final info = await PatchActions.read(widget.file);
      if (!mounted) return;
      setState(() {
        _info = info;
        _asCommits = info.hasCommits;
        _selected = info.parts.first.files.firstOrNull;
      });
    } on GitFfiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _apply() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    MergeOutcome? outcome;
    String? error;
    try {
      outcome = await runSigned(
        context,
        (failed) => PatchActions.apply(
          widget.repo,
          widget.file,
          _info!,
          asCommits: _asCommits,
          unsigned: failed != null,
        ),
      );
    } on GitFfiException catch (e) {
      error = e.message;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
    if (outcome != null) Navigator.of(context).pop(outcome);
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final info = _info;
    final error = _error;
    final height = math.max(240.0, MediaQuery.sizeOf(context).height * 0.62);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(
          translate('patch_apply_title')
              .replaceAll('{file}', p.basename(widget.file)),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        content: SizedBox(
          width: 760,
          height: info == null ? null : height,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (info != null) ...[
                if (info.hasCommits) ...[
                  _buildChoice(b),
                  const SizedBox(height: 12),
                ],
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: height * 0.35),
                  child: _buildList(b, info),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: _FileDiff(
                    key: ObjectKey(_selected),
                    file: _selected,
                  ),
                ),
              ] else if (error == null)
                const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              if (error != null) ...[
                if (info != null) const SizedBox(height: 12),
                // It can name many files.
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 80),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      error,
                      style: TextStyle(color: b.del, fontSize: 13),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: Text(translate(
              info == null && error != null ? 'close' : 'cancel',
            )),
          ),
          if (info != null)
            FilledButton(
              onPressed: _busy ? null : _apply,
              child: Text(translate('patch_apply_action')),
            ),
        ],
      ),
    );
  }

  Widget _buildChoice(BranchiColors b) => Wrap(
        spacing: 12,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(
                value: true,
                label: Text(translate('patch_as_commits')),
              ),
              ButtonSegment(
                value: false,
                label: Text(translate('patch_as_changes')),
              ),
            ],
            selected: {_asCommits},
            onSelectionChanged: _busy
                ? null
                : (value) => setState(() {
                      _asCommits = value.single;
                      _error = null;
                    }),
          ),
          Text(
            _asCommits
                ? translate('patch_as_commits_hint')
                    .replaceAll('{branch}', widget.branch ?? 'HEAD')
                : translate('patch_as_changes_hint'),
            style: TextStyle(color: b.muted, fontSize: 12),
          ),
        ],
      );

  Widget _buildList(BranchiColors b, PatchInfo info) {
    // A patch can change thousands of files, so only those shown are built.
    final rows = <Object>[
      for (final part in info.parts) ...[?part.commit, ...part.files],
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.fromBorderSide(b.hairline),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListView.builder(
          shrinkWrap: true,
          padding: const EdgeInsets.all(6),
          itemCount: rows.length,
          itemBuilder: (context, i) => switch (rows[i]) {
            final PatchCommit commit => _CommitRow(commit: commit),
            final PatchedFile file => _FileRow(
                file: file,
                selected: identical(file, _selected),
                onTap: () => setState(() => _selected = file),
              ),
            _ => const SizedBox(),
          },
        ),
      ),
    );
  }
}

/// A commit in the patch: its subject, author and date.
class _CommitRow extends StatelessWidget {
  const _CommitRow({required this.commit});

  final PatchCommit commit;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final time = commit.time;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Tooltip(
              message: commit.message,
              waitDuration: const Duration(milliseconds: 600),
              child: Text(
                commit.summary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: b.fg,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Tooltip(
              message: commit.email,
              child: Text(
                [commit.author, if (time != null) formatCommitDate(time)]
                    .join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: b.muted, fontSize: 12),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    required this.file,
    required this.selected,
    required this.onTap,
  });

  final PatchedFile file;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final entry = file.entry;
    final (letter, color) = switch (entry.status) {
      FileChangeStatus.new_ => ('A', b.add),
      FileChangeStatus.deleted => ('D', b.del),
      FileChangeStatus.renamed => ('R', b.mod),
      _ => ('M', b.mod),
    };
    final oldPath = file.oldPath;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      hoverColor: b.hover,
      child: Ink(
        decoration: BoxDecoration(
          color: selected ? b.hover : null,
          borderRadius: BorderRadius.circular(6),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        // Paths and numbers read the same way in every language.
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            children: [
              Text(letter, style: b.mono(fontSize: 11, color: color)),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  oldPath == null ? entry.path : '$oldPath → ${entry.path}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: b.mono(fontSize: 12, color: b.fg),
                ),
              ),
              if (!file.isBinary) ...[
                const SizedBox(width: 12),
                Text(
                  '+${entry.additions}',
                  style: TextStyle(fontSize: 12, color: b.add),
                ),
                const SizedBox(width: 8),
                Text(
                  '−${entry.deletions}',
                  style: TextStyle(fontSize: 12, color: b.del),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// What the patch does to the lines of [file].
class _FileDiff extends StatefulWidget {
  const _FileDiff({super.key, required this.file});

  final PatchedFile? file;

  @override
  State<_FileDiff> createState() => _FileDiffState();
}

class _FileDiffState extends State<_FileDiff> {
  // Another file gets a new state, by its key.
  late final ParsedDiff _diff =
      ParsedDiff.parse(widget.file?.entry.patch ?? '');

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final file = widget.file;
    final hasLines = _diff.hunks.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (hasLines) const DiffViewToggles(),
        Expanded(
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              border: Border.fromBorderSide(b.hairline),
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.antiAlias,
            child: hasLines
                ? UnifiedDiffView(
                    diff: _diff,
                    framed: false,
                    padding: EdgeInsets.zero,
                  )
                : Center(
                    child: Text(
                      translate(switch (file) {
                        PatchedFile(isBinary: true) => 'patch_binary',
                        PatchedFile(entry: DiffFileEntry(patch: null)) =>
                          'patch_too_large',
                        _ => 'changes_no_diff',
                      }),
                      style: TextStyle(color: b.muted, fontSize: 13),
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}
