import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

/// The fhirant icon, 32 × 32 PNG (fhirfli-icons `fhirant-32.png`).
///
/// Held in the code, not read from a file: the server runs as the CLI from
/// any directory, in the Docker image (which copies no icon file) and inside
/// the phone app. Read from `assets/` relative to the working directory, it
/// was found only when the server started in `packages/fhirant_server`.
final Uint8List faviconPng = base64Decode(
  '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'
  'GkdtBdd8eUUAAAAASUVORK5CYII=',
);

/// Favicon Handler
Future<Response> favicoHandler(Request request) async =>
    Response.ok(faviconPng, headers: {'Content-Type': 'image/png'});
