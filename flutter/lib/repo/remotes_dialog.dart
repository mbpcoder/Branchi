import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_theme.dart';
import 'branch_pins.dart';
import 'git_actions.dart';
import 'models.dart';
import 'repo_accounts_form.dart';
import 'repo_proxy_form.dart';
import 'repo_ssh_form.dart';

/// The repository's git config: its remotes, with actions to add, edit
/// (change URL) and remove them, its accounts and its proxy. Opened from the gear icon in
/// the repository toolbar and from the branches sidebar's menu.
///
/// [onChanged] runs after each change to the remotes.
Future<void> showRemotesDialog(
  BuildContext context,
  String repoPath, {
  VoidCallback? onChanged,
}) {
  return showDialog<void>(
    context: context,
    builder: (context) => _RemotesDialog(
      repoPath: repoPath,
      onChanged: onChanged,
    ),
  );
}

class _RemotesDialog extends StatefulWidget {
  const _RemotesDialog({required this.repoPath, this.onChanged});

  final String repoPath;
  final VoidCallback? onChanged;

  @override
  State<_RemotesDialog> createState() => _RemotesDialogState();
}

class _RemotesDialogState extends State<_RemotesDialog> {
  List<RemoteEntry>? _remotes;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final remotes = await GitActions.remotes(widget.repoPath);
      if (!mounted) return;
      setState(() {
        _remotes = remotes;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _remotes = const [];
        _error = e.toString();
      });
    }
  }

  Future<void> _addOrEditRemote({RemoteEntry? existing}) async {
    final nameController = TextEditingController(text: existing?.name ?? '');
    final urlController = TextEditingController(text: existing?.url ?? '');
    final formKey = GlobalKey<FormState>();
    final isEdit = existing != null;

    final result = await showDialog<(String, String)>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          isEdit ? translate('edit_remote') : translate('add_remote'),
        ),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: nameController,
                decoration: InputDecoration(labelText: translate('remote_name')),
                validator: (value) => (value == null || value.trim().isEmpty)
                    ? translate('remote_name_required')
                    : null,
              ),
              TextFormField(
                controller: urlController,
                decoration: InputDecoration(labelText: translate('remote_url')),
                validator: (value) => (value == null || value.trim().isEmpty)
                    ? translate('remote_url_required')
                    : null,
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
            onPressed: () {
              if (formKey.currentState?.validate() != true) return;
              Navigator.of(context).pop((
                nameController.text.trim(),
                urlController.text.trim(),
              ));
            },
            child: Text(isEdit ? translate('save') : translate('add')),
          ),
        ],
      ),
    );

    if (result == null) return;
    final (name, url) = result;

    final actionResult = isEdit
        ? await _saveRemote(existing, name, url)
        : await GitActions.addRemote(widget.repoPath, name, url);
    await _afterChange(actionResult);
  }

  /// Applies what changed: the name first, then the URL.
  Future<GitActionResult> _saveRemote(
    RemoteEntry existing,
    String name,
    String url,
  ) async {
    if (name != existing.name) {
      final renamed =
          await GitActions.renameRemote(widget.repoPath, existing.name, name);
      if (!renamed.isSuccess) return renamed;
      await BranchPins.renameRemote(widget.repoPath, existing.name, name);
    }
    if (url == existing.url) return const GitActionResult.success();
    return GitActions.setRemoteUrl(widget.repoPath, name, url);
  }

  /// Shows [result]'s error, if any, and reloads: a failed edit can still
  /// have renamed the remote.
  Future<void> _afterChange(GitActionResult result) async {
    widget.onChanged?.call();
    if (!mounted) return;
    if (!result.isSuccess) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result.error!)),
      );
    }
    await _load();
  }

  Future<void> _removeRemote(RemoteEntry remote) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(translate('remove_remote')),
        content: Text(translate('remove_remote_confirm').replaceAll(
          '{name}',
          remote.name,
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(translate('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(translate('remove')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await _afterChange(
      await GitActions.removeRemote(widget.repoPath, remote.name),
    );
  }

  @override
  Widget build(BuildContext context) {
    final remotes = _remotes;
    final b = context.branchi;
    return AlertDialog(
      title: Text(translate('git_config')),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingsGroup(
                label: translate('git_remotes'),
                trailing: TextButton.icon(
                  onPressed: () => _addOrEditRemote(),
                  icon: const Icon(Icons.add, size: 14),
                  label: Text(translate('add_remote')),
                ),
                child: _remoteList(b, remotes),
              ),
              if (remotes != null) ...[
                RepoAccountsForm(
                  // Starts over when the remotes change.
                  key: ValueKey(remotes.map((r) => r.url).join('\n')),
                  repoPath: widget.repoPath,
                ),
                RepoSshForm(
                  key: ValueKey(('ssh', remotes.map((r) => r.url).join('\n'))),
                  repoPath: widget.repoPath,
                ),
              ],
              const SizedBox(height: 24),
              if (remotes != null)
                RepoProxyForm(
                  key: ValueKey((
                    'proxy',
                    remotes.map((r) => '${r.name} ${r.url}').join('\n'),
                  )),
                  repoPath: widget.repoPath,
                  remotes: [
                    // Others don't use a proxy.
                    for (final remote in remotes)
                      if (remote.url.toLowerCase().startsWith('http'))
                        remote.name,
                  ],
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

  Widget _remoteList(BranchiColors b, List<RemoteEntry>? remotes) {
    return remotes == null
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        _error!,
                        style: TextStyle(color: b.del, fontSize: 12),
                      ),
                    ),
                  if (remotes.isEmpty && _error == null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Text(
                        translate('no_remotes_configured'),
                        style: TextStyle(color: b.muted),
                      ),
                    ),
                  for (var i = 0; i < remotes.length; i++)
                    Container(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        border: Border(
                          top: i == 0 ? BorderSide.none : b.hairline,
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  remotes[i].name,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  remotes[i].url,
                                  style: b.mono(fontSize: 12, color: b.muted),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.edit_outlined),
                            tooltip: translate('edit_remote'),
                            onPressed: () =>
                                _addOrEditRemote(existing: remotes[i]),
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline),
                            tooltip: translate('remove_remote'),
                            onPressed: () => _removeRemote(remotes[i]),
                          ),
                        ],
                      ),
                    ),
                ],
              );
  }
}
