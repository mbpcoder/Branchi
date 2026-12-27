import 'dart:isolate';

import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../git_actions.dart';
import '../git_ffi.dart';
import '../models.dart';

class TagEntry {
  const TagEntry({
    required this.name,
    required this.commitId,
    required this.message,
    required this.time,
  });

  TagEntry.fromJson(Map<String, dynamic> json)
      : name = json['name'] as String,
        commitId = json['commit_id'] as String,
        message = json['message'] as String?,
        time = DateTime.parse(json['time'] as String);

  final String name;
  final String commitId;

  /// Null for a lightweight tag.
  final String? message;
  final DateTime time;
}

/// Tag calls into the core, run off the UI thread and logged in Activity.
class TagActions {
  TagActions._();

  /// Newest first.
  static Future<List<TagEntry>> list(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const [];
    final raw = await Isolate.run(() => ffi.tags(repo));
    return [
      for (final json in raw) TagEntry.fromJson(json as Map<String, dynamic>),
    ];
  }

  /// Annotated when there is a [message], else lightweight.
  static Future<GitActionResult> create(
    String repo,
    String name,
    String commitId,
    String message, {
    bool unsigned = false,
  }) =>
      GitActions.run('tag $name', (ffi) {
        ffi.createTag(repo, name, commitId, message);
        return null;
      }, unsigned: unsigned);

  static Future<GitActionResult> push(
    String repo,
    String name,
    String remote, {
    bool skipHooks = false,
  }) =>
      GitActions.run('push tag $name to $remote', (ffi) {
        ffi.pushTag(repo, name, remote, skipHooks: skipHooks);
        return null;
      });

  /// Deletes the tag here, or on [remote] when given.
  static Future<GitActionResult> delete(
    String repo,
    String name, {
    String? remote,
  }) =>
      GitActions.run(
        'delete tag $name${remote == null ? '' : ' on $remote'}',
        (ffi) => ffi.deleteTag(repo, name, remote),
      );
}

/// Asks for a new tag on [commit]; null when cancelled.
Future<({String name, String message})?> showNewTagDialog(
  BuildContext context,
  CommitEntry commit,
) {
  var name = '';
  var message = '';
  return showDialog(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setState) {
        void submit() => Navigator.pop(
              dialogContext,
              (name: name.trim(), message: message.trim()),
            );
        return AlertDialog(
          title: Text(
            translate('tag_new_title').replaceAll('{commit}', commit.shortId),
          ),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: translate('tag_name'),
                    hintText: 'v1.0.0',
                  ),
                  onChanged: (value) => setState(() => name = value),
                  onSubmitted: (_) {
                    if (name.trim().isNotEmpty) submit();
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: translate('tag_message'),
                  ),
                  onChanged: (value) => message = value,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(translate('cancel')),
            ),
            FilledButton(
              onPressed: name.trim().isEmpty ? null : submit,
              child: Text(translate('tag_create')),
            ),
          ],
        );
      },
    ),
  );
}
