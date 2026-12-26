import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_locale.dart';
import '../repo/git_actions.dart';
import '../repo/models.dart';
import '../theme/app_theme.dart';
import '../widgets/form_row.dart';
import 'settings_widgets.dart';
import 'ssh_key_picker.dart';

/// The user's SSH keys, and which hosts use one of their own
/// (`~/.ssh/config`).
class SshSection extends StatefulWidget {
  const SshSection({super.key});

  @override
  State<SshSection> createState() => _SshSectionState();
}

class _SshSectionState extends State<SshSection> {
  List<SshKey>? _keys;
  List<SshHostKey>? _hosts;
  String? _keysError;
  String? _hostsError;

  @override
  void initState() {
    super.initState();
    _loadKeys();
    _loadHosts();
  }

  Future<void> _loadKeys() async {
    List<SshKey> keys = const [];
    String? error;
    try {
      keys = await GitActions.sshKeys();
    } catch (e) {
      error = e.toString();
    }
    if (!mounted) return;
    setState(() {
      _keys = keys;
      _keysError = error;
    });
  }

  Future<void> _loadHosts() async {
    List<SshHostKey> hosts = const [];
    String? error;
    try {
      hosts = await GitActions.sshHostKeys();
    } catch (e) {
      error = e.toString();
    }
    if (!mounted) return;
    setState(() {
      _hosts = hosts;
      _hostsError = error;
    });
  }

  void _say(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _create() async {
    final created = await showDialog<bool>(
      context: context,
      builder: (context) => const SshKeyDialog(),
    );
    if (created == true) await _loadKeys();
  }

  Future<void> _copy(SshKey key) async {
    await Clipboard.setData(ClipboardData(text: key.publicKey));
    if (mounted) _say(translate('ssh_public_copied'));
  }

  Future<void> _editHost([SshHostKey? existing]) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) =>
          SshHostKeyDialog(keys: _keys ?? const [], existing: existing),
    );
    if (saved == true) await _loadHosts();
  }

  Future<void> _removeHost(SshHostKey host) async {
    final result = await GitActions.setSshHostKey(host.host, null);
    if (!mounted) return;
    if (!result.isSuccess) _say(result.error!);
    await _loadHosts();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSectionTitle(
          title: translate('ssh_title'),
          subtitle: translate('ssh_description'),
        ),
        const SizedBox(height: 24),
        SettingsGroup(
          label: translate('ssh_keys'),
          trailing: TextButton.icon(
            onPressed: _keys == null ? null : _create,
            icon: const Icon(Icons.add, size: 14),
            label: Text(translate('ssh_new_key')),
          ),
          child: _list(b, _keys, _keysError, 'ssh_no_keys', _keyRow),
        ),
        const SizedBox(height: 24),
        SettingsGroup(
          label: translate('ssh_host_keys'),
          trailing: TextButton.icon(
            onPressed: _hosts == null ? null : _editHost,
            icon: const Icon(Icons.add, size: 14),
            label: Text(translate('cred_add_host')),
          ),
          child: _list(b, _hosts, _hostsError, 'ssh_no_host_keys', _hostRow),
        ),
      ],
    );
  }

  Widget _list<T>(
    BranchiColors b,
    List<T>? items,
    String? error,
    String empty,
    Widget Function(BranchiColors b, T item) row,
  ) {
    if (error != null || items == null || items.isEmpty) {
      return Text(
        error ?? (items == null ? '' : translate(empty)),
        style: TextStyle(fontSize: 12, color: error == null ? b.muted : b.del),
      );
    }
    return BorderedList(children: [for (final item in items) row(b, item)]);
  }

  Widget _row(
    BranchiColors b,
    String title,
    String details,
    List<Widget> actions,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, textDirection: TextDirection.ltr),
                const SizedBox(height: 2),
                Text(
                  details,
                  textDirection: TextDirection.ltr,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: b.muted),
                ),
              ],
            ),
          ),
          ...actions,
        ],
      ),
    );
  }

  Widget _keyRow(BranchiColors b, SshKey key) => _row(
    b,
    key.name,
    [
      key.kind,
      if (key.comment.isNotEmpty) key.comment,
      key.fingerprint,
    ].join(' · '),
    [
      IconButton(
        icon: const Icon(Icons.copy_outlined),
        tooltip: translate('ssh_copy_public'),
        onPressed: () => _copy(key),
      ),
    ],
  );

  Widget _hostRow(BranchiColors b, SshHostKey host) =>
      _row(b, host.host, host.path, [
        IconButton(
          icon: const Icon(Icons.edit_outlined),
          tooltip: translate('cred_edit_host'),
          onPressed: () => _editHost(host),
        ),
        IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: translate('remove'),
          onPressed: () => _removeHost(host),
        ),
      ]);
}

