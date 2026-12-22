/// A directory in a tree of files, built by [buildPathTree].
class PathNode<T> {
  PathNode(this.name, this.path, this._pathOf);

  /// Shown label; chains of single-child directories are joined into one
  /// node, e.g. `app/Http/Controllers`.
  String name;

  /// Full path from the repo root, used to remember collapsed folders.
  String path;
  final String Function(T file) _pathOf;
  final Map<String, PathNode<T>> dirs = {};
  final List<T> files = [];

  /// Every file in this directory and the ones below it.
  Iterable<T> get allFiles sync* {
    for (final dir in dirs.values) {
      yield* dir.allFiles;
    }
    yield* files;
  }

  List<PathNode<T>> get sortedDirs =>
      dirs.values.toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  List<T> get sortedFiles => files.toList()
    ..sort(
      (a, b) => baseName(
        _pathOf(a),
      ).toLowerCase().compareTo(baseName(_pathOf(b)).toLowerCase()),
    );
}

/// The last part of [path]; a folder's trailing `/` is dropped.
String baseName(String path) {
  final trimmed = trimSlash(path);
  return trimmed.substring(trimmed.lastIndexOf('/') + 1);
}

/// [path] without a folder's trailing `/`.
String trimSlash(String path) =>
    path.endsWith('/') ? path.substring(0, path.length - 1) : path;

/// Groups [files] by directory; the returned node is the repo root.
PathNode<T> buildPathTree<T>(
  Iterable<T> files,
  String Function(T file) pathOf,
) {
  final root = PathNode<T>('', '', pathOf);
  for (final file in files) {
    final parts = trimSlash(pathOf(file)).split('/');
    var node = root;
    for (var i = 0; i < parts.length - 1; i++) {
      final path = parts.sublist(0, i + 1).join('/');
      node = node.dirs.putIfAbsent(
        parts[i],
        () => PathNode<T>(parts[i], path, pathOf),
      );
    }
    node.files.add(file);
  }
  void compact(PathNode<T> node) {
    for (final child in node.dirs.values) {
      while (child.files.isEmpty && child.dirs.length == 1) {
        final only = child.dirs.values.single;
        child
          ..name = '${child.name}/${only.name}'
          ..path = only.path;
        child.dirs
          ..clear()
          ..addAll(only.dirs);
        child.files.addAll(only.files);
      }
      compact(child);
    }
  }

  compact(root);
  return root;
}
