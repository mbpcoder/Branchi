import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../repo/models.dart';
import '../theme/app_theme.dart';

/// Chooses a private key: one of [keys], another file, or with
/// [allowDefault] none (null).
class SshKeyPicker extends StatelessWidget {
  const SshKeyPicker({
    super.key,
    required this.keys,
    required this.selected,
    required this.onSelected,
    this.allowDefault = false,
  });

  final List<SshKey> keys;
  final String? selected;
  final ValueChanged<String?>? onSelected;
  final bool allowDefault;

  /// Not a path.
  static const _other = '';

  Future<void> _select(String? path) async {
    if (path != _other) {
      onSelected?.call(path);
      return;
    }
    final picked = await FilePicker.platform.pickFiles();
    final file = picked?.files.singleOrNull?.path;
    if (file != null) onSelected?.call(file);
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final selected = this.selected;
    final paths = {
      for (final key in keys) key.path,
      if (selected != null) selected,
    };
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
            if (allowDefault)
              DropdownMenuItem(child: Text(translate('ssh_default_key'))),
            for (final path in paths)
              DropdownMenuItem(
                value: path,
                child: Text(
                  path,
                  textDirection: TextDirection.ltr,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            DropdownMenuItem(
              value: _other,
              child: Text(translate('ssh_other_file')),
            ),
          ],
          onChanged: onSelected == null ? null : _select,
        ),
      ),
    );
  }
}
