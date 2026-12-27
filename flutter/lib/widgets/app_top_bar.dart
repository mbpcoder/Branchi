import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../models/repo_tab.dart';
import '../repo/choose_remote.dart';
import '../repo/file_explorer.dart';
import '../repo/git_actions.dart';
import '../repo/hooks/hooks_dialog.dart';
import '../repo/lfs/lfs_dialog.dart';
import '../repo/remotes_dialog.dart';
import '../repo/repo_controller.dart';
import '../repo/submodules/submodules_dialog.dart';
import '../shortcuts/app_shortcuts.dart';
import '../theme/app_theme.dart';
import 'auto_pull_button.dart';
import 'branch_pill.dart';
import 'tab_bar_row.dart';

/// Height of the first row of [AppTopBar] (title + tabs).
const double kAppTopBarHeight = 44;

/// Height of the active repository's toolbar, the second row.
const double kRepoToolbarHeight = 46;

/// The window's top area, outermost first:
///
/// 1. `Branchi  [tab] [tab] [+]  …  ☾ 📌 ⚙` - the open tabs, with the
///    app-wide buttons.
/// 2. `[branch]  [History | Changes N | Files | TODO | Report]  …
///    📁 >_ ⚙ [submodules] [hooks] [LFS]  [● Auto 1:42 ▾]  Fetch  Pull  [Push]` - the selected tab's
///    repository toolbar; only when that tab has a repository open
///    ([controller] non-null).
///
/// Everything under the tabs belongs to the selected tab.
class AppTopBar extends StatelessWidget {
  const AppTopBar({
    super.key,
    required this.tabs,
    required this.activeIndex,
    required this.onSelectTab,
    required this.onCloseTab,
    required this.onAddTab,
    required this.controller,
    required this.onOpenSettings,
    required this.isDark,
    required this.onToggleTheme,
    required this.isPinned,
    required this.onTogglePin,
    required this.onOpenWorktree,
    required this.onRemovingWorktree,
    this.repoPath,
    this.onOpenTerminal,
  });

  final List<RepoTab> tabs;
  final int activeIndex;
  final ValueChanged<int> onSelectTab;
  final ValueChanged<int> onCloseTab;
  final VoidCallback onAddTab;

  /// The active tab's repository controller; `null` on a start-page tab.
  final RepoController? controller;

  final VoidCallback onOpenSettings;
  final bool isDark;
  final VoidCallback onToggleTheme;
  final bool isPinned;
  final VoidCallback onTogglePin;

  /// See [BranchPill].
  final void Function(String path, {bool terminal}) onOpenWorktree;
  final ValueChanged<String> onRemovingWorktree;

  /// The active tab's repository folder, for the file explorer and git
  /// config buttons.
  final String? repoPath;

  /// Opens a new terminal in the repository (same as the branch menu's
  /// "Open in terminal").
  final VoidCallback? onOpenTerminal;

