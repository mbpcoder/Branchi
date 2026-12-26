import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_theme.dart';
import 'git_actions.dart';
import 'models.dart';

/// Chooses the proxy of one repository: the global one from Settings, its
/// own, or none. Saved as `http.proxy` in the repository's git config. With
/// several [remotes], each can differ from that (`remote.<name>.proxy`).
class RepoProxyForm extends StatefulWidget {
  const RepoProxyForm({
    super.key,
    required this.repoPath,
    this.remotes = const [],
  });

  final String repoPath;

  /// The names of the remotes that can use a proxy.
  final List<String> remotes;

  @override
  State<RepoProxyForm> createState() => _RepoProxyFormState();
}

class _RepoProxyFormState extends State<RepoProxyForm> {
  final _urlController = TextEditingController();

  /// By remote; null is for all of them.
  Map<String?, RepoProxy> _all = const {};
  String? _remote;
  RepoProxyMode _mode = RepoProxyMode.inherit;
  String? _globalUrl;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final all = {
        for (final remote in [null, ...widget.remotes])
          remote: await GitActions.repoProxy(widget.repoPath, remote: remote),
      };
      final globalUrl = await GitActions.globalProxy();
      if (!mounted) return;
      setState(() {
        _all = all;
        _globalUrl = globalUrl;
        _show(_remote);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  RepoProxy? get _saved => _all[_remote];

  void _show(String? remote) {
    _remote = remote;
    _error = null;
    _mode = _saved?.mode ?? RepoProxyMode.inherit;
    _urlController.text = _saved?.url ?? '';
  }

  bool get _hasScopes =>
      widget.remotes.length > 1 ||
      widget.remotes.any((r) => _all[r]?.mode != RepoProxyMode.inherit);

  bool get _changed =>
      _mode != _saved?.mode ||
      (_mode == RepoProxyMode.custom &&
          _urlController.text.trim() != (_saved?.url ?? ''));

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await GitActions.setRepoProxy(
      widget.repoPath,
      _mode,
      _urlController.text,
      remote: _remote,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = result.error;
    });
    // Shows the address as it was stored.
    if (result.isSuccess) await _load();
  }

  String get _hint => switch (_mode) {
    RepoProxyMode.inherit => _inheritHint,
    RepoProxyMode.custom => translate('proxy_supported'),
    RepoProxyMode.none => translate(
      _remote == null ? 'proxy_none_hint' : 'proxy_remote_none_hint',
    ),
  };

  String get _inheritHint {
    final repo = _remote == null ? null : _all[null];
    final (key, url) = switch (repo?.mode) {
      RepoProxyMode.custom => ('proxy_repository_url', repo!.url),
      RepoProxyMode.none => ('proxy_repository_none', null),
      _ => (
        _globalUrl == null ? 'proxy_inherit_none' : 'proxy_inherit_url',
        _globalUrl,
      ),
    };
    return translate(key).replaceAll('{url}', proxyDisplayUrl(url ?? ''));
  }

  String _modeLabel(RepoProxyMode mode) => translate(
    _remote != null && mode == RepoProxyMode.inherit
        ? 'proxy_mode_repository'
        : 'proxy_mode_${mode.name}',
  );

  /// A remote with its own setting, so those stand out.
  String _scopeLabel(String? remote) {
    if (remote == null) return translate('proxy_all_remotes');
    final own = _all[remote];
    return switch (own?.mode) {
      RepoProxyMode.custom => '$remote · ${proxyDisplayUrl(own!.url ?? '')}',
      RepoProxyMode.none => '$remote · ${translate('proxy_mode_none')}',
      _ => remote,
    };
  }

  Widget _scopePicker(BranchiColors b) => Container(
    height: 36,
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    decoration: BoxDecoration(
      border: Border.fromBorderSide(b.hairline),
      borderRadius: BorderRadius.circular(6),
    ),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<String?>(
        value: _remote,
        isDense: true,
        isExpanded: true,
        focusColor: Colors.transparent,
        dropdownColor: b.bg,
        borderRadius: BorderRadius.circular(8),
        icon: Icon(Icons.keyboard_arrow_down, size: 14, color: b.muted),
        style: TextStyle(fontSize: 13, color: b.fg),
        items: [
          for (final remote in [null, ...widget.remotes])
            DropdownMenuItem(
              value: remote,
              child: Text(_scopeLabel(remote), overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: _saving ? null : (remote) => setState(() => _show(remote)),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final loaded = _saved != null;
    return SettingsGroup(
      label: translate('proxy'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (loaded && _hasScopes) _scopePicker(b),
          SegmentedPicker<RepoProxyMode>(
            values: RepoProxyMode.values,
            selected: loaded ? _mode : null,
            labelOf: _modeLabel,
            onSelected: loaded && !_saving
                ? (mode) => setState(() {
                    _mode = mode;
                    _error = null;
                  })
                : null,
          ),
          if (_mode == RepoProxyMode.custom) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _urlController,
              textDirection: TextDirection.ltr,
              decoration: const InputDecoration(hintText: kProxyUrlExample),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (_changed && !_saving) _save();
              },
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  _error ?? _hint,
                  style: TextStyle(
                    fontSize: 12,
                    color: _error == null ? b.muted : b.del,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                onPressed: loaded && _changed && !_saving ? _save : null,
                child: Text(translate('save')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
