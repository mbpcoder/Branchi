import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../../widgets/popover.dart';
import '../git_ffi.dart';
import 'commit_message.dart';

/// What the repository's newest commits offer for a new message.
class CommitSuggestions {
  const CommitSuggestions({this.people = const [], this.scopes = const []});

  /// Without the user, who committed last first.
  final List<CoAuthor> people;

  /// Most used first.
  final List<String> scopes;

  static Future<CommitSuggestions> load(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const CommitSuggestions();
    final json = await Isolate.run(() => ffi.commitSuggestions(repo));
    return CommitSuggestions(
      people: [
        for (final p in json['people'] as List)
          CoAuthor(p['name'] as String, p['email'] as String),
      ].where((p) => p.isValid).toList(),
      scopes: (json['scopes'] as List).cast<String>(),
    );
  }
}

typedef LoadCommitSuggestions = Future<CommitSuggestions> Function();

/// It can fail before the picker is there to show why.
Future<CommitSuggestions>? _load(LoadCommitSuggestions? load) =>
    load?.call()?..ignore();

/// Shows the `type(scope)` in front of the summary, and opens a picker for
/// it. The summary stays free text: this only edits it.
class CommitTypeButton extends StatefulWidget {
  const CommitTypeButton({
    super.key,
    required this.summary,
    required this.summaryFocus,
    required this.onChanged,
    this.load,
  });

  final TextEditingController summary;

  /// Focused afterwards, to go on writing.
  final FocusNode summaryFocus;

  /// After a change made here, which [TextField.onChanged] doesn't report.
  final VoidCallback onChanged;
  final LoadCommitSuggestions? load;

  @override
  State<CommitTypeButton> createState() => _CommitTypeButtonState();
}

class _CommitTypeButtonState extends State<CommitTypeButton> {
  Future<void> _open() async {
    await showPopover(
      context,
      label: translate('commit_type'),
      maxHeight: 560,
      child: _TypePicker(
        initial: CommitPrefix.of(widget.summary.text),
        suggestions: _load(widget.load),
        onChanged: (prefix) {
          // The form can be gone, after switching tabs with the keyboard.
          if (!mounted) return;
          widget.summary.value =
              CommitPrefix.apply(widget.summary.value, prefix);
          widget.onChanged();
        },
      ),
    );
    if (mounted) widget.summaryFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.summary,
        builder: (context, _) {
          final prefix = CommitPrefix.of(widget.summary.text);
          return _HelperButton(
            icon: Icons.sell_outlined,
            label: prefix?.label ?? translate('commit_type'),
            tooltip: translate('commit_type_tooltip'),
            isCode: prefix != null,
            onTap: _open,
          );
        },
      );
}

/// Shows how many co-authors the description names, and opens a picker that
/// adds and removes their trailers there.
class CoAuthorsButton extends StatefulWidget {
  const CoAuthorsButton({super.key, required this.description, this.load});

  final TextEditingController description;
  final LoadCommitSuggestions? load;

  @override
  State<CoAuthorsButton> createState() => _CoAuthorsButtonState();
}

class _CoAuthorsButtonState extends State<CoAuthorsButton> {
  Future<void> _open() => showPopover(
        context,
        label: translate('co_authors'),
        child: _CoAuthorPicker(
          initial: CommitTrailers.of(widget.description.text).coAuthors,
          suggestions: _load(widget.load),
          onChanged: (author, chosen) {
            if (!mounted) return;
            final value = widget.description.value;
            widget.description.value = chosen
                ? CommitTrailers.add(value, author)
                : CommitTrailers.remove(value, author);
          },
        ),
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.description,
        builder: (context, _) {
          final authors =
              CommitTrailers.of(widget.description.text).coAuthors;
          return _HelperButton(
            icon: Icons.group_add_outlined,
            label: authors.isEmpty
                ? translate('co_authors')
                : translate('co_authors_count')
                    .replaceAll('{count}', '${authors.length}'),
            tooltip: authors.isEmpty
                ? translate('co_authors_tooltip')
                : authors.map((a) => a.name).join('\n'),
            isActive: authors.isNotEmpty,
            onTap: _open,
          );
        },
      );
}

