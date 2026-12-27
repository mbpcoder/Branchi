import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../../update/update_service.dart';
import 'lfs.dart';

/// Downloads the Git LFS files that are missing after a checkout, a pull or
/// a clone, and says so when that needs the user. Usually not visible.
class LfsBanner extends StatefulWidget {
  const LfsBanner({
    super.key,
    required this.repo,
    required this.status,
    required this.onDownloaded,
  });

  final String repo;

  /// Looks again whenever this is another object.
  final Object status;
  final VoidCallback onDownloaded;

  @override
  State<LfsBanner> createState() => _LfsBannerState();
}

/// What was tried in a repository; kept while another section is shown.
class _Tried {
  /// The files that were missing then, so that a failure isn't repeated
  /// with each refresh.
  String files = '';
  String? error;
  bool busy = false;
  bool dismissed = false;
}

class _LfsBannerState extends State<LfsBanner> {
  static final Map<String, _Tried> _all = {};

  LfsState? _state;

  _Tried get _tried => _all.putIfAbsent(widget.repo, _Tried.new);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(LfsBanner old) {
    super.didUpdateWidget(old);
    if (old.repo != widget.repo) _state = null;
    if (old.repo != widget.repo || !identical(old.status, widget.status)) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final repo = widget.repo;
    final LfsState state;
    try {
      state = await LfsActions.state(repo);
    } catch (_) {
      // The rest of the screen says what is wrong with the repository.
      return;
    }
    if (!mounted || repo != widget.repo) return;
    setState(() => _state = state);
    final tried = _tried;
    final files = state.missing.join('\n');
    if (tried.busy || files == tried.files) return;
    tried
      ..files = files
      ..error = null
      ..dismissed = false;
    if (files.isEmpty || state.manual || !state.installed) return;
    await _download();
  }

  Future<void> _download() async {
    final tried = _tried;
    if (tried.busy) return;
    setState(() {
      tried
        ..busy = true
        ..error = null;
    });
    final result = await LfsActions.download(widget.repo);
    tried
      ..busy = false
      ..error = result.error;
    if (!mounted) return;
    // Left out by `lfs.fetchexclude`, if some still are.
    if (result.isSuccess) tried.dismissed = true;
    setState(() {});
    widget.onDownloaded();
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final state = _state;
    final tried = _tried;
    if (state == null || !state.used) return const SizedBox.shrink();
    if (!tried.busy && (tried.dismissed || state.missing.isEmpty)) {
      // Without it, changed files can't be committed either.
      if (state.installed || tried.dismissed) return const SizedBox.shrink();
    }
    final count = '${state.missing.length}';
    final text = tried.busy
        ? translate('lfs_downloading').replaceAll('{count}', count)
        : !state.installed
        ? translate('lfs_not_installed')
        : tried.error != null
        ? translate('lfs_download_failed').replaceAll('{count}', count)
        : translate('lfs_missing').replaceAll('{count}', count);
    final failed = !tried.busy && tried.error != null && state.installed;
    final color = failed ? b.del : b.accent;
    return Container(
      constraints: const BoxConstraints(minHeight: 36),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        border: Border(bottom: b.hairline),
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_download_outlined, size: 16, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(text, style: TextStyle(fontSize: 13, color: b.fg)),
                  if (failed)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 80),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          tried.error!,
                          style: TextStyle(fontSize: 12, color: b.muted),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (tried.busy)
            const SizedBox(width: 120, child: LinearProgressIndicator())
          else ...[
            if (state.installed)
              TextButton(
                onPressed: _download,
                child: Text(translate('lfs_download')),
              )
            else
              TextButton(
                onPressed: () =>
                    UpdateService.openInBrowser('https://git-lfs.com'),
                child: Text(translate('lfs_get')),
              ),
            IconButton(
              tooltip: translate('dismiss'),
              iconSize: 16,
              icon: const Icon(Icons.close),
              onPressed: () => setState(() => tried.dismissed = true),
            ),
          ],
        ],
      ),
    );
  }
}
