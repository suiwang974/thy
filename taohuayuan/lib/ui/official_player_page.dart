import 'package:flutter/material.dart';

/// A whole page outside the detail-page aspect ratio. Controller ownership
/// stays in the detail state, preserving cookies, playback and translation.
class OfficialPlayerPage extends StatelessWidget {
  const OfficialPlayerPage({
    super.key,
    required this.child,
    required this.onBack,
    required this.onReload,
    required this.onRetryDirect,
  });
  final Widget child;
  final VoidCallback onBack;
  final VoidCallback onReload;
  final VoidCallback onRetryDirect;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) onBack();
    },
    child: Scaffold(
      key: const ValueKey('official-player-page'),
      backgroundColor: Colors.black,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        toolbarHeight: 44,
        leading: IconButton(
          key: const ValueKey('official-player-back'),
          tooltip: '返回详情',
          icon: const Icon(Icons.arrow_back),
          onPressed: onBack,
        ),
        actions: [
          IconButton(
            key: const ValueKey('official-player-reload'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: onReload,
          ),
          TextButton(
            key: const ValueKey('official-player-retry-direct'),
            onPressed: onRetryDirect,
            child: const Text('重试直链'),
          ),
        ],
      ),
      body: SafeArea(top: false, child: child),
    ),
  );
}
