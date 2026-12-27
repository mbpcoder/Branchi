import 'dart:async';

import 'package:flutter/material.dart';

import '../../code/file_preview.dart' show formatFileSize;
import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../commit_detail.dart';
import '../commit_list.dart' show formatCommitDate, formatRelativeTime;
import '../confirm_dialog.dart';
import '../image_diff.dart';
import '../models.dart';
import '../path_tree.dart' show baseName;
import 'discards.dart';

/// The recent discards, and the files of the selected one.
class DiscardsView extends StatefulWidget {
  const DiscardsView({
    super.key,
    required this.header,
    required this.load,
    required this.loadFiles,
    required this.loadPatch,
    required this.onRestore,
    required this.onDelete,
    required this.onOpenFile,
    required this.filesAsTree,
    required this.onFilesAsTreeChanged,
    this.loadImages,
  });

  /// The `ChangesSwitch`.
  final Widget header;

  final Future<List<DiscardEntry>> Function() load;
  final Future<List<DiffFileEntry>> Function(DiscardEntry entry) loadFiles;
  final Future<String> Function(DiscardEntry entry, String file) loadPatch;
  final Future<ImageDiff> Function(DiscardEntry entry, String file)? loadImages;

  /// Restores these files, or all when null.
  final Future<void> Function(DiscardEntry entry, List<String>? files)
      onRestore;
  final Future<void> Function(DiscardEntry entry) onDelete;
  final ValueChanged<String> onOpenFile;
  final bool filesAsTree;
  final ValueChanged<bool> onFilesAsTreeChanged;

  @override
  State<DiscardsView> createState() => _DiscardsViewState();
}

class _DiscardsViewState extends State<DiscardsView> {
  List<DiscardEntry>? _entries;
  String? _listError;

  DiscardEntry? _selected;
  List<DiffFileEntry> _files = const [];
  bool _loading = false;
  String? _error;
  String? _selectedFile;

  /// Something is being restored or deleted.
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final entries = await widget.load();
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _listError = null;
        if (!entries.any((e) => e.id == _selected?.id)) {
          _select(entries.firstOrNull);
        }
      });
    } catch (error) {
      if (mounted) setState(() => _listError = '$error');
    }
  }

  void _select(DiscardEntry? entry) {
    _selected = entry;
    _files = const [];
    _error = null;
    _selectedFile = null;
    _loading = entry != null;
    if (entry == null) return;
    widget.loadFiles(entry).then((files) {
      if (!mounted || _selected?.id != entry.id) return;
      setState(() {
        _files = files;
        _selectedFile = files.firstOrNull?.path;
        _loading = false;
      });
    }, onError: (Object error) {
      if (!mounted || _selected?.id != entry.id) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  Future<void> _delete(DiscardEntry entry) async {
    final confirmed = await confirmDanger(
      context,
      title: translate('discards_delete_title'),
      body: translate('discards_delete_body'),
      action: translate('discards_delete'),
    );
    if (confirmed && mounted) await _run(() => widget.onDelete(entry));
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final selected = _selected;
    return ColoredBox(
      color: b.bg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: 380,
            decoration:
                BoxDecoration(border: BorderDirectional(end: b.hairline)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                widget.header,
                Expanded(child: _list(b)),
              ],
            ),
          ),
          Expanded(
            child: selected == null
                ? const SizedBox()
                : CommitDetail(
                    key: ValueKey(selected.id),
                    commits: const [],
                    header: _header(b, selected),
                    diffFiles: _files,
                    isLoading: _loading,
                    error: _error,
                    selectedFilePath: _selectedFile,
                    filesAsTree: widget.filesAsTree,
                    onSelectFile: (path) =>
                        setState(() => _selectedFile = path),
                    onOpenFile: widget.onOpenFile,
                    loadPatch: (file) => widget.loadPatch(selected, file.path),
                    loadImages: widget.loadImages == null
                        ? null
                        : (file) => widget.loadImages!(selected, file.path),
                    onFilesAsTreeChanged: widget.onFilesAsTreeChanged,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _list(BranchiColors b) {
    final entries = _entries;
    final message = _listError ??
        ((entries?.isEmpty ?? false) ? translate('discards_empty') : null);
    if (message != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(color: b.muted),
          ),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: entries?.length ?? 0,
      itemBuilder: (context, index) => _row(b, entries![index]),
    );
  }

  static String _cause(DiscardEntry entry) => translate(switch (entry.cause) {
        DiscardCause.discard => 'discards_cause_discard',
        DiscardCause.restore => 'discards_cause_restore',
        DiscardCause.abort => 'discards_cause_abort',
        DiscardCause.resolve => 'discards_cause_resolve',
      });

  static String _meta(DiscardEntry entry) => [
        if (entry.cause != DiscardCause.discard) _cause(entry),
        formatRelativeTime(entry.time, DateTime.now()),
        if (entry.branch != null) entry.branch!,
      ].join(' · ');

  Widget _row(BranchiColors b, DiscardEntry entry) {
    final selected = entry.id == _selected?.id;
    return Material(
      color: selected ? b.hover : Colors.transparent,
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: selected ? null : () => setState(() => _select(entry)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            children: [
              Icon(Icons.restore,
                  size: 14, color: selected ? b.accent : b.muted),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: [
                        ...entry.names,
                        if (entry.files > entry.names.length) '…',
                      ].join('\n'),
                      waitDuration: const Duration(milliseconds: 600),
                      child: Text(
                        entry.names.map(baseName).join(', '),
                        textDirection: TextDirection.ltr,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: b.fg, fontSize: 13),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _meta(entry),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: b.mono(fontSize: 11, color: b.muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: translate('changes_files'),
                child: Text('${entry.files}',
                    style: TextStyle(color: b.muted, fontSize: 12)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(BranchiColors b, DiscardEntry entry) {
    final file = _selectedFile;
    final details = [
      formatCommitDate(entry.time),
      if (entry.branch != null) entry.branch!,
      formatFileSize(entry.size),
    ].join(' · ');
    return Container(
      padding: const EdgeInsets.fromLTRB(32, 24, 32, 20),
      decoration: BoxDecoration(border: Border(bottom: b.hairline)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _cause(entry),
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.18,
              color: b.fg,
            ),
          ),
          const SizedBox(height: 8),
          Text(details, style: TextStyle(fontSize: 12, color: b.muted)),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _run(() => widget.onRestore(entry, null)),
                child: Text(translate('discards_restore_all')),
              ),
              if (file != null && _files.length > 1)
                Tooltip(
                  message: file,
                  child: OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => _run(() => widget.onRestore(entry, [file])),
                    child: Text(
                      translate('discards_restore_file')
                          // Keeps its direction in a right-to-left text.
                          .replaceAll('{file}', '\u2068${baseName(file)}\u2069'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: b.del),
                onPressed: _busy ? null : () => _delete(entry),
                child: Text(translate('discards_delete')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
