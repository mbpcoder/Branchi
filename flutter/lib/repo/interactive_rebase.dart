import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'git_ffi.dart';
import 'hooks/hook_failure.dart';
import 'merge.dart';
import 'models.dart';

/// What an interactive rebase does with a commit.
enum RebaseAction {
  pick,
  reword,
  edit,
  squash,
  fixup,
  drop;

  String get label => translate('irebase_$name');

  /// Whether the commit becomes part of the one before it.
  bool get joins => this == squash || this == fixup;
}

/// A commit in a [RebasePlan], with what to do with it.
class RebaseStep {
  RebaseStep.fromJson(Map<String, dynamic> json)
      : commit = CommitEntry.fromJson(json),
        message = json['message'] as String,
        pushed = json['pushed'] as bool;

  final CommitEntry commit;

  /// The whole message it has now.
  final String message;

  /// Already on a remote.
  final bool pushed;
  RebaseAction action = RebaseAction.pick;

  /// The message typed for a reword, or for the combined commit that ends
  /// with this squash. Null until one is typed.
  String? newMessage;
}

/// The last commits of the current branch and what to make of them.
class RebasePlan {
  RebasePlan.fromJson(Map<String, dynamic> json)
      : branch = json['branch'] as String,
        head = json['head'] as String,
        dirty = json['dirty'] as bool,
        steps = [
          for (final c in json['commits'] as List)
            RebaseStep.fromJson(c as Map<String, dynamic>),
        ] {
    _before = [...steps];
  }

  final String branch;
  final String head;

  /// Whether there are uncommitted changes (rebasing is refused then).
  final bool dirty;

  /// Oldest first.
  final List<RebaseStep> steps;
  late final List<RebaseStep> _before;

  bool get rewritesPushed => steps.any((s) => s.pushed);

  /// The commits that stay, oldest first.
  Iterable<RebaseStep> get _kept =>
      steps.where((s) => s.action != RebaseAction.drop);

  /// Whether the message of [step] can be typed: for a reword, and for the
  /// last squash of commits that are combined, which has all of it.
  bool hasMessage(RebaseStep step) {
    if (step.action == RebaseAction.reword) return true;
    if (step.action != RebaseAction.squash) return false;
    return !_kept
        .skip(_kept.toList().indexOf(step) + 1)
        .takeWhile((s) => s.action.joins)
        .any((s) => s.action == RebaseAction.squash);
  }

  /// The message the commit has once [step] is done.
  String messageOf(RebaseStep step) {
    var message = '';
    for (final s in _kept) {
      message = switch (s.action) {
        RebaseAction.fixup => message,
        RebaseAction.squash =>
          s.newMessage ?? '${message.trimRight()}\n\n${s.message.trim()}',
        RebaseAction.reword => s.newMessage ?? s.message,
        _ => s.message,
      };
      if (identical(s, step)) break;
    }
    return message;
  }

  bool get _isUnchanged {
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (!identical(step, _before[i])) return false;
      if (step.action != RebaseAction.pick &&
          !(step.action == RebaseAction.reword &&
              messageOf(step).trim() == step.message.trim())) {
        return false;
      }
    }
    return true;
  }

  /// Why this can't be started, as a translation key; null when it can.
  String? get problem {
    if (dirty) return 'irebase_dirty';
    if (_kept.isEmpty) return 'irebase_all_dropped';
    if (_kept.first.action.joins) return 'irebase_first_squash';
    if (_kept.any((s) => hasMessage(s) && messageOf(s).trim().isEmpty)) {
      return 'irebase_empty_message';
    }
    if (_isUnchanged) return 'irebase_no_change';
    return null;
  }

  /// Sets the commits [ids], which follow each other, to be combined.
  void squash(Set<String> ids) {
    for (final step in steps.where((s) => ids.contains(s.commit.id)).skip(1)) {
      step.action = RebaseAction.squash;
    }
  }

  String toJson() => jsonEncode({
        'head': head,
        'steps': [
          for (final s in steps)
            {
              'id': s.commit.id,
              'action': s.action.name,
              if (s.action == RebaseAction.reword)
                'message': messageOf(s).trim()
              // Else joined by the core, after any edits on the way.
              else if (s.action == RebaseAction.squash && s.newMessage != null)
                'message': s.newMessage!.trim(),
            },
        ],
      });
}

