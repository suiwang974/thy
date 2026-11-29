import 'dart:async';

import 'package:flutter/material.dart';

import 'services/adblock_service.dart';
import 'services/downloader.dart';
import 'services/store.dart';
import 'ui/app_background.dart';
import 'ui/app_update_ui.dart';
import 'ui/author_screen.dart';
import 'ui/browser_sources_screen.dart';
import 'ui/home_screen.dart';
import 'ui/profile_screen.dart';
import 'ui/shorts_screen.dart';
import 'ui/shorts_search_screen.dart';
import 'ui/gallery_screen.dart';

/// 桃花源：从零重写的视频 App，不套 SkyStream。
/// 数据走 10 个在线源实时搜，没有本地目录。
/// 底部四栏：推荐 / 短视频 / 浏览器 / 我的
/// （2026-11-09 用户定：第 19 条时间表栏去掉换成浏览器栏；
///  第 21 条追番栏也去掉并进「我的」，所以最后剩四栏。
///  搜索放推荐页顶部，不占一栏）。
final appNavigatorKey = GlobalKey<NavigatorState>();
final appRecoveryGeneration = ValueNotifier<int>(0);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 全局兜底：任何 widget 构建/布局出错时，Flutter 在 release 下默认只画一块
  // 静默灰框（RenderErrorBox，0xF0C0C0C0），用户看不到任何提示、也没法操作——
  // 2026-11-09 详情页灰框就是这么来的（音频照常播、控制条全没了）。
  // 改成带文字的深色卡片：写明出问题了、把异常第一行打出来（截图就能定位）、
  // 并提示返回重进。Directionality 自带，免得首屏还没建好就再抛错。
  ErrorWidget.builder = (FlutterErrorDetails details) {
    final msg = details.exception.toString().replaceAll(RegExp(r'\s+'), ' ');
    final short = msg.length > 90 ? '${msg.substring(0, 90)}…' : msg;
    return ErrorRecoveryCard(
      message: short,
      onRetry: () {
        appNavigatorKey.currentState?.popUntil((route) => route.isFirst);
        appRecoveryGeneration.value++;
      },
      onBack: () => appNavigatorKey.currentState?.maybePop(),
    );
  };
  final store = await Store.load();
  // 广告拦截 + 下载管理后台初始化（不阻塞启动；规则 7 天没更新就后台拉一次）。
  unawaited(AdblockService.instance.init().catchError((_) {}));
  unawaited(DownloadManager.instance.init().catchError((_) {}));
  runApp(TaohuayuanApp(store: store));
}

class TaohuayuanApp extends StatelessWidget {
  final Store store;
  const TaohuayuanApp({super.key, required this.store});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '桃花源',
      navigatorKey: appNavigatorKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF141419),
        colorScheme: const ColorScheme.dark(primary: Colors.pinkAccent),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF141419)),
      ),
      home: ValueListenableBuilder<int>(
        valueListenable: appRecoveryGeneration,
        builder: (context, generation, _) =>
            HomeShell(key: ValueKey(generation), store: store),
      ),
    );
  }
}

class HomeShell extends StatefulWidget {
  final Store store;
  final List<Widget>? pages;
  final bool checkForUpdates;
  const HomeShell({
    super.key,
    required this.store,
    this.pages,
    this.checkForUpdates = true,
  });

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;
  // 第 49 条：底部“短视频”栏的刷新控制器（点栏刷新用）。
  final _shortsRefresh = ShortsRefreshController();

  @override
  void initState() {
    super.initState();
    // 第 50 条：启动时查一次新版（每天最多一次），有新版才弹窗，
    // 不阻塞启动、不在没网时报错。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!widget.checkForUpdates) return;
      unawaited(
        maybeCheckUpdateOnStartup(context, widget.store).catchError((_) {}),
      );
    });
  }

  void _openAuthor(String author) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AuthorScreen(author: author, store: widget.store),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pages =
        widget.pages ??
        <Widget>[
          HomeScreen(store: widget.store, onAuthorTap: _openAuthor),
          // 短视频栏不可见时（用户在推荐页），短视频不许自动播出声（第 15 条）。
          // 第 55 条：顶上的小放大镜点一下进短视频搜索（搜索框在搜索页里）。
          ShortsScreen(
            store: widget.store,
            visible: _index == 1,
            refreshController: _shortsRefresh,
            onSearchTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => ShortsSearchScreen(store: widget.store),
              ),
            ),
          ),
          GalleryHomeScreen(store: widget.store),
          BrowserSourcesScreen(store: widget.store),
          ProfileScreen(store: widget.store, onAuthorTap: _openAuthor),
        ];
    return Scaffold(
      // 第 61 条：四个栏底层都铺用户指定的背景图——Scaffold 本身透明，
      // 背景由 AppBackground 画；各栏自己的 Scaffold 也要透明（见各页）。
      backgroundColor: Colors.transparent,
      body: AppBackground(
        child: IndexedStack(index: _index, children: pages),
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _index,
        onTap: (i) {
          // 第 49 条：已经在短视频栏时再点它，就刷新换一批新的（跟抖音一样）；
          // 从别的栏切过来只导航，不刷新——不然 46 条的续播位置永远看不到。
          if (shouldRefreshShortsOnTabTap(
            tappedIndex: i,
            currentIndex: _index,
            shortsIndex: 1,
          )) {
            _shortsRefresh.refresh();
          }
          setState(() => _index = i);
        },
        type: BottomNavigationBarType.fixed,
        backgroundColor: const Color(0xFF1C1C22),
        selectedItemColor: Colors.pinkAccent,
        unselectedItemColor: Colors.white54,
        selectedFontSize: 12,
        unselectedFontSize: 12,
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.home), label: '推荐'),
          BottomNavigationBarItem(icon: Icon(Icons.play_circle), label: '短视频'),
          BottomNavigationBarItem(icon: Icon(Icons.photo_library), label: '图库'),
          BottomNavigationBarItem(icon: Icon(Icons.public), label: '浏览器'),
          BottomNavigationBarItem(icon: Icon(Icons.person), label: '我的'),
        ],
      ),
    );
  }
}

class ErrorRecoveryCard extends StatelessWidget {
  const ErrorRecoveryCard({
    super.key,
    required this.message,
    required this.onRetry,
    required this.onBack,
  });
  final String message;
  final VoidCallback onRetry;
  final VoidCallback onBack;
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: Material(
      color: const Color(0xFF2A2A35),
      child: Center(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline, color: Colors.orange),
                const Text('页面初始化失败，请重试或返回', textAlign: TextAlign.center),
                Text(
                  message,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
                Wrap(
                  spacing: 12,
                  children: [
                    TextButton(onPressed: onRetry, child: const Text('重试')),
                    TextButton(onPressed: onBack, child: const Text('返回')),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
