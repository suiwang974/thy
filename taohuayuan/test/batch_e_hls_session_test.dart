import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:taohuayuan/services/short_video_hls.dart';
import 'package:taohuayuan/services/stream_resolver.dart';

void main() {
  tearDown(ShortVideoHls.close);

  test('SWAG HLS 仅本机会话 URL 可播：清单与密钥不落盘，不缓存', () async {
    final key = Uint8List.fromList(List.generate(16, (i) => i));
    final url = await ShortVideoHls.publish(
      '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="swag-session-key"\n'
      '#EXTINF:4,\nhttps://cdn.example/segment.ts\n#EXT-X-ENDLIST',
      key,
    );
    final uri = Uri.parse(url);
    expect(uri.host, '127.0.0.1');
    expect(ShortVideoHls.owns(url), isTrue);
    expect(StreamResolver.isSaneStreamUrl(url), isTrue);
    expect(ShortVideoHls.owns('$url?arbitrary=1'), isFalse);
    final manifest = await http.get(uri);
    expect(manifest.statusCode, 200);
    expect(manifest.headers['cache-control'], 'no-store');
    expect(manifest.body, contains(uri.resolve('key').toString()));
    expect(manifest.body, isNot(contains('swag-session-key')));
    final response = await http.get(uri.resolve('key'));
    expect(response.bodyBytes, key);
    final head = await http.head(uri);
    expect(head.statusCode, 200);
    expect(head.body, isEmpty);
    expect(
      head.headers['content-length'],
      utf8.encode(manifest.body).length.toString(),
    );
    final unknown = await http.get(uri.resolve('unknown'));
    expect(unknown.statusCode, 404);
    final post = await http.post(uri);
    expect(post.statusCode, 404);
    await ShortVideoHls.close();
    expect(ShortVideoHls.owns(url), isFalse);
  });

  test('SWAG 播放会话最多 8 个，旧 URL 被收回且关闭后不能当直链', () async {
    final urls = <String>[];
    for (var i = 0; i < 9; i++) {
      urls.add(
        await ShortVideoHls.publish('#EXTM3U\n#EXT-X-ENDLIST', Uint8List(16)),
      );
    }
    expect(ShortVideoHls.owns(urls.first), isFalse);
    expect((await http.get(Uri.parse(urls.first))).statusCode, 404);
    for (final url in urls.skip(1)) {
      expect(ShortVideoHls.owns(url), isTrue);
    }
    expect(
      StreamResolver.isSaneStreamUrl('http://127.0.0.1:80/arbitrary.m3u8'),
      isFalse,
    );
  });
}
