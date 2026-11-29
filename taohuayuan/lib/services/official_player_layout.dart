/// Idempotent enhancement: never reparent the player or change its media source,
/// mute state or autoplay. Verification/login remain usable until a player exists.
const officialPlayerLayoutJs = r'''
(function () {
  if (window.__thyOfficialLayout) {
    window.__thyOfficialLayout.focus();
    return;
  }
  var playerSelectors = '.video-js,.plyr,.dplayer,.jwplayer,.artplayer-app,' +
    '.stui-player__video,.video-player,#video-player,#videoPlayer,#player';
  var focused = false;
  var scheduled = false;
  function player() {
    var candidates = Array.from(document.querySelectorAll('video')).concat(
      Array.from(document.querySelectorAll(playerSelectors +
        ',iframe[allowfullscreen],iframe[src*="/embed"],' +
        'iframe[src*="player"],iframe[src*="/play/"]')));
    return candidates.find(function (el) {
      var rect = el.getBoundingClientRect();
      return rect.width >= 120 && rect.height >= 60 &&
        getComputedStyle(el).visibility !== 'hidden' &&
        !el.closest('[data-ad],.advertisement,.ad-banner,.adsbygoogle');
    });
  }
  function focus() {
    scheduled = false;
    if (document.fullscreenElement || document.webkitFullscreenElement) return;
    var media = player();
    if (!media) return;
    var root = media.closest(playerSelectors) || media;
    if (!document.getElementById('thy-official-player-style')) {
      var style = document.createElement('style');
      style.id = 'thy-official-player-style';
      style.textContent =
        '[data-thy-chrome="hidden"]{display:none!important}' +
        'html,body{margin:0!important;padding:0!important;background:#000!important}' +
        '[data-thy-player="root"]{width:100%!important;max-width:none!important;' +
          'min-height:100vh!important;min-height:100dvh!important;' +
          'margin:0!important;padding:0!important;background:#000!important}' +
        '[data-thy-player="root"] video,[data-thy-player="root"] iframe,' +
        'video[data-thy-player="root"],iframe[data-thy-player="root"]{' +
          'width:100%!important;height:100vh!important;height:100dvh!important;' +
          'max-height:none!important;object-fit:contain!important;border:0!important}';
      (document.head || document.documentElement).appendChild(style);
    }
    root.setAttribute('data-thy-player', 'root');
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
      video.setAttribute('controls', '');
      video.setAttribute('playsinline', '');
    });
    if (!focused) {
      focused = true;
      root.scrollIntoView({block: 'start', inline: 'nearest', behavior: 'instant'});
    }
  }
  var observer = new MutationObserver(function () {
    if (!scheduled) { scheduled = true; setTimeout(focus, 100); }
  });
  observer.observe(document.documentElement, {childList: true, subtree: true});
  window.__thyOfficialLayout = {focus: focus};
  focus();
  var attempts = 0;
  var poll = setInterval(function () {
    focus();
    if (++attempts >= 15) clearInterval(poll);
  }, 1000);
  setTimeout(function () { observer.disconnect(); }, 45000);
})();
''';