  @override
  Widget build(BuildContext context) {
    final controller = this.controller;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTitleRow(context),
        if (controller != null)
          ListenableBuilder(
            listenable: controller,
            builder: (context, _) => _buildRepoToolbar(context, controller),
          ),
      ],
    );
  }

  Widget _buildTitleRow(BuildContext context) {
    final b = context.branchi;
    return Container(
      height: kAppTopBarHeight,
      padding: const EdgeInsetsDirectional.only(start: 20, end: 12),
      decoration: BoxDecoration(
        color: b.bg,
        border: Border(bottom: BorderSide(color: b.line)),
      ),
      child: Row(
        children: [
          Text(
            'Branchi',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              letterSpacing: -0.13,
              color: b.fg,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: TabBarRow(
              tabs: tabs,
              activeIndex: activeIndex,
              onSelect: onSelectTab,
              onClose: onCloseTab,
              onAddTab: onAddTab,
              embedded: true,
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: isDark
                ? translate('switch_to_light_mode')
                : translate('switch_to_dark_mode'),
            icon: Icon(
              isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
            ),
            onPressed: onToggleTheme,
          ),
          IconButton(
            tooltip: isPinned
                ? translate('unpin_window')
                : translate('pin_window'),
            icon: Icon(isPinned ? Icons.push_pin : Icons.push_pin_outlined),
            onPressed: onTogglePin,
          ),
          IconButton(
            tooltip: translate('settings'),
            icon: const Icon(Icons.settings_outlined),
            onPressed: onOpenSettings,
          ),
        ],
      ),
    );
  }

  Future<void> _openFileExplorer(BuildContext context, String path) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final error = await openInFileExplorer(path);
    if (error != null) {
      messenger?.showSnackBar(SnackBar(content: Text(error)));
    }
  }

  Widget _buildRepoToolbar(BuildContext context, RepoController controller) {
    final b = context.branchi;
    final path = repoPath;
    final tools = <_Tool>[
      if (path != null)
        (
          label: translate('bs_open_explorer'),
          icon: Icons.folder_open_outlined,
          onTap: () => _openFileExplorer(context, path),
        ),
      if (onOpenTerminal != null)
        (
          label: translate('bs_open_terminal'),
          icon: Icons.terminal,
          onTap: onOpenTerminal,
        ),
      if (path != null) ...[
        (
          label: translate('bs_git_config'),
          icon: Icons.settings_outlined,
          onTap: () => showRemotesDialog(
            context,
            path,
            onChanged: controller.refresh,
          ),
        ),
        (
          label: translate('submodules'),
          icon: Icons.account_tree_outlined,
          onTap: () => showSubmodulesDialog(
            context,
            repo: path,
            onOpen: onOpenWorktree,
            onChanged: controller.refresh,
          ),
        ),
        (
          label: translate('hooks'),
          icon: Icons.phishing,
          onTap: () => showHooksDialog(
            context,
            repo: path,
            onChanged: controller.refresh,
          ),
        ),
        (
          label: 'Git LFS',
          icon: Icons.inventory_2_outlined,
          onTap: () => showLfsDialog(
            context,
            repo: path,
            onChanged: controller.refresh,
          ),
        ),
      ],
    ];
    // A narrow window, such as a zoomed one, keeps the room for the section
    // tabs: the tools move into a menu, then Fetch and Pull too.
    return LayoutBuilder(builder: (context, constraints) {
    final toolsInMenu = constraints.maxWidth < _toolsInMenuBelow;
    final remoteInMenu = constraints.maxWidth < _remoteInMenuBelow;
    return Container(
      height: kRepoToolbarHeight,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(
        color: b.bg,
        border: Border(bottom: BorderSide(color: b.line)),
      ),
      child: Row(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                children: [
                  Flexible(
                    child: BranchPill(
                      controller: controller,
                      onOpenWorktree: onOpenWorktree,
                      onRemovingWorktree: onRemovingWorktree,
                    ),
                  ),
                  const SizedBox(width: 24),
                  // In a narrow window the sections shrink, leaving some
                  // room for the branch.
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: math.max(0, constraints.maxWidth - 24 - 96 - 12),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _SectionTabs(controller: controller),
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
            ),
          ),
          if (toolsInMenu)
            _ToolsMenu(
              tools: tools,
              busy: remoteInMenu &&
                  (controller.isFetching || controller.isPulling),
              remote: [
                if (remoteInMenu) ...[
                  (
                    label: translate('fetch'),
                    icon: Icons.sync,
                    onTap: controller.isFetching
                        ? null
                        : () => _runRemote(context, controller.fetch),
                  ),
                  (
                    label: translate('pull'),
                    icon: Icons.arrow_downward,
                    onTap: controller.isPulling ||
                            controller.currentBranch == null
                        ? null
                        : () => _runRemote(context, controller.pull),
                  ),
                ],
              ],
            )
          else
            for (final tool in tools) ...[
              _HoverBox(
                tooltip: tool.label,
                onTap: tool.onTap,
                padding: const EdgeInsets.all(6),
                child: Icon(tool.icon, size: 16, color: b.muted),
              ),
              const SizedBox(width: 4),
            ],
          if (tools.isNotEmpty)
            Container(
              width: 1,
              height: 18,
              margin: const EdgeInsets.symmetric(horizontal: 8),
              color: b.line,
            ),
          AutoPullButton(
            watcher: controller.watcher,
            isBusy: controller.isPulling,
          ),
          const SizedBox(width: 12),
          _RemoteActions(controller: controller, pushOnly: remoteInMenu),
        ],
      ),
    );
    });
  }
}

