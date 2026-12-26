import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../repo/confirm_dialog.dart';
import '../repo/git_actions.dart';
import '../repo/models.dart';
import '../theme/app_theme.dart';
import '../update/update_service.dart';
import '../widgets/form_row.dart';
import 'settings_widgets.dart';

const _gcmDownloadUrl =
    'https://github.com/git-ecosystem/git-credential-manager/releases/latest';

/// How to sign in to GitHub and GitLab hosts with Git Credential Manager
/// (`credential.https://<host>.*` in the global git config).
class CredentialsSection extends StatefulWidget {
  const CredentialsSection({super.key});

  @override
  State<CredentialsSection> createState() => _CredentialsSectionState();
}

class _CredentialsSectionState extends State<CredentialsSection> {
  GcmStatus? _gcm;
  List<CredentialHost>? _hosts;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
    _loadGcm();
  }

  Future<void> _loadGcm() async {
    try {
      final gcm = await GitActions.gcmStatus();
      if (mounted) setState(() => _gcm = gcm);
    } catch (_) {
      // Without the native library, which _load reports.
    }
  }

  Future<void> _load() async {
    try {
      final hosts = await GitActions.credentialHosts();
      if (!mounted) return;
      setState(() {
        _hosts = hosts;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _hosts = const [];
        _error = e.toString();
      });
    }
  }

  Future<void> _edit([CredentialHost? existing]) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => CredentialHostDialog(existing: existing),
    );
    if (saved == true) await _load();
  }

  Future<void> _remove(CredentialHost host) async {
    final confirmed = await confirmDanger(
      context,
      title: translate('cred_remove_host'),
      body: translate('cred_remove_host_confirm').replaceAll(
        '{host}',
        host.host,
      ),
      action: translate('remove'),
    );
    if (!confirmed) return;
    final result = await GitActions.removeCredentialHost(host.host);
    if (!mounted) return;
    if (!result.isSuccess) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result.error!)));
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final hosts = _hosts ?? const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSectionTitle(
          title: translate('cred_title'),
          subtitle: translate('cred_description'),
        ),
        const SizedBox(height: 24),
        if (_gcm != null) _gcmRow(b, _gcm!),
        const SizedBox(height: 24),
        SettingsGroup(
          label: translate('cred_hosts'),
          trailing: TextButton.icon(
            onPressed: _hosts == null ? null : _edit,
            icon: const Icon(Icons.add, size: 14),
            label: Text(translate('cred_add_host')),
          ),
          child: _error != null || hosts.isEmpty
              ? Text(
                  _error ??
                      (_hosts == null ? '' : translate('cred_no_hosts')),
                  style: TextStyle(
                    fontSize: 12,
                    color: _error == null ? b.muted : b.del,
                  ),
                )
              : BorderedList(
                  children: [for (final host in hosts) _hostRow(b, host)],
                ),
        ),
      ],
    );
  }

  Widget _gcmRow(BranchiColors b, GcmStatus gcm) {
    return Row(
      children: [
        Icon(
          gcm.installed ? Icons.check_circle_outline : Icons.error_outline,
          size: 16,
          color: gcm.installed ? b.muted : b.del,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            gcm.installed
                ? translate(
                    'cred_gcm_installed',
                  ).replaceAll('{version}', gcm.version ?? '')
                : translate('cred_gcm_missing'),
            style: TextStyle(fontSize: 12, color: b.muted),
          ),
        ),
        if (!gcm.installed) ...[
          const SizedBox(width: 12),
          TextButton(
            onPressed: () => UpdateService.openInBrowser(_gcmDownloadUrl),
            child: Text(translate('update_download')),
          ),
          TextButton(onPressed: _loadGcm, child: Text(translate('cred_check'))),
        ],
      ],
    );
  }

  Widget _hostRow(BranchiColors b, CredentialHost host) {
    final method = SignInMethod.of(host.methods);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(host.host, textDirection: TextDirection.ltr),
                const SizedBox(height: 2),
                Text(
                  '${host.provider.label} · '
                  '${method == null ? host.methods : signInMethodLabel(method)}',
                  style: TextStyle(fontSize: 12, color: b.muted),
                ),
              ],
            ),
          ),
          SignInButtons(host: host.host),
          IconButton(
            icon: const Icon(Icons.edit_outlined),
            tooltip: translate('cred_edit_host'),
            onPressed: () => _edit(host),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: translate('cred_remove_host'),
            onPressed: () => _remove(host),
          ),
        ],
      ),
    );
  }
}

String signInMethodLabel(SignInMethod method) =>
    translate('cred_method_${method.name}');

/// "Log in" and "Forget login" for [host]; with [repoPath], for the account
/// that repository uses.
class SignInButtons extends StatefulWidget {
  const SignInButtons({
    super.key,
    required this.host,
    this.repoPath,
    this.enabled = true,
  });

  final String host;
  final String? repoPath;
  final bool enabled;

