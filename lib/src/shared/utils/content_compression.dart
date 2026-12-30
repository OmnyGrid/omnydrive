import 'dart:io';

import 'package:omnyhub/omnyhub_gzip.dart' show GzipPolicy;

/// The gzip policy for drive content: which files, uploads and manifests are
/// worth compressing, and at what level.
///
/// The policy itself is omnyhub's [GzipPolicy], and everything that takes a
/// policy here accepts one directly. This class keeps the name and the static
/// members that omnydrive had before it moved to omnyhub.
///
/// The built-in HTTP transport ([ContentServer]/[HttpContentSource]) applies it
/// automatically, negotiated with the standard `Accept-Encoding` /
/// `Content-Encoding` headers. Pass a custom instance to [ContentServer],
/// [HttpContentSource], `networkedProviderRegistry` or [OmnyClient] to tune it,
/// or [ContentCompression.disabled] to turn it off.
///
/// ## Custom transports
///
/// A custom [ContentSource] over a non-HTTP channel can reuse it. Compress at
/// the **sending** edge and decompress at the **receiving** edge of the
/// transport (mirroring what the HTTP layer does internally):
///
/// ```dart
/// final gz = GzipPolicy.standard;
///
/// // sending side (e.g. an RPC write request):
/// final compress = gz.shouldCompress(path, bytes.length);
/// final payload = compress ? gz.encode(bytes) : bytes;
/// send(path, payload, gzip: compress); // carry the flag however the protocol allows
///
/// // receiving side, with that flag and a limit you can afford:
/// final bytes = compressed
///     ? GzipPolicy.decode(payload, maxLength: 64 * 1024 * 1024)
///     : payload;
/// ```
class ContentCompression extends GzipPolicy {
  /// See [GzipPolicy.defaultLevel].
  static const int defaultLevel = GzipPolicy.defaultLevel;

  /// See [GzipPolicy.defaultMinBytes].
  static const int defaultMinBytes = GzipPolicy.defaultMinBytes;

  /// See [GzipPolicy.defaultSkipExtensions].
  static const Set<String> defaultSkipExtensions =
      GzipPolicy.defaultSkipExtensions;

  /// The default policy used when none is injected.
  static final ContentCompression standard = ContentCompression();

  /// A policy that compresses nothing — every payload is sent verbatim.
  static final ContentCompression disabled = ContentCompression(enabled: false);

  /// Creates a compression policy. All parameters default to the standard
  /// values ([defaultLevel], [defaultMinBytes], [defaultSkipExtensions]).
  ContentCompression({
    super.enabled,
    super.level,
    super.minBytes,
    super.skipExtensions,
  });

  /// Gunzips [bytes], made at any level.
  ///
  /// This has no limit on the result, and silently returns only the start of it
  /// if [bytes] was cut off. Prefer [GzipPolicy.decode], above all for data that
  /// somebody else sent.
  static List<int> decode(List<int> bytes) => gzip.decode(bytes);

  /// See [GzipPolicy.looksGzipped].
  static bool looksGzipped(List<int> bytes) => GzipPolicy.looksGzipped(bytes);

  /// See [GzipPolicy.acceptsGzip].
  static bool acceptsGzip(String? acceptEncoding) =>
      GzipPolicy.acceptsGzip(acceptEncoding);

  /// See [GzipPolicy.isGzip].
  static bool isGzip(String? contentEncoding) =>
      GzipPolicy.isGzip(contentEncoding);
}
