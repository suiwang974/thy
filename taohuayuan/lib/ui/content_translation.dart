// 显示层翻译 Widget（批次 D · 任务 12）：抄 Hentai-Park 的结构，
// 原文始终留在 model 里，翻译只改显示（坑④）。中文词映射只用于搜索，
// 这里完全不碰（坑⑤）。

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/content_translation.dart';

/// 页面级显示状态：每页可临时控制（关闭/显示原文/重试）。
/// [enabled] 默认开（用户要中文），可在页面里放 [TranslationControls] 控制。
class TranslationPage extends StatefulWidget {
  const TranslationPage({
    super.key,
    required this.child,
    this.enabled = true,
    this.locale = 'zh-CN',
    this.onEnabledChanged,
  });

  final Widget child;
  final bool enabled;
  final String locale;
  final ValueChanged<bool>? onEnabledChanged;

  @override
  State<TranslationPage> createState() => TranslationPageState();
}

class TranslationPageState extends State<TranslationPage> {
  late bool _enabled;
  bool _showOriginal = false;
  int _retry = 0;

  @override
  void initState() {
    super.initState();
    _enabled = widget.enabled;
  }

  bool get showOriginal => _showOriginal;
  int get retry => _retry;

  void toggleEnabled() {
    setState(() => _enabled = !_enabled);
    widget.onEnabledChanged?.call(_enabled);
  }

  void translatePage() {
    setState(() {
      _enabled = true;
      _showOriginal = false;
      _retry++;
    });
  }

  @override
  void didUpdateWidget(TranslationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) _enabled = widget.enabled;
  }

  void setShowOriginal(bool value) => setState(() => _showOriginal = value);
  void retryTranslation() => setState(() => _retry++);

  @override
  Widget build(BuildContext context) {
    return _TranslationScope(
      state: this,
      enabled: _enabled,
      locale: widget.locale,
      showOriginal: _showOriginal,
      retry: _retry,
      child: widget.child,
    );
  }
}

class _TranslationScope extends InheritedWidget {
  const _TranslationScope({
    required this.state,
    required this.enabled,
    required this.locale,
    required this.showOriginal,
    required this.retry,
    required super.child,
  });

  final TranslationPageState state;
  final bool enabled;
  final String locale;
  final bool showOriginal;
  final int retry;

  static _TranslationScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_TranslationScope>();

  @override
  bool updateShouldNotify(_TranslationScope old) =>
      enabled != old.enabled ||
      locale != old.locale ||
      showOriginal != old.showOriginal ||
      retry != old.retry;
}

/// 一段可见文字的翻译显示：原文/译文由 scope 决定。
class TranslatedText extends StatefulWidget {
  const TranslatedText(
    this.text, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
    this.textAlign,
    this.queue,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;
  final ContentTranslationQueue? queue;

  @override
  State<TranslatedText> createState() => _TranslatedTextState();
}

class _TranslatedTextState extends State<TranslatedText> {
  String? _translated;
  bool _translating = false;
  bool _failed = false;
  int _attemptedRetry = -1;
  int _generation = 0;
  ModalRoute<dynamic>? _route;
  bool get _routeCurrent => _route?.isCurrent ?? true;

  ContentTranslationQueue get _queue =>
      widget.queue ?? ContentTranslationQueue.instance;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _reset();
  }

  @override
  void didUpdateWidget(TranslatedText old) {
    super.didUpdateWidget(old);
    if (widget.text != old.text || widget.queue != old.queue) {
      _reset();
    }
  }

  void _reset() {
    _generation++;
    _translated = null;
    _translating = false;
    _failed = false;
    _attemptedRetry = -1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _request();
    });
  }

  Future<void> _request() async {
    final scope = _TranslationScope.of(context);
    if (scope == null ||
        !scope.enabled ||
        scope.showOriginal ||
        widget.text.trim().isEmpty ||
        !_routeCurrent ||
        _attemptedRetry == scope.retry) {
      return;
    }
    final generation = _generation;
    final cached = _queue.cached(widget.text, scope.locale);
    if (cached != null) {
      if (mounted && generation == _generation) {
        setState(() {
          _translated = cached;
          _attemptedRetry = scope.retry;
        });
      }
      return;
    }
    final chunks = translationChunks(widget.text);
    if (chunks.isEmpty || chunks.any((c) => c.length > _queue.maxTextLength)) {
      return;
    }
    _attemptedRetry = scope.retry;
    if (mounted) {
      setState(() {
        _translating = true;
        _failed = false;
      });
    }
    final values = <String>[];
    for (final chunk in chunks) {
      if (!mounted || generation != _generation || !_routeCurrent) return;
      final value = await _queue.request(
        chunk,
        scope.locale,
        isActive: () => mounted && generation == _generation && _routeCurrent,
      );
      if (value == null) break; // 失败/限流：保留原文，不缓存
      values.add(value);
    }
    if (!mounted || generation != _generation) return;
    if (values.length == chunks.length) {
      setState(() {
        _translated = values.join();
        _translating = false;
      });
    } else {
      setState(() {
        _translating = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = _TranslationScope.of(context);
    final value = (scope == null || !scope.enabled || scope.showOriginal)
        ? widget.text
        : _translated ??
              _queue.cached(widget.text, scope.locale) ??
              widget.text;
    return GestureDetector(
      onTap: scope == null
          ? null
          : () {
              _queue.resetRateLimit();
              scope.state.translatePage();
            },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: widget.style,
            maxLines: widget.maxLines,
            overflow: widget.overflow,
            textAlign: widget.textAlign,
          ),
          if (scope != null && _translating)
            const Text(
              '翻译中…',
              style: TextStyle(color: Colors.white54, fontSize: 10),
            ),
          if (scope != null && _failed)
            InkWell(
              onTap: () {
                _queue.resetRateLimit();
                scope.state.retryTranslation();
              },
              child: const Text(
                '翻译失败，点一下重试',
                style: TextStyle(color: Colors.orangeAccent, fontSize: 10),
              ),
            ),
        ],
      ),
    );
  }
}

/// 页面级翻译控制按钮：显示译文 / 显示原文 / 重试（只改显示，不动 model）。
class TranslationControls extends StatelessWidget {
  const TranslationControls({super.key, this.color});

  final Color? color;

  @override
  Widget build(BuildContext context) {
    final scope = _TranslationScope.of(context);
    if (scope == null) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton(
          onPressed: () => scope.state.translatePage(),
          child: const Text('翻译本页'),
        ),
        PopupMenuButton<String>(
          icon: Icon(
            Icons.translate,
            color:
                color ??
                (scope.showOriginal ? Colors.white70 : Colors.pinkAccent),
          ),
          tooltip: '内容翻译',
          onSelected: (value) {
            switch (value) {
              case 'toggle':
                scope.state.toggleEnabled();
                if (!scope.enabled) scope.state.retryTranslation();
              case 'translate':
                scope.state.translatePage();
              case 'original':
                scope.state.setShowOriginal(!scope.showOriginal);
              case 'retry':
                scope.state.retryTranslation();
            }
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'original',
              child: Text(scope.showOriginal ? '显示译文' : '显示原文'),
            ),
            PopupMenuItem(
              value: 'toggle',
              child: Text(scope.enabled ? '关闭翻译' : '打开翻译'),
            ),
            const PopupMenuItem(value: 'translate', child: Text('翻译本页')),
            const PopupMenuItem(value: 'retry', child: Text('重试翻译')),
          ],
        ),
      ],
    );
  }
}
