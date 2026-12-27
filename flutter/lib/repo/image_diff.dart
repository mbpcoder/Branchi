import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'git_ffi.dart';

enum ImageSideKind { absent, content, tooLarge, lfs }

/// An image before or after a change.
class ImageSide {
  const ImageSide(this.kind, {this.size, this.bytes});

  factory ImageSide.fromJson(Map<String, dynamic> json) {
    final data = json['data'] as String?;
    return ImageSide(
      switch (json['kind']) {
        'content' => ImageSideKind.content,
        'too_large' => ImageSideKind.tooLarge,
        'lfs' => ImageSideKind.lfs,
        _ => ImageSideKind.absent,
      },
      size: json['size'] as int?,
      bytes: data == null ? null : base64Decode(data),
    );
  }

  static const absent = ImageSide(ImageSideKind.absent);

  final ImageSideKind kind;

  /// In bytes; null when unknown.
  final int? size;

  /// The file, for [ImageSideKind.content].
  final Uint8List? bytes;
}

/// Both sides of a changed image, read by the core off the UI thread. Each
/// loader throws a [GitFfiException] on failure.
class ImageDiff {
  const ImageDiff({required this.before, required this.after});

  final ImageSide before;
  final ImageSide after;

  /// The uncommitted change of [file]: staged (index vs HEAD) or unstaged
  /// (working tree vs index).
  static Future<ImageDiff> working(
    String repo,
    String file, {
    required bool staged,
  }) =>
      _load(repo, file, {
        'working': {'staged': staged},
      });

  /// What the commits [oldest] through [newest] changed in [file], which was
  /// [oldFile] before if they renamed it.
  static Future<ImageDiff> commits(
    String repo,
    String file, {
    String? oldFile,
    required String oldest,
    required String newest,
  }) =>
      _load(repo, file, oldFile: oldFile, {
        'commits': {'oldest': oldest, 'newest': newest},
      });

  static Future<ImageDiff> stash(String repo, String id, String file) =>
      _load(repo, file, {
        'stash': {'id': id},
      });

  /// What discard [id] threw away.
  static Future<ImageDiff> discard(String repo, String id, String file) =>
      _load(repo, file, {
        'discard': {'id': id},
      });

  static Future<ImageDiff> _load(
    String repo,
    String file,
    Map<String, dynamic> change, {
    String? oldFile,
  }) async {
    final ffi = GitFfi.instanceOrNull ??
        (throw GitFfiException('branchi_core library not loaded'));
    final query =
        jsonEncode({'file': file, 'old_file': oldFile, 'change': change});
    return Isolate.run(() {
      final json = ffi.imageDiff(repo, query);
      return ImageDiff(
        before: ImageSide.fromJson(json['old'] as Map<String, dynamic>),
        after: ImageSide.fromJson(json['new'] as Map<String, dynamic>),
      );
    });
  }
}
