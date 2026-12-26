import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_locale.dart';
import '../repo/confirm_dialog.dart';
import '../repo/detached_head.dart';
import '../repo/file_explorer.dart';
import '../repo/git_actions.dart';
import '../repo/repo_controller.dart';
import '../repo/worktree/new_worktree_dialog.dart';
import '../repo/worktree/worktree.dart';
import '../theme/app_theme.dart';

const double _menuWidth = 360;

/// The current-branch pill; opens a menu with the repository's worktrees
/// and a local-branch switcher.
class BranchPill extends StatefulWidget {
  const BranchPill({
    super.key,
    required this.controller,
    required this.onOpenWorktree,
    required this.onRemovingWorktree,
    this.loadWorktrees = WorktreeActions.list,
  });

  final RepoController controller;

  /// Opens the worktree in its own tab, and there a terminal if wanted.
  final void Function(String path, {bool terminal}) onOpenWorktree;

  /// Called before a worktree's folder is deleted, to close its tab.
  final ValueChanged<String> onRemovingWorktree;
  final Future<List<Worktree>> Function(String repo) loadWorktrees;

  @override
  State<BranchPill> createState() => _BranchPillState();
}

class _BranchPillState extends State<BranchPill> {
  final _menu = MenuController();
  List<Worktree> _worktrees = const [];

  /// Changed files per worktree folder, as far as counted.
  Map<String, int> _changes = const {};
  int _request = 0;

  String get _repo => widget.controller.repoPath;

  @override
  void didUpdateWidget(covariant BranchPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller.repoPath != _repo) {
      _request++;
      _worktrees = const [];
      _changes = const {};
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _load() async {
    final request = ++_request;
    try {
      final worktrees = await widget.loadWorktrees(_repo);
      if (!mounted || request != _request) return;
      setState(() => _worktrees = worktrees);
      for (final worktree in worktrees) {
        if (worktree.missing) continue;
        final int count;
        try {
          count = (await GitActions.status(worktree.path)).length;
        } catch (_) {
          continue; // Not readable; just no number.
        }
        if (!mounted || request != _request) return;
        setState(() => _changes = {..._changes, worktree.path: count});
      }
    } catch (e) {
      if (request == _request) _showError(e.toString());
    }
  }

  Future<void> _checkout(String name) async {
    if (!await leaveDetachedHead(context, _repo)) return;
    final result = await widget.controller.checkout(name);
    if (!result.isSuccess) _showError(result.error!);
  }

  Future<void> _newBranchHere(DetachedHead head) async {
    await continueOnNewBranch(context, _repo, head);
    if (mounted) widget.controller.refresh();
  }

  Future<void> _new() async {
    final created = await showNewWorktreeDialog(
      context,
      repo: _repo,
      worktrees: _worktrees,
      branches: widget.controller.branches,
    );
    if (created == null || !mounted) return;
    widget.controller.refresh();
    if (created.open) widget.onOpenWorktree(created.path);
  }

  Future<void> _setLocked(Worktree worktree, bool locked) async {
    final error =
        await WorktreeActions.setLocked(_repo, worktree.path, locked);
    if (error != null) _showError(error);
  }

  Future<void> _remove(Worktree worktree) async {
    var changes = 0;
    if (!worktree.missing) {
      try {
        // Counted again: it decides what the warning says.
        changes = (await GitActions.status(worktree.path)).length;
      } catch (e) {
        return _showError(e.toString());
      }
    }
    if (!mounted) return;
    final confirmed = await confirmDanger(
      context,
      title: translate('worktree_remove_title')
          .replaceAll('{name}', worktree.name),
      body: [
        if (changes > 0)
          translate('worktree_remove_changes')
              .replaceAll('{count}', '$changes'),
        translate('worktree_remove_body')
            .replaceAll('{path}', worktree.path)
            .replaceAll('{branch}', worktree.branch ?? 'HEAD'),
      ].join('\n\n'),
      action: translate('worktree_remove_confirm'),
    );
    if (!confirmed || !mounted) return;
    widget.onRemovingWorktree(worktree.path);
    final error = await WorktreeActions.remove(
      _repo,
      worktree.path,
      // Changes made since the warning still stop it.
      force: changes > 0,
    );
    if (error != null) _showError(error);
  }

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
        child: Text(text,
            style: TextStyle(color: context.branchi.muted, fontSize: 11)),
      );