/// Toolbar widths, in English about where the section tabs would shrink.
const double _toolsInMenuBelow = 1000;
const double _remoteInMenuBelow = 800;

/// A toolbar button or menu entry; disabled without [onTap].
typedef _Tool = ({String label, IconData icon, VoidCallback? onTap});

/// The toolbar's buttons that a narrow window has no room for.
class _ToolsMenu extends StatelessWidget {
  const _ToolsMenu({
    required this.tools,
    required this.remote,
    required this.busy,
  });

  final List<_Tool> tools;

  /// Fetch and Pull, if they are here too.
  final List<_Tool> remote;

  /// Shows a spinner, while one of [remote] runs.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    Widget item(_Tool tool) => MenuItemButton(
          onPressed: tool.onTap,
          leadingIcon: Icon(tool.icon, size: 14, color: b.muted),
          child: Text(tool.label),
        );
    return MenuAnchor(
      alignmentOffset: const Offset(0, 6),
      menuChildren: [
        for (final tool in remote) item(tool),
        if (remote.isNotEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: Divider(height: 1),
          ),
        for (final tool in tools) item(tool),
      ],
      builder: (context, menu, _) => _HoverBox(
        tooltip: translate('bs_more'),
        onTap: () => menu.isOpen ? menu.close() : menu.open(),
        padding: const EdgeInsets.all(6),
        child: SizedBox.square(
          dimension: 16,
          child: busy
              ? Padding(
                  padding: const EdgeInsets.all(2),
                  child: CircularProgressIndicator(
                    strokeWidth: 1.5,
                    color: b.muted,
                  ),
                )
              : Icon(Icons.more_horiz, size: 16, color: b.muted),
        ),
      ),
    );
  }
}

/// `[History | Changes N | Files | TODO | Report]` segmented control.
class _SectionTabs extends StatelessWidget {
  const _SectionTabs({required this.controller});

  final RepoController controller;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    Widget segment(
      RepoSection section,
      String label,
      AppShortcut shortcut, {
      int? count,
    }) {
      final selected = controller.section == section;
      return Tooltip(
        message: AppShortcuts.labelOf(context, shortcut),
        waitDuration: const Duration(milliseconds: 500),
        child: GestureDetector(
        onTap: () => controller.section = section,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(
              color: selected ? b.bg : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    color: selected ? b.fg : b.muted,
                    fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                  ),
                ),
                if (count != null && count > 0) ...[
                  const SizedBox(width: 5),
                  Text('$count', style: TextStyle(color: b.accent)),
                ],
              ],
            ),
          ),
        ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: b.hover,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          segment(RepoSection.history, translate('history'),
              AppShortcut.history),
          const SizedBox(width: 4),
          segment(
            RepoSection.changes,
            translate('changes'),
            AppShortcut.changes,
            count: controller.changesCount,
          ),
          const SizedBox(width: 4),
          segment(RepoSection.files, translate('files'), AppShortcut.files),
          const SizedBox(width: 4),
          segment(RepoSection.todo, translate('todo'), AppShortcut.todo),
          const SizedBox(width: 4),
          segment(RepoSection.report, translate('report'), AppShortcut.report),
        ],
      ),
    );
  }
}

