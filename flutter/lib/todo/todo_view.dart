import 'dart:async';

import 'package:flutter/material.dart';

import '../code/content_search_panel.dart';
import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'todo_controller.dart';

/// The TODO section: the TODO, FIXME, HACK and XXX notes in the
/// repository's files, grouped by file.
class TodoView extends StatefulWidget {
  const TodoView({super.key, required this.controller, required this.onOpen});

  final TodoController controller;
  final ValueChanged<TodoItem> onOpen;

  @override
  State<TodoView> createState() => _TodoViewState();
}

class _TodoViewState extends State<TodoView> {
  late final _query = TextEditingController(text: widget.controller.query);

  /// The files may have been edited elsewhere in the meantime.
  late final AppLifecycleListener _lifecycle;

  void _load() => unawaited(widget.controller.load());

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _load);
    // It notifies its listeners at once, which can't happen in a build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      final matching = controller.matching;
      final shown = [
        for (final item in matching)
          if (controller.tag == null || item.tag == controller.tag) item,
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolbar(context, matching),
          SizedBox(
            height: 2,
            child: controller.isLoading
                ? const LinearProgressIndicator(
                    minHeight: 2,
                    backgroundColor: Colors.transparent,
                  )
                : null,
          ),
          Expanded(child: _list(context, shown)),
        ],
      );
    },
  );

  Widget _toolbar(BuildContext context, List<TodoItem> matching) {
    final b = context.branchi;
    final controller = widget.controller;
    int count(String tag) => matching.where((item) => item.tag == tag).length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _TagFilter(
                  label: translate('report_chip_all'),
                  count: matching.length,
                  selected: controller.tag == null,
                  onTap: () => controller.tag = null,
                ),
                for (final tag in kTodoTags)
                  _TagFilter(
                    label: tag,
                    count: count(tag),
                    color: _tagColor(b, tag),
                    selected: controller.tag == tag,
                    onTap: () =>
                        controller.tag = controller.tag == tag ? null : tag,
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 240,
            child: TextField(
              controller: _query,
              style: TextStyle(fontSize: 13, color: b.fg),
              decoration: InputDecoration(
                isDense: true,
                hintText: translate('todo_filter'),
                prefixIcon: Icon(Icons.search, size: 16, color: b.muted),
                prefixIconConstraints: const BoxConstraints(minWidth: 32),
              ),
              onChanged: (value) => controller.query = value,
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: translate('changes_refresh'),
            icon: Icon(Icons.refresh, size: 16, color: b.muted),
            onPressed: controller.isLoading ? null : _load,
          ),
        ],
      ),
    );
  }

  Widget _list(BuildContext context, List<TodoItem> shown) {
    final b = context.branchi;
    final controller = widget.controller;
    if (shown.isEmpty) {
      if (!controller.isLoaded) return const SizedBox.shrink();
      final error = controller.error;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            error ??
                translate(
                  controller.items.isEmpty ? 'todo_empty' : 'todo_no_matches',
                ),
            textAlign: TextAlign.center,
            style: TextStyle(color: error == null ? b.muted : b.del),
          ),
        ),
      );
    }

    final byFile = <String, List<TodoItem>>{};
    for (final item in shown) {
      byFile.putIfAbsent(item.path, () => []).add(item);
    }
    // Files by their path, notes as themselves.
    final rows = <Object>[
      for (final MapEntry(key: path, value: items) in byFile.entries) ...[
        path,
        if (!controller.collapsed.contains(path)) ...items,
      ],
    ];
    final notice =
        controller.error ??
        (controller.isTruncated ? translate('content_search_truncated') : null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (notice != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
            child: Text(
              notice,
              style: TextStyle(
                fontSize: 12,
                color: controller.error == null ? b.muted : b.del,
              ),
            ),
          ),
        Expanded(
          child: ListView.builder(
            // Keeps its place while a note is open in the editor.
            key: PageStorageKey('todo:${controller.repoPath}'),
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
            itemCount: rows.length,
            itemBuilder: (context, index) => switch (rows[index]) {
              final TodoItem item => _TodoRow(
                item: item,
                onTap: () => widget.onOpen(item),
              ),
              final path => ContentFileHeader(
                path: path as String,
                count: byFile[path]!.length,
                collapsed: controller.collapsed.contains(path),
                onTap: () => controller.toggleCollapsed(path),
              ),
            },
          ),
        ),
      ],
    );
  }
}

Color _tagColor(BranchiColors b, String tag) => switch (tag) {
  'TODO' => b.accent,
  'FIXME' => b.del,
  _ => b.mod,
};

/// Shows only one kind of note, or all.
class _TagFilter extends StatelessWidget {
  const _TagFilter({
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    this.color,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? b.hover : null,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: selected ? b.muted : b.line),
        ),
        child: Text.rich(
          TextSpan(
            text: label,
            style: TextStyle(fontSize: 12, color: color ?? b.fg),
            children: [
              TextSpan(
                text: '  $count',
                style: TextStyle(color: b.muted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TodoRow extends StatelessWidget {
  const _TodoRow({required this.item, required this.onTap});

  final TodoItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(24, 5, 8, 5),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              child: Text(
                '${item.line}',
                style: b.mono(fontSize: 11, color: b.muted),
              ),
            ),
            SizedBox(
              width: 56,
              child: Text(
                item.tag,
                style: b.mono(
                  fontSize: 11,
                  color: _tagColor(b, item.tag),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Expanded(
              child: Text(
                item.text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: b.fg),
              ),
            ),
            if (item.owner case final owner?) ...[
              const SizedBox(width: 12),
              Text(owner, style: TextStyle(fontSize: 12, color: b.muted)),
            ],
          ],
        ),
      ),
    );
  }
}
