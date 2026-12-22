import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../repo/git_actions.dart';
import '../repo/models.dart';
import '../theme/app_theme.dart';
import '../widgets/form_row.dart';
import 'settings_widgets.dart';

/// The proxy git uses in every repository without one of its own
/// (`http.proxy` in the global git config).
class ProxySection extends StatefulWidget {
  const ProxySection({super.key});

  @override
  State<ProxySection> createState() => _ProxySectionState();
}

class _ProxySectionState extends State<ProxySection> {
  final _urlController = TextEditingController();
  bool _busy = true;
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
      final url = await GitActions.globalProxy();
      if (!mounted) return;
      setState(() {
        _urlController.text = url ?? '';
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _busy = false;
      });
    }
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await GitActions.setGlobalProxy(_urlController.text);
    if (!mounted) return;
    if (!result.isSuccess) {
      setState(() {
        _busy = false;
        _error = result.error;
      });
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(translate('saved'))));
    // Shows the address as it was stored.
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSectionTitle(
          title: translate('settings_proxy'),
          subtitle: translate('settings_proxy_description'),
        ),
        const SizedBox(height: 40),
        FormRow(
          label: translate('proxy_address'),
          child: TextField(
            controller: _urlController,
            enabled: !_busy,
            textDirection: TextDirection.ltr,
            decoration: const InputDecoration(hintText: kProxyUrlExample),
            onSubmitted: (_) => _save(),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _error ?? translate('proxy_supported'),
          style: TextStyle(
            fontSize: 12,
            color: _error == null ? b.muted : b.del,
          ),
        ),
        const SizedBox(height: 24),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: FilledButton(
            onPressed: _busy ? null : _save,
            child: Text(translate('save')),
          ),
        ),
      ],
    );
  }
}