/// Runs a fetch, pull or push and shows why it failed, if it did.
Future<void> _runRemote(
  BuildContext context,
  Future<GitActionResult?> Function() action,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final result = await action();
  if (result != null && !result.isSuccess) {
    messenger?.showSnackBar(SnackBar(content: Text(result.error!)));
  }
}

/// Fetch / Pull / [Push] buttons, backed by [RepoController] (which calls
/// [GitActions]). Failures are shown in a snackbar; every run is recorded
/// in the action log (shown in the footer and the logs panel).
class _RemoteActions extends StatelessWidget {
  const _RemoteActions({required this.controller, required this.pushOnly});

  final RepoController controller;

  /// Fetch and Pull are in the [_ToolsMenu].
  final bool pushOnly;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final hasBranch = controller.currentBranch != null;
    final branch = controller.currentBranchEntry;
    final isNew = branch != null && !branch.hasUpstream;

    Widget label(String text, bool busy, Color color) {
      if (!busy) return Text(text);
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 10,
            height: 10,
            child: CircularProgressIndicator(strokeWidth: 1.5, color: color),
          ),
          const SizedBox(width: 6),
          Text(text),
        ],
      );
    }

    final quiet = TextButton.styleFrom(
      foregroundColor: b.muted,
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400),
    );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!pushOnly) ...[
        Tooltip(
          message: translate('fetch_tooltip'),
          child: TextButton(
            style: quiet,
            onPressed: controller.isFetching
                ? null
                : () => _runRemote(context, controller.fetch),
            child: label(translate('fetch'), controller.isFetching, b.muted),
          ),
        ),
        const SizedBox(width: 4),
        Tooltip(
          message: translate(
            controller.detached == null ? 'pull_tooltip' : 'detached_no_branch',
          ),
          child: TextButton(
            style: quiet,
            onPressed: controller.isPulling || !hasBranch
                ? null
                : () => _runRemote(context, controller.pull),
            child: label(translate('pull'), controller.isPulling, b.muted),
          ),
        ),
        const SizedBox(width: 8),
        ],
        Tooltip(
          message: translate(
            controller.detached != null
                ? 'detached_no_branch'
                : isNew
                    ? 'publish_tooltip'
                    : 'push_tooltip',
          ),
          child: FilledButton(
            onPressed: controller.isPushing || !hasBranch
                ? null
                : () => _runRemote(
                      context,
                      () => pushBranch(
                        context,
                        controller.repoPath,
                        branch,
                        (remote, skipHooks) => controller.push(
                          remote: remote,
                          skipHooks: skipHooks,
                        ),
                        onChanged: controller.refresh,
                        onConflicts: () =>
                            controller.section = RepoSection.changes,
                      ),
                    ),
            child: label(translate(isNew ? 'publish' : 'push'), controller.isPushing, b.bg),
          ),
        ),
      ],
    );
  }
}

/// A small hoverable, clickable box with a 6px radius.
class _HoverBox extends StatefulWidget {
  const _HoverBox({
    required this.child,
    required this.onTap,
    this.tooltip,
    this.padding = EdgeInsets.zero,
  });

  final Widget child;
  final VoidCallback? onTap;
  final String? tooltip;
  final EdgeInsetsGeometry padding;

  @override
  State<_HoverBox> createState() => _HoverBoxState();
}

class _HoverBoxState extends State<_HoverBox> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    Widget box = MouseRegion(
      cursor: widget.onTap == null
          ? SystemMouseCursors.basic
          : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          padding: widget.padding,
          decoration: BoxDecoration(
            color: _hovered && widget.onTap != null
                ? b.hover
                : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: widget.child,
        ),
      ),
    );
    if (widget.tooltip != null) {
      box = Tooltip(message: widget.tooltip!, child: box);
    }
    return box;
  }
}
