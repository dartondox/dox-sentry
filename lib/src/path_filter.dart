/// The paths that get no scope and no transaction (`ignorePaths`).
class PathFilter {
  PathFilter(List<String> paths)
    : _ignored = <String>[for (String p in paths) _prefix(p)];

  /// the ignored paths: a leading `/`, no trailing `/`, no `//`
  final List<String> _ignored;

  static final RegExp _slashes = RegExp('/{2,}');

  bool get isEmpty => _ignored.isEmpty;

  /// true when [path] is one of the paths, or is under one
  bool ignores(String path) {
    if (_ignored.isEmpty) return false;
    // like the router: `//` is one `/`
    String p = path.contains('//') ? path.replaceAll(_slashes, '/') : path;
    for (String prefix in _ignored) {
      if (p == prefix || p.startsWith('$prefix/')) return true;
    }
    return false;
  }

  static String _prefix(String path) {
    String p = (path.startsWith('/') ? path : '/$path').replaceAll(
      _slashes,
      '/',
    );
    return p.length > 1 && p.endsWith('/') ? p.substring(0, p.length - 1) : p;
  }
}
