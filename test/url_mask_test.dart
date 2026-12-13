import 'package:dox_sentry/dox_sentry.dart';
import 'package:test/test.dart';

void main() {
  UrlMask mask = UrlMask();

  test('the values of hidden query keys are REDACTED, any case', () {
    expect(mask.query('a=1&Token=x&b=2'), 'a=1&Token=REDACTED&b=2');
    expect(mask.query('user[password]=p&q'), 'user[password]=REDACTED&q');
    expect(
      mask.query('password[]=a;sig=b'),
      'password[]=REDACTED;sig=REDACTED',
    );
    expect(mask.query('X-Amz-Signature=abc'), 'X-Amz-Signature=REDACTED');
    expect(mask.query('%74oken=x'), '%74oken=REDACTED');
    expect(mask.query('page=2'), 'page=2');
  });

  test('a key that can not be decoded is hidden', () {
    expect(mask.query('%zz=x'), '%zz=REDACTED');
  });

  test('url takes out user info, fragment and query secrets', () {
    expect(
      mask.url('https://user:pass@host.io/p?token=t&a=1#access_token=f'),
      'https://host.io/p?token=REDACTED&a=1',
    );
    expect(mask.url('https://host.io/plain'), 'https://host.io/plain');
    expect(mask.url('//u:p@host/x'), '//host/x');
  });

  test('a text that is not a URL is cut at the secret part', () {
    expect(mask.url(r'http://host\@evil/x'), 'http://REDACTED');
  });

  test('own hidden keys', () {
    expect(
      UrlMask(<String>['session']).query('session=1&token=2'),
      'session=REDACTED&token=2',
    );
  });
}