/// Calls into the core, run off the UI thread.
class InteractiveRebaseActions {
  InteractiveRebaseActions._();

  /// Every commit from [oldest] on, to be kept as it is.
  static Future<RebasePlan> plan(String repo, String oldest) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError('branchi_core library not loaded');
    final json = await Isolate.run(() => ffi.rebaseRange(repo, oldest));
    return RebasePlan.fromJson(json);
  }

  /// Throws a [GitFfiException] with a readable message on failure.
  static Future<MergeOutcome> start(
    String repo,
    RebasePlan plan, {
    bool unsigned = false,
  }) {
    final json = plan.toJson();
    return MergeActions.outcome(
      'interactive rebase of ${plan.branch}',
      (ffi) => ffi.interactiveRebase(repo, json),
      unsigned: unsigned,
    );
  }
}

/// Whether [commits], newest first, follow each other without a merge.
bool canSquash(List<CommitEntry> commits) {
  if (commits.length < 2 || commits.any((c) => c.isMergeCommit)) return false;
  for (var i = 0; i + 1 < commits.length; i++) {
    if (commits[i].parentIds.firstOrNull != commits[i + 1].id) return false;
  }
  return true;
}

/// Asks what to do with the commits from [oldest] to the end of the current
/// branch, and does it. [squash] are the ones to combine to begin with.
/// Returns the outcome, or null when cancelled.
Future<MergeOutcome?> showInteractiveRebase(
  BuildContext context, {
  required String repo,
  required String oldest,
  Set<String> squash = const {},
}) {
  return showDialog<MergeOutcome>(
    context: context,
    // Not with a stray click, which would lose the plan.
    barrierDismissible: false,
    builder: (_) =>
        _InteractiveRebaseDialog(repo: repo, oldest: oldest, squash: squash),
  );
}

class _InteractiveRebaseDialog extends StatefulWidget {
  const _InteractiveRebaseDialog({
    required this.repo,
    required this.oldest,
    required this.squash,
  });

  final String repo;
  final String oldest;
  final Set<String> squash;

  @override
  State<_InteractiveRebaseDialog> createState() =>
      _InteractiveRebaseDialogState();
}

class _InteractiveRebaseDialogState extends State<_InteractiveRebaseDialog> {
  RebasePlan? _plan;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final plan =
          await InteractiveRebaseActions.plan(widget.repo, widget.oldest);
      if (mounted) setState(() => _plan = plan..squash(widget.squash));
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is GitFfiException ? e.message : '$e');
      }
    }
  }

  Future<void> _start() async {
    final plan = _plan!;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final outcome = await runSigned(
        context,
        (failed) => InteractiveRebaseActions.start(
          widget.repo,
          plan,
          unsigned: failed != null,
        ),
      );
      if (!mounted) return;
      if (outcome == null) {
        setState(() => _busy = false);
      } else {
        Navigator.of(context).pop(outcome);
      }
    } on GitFfiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final plan = _plan;
    final problem = plan?.problem;
    String t(String key) =>
        translate(key).replaceAll('{branch}', plan?.branch ?? '');
    return AlertDialog(
      title: Text(plan == null ? translate('irebase_menu') : t('irebase_title')),
      content: SizedBox(
        width: 720,
        child: plan == null
            ? _error == null
                ? const SizedBox(
                    height: 80,
                    child: Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : Text(_error!, style: TextStyle(color: b.del))
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    translate('irebase_hint'),
                    style: TextStyle(color: b.muted, fontSize: 12),
                  ),
                  if (plan.rewritesPushed) ...[
                    const SizedBox(height: 6),
                    Text(
                      translate('rebase_pushed_warning')
                          .replaceAll('{target}', plan.branch),
                      style: TextStyle(color: b.mod),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Flexible(child: _buildList(plan)),
                  if ((_error ?? problem) != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _error ?? translate(problem!),
                      style: TextStyle(
                        color: _error != null
                            ? b.del
                            : problem == 'irebase_no_change'
                                ? b.muted
                                : b.mod,
                      ),
                    ),
                  ],
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(translate(plan == null ? 'close' : 'cancel')),
        ),
        if (plan != null)
          FilledButton(
            onPressed: _busy || problem != null ? null : _start,
            child: Text(translate('irebase_start')),
          ),
      ],
    );
  }

  /// Newest first, as in History.
  Widget _buildList(RebasePlan plan) {
    final steps = plan.steps;
    return IgnorePointer(
      ignoring: _busy,
      child: ReorderableListView.builder(
        shrinkWrap: true,
        buildDefaultDragHandles: false,
        itemCount: steps.length,
        onReorderItem: (from, to) => setState(() {
          final step = steps.removeAt(steps.length - 1 - from);
          steps.insert(steps.length - to, step);
        }),
        itemBuilder: (context, index) {
          final step = steps[steps.length - 1 - index];
          return _StepRow(
            key: ValueKey(step.commit.id),
            index: index,
            step: step,
            message: plan.hasMessage(step) ? plan.messageOf(step) : null,
            onAction: (action) => setState(() {
              step
                ..action = action
                // It was for another purpose.
                ..newMessage = null;
            }),
            onMessage: (text) => setState(() => step.newMessage = text),
          );
        },
      ),
    );
  }
}

