// 批次 C 任务 7：卡片元数据“没有就不编”测试。
// 角标是 niacg 的方括号小标签样式：有分辨率出 [1080p]，
// 标题/关键词含中字/中文字幕/汉化出 [中字]；没有数据就不出，
// VideoItem 没有文件大小字段，永远不显示大小。
import 'package:flutter_test/flutter_test.dart';
import 'package:taohuayuan/models/gallery_item.dart';
import 'package:taohuayuan/models/video_item.dart';
import 'package:taohuayuan/ui/widgets.dart';

VideoItem video({
  String title = 'test',
  String resolution = '',
  List<String> keywords = const [],
}) =>
    VideoItem(
      id: 'v1',
      title: title,
      source: 'niacg',
      resolution: resolution,
      keywords: keywords,
    );

void main() {
  group('videoCardBadges（视频卡片角标）', () {
    test('有分辨率出 [1080p]', () {
      expect(videoCardBadges(video(resolution: '1080p')), ['[1080p]']);
      expect(videoCardBadges(video(resolution: '4K')), ['[4K]']);
    });

    test('标题含“中字”出 [中字]', () {
      expect(
        videoCardBadges(video(title: '足交 中字')),
        ['[中字]'],
      );
      expect(
        videoCardBadges(video(title: '中文字幕版')),
        ['[中字]'],
      );
      expect(
        videoCardBadges(video(title: '汉化版')),
        ['[中字]'],
      );
    });

    test('关键词含中字也出 [中字]', () {
      expect(
        videoCardBadges(video(keywords: ['足交', '中字'])),
        ['[中字]'],
      );
    });

    test('分辨率 + 中字一起出', () {
      expect(
        videoCardBadges(
          video(title: '足交 中字', resolution: '1080p'),
        ),
        ['[1080p]', '[中字]'],
      );
    });

    test('什么都没有就什么都不出——不编大小、不编竖屏、不编中字', () {
      expect(videoCardBadges(video()), isEmpty);
      // 标题里没有中字相关词，就不出 [中字]。
      expect(videoCardBadges(video(title: '足交')), isEmpty);
    });

    test('“中字”只出现一次，不重复出角标', () {
      expect(
        videoCardBadges(video(title: '中字 中文字幕 汉化')),
        ['[中字]'],
      );
    });
  });

  group('galleryCardBadges（图集卡片角标）', () {
    test('有页数出 [62页]，有语言出 [中文]', () {
      expect(
        galleryCardBadges(const GalleryItem(
          id: '1',
          title: 't',
          pageCount: 62,
          language: '中文',
          source: 'nhentai',
        )),
        ['[62页]', '[中文]'],
      );
    });

    test('页数未知就不出页数角标', () {
      expect(
        galleryCardBadges(
            const GalleryItem(id: '1', title: 't', source: 'wnacg')),
        isEmpty,
      );
    });

    test('单图画廊出 [1页]', () {
      expect(
        galleryCardBadges(const GalleryItem(
          id: '1',
          title: 't',
          pageCount: 1,
          source: 'gelbooru',
        )),
        ['[1页]'],
      );
    });
  });
}
