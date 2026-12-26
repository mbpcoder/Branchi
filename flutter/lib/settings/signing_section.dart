import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../repo/git_actions.dart';
import '../repo/models.dart';
import '../theme/app_theme.dart';
import '../widgets/form_row.dart';
import 'settings_widgets.dart';
import 'ssh_key_picker.dart';

/// Whether commits and tags are signed, and with which key (`commit.gpgsign`
/// and the like in the global git config).
class SigningSection extends StatefulWidget {
  const SigningSection({super.key});

  @override
  State<SigningSection> createState() => _SigningSectionState();
}

class _SigningSectionState extends State<SigningSection> {
  bool _busy = true;
  bool _commits = false;
  bool _tags = false;
  String _format = SigningSettings.openpgp;

  /// The key of each format, so that switching between them keeps both.
  final Map<String, String?> _keys = {};
  List<GpgKey> _gpgKeys = const [];
  List<SshKey> _sshKeys = const [];

  /// Why the GPG keys couldn't be listed.
  String? _gpgError;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
    _loadGpgKeys();
    _loadSshKeys();
  }

  Future<void> _load() async {
    try {
      final settings = await GitActions.globalSigning();
      if (!mounted) return;
      setState(() {
        _commits = settings.commits;
        _tags = settings.tags;
        _format = settings.format;
        _keys[settings.format] = settings.key;
        _busy = false;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _loadGpgKeys() async {
    try {
      final keys = await GitActions.gpgKeys();
      if (mounted) setState(() => _gpgKeys = keys);
    } catch (e) {
      if (mounted) setState(() => _gpgError = e.toString());
    }
  }

  Future<void> _loadSshKeys() async {
    try {
      final keys = await GitActions.sshKeys();
      if (mounted) setState(() => _sshKeys = keys);
    } catch (_) {
      // Another file can still be chosen.
    }
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await GitActions.setGlobalSigning(
      SigningSettings(
        commits: _commits,
        tags: _tags,
        format: _format,
        key: _keys[_format],
      ),
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = result.error;
    });
    if (result.isSuccess) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(translate('saved'))));
    }
  }

  void _change(VoidCallback change) => setState(() {
    change();
    _error = null;
  });

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final ssh = _format == SigningSettings.ssh;
    final known = ssh || _format == SigningSettings.openpgp;
    final needsKey = ssh && (_commits || _tags) && _keys[_format] == null;
    final note = ssh ? null : _gpgError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSectionTitle(
          title: translate('signing_title'),
          subtitle: translate('signing_description'),
        ),
        const SizedBox(height: 24),
        HairlineList(
          children: [
            SettingsToggleRow(
              title: translate('signing_commits'),
              value: _commits,
              onChanged: _busy
                  ? null
                  : (value) => _change(() => _commits = value),
            ),
            SettingsToggleRow(
              title: translate('signing_tags'),
              hint: translate('signing_tags_hint'),
              value: _tags,
              onChanged: _busy ? null : (value) => _change(() => _tags = value),
            ),
          ],
        ),
        const SizedBox(height: 24),
        SegmentedPicker<String>(
          values: const [SigningSettings.openpgp, SigningSettings.ssh],
          selected: _format,
          labelOf: (format) => format == SigningSettings.ssh ? 'SSH' : 'GPG',
          onSelected: _busy
              ? null
              : (format) => _change(() => _format = format),
        ),
        const SizedBox(height: 18),
        if (known)
          FormRow(
            label: translate('signing_key'),
            child: ssh
                ? SshKeyPicker(
                    keys: _sshKeys,
                    selected: _keys[_format],
                    onSelected: _busy
                        ? null
                        : (key) => _change(() => _keys[_format] = key),
                  )
                : _GpgKeyPicker(
                    keys: _gpgKeys,
                    selected: _keys[_format],
                    onSelected: _busy
                        ? null
                        : (key) => _change(() => _keys[_format] = key),
                  ),
          ),
        const SizedBox(height: 8),
        Text(
          _error ??
              note ??
              translate(ssh ? 'signing_ssh_hint' : 'signing_gpg_hint'),
          style: TextStyle(
            fontSize: 12,
            color: _error == null && note == null ? b.muted : b.del,
          ),
        ),
        const SizedBox(height: 24),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: FilledButton(
            onPressed: _busy || !known || needsKey ? null : _save,
            child: Text(translate('save')),
          ),
        ),
      ],
    );
  }
}

/// Chooses one of [keys], or null for the one of the commit's email.
class _GpgKeyPicker extends StatelessWidget {
  const _GpgKeyPicker({
    required this.keys,
    required this.selected,
    required this.onSelected,
  });

  final List<GpgKey> keys;
  final String? selected;
  final ValueChanged<String?>? onSelected;

  /// Whether [selected], which may be only the end of a fingerprint, is
  /// [key].
  bool _isSelected(GpgKey key) {
    final id = selected?.toUpperCase().replaceFirst(RegExp('^0X'), '');
    return id != null &&
        RegExp(r'^[0-9A-F]{8,}$').hasMatch(id) &&
        key.id.endsWith(id);
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final listed = keys.any(_isSelected);
    DropdownMenuItem<String?> item(String value, String label) =>
        DropdownMenuItem(
          value: value,
          child: Text(
            label,
            textDirection: TextDirection.ltr,
            overflow: TextOverflow.ellipsis,
          ),
        );
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        border: Border.fromBorderSide(b.hairline),
        borderRadius: BorderRadius.circular(6),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String?>(
          value: selected,
          isDense: true,
          isExpanded: true,
          focusColor: Colors.transparent,
          dropdownColor: b.bg,
          borderRadius: BorderRadius.circular(8),
          icon: Icon(Icons.keyboard_arrow_down, size: 14, color: b.muted),
          style: TextStyle(fontSize: 13, color: b.fg),
          items: [
            DropdownMenuItem(child: Text(translate('signing_key_by_email'))),
            for (final key in keys)
              item(
                _isSelected(key) ? selected! : key.id,
                '${key.user} · ${key.id.substring(key.id.length - 8)}',
              ),
            if (selected != null && !listed) item(selected!, selected!),
          ],
          onChanged: onSelected,
        ),
      ),
    );
  }
}