class _StepRow extends StatefulWidget {
  const _StepRow({
    super.key,
    required this.index,
    required this.step,
    required this.message,
    required this.onAction,
    required this.onMessage,
  });

  final int index;
  final RebaseStep step;

  /// What the message field shows; null hides it.
  final String? message;
  final ValueChanged<RebaseAction> onAction;
  final ValueChanged<String> onMessage;

  @override
  State<_StepRow> createState() => _StepRowState();
}

class _StepRowState extends State<_StepRow> {
  late final _message = TextEditingController(text: widget.message);

  @override
  void didUpdateWidget(covariant _StepRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Other commits it's combined with changed. Not while typing: then it's
    // the same text.
    final message = widget.message;
    if (message != null && message != _message.text) _message.text = message;
  }

  @override
  void dispose() {
    _message.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final step = widget.step;
    final dropped = step.action == RebaseAction.drop;
    return Material(
      color: Theme.of(context).dialogTheme.backgroundColor ?? b.bg,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                ReorderableDragStartListener(
                  index: widget.index,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(Icons.drag_indicator,
                          size: 16, color: b.muted),
                    ),
                  ),
                ),
                SizedBox(width: 120, child: _buildAction(b)),
                const SizedBox(width: 12),
                if (step.action.joins) ...[
                  Icon(Icons.arrow_downward, size: 14, color: b.accent),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Tooltip(
                    message: step.message,
                    waitDuration: const Duration(milliseconds: 600),
                    child: Text(
                      step.commit.summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: dropped ? b.muted : b.fg,
                        fontSize: 13,
                        decoration:
                            dropped ? TextDecoration.lineThrough : null,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  step.commit.shortId,
                  style: b.mono(fontSize: 11, color: b.muted),
                ),
                const SizedBox(width: 6),
              ],
            ),
            if (widget.message != null)
              Padding(
                padding:
                    const EdgeInsetsDirectional.fromSTEB(28, 8, 6, 6),
                child: TextField(
                  controller: _message,
                  minLines: 1,
                  maxLines: 6,
                  style: TextStyle(color: b.fg, fontSize: 13),
                  decoration: InputDecoration(
                    labelText: translate(step.action == RebaseAction.reword
                        ? 'irebase_message'
                        : 'irebase_combined_message'),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: widget.onMessage,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildAction(BranchiColors b) {
    return DropdownButton<RebaseAction>(
      value: widget.step.action,
      isDense: true,
      isExpanded: true,
      menuWidth: 420,
      underline: const SizedBox(),
      style: TextStyle(color: b.fg, fontSize: 13),
      selectedItemBuilder: (_) => [
        for (final action in RebaseAction.values)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(action.label, overflow: TextOverflow.ellipsis),
          ),
      ],
      items: [
        for (final action in RebaseAction.values)
          DropdownMenuItem(
            value: action,
            child: Text.rich(
              TextSpan(
                text: action.label,
                children: [
                  TextSpan(
                    text: '  ${translate('irebase_${action.name}_tip')}',
                    style: TextStyle(color: b.muted, fontSize: 12),
                  ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: (action) {
        if (action != null) widget.onAction(action);
      },
    );
  }
}
