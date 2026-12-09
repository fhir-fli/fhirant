import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_server/src/handlers/favico_handler.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// The server runs as the CLI from any directory, in the Docker image (which
/// copies no icon file) and inside the phone app, so the icon must not depend
/// on the working directory.
void main() {
  late Directory elsewhere;
  late Directory before;

  setUp(() async {
    before = Directory.current;
    elsewhere = await Directory.systemTemp.createTemp('favicon_cwd_');
    Directory.current = elsewhere;
  });

  tearDown(() async {
    Directory.current = before;
    await elsewhere.delete(recursive: true);
  });

  test('GET /favicon.ico answers the 32 px PNG from any directory', () async {
    final response = await favicoHandler(
      Request('GET', Uri.parse('http://localhost/favicon.ico')),
    );
    expect(response.statusCode, 200);
    expect(response.headers['content-type'], 'image/png');
    final bytes = Uint8List.fromList([
      for (final chunk in await response.read().toList()) ...chunk,
    ]);
    // PNG signature, then the IHDR chunk's width and height (PNG spec 11.2.2).
    expect(bytes.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
    final header = ByteData.sublistView(bytes, 16, 24);
    expect(header.getUint32(0), 32);
    expect(header.getUint32(4), 32);
  });
}
