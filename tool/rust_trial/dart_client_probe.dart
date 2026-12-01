// @dart=3.10
// Can a Dart HttpClient read a server's certificate? Accepts any certificate
// (badCertificateCallback true), as the app's own `_serverAnswers` does, and
// prints one line: the status, or the handshake error.
//
//   dart run tool/rust_trial/dart_client_probe.dart https://127.0.0.1:18080/health
import 'dart:io';

Future<void> main(List<String> args) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3)
    ..badCertificateCallback = (_, _, _) => true;
  try {
    final response = await (await client.getUrl(
      Uri.parse(args.first),
    )).close().timeout(const Duration(seconds: 5));
    await response.drain<void>();
    stdout.writeln(
      '${DateTime.now().toIso8601String()}\tstatus ${response.statusCode}',
    );
  } catch (e) {
    stdout.writeln(
      '${DateTime.now().toIso8601String()}\t${'$e'.replaceAll(RegExp(r'\s+'), ' ')}',
    );
  } finally {
    client.close(force: true);
  }
}
