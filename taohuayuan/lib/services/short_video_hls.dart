import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// SWAG's authenticated keys cannot be handed to the native HLS player as API
/// URLs. Publish only a rewritten VOD playlist and its key on loopback; segments
/// remain HTTPS CDN URLs. Nothing is written to disk or used as an open proxy.
class ShortVideoHls {
  static HttpServer? _server;
  static Future<HttpServer>? _starting;
  static final _sessions =
      <String, ({Map<String, Uint8List> files, Timer expiry})>{};

  static String nonce() {
    final random = Random.secure();
    return List.generate(
      24,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static bool owns(String value) {
    final uri = Uri.tryParse(value);
    final server = _server;
    return server != null &&
        uri != null &&
        uri.scheme == 'http' &&
        uri.host == '127.0.0.1' &&
        uri.port == server.port &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.userInfo.isEmpty &&
        _sessions.values.any((s) => s.files.containsKey(uri.path));
  }

  static Future<String> publish(String manifest, Uint8List key) async {
    if (key.length != 16 || !manifest.startsWith('#EXTM3U')) {
      throw const FormatException('短片播放数据无效');
    }
    final server = _server ?? await (_starting ??= _start());
    final token = nonce();
    final root = 'http://127.0.0.1:${server.port}/$token';
    final files = <String, Uint8List>{
      '/$token/index.m3u8': Uint8List.fromList(
        utf8.encode(manifest.replaceAll('swag-session-key', '$root/key')),
      ),
      '/$token/key': Uint8List.fromList(key),
    };
    _sessions[token] = (
      files: files,
      expiry: Timer(const Duration(minutes: 30), () => _expire(token)),
    );
    while (_sessions.length > 8) {
      _expire(_sessions.keys.first);
    }
    return '$root/index.m3u8';
  }

  static Future<HttpServer> _start() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen((request) async {
        try {
          Uint8List? body;
          if (!request.uri.hasQuery &&
              (request.method == 'GET' || request.method == 'HEAD')) {
            for (final session in _sessions.values) {
              body = session.files[request.uri.path];
              if (body != null) break;
            }
          }
          if (body == null) {
            request.response.statusCode = HttpStatus.notFound;
          } else {
            request.response.headers.set('Cache-Control', 'no-store');
            request.response.headers.contentType =
                request.uri.path.endsWith('.m3u8')
                ? ContentType('application', 'vnd.apple.mpegurl')
                : ContentType.binary;
            request.response.contentLength = body.length;
            if (request.method == 'GET') request.response.add(body);
          }
          await request.response.close();
        } catch (_) {
          try {
            await request.response.close();
          } catch (_) {}
        }
      });
      return server;
    } finally {
      _starting = null;
    }
  }

  static void _expire(String token) {
    final session = _sessions.remove(token);
    session?.expiry.cancel();
    // Zero out key bytes when the finite playback lease ends.
    for (final file
        in session?.files.entries ?? <MapEntry<String, Uint8List>>[]) {
      if (file.key.endsWith('/key')) {
        file.value.fillRange(0, file.value.length, 0);
      }
    }
    if (_sessions.isEmpty) {
      final server = _server;
      _server = null;
      unawaited(server?.close(force: true));
    }
  }

  static Future<void> close() async {
    final server = _server;
    _server = null;
    for (final token in _sessions.keys.toList()) {
      _expire(token);
    }
    await server?.close(force: true);
    _server = null;
  }
}
