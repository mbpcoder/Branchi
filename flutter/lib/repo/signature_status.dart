import 'dart:async';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'git_ffi.dart';

/// What checking the signature of a commit found, as in the core's
/// `CommitSignature`.
class CommitSignature {
  const CommitSignature({
    required this.kind,
    required this.state,
    this.signer,
    this.key,
    this.reason,
    this.detail,
  });

  CommitSignature.fromJson(Map<String, dynamic> json)
    : kind = json['kind'] as String,
      state = json['state'] as String,
      signer = json['signer'] as String?,
      key = json['key'] as String?,
      reason = json['reason'] as String?,
      detail = json['detail'] as String?;

  /// Checks commit [id] of the repository at [path], which runs GPG or
  /// ssh-keygen; null if it has no signature.
  static Future<CommitSignature?> check(String path, String id) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return null;
    final json = await Isolate.run(() => ffi.commitSignature(path, id));
    return json == null ? null : CommitSignature.fromJson(json);
  }

  /// `open_pgp`, `ssh`, `x509` or `unknown`.
  final String kind;

  /// `good`, `untrusted`, `bad`, `expired_key`, `expired_signature`,
  /// `revoked_key` or `unchecked`.
  final String state;

  /// Whose key it is, which may not be the commit's author.
  final String? signer;

  /// The key's fingerprint.
  final String? key;

  /// Why it is `unchecked`, with a [detail] that depends on it.
  final String? reason;
  final String? detail;
}

/// Checks the signature of one commit in the background and tells the result,
/// under the commit's author. Needs a key of the commit, so that another one
/// starts anew.
class SignatureStatus extends StatefulWidget {
  const SignatureStatus({super.key, required this.load});

  final Future<CommitSignature?> Function() load;

  @override
  State<SignatureStatus> createState() => _SignatureStatusState();
}

class _SignatureStatusState extends State<SignatureStatus> {
  Timer? _start;
  CommitSignature? _signature;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    // Not a program for each commit somebody clicks through.
    _start = Timer(const Duration(milliseconds: 200), _check);
  }

  @override
  void dispose() {
    _start?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    CommitSignature? signature;
    try {
      signature = await widget.load();
    } catch (e) {
      signature = CommitSignature(
        kind: 'unknown',
        state: 'unchecked',
        reason: 'failed',
        detail: '$e',
      );
    }
    if (!mounted) return;
    setState(() {
      _signature = signature;
      _done = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final signature = _signature;
    if (_done && signature == null) return const SizedBox.shrink();
    final (icon, color, title, hint) = signature == null
        ? (
            Icons.draw_outlined,
            b.muted,
            translate('signature_checking'),
            null,
          )
        : _describe(signature, b);
    final key = signature?.key;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 14, color: color),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: signature == null ? null : FontWeight.w500,
                    color: color,
                  ),
                ),
                if (hint != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Tooltip(
                      message: hint,
                      waitDuration: const Duration(milliseconds: 600),
                      child: Text(
                        hint,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: b.muted),
                      ),
                    ),
                  ),
                if (key != null) _Key(signatureKey: key),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The icon, its color, the result and what to know about it. Only a result
/// that is known to be good looks like one.
(IconData, Color, String, String?) _describe(
  CommitSignature signature,
  BranchiColors b,
) {
  final signer = signature.signer;
  String by(String key) => translate(
    key,
  ).replaceAll('{signer}', _isolated(signer ?? signature.key ?? '?'));
  return switch (signature.state) {
    'good' => (Icons.check_circle_outline, b.add, by('signature_good'), null),
    'untrusted' => (
      Icons.help_outline,
      b.mod,
      translate('signature_untrusted'),
      signature.kind == 'ssh'
          ? translate('signature_untrusted_ssh')
          : by('signature_untrusted_gpg'),
    ),
    'bad' => (
      Icons.error_outline,
      b.del,
      translate('signature_bad'),
      translate('signature_bad_hint'),
    ),
    'expired_key' => (
      Icons.timer_off_outlined,
      b.mod,
      by('signature_expired_key'),
      null,
    ),
    'expired_signature' => (
      Icons.timer_off_outlined,
      b.mod,
      by('signature_expired'),
      null,
    ),
    'revoked_key' => (Icons.block, b.del, by('signature_revoked'), null),
    _ => (
      Icons.draw_outlined,
      b.muted,
      translate('signature_unchecked'),
      _reason(signature),
    ),
  };
}

String? _reason(CommitSignature signature) {
  final detail = signature.detail;
  String about(String key) => translate(
    key,
  ).replaceAll(RegExp(r'\{\w+\}'), _isolated(detail ?? '?'));
  return switch (signature.reason) {
    'missing_key' => translate('signature_no_key'),
    'program_missing' => about('signature_no_program'),
    'program_of_repository' => about('signature_repo_program'),
    'no_allowed_signers' when detail == null => translate(
      'signature_no_signers',
    ),
    'no_allowed_signers' => about('signature_signers_missing'),
    'timeout' => about('signature_timeout'),
    'unsupported' when signature.kind == 'x509' => translate('signature_x509'),
    'unsupported' => translate('signature_unknown'),
    _ => detail,
  };
}

/// [text] with its own direction, so that a name can't change how the
/// sentence around it reads.
String _isolated(String text) => '\u2068$text\u2069';

/// The fingerprint of the key; a click copies it.
class _Key extends StatelessWidget {
  const _Key({required this.signatureKey});

  final String signatureKey;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Tooltip(
        message: '$signatureKey\n${translate('copy')}',
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => Clipboard.setData(ClipboardData(text: signatureKey)),
            child: Text(
              signatureKey,
              textDirection: TextDirection.ltr,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: b.mono(fontSize: 11, color: b.muted),
            ),
          ),
        ),
      ),
    );
  }
}
