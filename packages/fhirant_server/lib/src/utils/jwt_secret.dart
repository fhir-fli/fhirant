import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:fhirant_logging/fhirant_logging.dart';

/// Generation and offline-friendly persistence of the JWT signing secret.
///
/// The signing secret must be strong and unique per deployment: anyone who
/// knows it can forge tokens for any user, including admins. Earlier versions
/// fell back to a hardcoded string when nothing was configured, so this class
/// centralizes secure handling.
///
/// [resolveForServer] is designed for headless (CLI/container) deployments
/// that may run **completely offline in the field with no administrator to set
/// environment variables**: when nothing is configured it generates a strong
/// secret and persists it locally, so a zero-config deployment still gets a
/// stable, unguessable secret without contacting anything.
class JwtSecret {
  JwtSecret._();

  /// Generates a cryptographically strong secret: 32 bytes of secure
  /// randomness, base64url-encoded.
  static String generate() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64Url.encode(bytes);
  }

  /// Resolves the signing secret for a headless deployment.
  ///
  /// Precedence:
  /// 1. [explicit] — a value the caller already holds (e.g. from secure
  ///    storage on mobile), used verbatim when non-empty.
  /// 2. [envValue] — e.g. `FHIRANT_JWT_SECRET`, for an administrator who
  /// manages    the secret. One per server: a server accepts every token signed
  ///    with it whose account key (`sub`) it holds, which after a restore
  ///    includes the other server's accounts, and a revocation on one never
  ///    reaches the other (REVIEW-2026-10-17, ASVS V10.3.3; JwtService).
  /// 3. A secret persisted at [persistPath], created (with owner-only
  ///    permissions where supported) if the file is absent or empty.
  ///
  /// Never returns a shared or hardcoded default.
  static String resolveForServer({
    String? explicit,
    String? envValue,
    required String persistPath,
  }) {
    if (explicit != null && explicit.isNotEmpty) return explicit;
    if (envValue != null && envValue.isNotEmpty) return envValue;

    final file = File(persistPath);
    if (file.existsSync()) {
      final existing = file.readAsStringSync().trim();
      if (existing.isNotEmpty) return existing;
    }

    final secret = generate();
    writeOwnerOnly(file, secret);
    return secret;
  }

  /// Writes [contents] to [file] so that only its owner can read it: the
  /// file is emptied and restricted first, then written, so the secret is
  /// never on disk under a wider mode.
  static void writeOwnerOnly(File file, String contents) {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('', flush: true);
    restrictToOwner(file);
    file.writeAsStringSync(contents, flush: true);
  }

  /// Best-effort tightening of file permissions to owner-only (POSIX).
  /// No-op on platforms without `chmod` (e.g. Windows), where filesystem
  /// ACLs govern access instead. Non-fatal on failure — the secret is still
  /// random and local either way — but logged, so a secret left readable
  /// by others is at least visible.
  ///
  /// libc's chmod(2), through dart:ffi. It ran the `chmod` program, which
  /// the server's Docker image (an empty base since 2026-12-05) does not
  /// have: every file was left as created (CI log, PR #140).
  static void restrictToOwner(File file) {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    try {
      final path = file.path.toNativeUtf8();
      try {
        final result = _chmod(path, 384); // 0o600
        if (result != 0) {
          throw FileSystemException('chmod(2) returned $result', file.path);
        }
      } finally {
        malloc.free(path);
      }
    } catch (e, stackTrace) {
      FhirantLogging().logWarning(
        'Could not restrict ${file.path} to its owner (chmod 600)',
        e,
        stackTrace,
      );
    }
  }

  // mode_t is 32 bits on Linux and 16 on macOS (sys/types.h).
  static final int Function(Pointer<Utf8>, int) _chmod = Platform.isMacOS
      ? DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Uint16),
          int Function(Pointer<Utf8>, int)>('chmod')
      : DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, int)>('chmod');
}
