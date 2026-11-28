// 用系统默认浏览器打开（批次 D · 任务 11）。
//
// 只加入口、不强制跳出去：内置浏览器/官方播放器照常在 App 里打开，
// 用户点入口时才走这里。用户手机默认浏览器是 1DM，调系统默认浏览器就是调 1DM。
// 调不起来（没装默认浏览器/被系统拒绝）时抛 [ExternalBrowserFailure]，
// 界面必须写明原因，不许静默失败。
//
// [launch] 可注入，测试里 mock 掉断言调用参数，不真开浏览器。

import 'package:url_launcher/url_launcher.dart';

/// 外部浏览器打不开的明确原因。
class ExternalBrowserFailure implements Exception {
  final String message;
  const ExternalBrowserFailure(this.message);
  @override
  String toString() => 'ExternalBrowserFailure: $message';
}

typedef UrlLauncher = Future<bool> Function(Uri url);

/// 打开当前页的系统默认浏览器（用户手机上是 1DM）。
Future<void> openInDefaultBrowser(
  String url, {
  UrlLauncher? launch,
}) async {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw const ExternalBrowserFailure('当前地址不是网页，不能用浏览器打开');
  }
  final doLaunch = launch ?? _launchUrl;
  try {
    final ok = await doLaunch(uri);
    if (!ok) {
      throw const ExternalBrowserFailure('没找到可用的默认浏览器，或系统拒绝了打开请求');
    }
  } on ExternalBrowserFailure {
    rethrow;
  } catch (e) {
    throw ExternalBrowserFailure('调用默认浏览器失败：$e');
  }
}

Future<bool> _launchUrl(Uri url) => launchUrl(
      url,
      mode: LaunchMode.externalApplication,
    );
