/// Takes the secrets out of URLs before they leave the app.
///
/// The value of a query field in [hiddenKeys] (any case) becomes
/// [hidden]. A key like `user[password]` or `password[]` is hidden when
/// one of its parts is a hidden key. [url] also takes out the user info
/// (`user:pass@`) and the fragment.
class UrlMask {
  UrlMask([List<String> hiddenKeys = defaultHiddenKeys])
    : _hidden = <String>{for (String k in hiddenKeys) k.toLowerCase()};

  final Set<String> _hidden;

  /// what a hidden value becomes
  static const String hidden = 'REDACTED';

  /// The common names of secret fields, and the signed URL fields that
  /// the OpenTelemetry HTTP conventions name.
  static const List<String> defaultHiddenKeys = <String>[
    'password',
    'password_confirmation',
    'current_password',
    'token',
    'access_token',
    'refresh_token',
    'id_token',
    'secret',
    'client_secret',
    'api_key',
    'apikey',
    'key',
    '_token',
    'csrf_token',
    'code',
    'x-amz-signature',
    'x-amz-credential',
    'x-amz-security-token',
    'awsaccesskeyid',
    'signature',
    'sig',
    'x-goog-signature',
  ];

  /// [query] (the part after `?`, not decoded) with the values of the
  /// hidden keys hidden. The separators `&` and `;` and the rest stay as
  /// they are.
  String query(String query) {
    StringBuffer out = StringBuffer();
    int start = 0;
    for (int i = 0; i <= query.length; i++) {
      if (i < query.length && query[i] != '&' && query[i] != ';') continue;
      String part = query.substring(start, i);
      int eq = part.indexOf('=');
      String raw = eq < 0 ? part : part.substring(0, eq);
      out.write(_hiddenKey(raw) ? '$raw=$hidden' : part);
      if (i < query.length) out.write(query[i]);
      start = i + 1;
    }
    return out.toString();
  }

  /// [text] with the secrets of a URL hidden: the user info goes, the
  /// fragment goes, and the values of hidden keys in the query are
  /// [hidden]. A text with no `?`, `#` or `@` is not changed. A text that
  /// is not a URL but has one of them is cut there.
  String url(String text) {
    int q = text.indexOf('?');
    int hash = text.indexOf('#');
    int at = text.indexOf('@');
    if (q < 0 && hash < 0 && at < 0) return text;
    // `host\@evil` parses to another host: treat it as not a URL
    bool odd = at >= 0 && text.lastIndexOf(r'\', at) >= 0;
    if (odd || Uri.tryParse(text) == null) return _cut(text, q, hash, at);
    String out = text;
    if (hash >= 0) {
      out = out.substring(0, hash);
      if (q > hash) q = -1;
    }
    int host = _authorityStart(out);
    if (host >= 0) {
      int end = out.length;
      for (String stop in const <String>['/', '?']) {
        int i = out.indexOf(stop, host);
        if (i >= 0 && i < end) end = i;
      }
      int user = end > host ? out.lastIndexOf('@', end - 1) : -1;
      if (user >= host) {
        out = '${out.substring(0, host)}${out.substring(user + 1)}';
        q = out.indexOf('?');
      }
    }
    if (q < 0) return out;
    return '${out.substring(0, q + 1)}${query(out.substring(q + 1))}';
  }

  /// after `://`, or after a leading `//`; -1 when there is none
  static int _authorityStart(String text) {
    int scheme = text.indexOf('://');
    if (scheme >= 0) return scheme + 3;
    return text.startsWith('//') ? 2 : -1;
  }

  static final RegExp _space = RegExp(r'\s');

  /// A text that is not a URL: cut at the first `?`, `#` or `@`. A cut at
  /// `@` goes back to the start of the user info.
  static String _cut(String text, int q, int hash, int at) {
    int cut = text.length;
    for (int i in <int>[q, hash, at]) {
      if (i >= 0 && i < cut) cut = i;
    }
    if (cut == at) {
      int host = text.lastIndexOf('://', at);
      if (host >= 0) {
        host += 3;
      } else if (text.startsWith('//')) {
        host = 2;
      } else {
        host = text.lastIndexOf(_space, at) + 1;
      }
      int space = text.lastIndexOf(_space, at);
      if (space + 1 > host) host = space + 1;
      cut = host;
    }
    return '${text.substring(0, cut)}$hidden';
  }

  static final RegExp _brackets = RegExp(r'[\[\]]');

  bool _hiddenKey(String raw) {
    String key;
    try {
      key = Uri.decodeQueryComponent(raw);
    } catch (_) {
      // a key that can not be read may be anything: hide its value
      return true;
    }
    // `&amp;token=`, `+token=`, ` token=`: the key is still `token`
    key = key.trim();
    if (key.toLowerCase().startsWith('amp;')) key = key.substring(4);
    while (key.startsWith('+')) {
      key = key.substring(1);
    }
    key = key.trim();
    for (String part in key.split(_brackets)) {
      if (part.isNotEmpty && _hidden.contains(part.toLowerCase())) return true;
    }
    return false;
  }
}
