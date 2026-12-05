// Run by jwt_secret_test.dart in a process with an empty PATH, as in the
// server's Docker image, which has no `chmod` program. Writes a secret and
// a bootstrap-style file and prints each one's permission bits in octal.
import 'dart:io';

import 'package:fhirant_server/src/utils/jwt_secret.dart';

void main(List<String> args) {
  final dir = args.single;
  JwtSecret.resolveForServer(persistPath: '$dir/.jwt_secret');
  final token = File('$dir/token')..writeAsStringSync('old');
  JwtSecret.writeOwnerOnly(token, 'new');
  for (final name in ['.jwt_secret', 'token']) {
    final mode = File('$dir/$name').statSync().mode & 0x1FF;
    stdout.writeln('$name ${mode.toRadixString(8)}');
  }
}