/// Creates a key pair in `~/.ssh`. Pops true once it's there.
class SshKeyDialog extends StatefulWidget {
  const SshKeyDialog({super.key});

  @override
  State<SshKeyDialog> createState() => _SshKeyDialogState();
}

class _SshKeyDialogState extends State<SshKeyDialog> {
  final _name = TextEditingController(text: 'id_ed25519');
  final _comment = TextEditingController();
  final _passphrase = TextEditingController();
  final _repeated = TextEditingController();
  String _kind = 'ed25519';
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _comment.dispose();
    _passphrase.dispose();
    _repeated.dispose();
    super.dispose();
  }

  void _setKind(String kind) => setState(() {
    if (_name.text == 'id_$_kind') _name.text = 'id_$kind';
    _kind = kind;
  });

  Future<void> _save() async {
    if (_passphrase.text != _repeated.text) {
      setState(() => _error = translate('ssh_passphrase_mismatch'));
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await GitActions.createSshKey(
      name: _name.text,
      kind: _kind,
      comment: _comment.text,
      passphrase: _passphrase.text,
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
      title: Text(translate('ssh_new_key')),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedPicker<String>(
                values: const ['ed25519', 'rsa'],
                selected: _kind,
                labelOf: (kind) => kind == 'rsa' ? 'RSA 4096' : 'Ed25519',
                onSelected: _setKind,
              ),
              gap,
              _field('ssh_file_name', _name),
              gap,
              _field('ssh_comment', _comment, hint: 'me@laptop'),
              gap,
              _field('ssh_passphrase', _passphrase, secret: true),
              const SizedBox(height: 8),
              Text(
                translate('ssh_passphrase_hint'),
                style: TextStyle(fontSize: 12, color: b.muted),
              ),
              gap,
              _field('ssh_passphrase_repeat', _repeated, secret: true),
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
          onPressed: _saving || _name.text.trim().isEmpty ? null : _save,
          child: Text(translate('ssh_create')),
        ),
      ],
    );
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    bool secret = false,
    String? hint,
  }) => FormRow(
    label: translate(label),
    child: TextField(
      controller: controller,
      obscureText: secret,
      textDirection: TextDirection.ltr,
      decoration: InputDecoration(hintText: hint),
      onChanged: (_) => setState(() {}),
    ),
  );
}

/// Chooses the key of a host. Pops true once it's saved.
class SshHostKeyDialog extends StatefulWidget {
  const SshHostKeyDialog({super.key, required this.keys, this.existing});

  final List<SshKey> keys;
  final SshHostKey? existing;

  @override
  State<SshHostKeyDialog> createState() => _SshHostKeyDialogState();
}

class _SshHostKeyDialogState extends State<SshHostKeyDialog> {
  late final _host = TextEditingController(text: widget.existing?.host);
  late String? _path = widget.existing?.path ?? widget.keys.firstOrNull?.path;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _host.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await GitActions.setSshHostKey(_host.text, _path);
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
                  enabled: widget.existing == null,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    hintText: 'git.example.com',
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              gap,
              FormRow(
                label: translate('ssh_key'),
                child: SshKeyPicker(
                  keys: widget.keys,
                  selected: _path,
                  onSelected: (path) => setState(() => _path = path),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                translate('ssh_host_key_hint'),
                style: TextStyle(fontSize: 12, color: b.muted),
              ),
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
          onPressed: _saving || _host.text.trim().isEmpty || _path == null
              ? null
              : _save,
          child: Text(translate('save')),
        ),
      ],
    );
  }
}
