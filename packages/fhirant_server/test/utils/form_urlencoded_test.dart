import 'package:fhirant_server/src/utils/form_urlencoded.dart';
import 'package:test/test.dart';

/// The URL Standard's urlencoded parser (url.spec.whatwg.org §5.1, §1.3),
/// which never fails; `Uri.splitQueryString` threw on the first three.
void main() {
  test('a percent sign not followed by two hex digits is kept', () {
    expect(parseFormUrlencoded('a=%ZZ&b=%&c=%4'), [
      ('a', '%ZZ'),
      ('b', '%'),
      ('c', '%4'),
    ]);
  });

  test('bytes that are not UTF-8 become U+FFFD', () {
    expect(parseFormUrlencoded('a=%E9'), [('a', '�')]);
  });

  test('plus is a space, escapes decode as UTF-8', () {
    expect(parseFormUrlencoded('a+b=c%20d%C3%A9+'), [('a b', 'c dé ')]);
  });

  test('empty sequences are skipped; = splits at the first one', () {
    expect(parseFormUrlencoded('&&a&=x&b=c=d'), [
      ('a', ''),
      ('', 'x'),
      ('b', 'c=d'),
    ]);
  });

  test('formToMapAll keeps every value; formToMap the last', () {
    expect(formToMapAll('a=1&a=2'), {
      'a': ['1', '2'],
    });
    expect(formToMap('a=1&a=2'), {'a': '2'});
  });

  test('a leading byte-order mark is kept, as UTF-8 decode without BOM does',
      () {
    expect(parseFormUrlencoded('%EF%BB%BFtoken=x'), [('\uFEFFtoken', 'x')]);
  });
}
