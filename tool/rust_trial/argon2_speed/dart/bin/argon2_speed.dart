// Argon2id at fhirant's parameters (m=19456 KiB, t=2, p=1, 32-byte output),
// pointycastle, as fhirant_server's PasswordHasher calls it. One line per
// hash, flushed: run, milliseconds, hex digest. Run AOT-compiled, as the app
// runs.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

void main(List<String> args) {
  final runs = args.isEmpty ? 10 : int.parse(args.first);
  for (var i = 0; i < runs; i++) {
    final sw = Stopwatch()..start();
    final gen = Argon2BytesGenerator()
      ..init(
        Argon2Parameters(
          Argon2Parameters.ARGON2_id,
          Uint8List.fromList(utf8.encode('fhirant-speed-salt')),
          desiredKeyLength: 32,
          iterations: 2,
          memory: 19456,
          lanes: 1,
        ),
      );
    final dk = gen.process(
      Uint8List.fromList(utf8.encode('correct horse battery staple')),
    );
    final ms = sw.elapsedMicroseconds / 1000;
    final hex = dk.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    stdout.writeln('dart\t$i\t${ms.toStringAsFixed(1)}\t$hex');
  }
}