  Widget _worktreeRow(Worktree worktree) {
    final b = context.branchi;
    final changes = _changes[worktree.path] ?? 0;
    final small = TextStyle(fontSize: 11, color: b.muted);
    return SizedBox(
      width: _menuWidth,
      child: Row(
        children: [
          Expanded(
            child: MenuItemButton(
              onPressed: worktree.isCurrent || worktree.missing
                  ? null
                  : () => widget.onOpenWorktree(worktree.path),
              leadingIcon: Icon(
                Icons.folder_copy_outlined,
                size: 14,
                color: worktree.isCurrent ? b.accent : b.muted,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: SizedBox(
                  width: _menuWidth - 100,
                  child: Row(
                    children: [
                      Expanded(
                        child: Tooltip(
                          message: worktree.path,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                worktree.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: b.fg, fontSize: 13),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                worktree.branch ?? 'HEAD',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: b.mono(fontSize: 11, color: b.muted),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      if (worktree.missing)
                        Text(translate('worktree_missing'),
                            style: small.copyWith(color: b.del))
                      else if (changes > 0)
                        Text(
                          translate('worktree_changes')
                              .replaceAll('{count}', '$changes'),
                          style: small.copyWith(color: b.mod),
                        ),
                      if (worktree.isCurrent) ...[
                        const SizedBox(width: 8),
                        Text(translate('worktree_current'), style: small),
                      ],
                      if (worktree.locked) ...[
                        const SizedBox(width: 6),
                        Icon(Icons.lock_outline, size: 13, color: b.muted),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          // Not a SubmenuButton: that opens on hover, so a click closes it.
          MenuAnchor(
            menuChildren: _worktreeActions(worktree),
            builder: (context, menu, _) => IconButton(
              tooltip: translate('bs_more'),
              icon: Icon(Icons.more_horiz, size: 16, color: b.muted),
              onPressed: () => menu.isOpen ? menu.close() : menu.open(),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  List<Widget> _worktreeActions(Worktree worktree) {
    final path = worktree.path;
    return [
      if (!worktree.missing) ...[
        MenuItemButton(
          onPressed: () => widget.onOpenWorktree(path, terminal: true),
          child: Text(translate('bs_open_terminal')),
        ),
        MenuItemButton(
          onPressed: () async {
            final error = await openInFileExplorer(path);
            if (error != null) _showError(error);
          },
          child: Text(translate('bs_open_explorer')),
        ),
      ],
      MenuItemButton(
        onPressed: () => Clipboard.setData(ClipboardData(text: path)),
        child: Text(translate('worktree_copy_path')),
      ),
      if (!worktree.isMain) ...[
        MenuItemButton(
          onPressed: () => _setLocked(worktree, !worktree.locked),
          child: Text(translate(
              worktree.locked ? 'worktree_unlock' : 'worktree_lock')),
        ),
        MenuItemButton(
          onPressed: worktree.locked || worktree.isCurrent
              ? null
              : () => _remove(worktree),
          child: Text(
            translate('worktree_remove'),
            style: worktree.locked || worktree.isCurrent
                ? null
                : TextStyle(color: context.branchi.del),
          ),
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final current = widget.controller.currentBranch;
    final detached = widget.controller.detached;
    final local = widget.controller.branches.where((br) => !br.isRemote).toList()
      ..sort((x, y) => x.name.compareTo(y.name));
    // Checked out in another folder, so it can only be opened there.
    final elsewhere = {
      for (final w in _worktrees)
        if (!w.isCurrent && !w.missing && w.branch != null) w.branch!: w.path,
    };
    return MenuAnchor(
      controller: _menu,
      onOpen: _load,
      alignmentOffset: const Offset(0, 6),
      style: const MenuStyle(
        minimumSize: WidgetStatePropertyAll(Size(_menuWidth, 0)),
      ),
      menuChildren: [
        _heading(translate('worktrees')),
        for (final worktree in _worktrees) _worktreeRow(worktree),
        MenuItemButton(
          onPressed: local.isEmpty ? null : _new,
          leadingIcon: Icon(Icons.add, size: 14, color: b.accent),
          child: Text(
            translate('worktree_new'),
            style: TextStyle(color: b.accent),
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 6),
          child: Divider(height: 1),
        ),
        _heading(translate('switch_branch')),
        if (detached != null)
          MenuItemButton(
            onPressed: () => _newBranchHere(detached),
            leadingIcon: Icon(Icons.add, size: 14, color: b.accent),
            child: Text(
              translate('detached_new_branch'),
              style: TextStyle(color: b.accent),
            ),
          ),
        for (final branch in local)
          MenuItemButton(
            onPressed: branch.isHead
                ? null
                : elsewhere.containsKey(branch.name)
                    ? () => widget.onOpenWorktree(elsewhere[branch.name]!)
                    : () => _checkout(branch.name),
            leadingIcon: SizedBox(
              width: 14,
              child: branch.isHead
                  ? Icon(Icons.check, size: 14, color: b.accent)
                  : elsewhere.containsKey(branch.name)
                      ? Icon(Icons.folder_copy_outlined,
                          size: 13, color: b.muted)
                      : null,
            ),
            child: Text(
              branch.name,
              style: b.mono(
                fontSize: 12,
                color: branch.isHead ? b.fg : b.muted,
              ),
            ),
          ),
      ],
      builder: (context, menu, _) => Tooltip(
        message:
            translate(detached == null ? 'branch_pill_tip' : 'detached_info'),
        child: Material(
          color: Colors.transparent,
          shape: StadiumBorder(side: b.hairline),
          child: InkWell(
            customBorder: const StadiumBorder(),
            hoverColor: b.hover,
            onTap: () => menu.isOpen ? menu.close() : menu.open(),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    detached == null ? Icons.call_split : Icons.commit,
                    size: 12,
                    color: detached == null ? b.muted : b.mod,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 200),
                      child: Text(
                        current ?? detached?.label ?? '—',
                        overflow: TextOverflow.ellipsis,
                        style: b.mono(
                          fontSize: 12,
                          color: detached == null ? null : b.mod,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.expand_more, size: 13, color: b.muted),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
