import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// Buffer size for streaming hashes (SPK-FV-02: reuse one 256 KiB buffer via
/// `readIntoSync`; ~106 MiB less RSS than `openRead()` on large media).
const int fileHashBufferSize = 256 * 1024;

/// Lowercase hex SHA-256 of [bytes].
String sha256OfBytes(List<int> bytes) =>
    crypto.sha256.convert(bytes).toString();

/// Streams [file] through SHA-256 with a single reusable buffer. Synchronous so
/// scanner isolates can call it without event-loop overhead. Throws
/// [FileSystemException] when the file cannot be read (callers on Windows
/// retry sharing violations `osCode` 5/32/33).
String sha256OfFileSync(File file, {Uint8List? buffer}) {
  final chunk = buffer ?? Uint8List(fileHashBufferSize);
  final output = _DigestSink();
  final input = crypto.sha256.startChunkedConversion(output);
  final raf = file.openSync();
  try {
    while (true) {
      final read = raf.readIntoSync(chunk);
      if (read <= 0) {
        break;
      }
      input.add(
        read == chunk.length ? chunk : Uint8List.sublistView(chunk, 0, read),
      );
    }
  } finally {
    raf.closeSync();
  }
  input.close();
  return output.value.toString();
}

final class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? _value;

  crypto.Digest get value => _value!;

  @override
  void add(crypto.Digest data) {
    _value = data;
  }

  @override
  void close() {}
}
