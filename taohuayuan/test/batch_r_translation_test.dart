import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:taohuayuan/services/browser_page_translator.dart';
import 'package:taohuayuan/services/content_translation.dart';
import 'package:taohuayuan/services/page_translator.dart';

http.Response _ok([String text = '测试译文']) => http.Response(
  jsonEncode({
    'choices': [
      {
        'message': {'role': 'assistant', 'content': text},
      },
    ],
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Map<String, Object> _page(
  List<String> texts, {
  String title = '',
  bool truncated = false,
}) => {'title': title, 'texts': texts, 'truncated': truncated};

Map<String, String> _payload(String js) {
  const prefix = 'const translations = JSON.parse(';
  final start = js.indexOf(prefix) + prefix.length;
  final end = js.indexOf(');\n  window.__ptApplied', start);
  final literal = js.substring(start, end);
  return Map<String, String>.from(
    jsonDecode(jsonDecode(literal) as String) as Map,
  );
}

class _Harness {
  _Harness(this.collected, {Object? appliedCount, this.zeroWrites = false})
    : count = appliedCount;
  Object? collected;
  Object? count;
  bool zeroWrites;
  int collections = 0;
  int countReads = 0;
  final applied = <Map<String, String>>[];
  Future<Object?> run(String js) async {
    if (js == 'window.__ptApplied||0') {
      countReads++;
      return zeroWrites ? 0 : count ?? applied.last.length;
    }
    collections++;
    return jsonEncode(collected);
  }

  Future<void> apply(String js) async => applied.add(_payload(js));
  BrowserPageTranslator translator(
    http.Client client, {
    ContentTranslationQueue? queue,
    void Function(int, int)? onProgress,
    String? onlyProvider,
  }) => BrowserPageTranslator(
    runJs: run,
    applyJs: apply,
    client: client,
    queue: queue,
    onProgress: onProgress,
    onlyProvider: onlyProvider,
  );
}

// 不引入 JS/DOM 依赖：Node 仅作为执行器，提供受控的最小 DOM，真正执行生产 JS。
// querySelector 只看 light DOM，故 shadow/iframe 用例能抓出“只查顶层”的回归。
const _dom = r'''
const window = globalThis;
class Element {
  constructor(tag, doc) {
    this.nodeType = 1; this.tagName = tag; this.ownerDocument = doc;
    this.childNodes = []; this.attrs = {}; this.parentElement = null;
    this.parentNode = null; this.offsetParent = {}; this.rects = 1;
  }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k] ?? null; }
  getClientRects() { return Array(this.rects); }
  getRootNode() { let n = this; while(n.parentNode) n = n.parentNode; return n; }
  querySelectorAll(q) { return elements(this); }
  querySelector(q) { return query(this, q); }
}
class Root {
  constructor(doc, host) {
    this.nodeType = host ? 11 : 9; this.childNodes = [];
    this.host = host; this.ownerDocument = doc || this;
  }
  querySelectorAll(q) { return elements(this); }
  querySelector(q) { return query(this, q); }
}
function elements(root) {
  const out = [];
  for (const n of root.childNodes) if (n.nodeType === 1) {
    out.push(n); out.push(...elements(n));
  }
  return out;
}
function query(root, q) {
  const m = /^\[([^=]+)="([^"]*)"\]$/.exec(q);
  if (!m) throw Error('Unexpected selector: ' + q);
  return elements(root).find(el => el.getAttribute(m[1]) === m[2]) || null;
}
function append(parent, node) {
  node.parentNode = parent;
  node.parentElement = parent.nodeType === 1 ? parent : null;
  parent.childNodes.push(node); return node;
}
function doc(title = '') {
  const d = new Root(); d.title = title;
  d.defaultView = {
    frameElement: null,
    getComputedStyle: el => ({display: el.display || 'block', visibility: el.visibility || 'visible'})
  };
  d.body = append(d, new Element('BODY', d)); d.body.offsetParent = null;
  return d;
}
function el(parent, tag = 'P') {
  return append(parent, new Element(tag, parent.ownerDocument));
}
function text(parent, value) {
  return append(parent, {nodeType: 3, nodeValue: value, childNodes: [],
    isConnected: true, ownerDocument: parent.ownerDocument});
}
class MutationObserver {
  static all = [];
  constructor(callback) { this.callback = callback; this.roots = []; MutationObserver.all.push(this); }
  observe(root, options) { this.roots.push(root); this.options = options; }
}
const document = doc('Page title');
function mutations(items) { MutationObserver.all[0].callback(items); }
''';

Future<Map<String, dynamic>> _js(String body) async {
  final result = await Process.run('node', ['-e', '$_dom\n$body']);
  expect(result.exitCode, 0, reason: '${result.stderr}\n${result.stdout}');
  return jsonDecode((result.stdout as String).trim()) as Map<String, dynamic>;
}

void main() {
  setUp(PageTranslator.resetProviderHealthForTesting);

  test('R-1 收集 JS 独立实现：索引/原文/2000/标题/观察器/同源 iframe', () {
    for (final token in [
      'data-pt-tr',
      'data-pt-ci',
      'data-pt-orig',
      'MutationObserver',
      '__ptObserverInstalled',
      'characterData: true',
      'childList: true',
      'contentDocument',
      'catch',
      'MAX_NODES = 2000',
      'document.title',
      'shadowRoot',
      "'CODE'",
      "'PRE'",
      'getClientRects',
      'offsetParent',
    ]) {
      expect(collectVisibleTextJs, contains(token));
    }
    expect(collectVisibleTextJs, isNot(PageTranslator.collectJs));
    expect(collectVisibleTextJs, isNot(contains('maxTotalChars')));
  });

  test('R-2 写回 JS 有新/旧索引、标题、深层查找和每次计数', () {
    final js = applyTranslationsJs({
      'pt-0': '正文',
      'pt-1-0': '旧节点',
      'pt-title': '标题',
    });
    for (final token in [
      'data-pt-tr',
      'data-pt-ci',
      'data-pt-parent',
      'childNodes',
      'window.__ptApplied = 0',
      'window.__ptApplied++',
      'document.title = value',
      'pt-title',
      'pt-1-0',
      'JSON.parse',
      'shadowRoot',
      'contentDocument',
    ]) {
      expect(js, contains(token));
    }
  });

  test('R-2 JS 实际执行：引号/反斜杠/换行/结束标签转义 round-trip', () async {
    const translation = '译文 "双引号" \'单引号\' \\反斜杠\n下一行 </script> \u2028尾';
    final js = applyTranslationsJs({
      'pt-0': translation,
      'pt-title': translation,
      'pt-9-0': translation,
    });
    expect(_payload(js)['pt-0'], translation);
    final result = await _js('''
const p = el(document.body); const n = text(p, 'English text');
const old = el(document.body); old.setAttribute('data-pt-parent', 'p-9');
const oldText = text(old, 'Legacy text');
eval(${jsonEncode(collectVisibleTextJs)});
eval(${jsonEncode(js)});
const firstCount = window.__ptApplied;
eval(${jsonEncode(applyTranslationsJs({'pt-title': '单次标题'}))});
console.log(JSON.stringify({text: n.nodeValue, legacy: oldText.nodeValue,
  original: p.getAttribute('data-pt-orig'), title: document.title,
  firstCount, secondCount: window.__ptApplied}));
''');
    expect(result['text'], translation);
    expect(result['legacy'], translation);
    expect(result['original'], 'English text');
    expect(result['title'], '单次标题');
    expect(result['firstCount'], 3);
    expect(result['secondCount'], 1);
  });

  test('R-1/R-2 JS 实际执行：多兄弟文本/open shadow/嵌套同源 iframe；跨域跳过', () async {
    final result = await _js('''
const p = el(document.body); const a = text(p, 'First text');
const b = text(el(p, 'SPAN'), 'Nested text'); const c = text(p, 'Last text');
const host = el(document.body, 'CUSTOM'); host.shadowRoot = new Root(document, host);
const s = text(el(host.shadowRoot), 'Shadow text');
const frame = el(host.shadowRoot, 'IFRAME'); frame.contentDocument = doc();
frame.contentDocument.defaultView.frameElement = frame;
const f = text(el(frame.contentDocument.body), 'Frame text');
const cross = el(document.body, 'IFRAME');
Object.defineProperty(cross, 'contentDocument', {get(){throw Error('SecurityError');}});
const collected = JSON.parse(eval(${jsonEncode(collectVisibleTextJs)}));
eval(${jsonEncode(applyTranslationsJs({for (var i = 0; i < 5; i++) 'pt-$i': '译文$i'}))});
console.log(JSON.stringify({collected, values: [a,b,c,s,f].map(n=>n.nodeValue),
  applied: window.__ptApplied, slots: JSON.parse(p.getAttribute('data-pt-slots'))}));
''');
    expect(result['collected']['texts'], [
      'First text',
      'Nested text',
      'Last text',
      'Shadow text',
      'Frame text',
    ]);
    expect(result['values'], [for (var i = 0; i < 5; i++) '译文$i']);
    expect(result['applied'], 5);
    expect(result['slots']['0']['orig'], 'First text');
    expect(result['slots']['2']['orig'], 'Last text');
  });

  test('R-1 JS 实际执行：observer 当场标记，只装一次，原文不被自己的译文覆盖', () async {
    final result = await _js('''
const p = el(document.body); const n = text(p, 'Original text');
eval(${jsonEncode(collectVisibleTextJs)});
eval(${jsonEncode(applyTranslationsJs({'pt-0': '已翻译'}))});
mutations([{type:'characterData', target:n}]);
const added = text(el(document.body), 'Added text');
mutations([{type:'childList', target:document.body, addedNodes:[added.parentElement]}]);
const stamped = added.parentElement.getAttribute('data-pt-tr');
const before = added.nodeValue;
const collected = JSON.parse(eval(${jsonEncode(collectVisibleTextJs)}));
added.nodeValue = 'Updated text';
mutations([{type:'characterData', target:added}]);
const updated = JSON.parse(eval(${jsonEncode(collectVisibleTextJs)}));
console.log(JSON.stringify({stamped, before, collected, updated,
  observers:MutationObserver.all.length, original:p.getAttribute('data-pt-orig')}));
''');
    expect(result['stamped'], '1');
    expect(result['before'], 'Added text');
    expect(result['collected']['texts'], ['Original text', 'Added text']);
    expect(result['updated']['texts'], ['Original text', 'Updated text']);
    expect(result['observers'], 1);
    expect(result['original'], 'Original text');
  });

  test('R-1 JS 实际执行：跳过代码/表单/隐藏/超长/无英文，2000 段显式截断，无字符总额', () async {
    final result = await _js('''
for (const tag of ['SCRIPT','STYLE','NOSCRIPT','TEXTAREA','INPUT','SELECT','OPTION','BUTTON','CODE','PRE']) {
  text(el(el(document.body, tag), 'SPAN'), 'Should skip');
}
for (const prop of ['offsetParent', 'rects', 'visibility', 'display']) {
  const hidden = el(document.body);
  hidden[prop] = {offsetParent:null, rects:0, visibility:'hidden', display:'none'}[prop];
  text(el(hidden, 'SPAN'), 'Hidden text');
}
for (const value of ['  ', '纯中文', 'x'.repeat(201)]) text(el(document.body), value);
for (let i=0;i<2001;i++) text(el(document.body), 'English '.repeat(20));
const collected = JSON.parse(eval(${jsonEncode(collectVisibleTextJs)}));
console.log(JSON.stringify({length:collected.texts.length, truncated:collected.truncated,
  chars:collected.texts.join('').length, first:collected.texts[0]}));
''');
    expect(result['length'], 2000);
    expect(result['truncated'], true);
    expect(result['chars'] as int, greaterThan(12000));
    expect(result['first'], 'English ' * 19 + 'English');
  });

  test('R-2 JS 实际执行：节点结构改变或丢失会跳过，继续标题/后续条目', () async {
    final result = await _js('''
const p = el(document.body); text(p, 'Original text');
eval(${jsonEncode(collectVisibleTextJs)});
p.childNodes.unshift({nodeType:1});
eval(${jsonEncode(applyTranslationsJs({'pt-0': '不能乱写', 'pt-999': '丢失', 'bad-id': '错误', 'pt-title': '标题'}))});
console.log(JSON.stringify({applied:window.__ptApplied, failed:window.__ptApplyFailed,
  original:p.childNodes[1].nodeValue, title:document.title}));
''');
    expect(result, {
      'applied': 1,
      'failed': 3,
      'original': 'Original text',
      'title': '标题',
    });
  });

  test('R-3 解析兼容旧形状/新形状/双层 JSON，标题不混入 texts，空洞不改编号', () {
    final old = [
      {'id': 'pt-1-0', 'text': 'Old text'},
    ];
    expect(
      BrowserPageTranslator.parseCollectedNodes(jsonEncode(jsonEncode(old)))
          .single
          .id,
      'pt-1-0',
    );
    final nodes = BrowserPageTranslator.parseCollectedNodes(
      _page(['First', '', 'Third'], title: 'Page title', truncated: true),
    );
    expect(nodes.map((n) => n.id), ['pt-0', 'pt-2']);
    expect(nodes.map((n) => n.text), ['First', 'Third']);
  });

  test('R-3 malformed/null/错误字段都宽容返回空列表', () {
    for (final raw in [
      null,
      'bad json',
      '"bad json"',
      2,
      {},
      {'texts': 'bad'},
      [
        null,
        {},
        {'id': 3, 'text': 'Hello'},
      ],
    ]) {
      expect(BrowserPageTranslator.parseCollectedNodes(raw), isEmpty);
    }
  });

  test('R-3 首次空白等 2 秒补抽后仍能翻译', () async {
    final harness = _Harness(_page(['Late text']));
    final watch = Stopwatch()..start();
    var collections = 0;
    final translator = BrowserPageTranslator(
      runJs: (js) async {
        if (js == 'window.__ptApplied||0') return 1;
        return _page(++collections == 1 ? [] : ['Late text']);
      },
      applyJs: harness.apply,
      client: MockClient((_) async => _ok()),
    );
    expect(await translator.translatePage(), 1);
    expect(collections, 2);
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 2)));
  });

  test('R-3 两次都没有节点时返回 0，不写回不抛错', () async {
    final h = _Harness(_page([]));
    expect(
      await h
          .translator(MockClient((_) async => throw StateError('不该请求')))
          .translatePage(),
      0,
    );
    expect(h.collections, 2);
    expect(h.applied, isEmpty);
  });

  test('R-3 每新翻好 4 段立刻写回，余下请求未完成时首批已上屏，进度单调', () async {
    final gate = Completer<void>();
    final firstWrite = Completer<void>();
    var started = 0;
    final h = _Harness(_page([for (var i = 0; i < 8; i++) 'Paragraph $i']));
    final progress = <(int, int)>[];
    final client = MockClient((_) async {
      if (++started > 4) await gate.future;
      return _ok();
    });
    final translator = BrowserPageTranslator(
      runJs: h.run,
      client: client,
      applyJs: (js) async {
        await h.apply(js);
        if (!firstWrite.isCompleted) firstWrite.complete();
      },
      onProgress: (done, total) => progress.add((done, total)),
    );
    final running = translator.translatePage();
    await firstWrite.future.timeout(const Duration(seconds: 3));
    expect(h.applied.first, hasLength(4));
    expect(gate.isCompleted, false);
    gate.complete();
    expect(await running, 8);
    expect(h.applied, hasLength(2));
    expect(h.countReads, 2);
    expect(progress, [(4, 8), (8, 8)]);
  });

  test('R-3 65 段按队列容量喂，所有段都有结果，HTTP 同时在途不超过 2', () async {
    var active = 0, maxActive = 0, calls = 0;
    final client = MockClient((_) async {
      calls++;
      active++;
      if (active > maxActive) maxActive = active;
      await Future<void>.delayed(const Duration(milliseconds: 2));
      active--;
      return _ok();
    });
    final h = _Harness(_page([for (var i = 0; i < 65; i++) 'Paragraph $i']));
    expect(await h.translator(client).translatePage(), 65);
    expect(calls, 65);
    expect(maxActive, 2);
    expect(h.applied.every((batch) => batch.length <= 4), true);
  });

  test('R-3 同页重复文本只请求一次，每个节点仍写回', () async {
    var calls = 0;
    final h = _Harness(_page(['Same text', 'Same text']));
    final t = h.translator(
      MockClient((_) async {
        calls++;
        return _ok();
      }),
    );
    expect(await t.translatePage(), 2);
    expect(calls, 1);
    expect(h.applied.single.keys, ['pt-0', 'pt-1']);
  });

  test('R-3 注入同一队列跨 translator/跨页复用缓存', () async {
    var calls = 0;
    final client = MockClient((_) async {
      calls++;
      return _ok();
    });
    final queue = BrowserPageTranslator.createQueue(onlyProvider: 'bilibili');
    for (var i = 0; i < 2; i++) {
      final h = _Harness(_page(['Shared text']));
      expect(
        await h
            .translator(client, queue: queue, onlyProvider: 'bilibili')
            .translatePage(),
        1,
      );
    }
    expect(calls, 1);
    expect(queue.cacheSize, 1);
    expect(ContentTranslationQueue.maxConcurrent, 2);
    expect(ContentTranslationQueue.maxQueued, 32);
    expect(ContentTranslationQueue.maxCached, 512);
  });

  test('R-3 默认队列独立，全失败不会命中前一 translator 的缓存', () async {
    final h = _Harness(_page(['Video title']));
    expect(
      await h.translator(MockClient((_) async => _ok())).translatePage(),
      1,
    );
    await expectLater(
      h
          .translator(MockClient((_) async => http.Response('fail', 500)))
          .translatePage(),
      throwsA(isA<BrowserTranslationFailure>()),
    );
  });

  test('R-3 可注入全新 ContentTranslationQueue，超长守卫仍在', () async {
    var calls = 0;
    final queue = ContentTranslationQueue(
      translate: (text, target, client) async {
        calls++;
        return '注入译文';
      },
    );
    final h = _Harness(_page(['Injected text']));
    expect(
      await h
          .translator(
            MockClient((_) async => throw StateError('不走 HTTP')),
            queue: queue,
          )
          .translatePage(),
      1,
    );
    expect(await queue.request('x' * 1001, 'zh-CN'), isNull);
    expect(calls, 1);
  });

  for (final provider in <String?>[null, 'bilibili']) {
    test('R-3 429 整队清空和 30 秒冷却，下一页不发请求（${provider ?? '自动链'}）', () async {
      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        return http.Response('too many requests', 429);
      });
      final queue = BrowserPageTranslator.createQueue(onlyProvider: provider);
      final h = _Harness(
        _page([for (var i = 0; i < 40; i++) 'Rate limited $i']),
      );
      final t = h.translator(client, queue: queue, onlyProvider: provider);
      await expectLater(
        t.translatePage(),
        throwsA(
          isA<BrowserTranslationFailure>().having(
            (e) => e.message,
            'reason',
            contains('429'),
          ),
        ),
      );
      expect(queue.rateLimited, true);
      expect(queue.queued, 0);
      final before = calls;
      expect(before, greaterThan(0));
      h.collected = _page(['Second page']);
      await expectLater(
        t.translatePage(),
        throwsA(isA<BrowserTranslationFailure>()),
      );
      expect(calls, before);
      // State 下一页重建 translator 但复用队列时也保留冷却。
      await expectLater(
        h
            .translator(client, queue: queue, onlyProvider: provider)
            .translatePage(),
        throwsA(isA<BrowserTranslationFailure>()),
      );
      expect(calls, before);
    });
  }

  test('R-3 多段全失败聚合第一条真实 412 原因，后续冷却不覆盖，按 providerOrder 排序', () async {
    final h = _Harness(_page([for (var i = 0; i < 10; i++) 'Failed text $i']));
    final t = h.translator(
      MockClient((_) async => http.Response('blocked', 412)),
    );
    await expectLater(
      t.translatePage(),
      throwsA(
        isA<BrowserTranslationFailure>().having(
          (e) => e.message,
          'reason',
          allOf(
            contains('412'),
            contains('Bilibili'),
            contains('爱词霸'),
            contains('Yandex'),
          ),
        ),
      ),
    );
    expect(
      t.lastAttemptLog.map((a) => a.provider),
      PageTranslator.providerOrder,
    );
    expect(t.lastAttemptLog.every((a) => a.reason!.contains('412')), true);
    expect(t.lastAttemptLog.every((a) => !a.reason!.contains('冷却中')), true);
  });

  test('R-3 同一 translator 下一次调用清掉旧失败记录和截断标志', () async {
    var fail = true;
    final h = _Harness(_page(['First text'], truncated: true));
    final t = h.translator(
      MockClient((_) async => fail ? http.Response('blocked', 412) : _ok()),
    );
    await expectLater(
      t.translatePage(),
      throwsA(isA<BrowserTranslationFailure>()),
    );
    expect(t.lastAttemptLog, isNotEmpty);
    expect(t.truncated, true);
    fail = false;
    h.collected = _page(['Second text']);
    expect(await t.translatePage(), 1);
    expect(t.lastAttemptLog, isEmpty);
    expect(t.lastReason, isNull);
    expect(t.truncated, false);
  });

  test('R-2 明确写回数 0 算失败，消息含写回失败', () async {
    final h = _Harness(_page(['Text']), zeroWrites: true);
    await expectLater(
      h.translator(MockClient((_) async => _ok())).translatePage(),
      throwsA(
        isA<BrowserTranslationFailure>().having(
          (e) => e.message,
          'reason',
          contains('写回失败'),
        ),
      ),
    );
    expect(h.countReads, 1);
  });

  test('R-2 旧 mock 无法读整数回落到计划数；兼容旧 id 原样写回', () async {
    final h = _Harness(
      [
        {'id': 'pt-1-0', 'text': 'Video title'},
      ],
      appliedCount: jsonEncode([
        {'id': 'pt-1-0', 'text': 'Video title'},
      ]),
    );
    expect(
      await h.translator(MockClient((_) async => _ok())).translatePage(),
      1,
    );
    expect(h.applied.single, {'pt-1-0': '测试译文'});
  });

  test('R-2 后续批继续写回，部分成功只返回实际数', () async {
    final h = _Harness(_page([for (var i = 0; i < 8; i++) 'Text $i']));
    final t = BrowserPageTranslator(
      runJs: (js) async => js == 'window.__ptApplied||0'
          ? (h.applied.length == 1 ? 0 : 2)
          : h.collected,
      applyJs: h.apply,
      client: MockClient((_) async => _ok()),
    );
    expect(await t.translatePage(), 2);
    expect(h.applied, hasLength(2));
  });

  test('R-2 单次 apply 抛错不打断后续批', () async {
    final h = _Harness(_page([for (var i = 0; i < 8; i++) 'Text $i']));
    final t = BrowserPageTranslator(
      runJs: h.run,
      applyJs: (js) async {
        await h.apply(js);
        if (h.applied.length == 1) throw StateError('DOM changed');
      },
      client: MockClient((_) async => _ok()),
    );
    expect(await t.translatePage(), 4);
    expect(h.applied, hasLength(2));
  });

  test('R-0 收集标题写回 pt-title，与正文/translateTitle 共用队列缓存', () async {
    var calls = 0;
    final h = _Harness(
      _page(['Video title'], title: 'Video title', truncated: true),
    );
    final t = h.translator(
      MockClient((_) async {
        calls++;
        return _ok('视频标题');
      }),
    );
    expect(await t.translatePage(), 2);
    expect(h.applied.single, {'pt-title': '视频标题', 'pt-0': '视频标题'});
    expect(t.truncated, true);
    expect(await t.translateTitle('Video title'), '视频标题');
    expect(await t.translateTitle('Video title'), '视频标题');
    expect(calls, 1);
  });

  test('R-0 标题慢于正文时也在第一次写回里', () async {
    final h = _Harness(
      _page([for (var i = 0; i < 7; i++) 'Body $i'], title: 'Slow title'),
    );
    var calls = 0;
    final t = h.translator(
      MockClient((_) async {
        if (++calls == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        return _ok();
      }),
    );
    expect(await t.translatePage(), 8);
    expect(h.applied.first, contains('pt-title'));
    expect(h.applied, hasLength(2));
  });

  test('R-0 translateTitle 英文翻译并缓存，中文/空白/30%中文/机器值跳过', () async {
    var calls = 0;
    final h = _Harness(_page([]));
    final t = h.translator(
      MockClient((_) async {
        calls++;
        return _ok('译后标题');
      }),
    );
    expect(await t.translateTitle('English title'), '译后标题');
    expect(await t.translateTitle('English title'), '译后标题');
    for (final title in [
      '中文标题',
      '',
      '   ',
      '中文中abcde12',
      'https://example.com',
    ]) {
      expect(await t.translateTitle(title), isNull);
    }
    expect(calls, 1);
  });

  test('R-0 translateTitle 失败返回 null，正文成功不受影响', () async {
    var fail = false;
    final h = _Harness(_page(['Body text']));
    final t = h.translator(
      MockClient((_) async => fail ? http.Response('fail', 500) : _ok()),
    );
    expect(await t.translatePage(), 1);
    fail = true;
    expect(await t.translateTitle('Failed title'), isNull);
    expect(h.applied, hasLength(1));
  });

  test('R-0 仅有 document.title 也能翻，中文标题不占正文写回数', () async {
    final h = _Harness(_page([], title: 'Only title'));
    expect(
      await h.translator(MockClient((_) async => _ok())).translatePage(),
      1,
    );
    expect(h.applied.single, contains('pt-title'));
    final chinese = _Harness(_page(['Body text'], title: '中文标题'));
    expect(
      await chinese.translator(MockClient((_) async => _ok())).translatePage(),
      1,
    );
    expect(chinese.applied.single, isNot(contains('pt-title')));
  });

  test('R-3 原文不能冒充成功译文', () async {
    final h = _Harness(_page(['Same original']));
    await expectLater(
      h
          .translator(MockClient((_) async => _ok('Same original')))
          .translatePage(),
      throwsA(isA<BrowserTranslationFailure>()),
    );
    expect(h.applied, isEmpty);
  });
}
