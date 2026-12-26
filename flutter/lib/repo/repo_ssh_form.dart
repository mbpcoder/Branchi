import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../settings/settings_widgets.dart';
import '../settings/ssh_key_picker.dart';
import '../theme/app_theme.dart';
import 'git_actions.dart';
import 'models.dart';

/// Chooses the key one repository uses for SSH. Shows nothing without a
/// remote that uses SSH, unless a key is set.
class RepoSshForm extends StatefulWidget {
  const RepoSshForm({super.key, required this.repoPath});

  final String repoPath;

  @override
  State<RepoSshForm> createState() => _RepoSshFormState();
}

class _RepoSshFormState extends State<RepoSshForm> {
  RepoSshKey? _key;
  List<SshKey> _keys = const [];
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final key = await GitActions.repoSshKey(widget.repoPath);
      final keys = key.isShown ? await GitActions.sshKeys() : _keys;
      if (!mounted) return;
      setState(() {
        _key = key;
        _keys = keys;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _save(String? path) async {
    setState(() => _saving = true);
    final result = await GitActions.setRepoSshKey(widget.repoPath, path);
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = result.error;
    });
    if (result.isSuccess) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final key = _key;
    if (_error == null && !(key?.isShown ?? false)) {
      return const SizedBox.shrink();
    }
    final command = key?.command;
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: SettingsGroup(
        label: translate('ssh_repo_key'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _error ??
                  (command == null
                      ? translate('ssh_repo_key_hint')
                      : translate(
                          'ssh_repo_command',
                        ).replaceAll('{command}', command)),
              style: TextStyle(
                fontSize: 12,
                color: _error == null ? b.muted : b.del,
              ),
            ),
            if (key != null) ...[
              const SizedBox(height: 12),
              SshKeyPicker(
                keys: _keys,
                selected: key.path,
                allowDefault: true,
                onSelected: _saving ? null : _save,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