/// Sits at the end of a field's label.
class _HelperButton extends StatelessWidget {
  const _HelperButton({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.isCode = false,
    this.isActive = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool isCode;
  final bool isActive;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final color = isCode || isActive ? b.fg : b.muted;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 13, color: color),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textDirection: isCode ? TextDirection.ltr : null,
                    style: isCode
                        ? b.mono(fontSize: 11)
                        : TextStyle(color: color, fontSize: 11),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Every choice changes the summary right away.
class _TypePicker extends StatefulWidget {
  const _TypePicker({
    required this.initial,
    required this.suggestions,
    required this.onChanged,
  });

  final CommitPrefix? initial;
  final Future<CommitSuggestions>? suggestions;
  final ValueChanged<CommitPrefix?> onChanged;

  @override
  State<_TypePicker> createState() => _TypePickerState();
}

class _TypePickerState extends State<_TypePicker> {
  static const _maxScopes = 8;

  late String? _type = widget.initial?.type;
  late final _scope = TextEditingController(text: widget.initial?.scope);
  late bool _breaking = widget.initial?.breaking ?? false;

  @override
  void dispose() {
    _scope.dispose();
    super.dispose();
  }

  void _change(VoidCallback change) {
    final had = _type != null;
    setState(change);
    final type = _type;
    if (type == null && !had) return;
    widget.onChanged(type == null
        ? null
        : CommitPrefix(type, scope: _scope.text.trim(), breaking: _breaking));
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final type in commitTypes)
            _PickerRow(
              selected: type == _type,
              onTap: () => _change(() => _type = type),
              child: Row(
                children: [
                  SizedBox(
                    width: 74,
                    child: Text(
                      type,
                      textDirection: TextDirection.ltr,
                      textAlign: AppLocale.isRtl ? TextAlign.right : null,
                      style: b.mono(fontSize: 12),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      translate('commit_type_$type'),
                      style: TextStyle(color: b.muted, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          Divider(height: 13, color: b.line),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
            child: TextField(
              controller: _scope,
              textDirection: TextDirection.ltr,
              style: b.mono(fontSize: 12),
              inputFormatters: [
                FilteringTextInputFormatter.deny(RegExp(r'[()\r\n]')),
              ],
              decoration: InputDecoration(
                hintText: translate('commit_scope_hint'),
                hintTextDirection: Directionality.of(context),
              ),
              onChanged: (_) => _change(() {}),
              onSubmitted: (_) => Navigator.of(context).pop(),
            ),
          ),
          _buildScopes(b),
          _PickerRow(
            selected: false,
            onTap: () => _change(() => _breaking = !_breaking),
            child: Row(
              children: [
                _PickerTick(
                  value: _breaking,
                  label: translate('commit_breaking'),
                  onChanged: () => _change(() => _breaking = !_breaking),
                ),
                const SizedBox(width: 8),
                Expanded(child: Text(translate('commit_breaking'))),
              ],
            ),
          ),
          if (_type != null)
            _PickerRow(
              selected: false,
              onTap: () {
                _change(() => _type = null);
                Navigator.of(context).pop();
              },
              child: Row(
                children: [
                  Icon(Icons.close, size: 16, color: b.muted),
                  const SizedBox(width: 8),
                  Expanded(child: Text(translate('commit_type_remove'))),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildScopes(BranchiColors b) => FutureBuilder(
        future: widget.suggestions,
        builder: (context, snapshot) {
          final typed = _scope.text.trim();
          final all = snapshot.data?.scopes ?? const <String>[];
          // A finished one shows the others again, to change it.
          final scopes = all.contains(typed)
              ? all
              : all.where(
                  (s) => s.toLowerCase().contains(typed.toLowerCase()));
          if (scopes.isEmpty) return const SizedBox();
          return Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final scope in scopes.take(_maxScopes))
                  Material(
                    color: scope == typed
                        ? b.accent.withValues(alpha: 0.2)
                        : b.hover,
                    borderRadius: BorderRadius.circular(6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => _change(
                        () => _scope.text = scope == typed ? '' : scope,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        child: Text(
                          scope,
                          textDirection: TextDirection.ltr,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: b.mono(fontSize: 11),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );
}

/// Every tick changes the description right away.
class _CoAuthorPicker extends StatefulWidget {
  const _CoAuthorPicker({
    required this.initial,
    required this.suggestions,
    required this.onChanged,
  });

  final List<CoAuthor> initial;
  final Future<CommitSuggestions>? suggestions;
  final void Function(CoAuthor author, bool chosen) onChanged;

  @override
  State<_CoAuthorPicker> createState() => _CoAuthorPickerState();
}

class _CoAuthorPickerState extends State<_CoAuthorPicker> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();

  /// Those named in the message when this opened, or typed since. They stay
  /// listed first, so that unticking one can be taken back.
  late final List<CoAuthor> _named = [...widget.initial];
  late final Set<String> _chosen = {
    for (final a in widget.initial) a.key,
  };

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _toggle(CoAuthor author) {
    final chosen = !_chosen.contains(author.key);
    setState(() => chosen ? _chosen.add(author.key) : _chosen.remove(author.key));
    widget.onChanged(author, chosen);
  }

  void _addTyped(CoAuthor author, List<CoAuthor> all) {
    setState(() {
      if (!all.any((a) => a.key == author.key)) _named.insert(0, author);
      _search.clear();
    });
    if (!_chosen.contains(author.key)) _toggle(author);
    _searchFocus.requestFocus();
  }

  List<CoAuthor> _find(List<CoAuthor> all) {
    final typed = CoAuthor.parse(_search.text);
    return all
        .where((a) => typed == null
            ? a.matches(_search.text)
            : a.key == typed.key)
        .toList();
  }

  /// Enter takes the one that was typed, else the first one found.
  void _submit(List<CoAuthor> all) {
    final typed = CoAuthor.parse(_search.text);
    if (typed != null) {
      _addTyped(typed, all);
    } else if (_search.text.trim().isEmpty) {
      Navigator.of(context).pop();
    } else {
      final first = _find(all).firstOrNull;
      if (first != null) {
        _toggle(first);
        setState(_search.clear);
      }
      _searchFocus.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: widget.suggestions,
        builder: (context, snapshot) {
          final b = context.branchi;
          final named = {for (final a in _named) a.key};
          final all = [
            ..._named,
            for (final p in snapshot.data?.people ?? const <CoAuthor>[])
              if (!named.contains(p.key)) p,
          ];
          final typed = CoAuthor.parse(_search.text);
          final found = _find(all);
          final isLoading = widget.suggestions != null &&
              snapshot.connectionState != ConnectionState.done;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                child: TextField(
                  controller: _search,
                  focusNode: _searchFocus,
                  autofocus: true,
                  style: TextStyle(color: b.fg, fontSize: 13),
                  decoration: InputDecoration(
                    hintText: translate('co_authors_search'),
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _submit(all),
                ),
              ),
              if (typed != null && found.isEmpty)
                _PickerRow(
                  selected: false,
                  onTap: () => _addTyped(typed, all),
                  child: Row(
                    children: [
                      Icon(Icons.person_add_outlined,
                          size: 16, color: b.muted),
                      const SizedBox(width: 8),
                      Expanded(child: _person(b, typed)),
                    ],
                  ),
                ),
              if (isLoading)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: Center(
                    child: SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                ),
              if (snapshot.hasError)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  child: Text(
                    '${snapshot.error}',
                    style: TextStyle(color: b.del, fontSize: 12),
                  ),
                ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  // Same height for all, so a long list scrolls cheaply.
                  prototypeItem: _PickerRow(
                    selected: false,
                    onTap: () {},
                    child: _person(b, CoAuthor('N', 'e')),
                  ),
                  itemCount: found.length,
                  itemBuilder: (context, i) {
                    final author = found[i];
                    return _PickerRow(
                      selected: false,
                      onTap: () => _toggle(author),
                      child: Row(
                        children: [
                          _PickerTick(
                            value: _chosen.contains(author.key),
                            label: '${author.name} <${author.email}>',
                            onChanged: () => _toggle(author),
                          ),
                          const SizedBox(width: 10),
                          Expanded(child: _person(b, author)),
                        ],
                      ),
                    );
                  },
                ),
              ),
              if (typed == null && !isLoading)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                  child: Text(
                    translate('co_authors_type'),
                    style: TextStyle(color: b.muted, fontSize: 11),
                  ),
                ),
            ],
          );
        },
      );

  Widget _person(BranchiColors b, CoAuthor author) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(author.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          Text(
            author.email,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textDirection: TextDirection.ltr,
            style: TextStyle(color: b.muted, fontSize: 11),
          ),
        ],
      );
}

class _PickerRow extends StatelessWidget {
  const _PickerRow({
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        selected: selected,
        child: Material(
          color: selected
              ? context.branchi.accent.withValues(alpha: 0.2)
              : Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: child,
            ),
          ),
        ),
      );
}

class _PickerTick extends StatelessWidget {
  const _PickerTick({
    required this.value,
    required this.label,
    required this.onChanged,
  });

  final bool value;
  final String label;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: 16,
        child: Transform.scale(
          scale: 0.85,
          // The row around it takes the keyboard.
          child: ExcludeFocus(
            child: Checkbox(
              value: value,
              semanticLabel: label,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              onChanged: (_) => onChanged(),
            ),
          ),
        ),
      );
}
