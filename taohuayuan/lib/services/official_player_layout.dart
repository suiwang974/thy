/// Idempotent enhancement: never reparent the player or change its media source,
/// mute state or autoplay. Verification/login remain usable until a player exists.
const officialPlayerLayoutJs = r'''
(function () {
  if (window.__thyOfficialLayout) {
    window.__thyOfficialLayout.focus();
    return;
  }
  var playerSelectors = '.video-js,.plyr,.dplayer,.jwplayer,.artplayer-app,' +
    '.stui-player__video,.video-player,#video-player,#videoPlayer,#player,' +
    // 批 N-6a：91hub 这类自绘播放器（xgplayer，#mse 里运行时建真 video）
    // 不在上面 9 个选择器里——按 class/id 里含 player 兜底找，
    // 否则 hasPlayer() 恒 false、20 秒后误报“没找到播放器”。
    // （2026-11-29 纠正：91hub 不是 Shadow DOM，HTML 里 "shadow"
    // 全是 CSS；xgplayer 在 #mse 里建真的 <video>，player() 的
    // querySelectorAll('video') 本来就能找到，兜底只当保险。）
    '[class*="player" i],[id*="player" i]';
  var focused = false;
  var scheduled = false;
  function player() {
    var candidates = Array.from(document.querySelectorAll('video')).concat(
      Array.from(document.querySelectorAll(playerSelectors +
        ',iframe[allowfullscreen],iframe[src*="/embed"],' +
        'iframe[src*="player"],iframe[src*="/play/"]')));
    return candidates.find(function (el) {
      var rect = el.getBoundingClientRect();
      // v33：裸 video 只要在页面里露出来就算有播放器——Plyr 这类异步
      // 初始化的播放器，包层出来之前页里只有一个裸 video，尺寸可能
      // 还没到 120x60（元数据没回来），按旧阈值报 false，Q-2 黑盖
      // 就一直不揭。容器/iframe 仍按 120x60 认，别把小广告框当播放器。
      var minW = el.tagName === 'VIDEO' ? 0 : 120;
      var minH = el.tagName === 'VIDEO' ? 0 : 60;
      return rect.width > minW && rect.height > minH &&
        getComputedStyle(el).visibility !== 'hidden' &&
        !el.closest('[data-ad],.advertisement,.ad-banner,.adsbygoogle');
    });
  }
  // v33：用户没碰页面之前，页面里的视频一律先停住、不预加载——
  // 官方页黑屏时视频还在后台下流（200MB 的主因）。用户手指一碰
  // 页面（点播/点任意处）就停手，之后播不播全由用户和站播放器定。
  // 注意：这里只调 pause，不点播、不改静音（K-5/I-6 的规矩）。
  function pauseAutoplay() {
    if (window.__thyUserTouched) return;
    Array.from(document.querySelectorAll('video,audio')).forEach(function (v) {
      try { v.pause(); } catch (e) {}
      if (v.tagName === 'VIDEO') {
        try { v.preload = 'none'; } catch (e) {}
      }
    });
  }
  document.addEventListener('pointerdown', function () {
    window.__thyUserTouched = true;
  }, true);
  document.addEventListener('touchstart', function () {
    window.__thyUserTouched = true;
  }, true);
  function fitViewport() {
    // 批 J-4：站页常带固定宽度 viewport 或干脆没有，手机上缩成桌面版、
    // 两边留白——强制按设备宽度铺满。
    var viewport = document.querySelector('meta[name="viewport"]');
    if (!viewport) {
      viewport = document.createElement('meta');
      viewport.setAttribute('name', 'viewport');
      (document.head || document.documentElement).appendChild(viewport);
    }
    viewport.setAttribute('content',
      'width=device-width, initial-scale=1, viewport-fit=cover');
  }
  function focus() {
    scheduled = false;
    fitViewport();
    // v33：用户没碰页面之前，先把页面里已有的视频停住、不预加载
    // （黑屏下流是 200MB 的主因）；focus 每秒重跑，没碰就一直停，
    // 碰过一次就停手。放 fullscreen 检查前面——全屏也是用户碰过
    // 才进的，标记已置，不会误停。
    pauseAutoplay();
    if (document.fullscreenElement || document.webkitFullscreenElement) return;
    var media = player();
    if (!media) return;
    // 批 N-6a：root 永不取裸 video。kfan2 的自绘播放器不在 playerSelectors
    // 里，closest() 为空时旧代码 root 就是 video 本身，随后 walk-up 循环把
    // video 每一层祖先的全部兄弟元素打上 hidden——自绘播放键、控制条恰好是
    // video 的兄弟元素，全被藏掉，黑屏上什么都点不到。改成取 video 的父容器：
    // 播放键和控制条在父容器里面，藏父容器的兄弟是安全的。
    var root = media.closest(playerSelectors) ||
        (media.tagName === 'VIDEO' && media.parentElement &&
            media.parentElement !== document.body ? media.parentElement : media);
    if (!document.getElementById('thy-official-player-style')) {
      var style = document.createElement('style');
      style.id = 'thy-official-player-style';
      style.textContent =
        '[data-thy-chrome="hidden"]{display:none!important}' +
        'html,body{margin:0!important;padding:0!important;background:#000!important;' +
          'width:100%!important;max-width:none!important}' +
        // v33：竖屏恢复满宽——root/video 宽 100% + 自然高（不拉满屏高）。
        // v32 把“自然尺寸”理解错了：他 11-29 要的是“别强制放大到满屏”
        // （别拉满屏高），不是“连满宽都不要”。正常手机视频就该满宽 +
        // 自然高；竖屏不给宽 100%，Video.js 这类非 fluid 播放器就缩成
        // 一小块贴顶部、下面 60% 空黑（iwara 40/60 的根因）。
        '[data-thy-player="root"]{width:100%!important;max-width:100%!important;' +
          'margin:0!important;padding:0!important;background:#000!important}' +
        'html[data-thy-landscape="1"] [data-thy-player="root"]{' +
          'width:100%!important;max-width:none!important;' +
          'min-height:100vh!important;min-height:100dvh!important}' +
        '[data-thy-player="root"] video,[data-thy-player="root"] iframe,' +
        'video[data-thy-player="root"],iframe[data-thy-player="root"]{' +
          'width:100%!important;max-width:100%!important;' +
          'max-height:none!important;object-fit:contain!important;border:0!important}' +
        'html[data-thy-landscape="1"] [data-thy-player="root"] video,' +
        'html[data-thy-landscape="1"] [data-thy-player="root"] iframe,' +
        'html[data-thy-landscape="1"] video[data-thy-player="root"],' +
        'html[data-thy-landscape="1"] iframe[data-thy-player="root"]{' +
          'width:100%!important;height:100vh!important;height:100dvh!important}';
      (document.head || document.documentElement).appendChild(style);
    }
    root.setAttribute('data-thy-player', 'root');
    // v33：祖先宽度竖屏横屏都拉满（root 的宽 100% 是相对祖先的，
    // 祖先窄、root 再宽 100% 也窄，40/60 照样回来）；只拉宽不拉高，
    // 满屏高仍只在横屏生效，竖屏是满宽 + 自然高。
    var path = root;
    while (path && path !== document.body && path.parentElement) {
      Array.from(path.parentElement.children).forEach(function (sibling) {
        if (sibling !== path && !/^(SCRIPT|STYLE|LINK)$/.test(sibling.tagName)) {
          sibling.setAttribute('data-thy-chrome', 'hidden');
        }
      });
      path.parentElement.style.setProperty('max-width', 'none', 'important');
      path.parentElement.style.setProperty('width', '100%', 'important');
      path.parentElement.style.setProperty('margin', '0', 'important');
      path.parentElement.style.setProperty('padding', '0', 'important');
      path = path.parentElement;
    }
    var frames = root.tagName === 'IFRAME' ? [root] :
      Array.from(root.querySelectorAll('iframe'));
    frames.forEach(function (frame) {
      frame.setAttribute('allowfullscreen', '');
      var allow = frame.getAttribute('allow') || '';
      ['fullscreen', 'autoplay', 'encrypted-media', 'picture-in-picture'].forEach(function (feature) {
        if (allow.indexOf(feature) < 0) allow += '; ' + feature;
      });
      frame.setAttribute('allow', allow.replace(/^;\s*/, ''));
    });
    var videos = root.tagName === 'VIDEO' ? [root] :
      Array.from(root.querySelectorAll('video'));
    videos.forEach(function (video) {
      // 批 O-2（2026-11-29 他真机验 v27）：kfan2 这类自绘播放器
      //（div.player，data-controls="false"）自己有控制条（含倍速/静音），
      // 再硬加原生 controls 会叠出两条进度条，原生静音键还会被站内浮层
      //（poster-layer 等）盖住点不到。只给裸 video 加 controls；
      // 在自绘播放器容器里的 video 只留站内自己的控制条。
      // playsinline 照加；静音/点播一律不碰（K-5/I-6 的规矩）。
      // v33：Q-4 已拆，不再有任何代码给 video 打 data-thy-had-controls
      // 标记，这里的跳过判断跟着去掉——裸 video 一律补 controls。
      if (!video.closest(playerSelectors)) {
        video.setAttribute('controls', '');
      }
      video.setAttribute('playsinline', '');
    });
    // 批 N-6a 修正（2026-11-29）：这里不许替用户点播。K-5/I-6 的规矩是
    // 布局脚本绝不替用户点播、不改静音/自动播放——kfan2 黑屏的根因是播放键
    // 被藏掉，不是没人点播；root 修好后播放键露出来，用户自己点。之前加的
    // 一次性点播已删（全量测试 K-5/I-6 因此挂了 2 条）。
    if (!focused) {
      focused = true;
      root.scrollIntoView({block: 'start', inline: 'nearest', behavior: 'instant'});
    }
  }
  var observer = new MutationObserver(function () {
    if (!scheduled) { scheduled = true; setTimeout(focus, 100); }
  });
  observer.observe(document.documentElement, {childList: true, subtree: true});
  window.__thyOfficialLayout = {
    focus: focus,
    // 批 K-5：Dart 侧 20 秒后查一次——播放器一直没出现就别让用户
    // 对着黑框干等，显示“没找到视频播放器”提示条。
    hasPlayer: function () { return !!player(); },
    // 批 Q-3：横屏才满屏。Dart 侧在注入后和每次旋转后调一次；
    // 竖屏下 root/video 不拉满屏高（自然尺寸）。
    setLandscape: function (on) {
      if (on) document.documentElement.setAttribute('data-thy-landscape', '1');
      else document.documentElement.removeAttribute('data-thy-landscape');
    },
  };
  focus();
  var attempts = 0;
  var poll = setInterval(function () {
    focus();
    // 批 K-5：15 次 → 45 次。kfan2 这类 Next.js 重页播放器出现得晚，
    // 15 秒就停的话，站就一直不隔离、整站露出来（他说的“黑框里出现
    // 整个网站”）；45 秒和 observer 的 45 秒对齐。
    if (++attempts >= 45) clearInterval(poll);
  }, 1000);
  setTimeout(function () { observer.disconnect(); }, 45000);
  // 批 P-6（2026-11-29 他真机验 v27：iwara 全屏后什么按键都没有）：
  // 全屏时浏览器只渲染 video 元素本身，站内自绘控制条（DOM）不在全屏容器里；
  // O-2 又故意不给自绘播放器里的 video 加原生 controls——全屏就没任何按键，
  // 暂停/倍速全点不出来。fullscreenchange 时给全屏里的 video 强制加 controls，
  // 退出全屏再还回去（只摘这次强制加的，带标记的才摘，不碰站内自带的）。
  // 只动 controls 属性，不点播、不改静音（K-5/I-6 的规矩）。
  function fullscreenVideo() {
    var fs = document.fullscreenElement || document.webkitFullscreenElement;
    if (!fs) return null;
    if (fs.tagName === 'VIDEO') return fs;
    return fs.querySelector('video');
  }
  function syncFullscreenControls() {
    var video = fullscreenVideo();
    Array.from(document.querySelectorAll('video[data-thy-fs-controls]')).forEach(function (v) {
      if (v !== video) {
        v.removeAttribute('controls');
        v.removeAttribute('data-thy-fs-controls');
      }
    });
    if (video && !video.hasAttribute('controls')) {
      video.setAttribute('controls', '');
      video.setAttribute('data-thy-fs-controls', '');
    }
  }
  document.addEventListener('fullscreenchange', syncFullscreenControls);
  document.addEventListener('webkitfullscreenchange', syncFullscreenControls);
})();
''';
