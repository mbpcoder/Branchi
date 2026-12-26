import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../settings/credentials_section.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_theme.dart';
import 'git_actions.dart';
import 'models.dart';

/// Chooses the account one repository uses on each `https://` host of its
/// remotes, so two accounts on one host can be kept apart. Shows nothing
/// without such remotes.
class RepoAccountsForm extends StatefulWidget {
  const RepoAccountsForm({super.key, required this.repoPath});

  final String repoPath;

  @override
  State<RepoAccountsForm> createState() => _RepoAccountsFormState();
}

class _RepoAccountsFormState extends State<RepoAccountsForm> {
  List<RepoAccount> _accounts = const [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final accounts = await GitActions.repoAccounts(widget.repoPath);
      if (!mounted) return;
      setState(() {
        _accounts = accounts;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    if (_accounts.isEmpty && _error == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: SettingsGroup(
        label: translate('cred_accounts'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _error ?? translate('cred_accounts_hint'),
              style: TextStyle(
                fontSize: 12,
                color: _error == null ? b.muted : b.del,
              ),
            ),
            for (final account in _accounts)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: _AccountRow(
                  key: ValueKey(account.host),
                  repoPath: widget.repoPath,
                  account: account,
                  onSaved: _load,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AccountRow extends StatefulWidget {
  const _AccountRow({
    super.key,
    required this.repoPath,
    required this.account,
    required this.onSaved,
  });

  final String repoPath;
  final RepoAccount account;
  final Future<void> Function() onSaved;

  @override
  State<_AccountRow> createState() => _AccountRowState();
}

class _AccountRowState extends State<_AccountRow> {
  late final _controller = TextEditingController(
    text: widget.account.urlUsername ?? widget.account.account,
  );
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _inUrl => widget.account.urlUsername != null;

  bool get _changed =>
      !_inUrl && _controller.text.trim() != (widget.account.account ?? '');

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await GitActions.setRepoAccount(
      widget.repoPath,
      widget.account.host,
      _controller.text,
    );
    if (result.isSuccess) await widget.onSaved();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final note = _error ?? (_inUrl ? translate('cred_account_in_url') : null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                widget.account.host,
                textDirection: TextDirection.ltr,
                style: b.mono(fontSize: 12, color: b.muted),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            SignInButtons(
              host: widget.account.host,
              repoPath: widget.repoPath,
              // They use what is saved.
              enabled: !_changed && !_saving,
            ),
          ],
        ),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _controller,
                enabled: !_inUrl && !_saving,
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(
                  hintText: translate('cred_account_default'),
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) {
                  if (_changed && !_saving) _save();
                },
              ),
            ),
            const SizedBox(width: 12),
            FilledButton(
              onPressed: _changed && !_saving ? _save : null,
              child: Text(translate('save')),
            ),
          ],
        ),
        if (note != null) ...[
          const SizedBox(height: 8),
          Text(
            note,
            style: TextStyle(
              fontSize: 12,
              color: _error == null ? b.muted : b.del,
            ),
          ),
        ],
      ],
    );
  }
}
