import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_theme.dart';
import 'git_actions.dart';
import 'models.dart';

/// Chooses the proxy of one repository: the global one from Settings, its
/// own, or none. Saved as `http.proxy` in the repository's git config.
class RepoProxyForm extends StatefulWidget {
  const RepoProxyForm({super.key, required this.repoPath});

  final String repoPath;

  @override
  State<RepoProxyForm> createState() => _RepoProxyFormState();
}

class _RepoProxyFormState extends State<RepoProxyForm> {
  final _urlController = TextEditingController();
  RepoProxy? _saved;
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
      final proxy = await GitActions.repoProxy(widget.repoPath);
      final globalUrl = await GitActions.globalProxy();
      if (!mounted) return;
      setState(() {
        _saved = proxy;
        _mode = proxy.mode;
        _urlController.text = proxy.url ?? '';
        _globalUrl = globalUrl;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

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
    RepoProxyMode.inherit =>
      _globalUrl == null
          ? translate('proxy_inherit_none')
          : translate(
              'proxy_inherit_url',
            ).replaceAll('{url}', proxyDisplayUrl(_globalUrl!)),
    RepoProxyMode.custom => translate('proxy_http_only'),
    RepoProxyMode.none => translate('proxy_none_hint'),
  };

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final loaded = _saved != null;
    return SettingsGroup(
      label: translate('proxy'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedPicker<RepoProxyMode>(
            values: RepoProxyMode.values,
            selected: loaded ? _mode : null,
            labelOf: (mode) => translate('proxy_mode_${mode.name}'),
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
