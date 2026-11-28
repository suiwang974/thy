import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/data/sources.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/services/author_aggregation.dart';

void main() {
  group('任务 9 · 作者多写法合并去重', () {
    test('下划线/空格/大小写算同一人，生成变体包含所有写法', () {
      final variants = authorQueryVariants('Funen_Gomi');
      expect(variants, contains('Funen_Gomi'));
      expect(variants, contains('Funen Gomi'));
      expect(variants, contains('funen_gomi'));
      expect(variants, contains('funen gomi'));
      // 去重：同一个写法只出现一次
      expect(variants.length, variants.toSet().length);
    });

    test('空作者名不生成变体', () {
      expect(authorQueryVariants('   '), isEmpty);
    });

    test('归一化把下划线/连字符/点都当空格', () {
      expect(normalizeAuthorName('Funen_Gomi'), 'funen gomi');
      expect(normalizeAuthorName('Funen-Gomi'), 'funen gomi');
      expect(normalizeAuthorName('Funen.Gomi'), 'funen gomi');
    });

    test('多源结果按 id 去重，保留首次出现顺序', () {
      final a = VideoItem(id: 'x1', title: 't1', source: 'a');
      final b = VideoItem(id: 'x2', title: 't2', source: 'b');
      final dup = VideoItem(id: 'x1', title: 't1 dup', source: 'c');
      final merged = mergeAuthorResults([a, b, dup]);
      expect(merged.length, 2);
      expect(merged.map((v) => v.id), ['x1', 'x2']);
      expect(merged.first.source, 'a'); // 保留首次出现
    });

    test('三字段匹配：标题、作者、上传者任一命中即可', () {
      expect(authorMatches('Funen_Gomi', 'Prier Tactics', 'Funen Gomi', ''), isTrue);
      expect(authorMatches('Funen Gomi', 'by funen_gomi', '', ''), isTrue);
      expect(authorMatches('Funen_Gomi', 'Unrelated', '', 'FUNEN GOMI'), isTrue);
      expect(authorMatches('Funen_Gomi', 'Unrelated', 'Other', ''), isFalse);
    });

    test('matchItemsForAuthor 多写法合并后命中不同写法的条目', () {
      final items = [
        VideoItem(id: '1', title: 'A', author: 'Funen_Gomi', source: 'a'),
        VideoItem(id: '2', title: 'B Funen Gomi', source: 'b'),
        VideoItem(id: '3', title: 'C', author: 'Nobody', source: 'c'),
      ];
      final matched = matchItemsForAuthor(items, authorQueryVariants('Funen_Gomi'));
      expect(matched.map((v) => v.id), ['1', '2']);
    });
  });

  group('任务 9 · 搜不全时每源状态齐全', () {
    test('成功/失败/没结果三种状态文案区分明确', () {
      final results = [
        SourceResult(sourceId: 'a', sourceName: 'A站', items: [
          VideoItem(id: '1', title: 't', source: 'a'),
        ]),
        SourceResult(sourceId: 'b', sourceName: 'B站', error: '超时（5秒）'),
        SourceResult(sourceId: 'c', sourceName: 'C站'),
      ];
      final statuses = statusesFromResults(results);
      expect(statuses.length, 3);
      expect(statuses[0].label, contains('1 条'));
      expect(statuses[1].label, contains('超时'));
      expect(statuses[1].ok, isFalse);
      expect(statuses[2].label, contains('没搜到该作者'));
      expect(statuses[2].matched, 0);
    });

    test('error 写明验证失败原因时原样带出', () {
      final status = AuthorSourceStatus(
        sourceId: 'niacg',
        sourceName: 'niacg',
        matched: 0,
        error: '过验证失败',
      );
      expect(status.label, 'niacg：过验证失败');
      expect(status.ok, isFalse);
    });
  });
}
