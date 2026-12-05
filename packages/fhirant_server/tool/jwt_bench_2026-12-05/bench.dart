// What HS256 costs per token: dart_jsonwebtoken (pointycastle's HMAC)
// against package:crypto's HMAC over the same signing input, and both
// libraries' answers compared. Rounds alternate pc, crypto, crypto, pc.
// One line per round to <out.tsv>, flushed.
//   dart compile exe bench.dart -o bench && ./bench <out.tsv>
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';

void main(List<String> args) {
  final out = File(args.single).openSync(mode: FileMode.append);
  const secret = 'k8Jx2mQ9vR4tY7wZ1aB3cD5eF6gH0iJ2kL4mN6oP8qR=';
  final claims = {
    'sub': 'dGhpcyBpcyBhIDEyOC1iaXQga2V5',
    'scope': 'user/*.cruds openid fhirUser',
    'gen': 3,
    'jti': 'c29tZSByYW5kb20gamlk',
    'exp': 1893456000,
    'iat': 1764950400,
  };
  final token = JWT(claims, header: {'typ': 'at+jwt'})
      .sign(SecretKey(secret), noIssueAt: true); // HS256 is the default
  final dot = token.lastIndexOf('.');
  final input = utf8.encode(token.substring(0, dot));
  final mac = Hmac(sha256, utf8.encode(secret));
  final viaCrypto =
      base64Url.encode(mac.convert(input).bytes).replaceAll('=', '');
  final same = viaCrypto == token.substring(dot + 1);
  stdout.writeln('same signature from both: $same');
  out.writeStringSync('# same_signature\t$same\n');
  const n = 20000;
  for (final label in ['pc', 'crypto', 'crypto', 'pc', 'pc', 'crypto']) {
    final sw = Stopwatch()..start();
    for (var i = 0; i < n; i++) {
      if (label == 'pc') {
        JWT.verify(token, SecretKey(secret), checkHeaderType: false);
      } else {
        final m = mac.convert(input);
        if (m.bytes.length != 32) throw StateError('mac');
        final body = token.substring(token.indexOf('.') + 1, dot);
        jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(body))));
      }
    }
    final us = sw.elapsedMicroseconds / n;
    out
      ..writeStringSync('$label\t$n\t${us.toStringAsFixed(2)}\n')
      ..flushSync();
    stdout.writeln('$label verify: ${us.toStringAsFixed(2)} us/token');
  }
  out.closeSync();
}
