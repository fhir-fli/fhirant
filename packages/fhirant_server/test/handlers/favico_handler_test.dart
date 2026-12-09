import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_server/src/handlers/favico_handler.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// The server runs as the CLI from any directory, in the Docker image (which
/// copies no icon file) and inside the phone app, so the icon must not come
/// from a file. Every file this zone opens throws; the working directory is
/// left alone, because it is the whole test process's.
void main() {
  test('GET /favicon.ico answers the 32 px PNG without reading a file',
      () async {
    final response = await IOOverrides.runZoned(
      () => favicoHandler(
        Request('GET', Uri.parse('http://localhost/favicon.ico')),
      ),
      createFile: (path) => throw FileSystemException('no files here', path),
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