  @override
  State<SignInButtons> createState() => _SignInButtonsState();
}

class _SignInButtonsState extends State<SignInButtons> {
  bool _busy = false;

  Future<void> _run(
    Future<GitActionResult> Function(String host, {String? repoPath}) action,
    String done,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    final result = await action(widget.host, repoPath: widget.repoPath);
    if (!mounted) return;
    setState(() => _busy = false);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.error ?? translate(done).replaceAll('{host}', widget.host),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled && !_busy;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton(
          onPressed: enabled
              ? () => _run(GitActions.signIn, 'cred_logged_in')
              : null,
          child: Text(translate(_busy ? 'cred_waiting' : 'cred_log_in')),
        ),
        TextButton(
          onPressed: enabled
              ? () => _run(GitActions.signOut, 'cred_forgotten')
              : null,
          child: Text(translate('cred_forget')),
        ),
      ],
    );
  }
}

/// Adds a host, or edits [existing]. Pops true once it's saved.
class CredentialHostDialog extends StatefulWidget {
  const CredentialHostDialog({super.key, this.existing});

  final CredentialHost? existing;

  @override
  State<CredentialHostDialog> createState() => _CredentialHostDialogState();
}

class _CredentialHostDialogState extends State<CredentialHostDialog> {
  late final _host = TextEditingController(text: widget.existing?.host);
  late final _clientId = TextEditingController(text: widget.existing?.clientId);
  late final _secret = TextEditingController(
    text: widget.existing?.clientSecret,
  );
  late CredentialProvider _provider =
      widget.existing?.provider ?? CredentialProvider.gitlab;

  /// As saved, so a list Branchi has no button for is kept.
  late String _methods =
      widget.existing?.methods ?? SignInMethod.browser.gcmName;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _host.dispose();
    _clientId.dispose();
    _secret.dispose();
    super.dispose();
  }

  /// GCM only comes with an OAuth application for gitlab.com.
  bool get _needsApp =>
      _provider == CredentialProvider.gitlab &&
      (_methods.isEmpty || _methods.contains('browser')) &&
      !RegExp(
        r'^\s*(https://)?gitlab\.com(/|\s*$)',
        caseSensitive: false,
      ).hasMatch(_host.text);

  Future<void> _save() async {
    if (_needsApp && _methods.isNotEmpty && _clientId.text.trim().isEmpty) {
      setState(() => _error = translate('cred_client_id_required'));
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await GitActions.setCredentialHost(
      CredentialHost(
        host: _host.text,
        provider: _provider,
        methods: _methods,
        clientId: _needsApp ? _clientId.text : '',
        clientSecret: _needsApp ? _secret.text : '',
      ),
      replaces: widget.existing?.host,
    );
    if (!mounted) return;
    if (result.isSuccess) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    const gap = SizedBox(height: 18);
    return AlertDialog(
      title: Text(
        translate(widget.existing == null ? 'cred_add_host' : 'cred_edit_host'),
      ),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FormRow(
                label: translate('cred_host'),
                child: TextField(
                  controller: _host,
                  autofocus: widget.existing == null,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    hintText: 'gitlab.example.com',
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              gap,
              SegmentedPicker<CredentialProvider>(
                values: CredentialProvider.values,
                selected: _provider,
                labelOf: (provider) => provider.label,
                onSelected: (provider) => setState(() => _provider = provider),
              ),
              gap,
              FormRow(
                label: translate('cred_method'),
                child: SegmentedPicker<SignInMethod>(
                  values: SignInMethod.values,
                  selected: SignInMethod.of(_methods),
                  labelOf: signInMethodLabel,
                  onSelected: (method) =>
                      setState(() => _methods = method.gcmName),
                ),
              ),
              if (_needsApp) ...[
                gap,
                Text(
                  translate('cred_gitlab_app_hint'),
                  style: TextStyle(fontSize: 12, color: b.muted),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  'Redirect URI: http://127.0.0.1/\n'
                  'Scopes: read_repository, write_repository\n'
                  'Confidential: off',
                  textDirection: TextDirection.ltr,
                  style: b.mono(fontSize: 12, color: b.muted),
                ),
                gap,
                FormRow(
                  label: translate('cred_client_id'),
                  child: TextField(
                    controller: _clientId,
                    textDirection: TextDirection.ltr,
                  ),
                ),
                gap,
                FormRow(
                  label: translate('cred_client_secret'),
                  child: TextField(
                    controller: _secret,
                    obscureText: true,
                    textDirection: TextDirection.ltr,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  translate('cred_secret_hint'),
                  style: TextStyle(fontSize: 12, color: b.muted),
                ),
              ],
              if (_error != null) ...[
                gap,
                Text(_error!, style: TextStyle(fontSize: 12, color: b.del)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(translate('cancel')),
        ),
        FilledButton(
          onPressed: _saving || _host.text.trim().isEmpty ? null : _save,
          child: Text(translate('save')),
        ),
      ],
    );
  }
}
