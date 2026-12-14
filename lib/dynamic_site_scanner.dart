import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// A single, serialized WebView used by the importer to inspect public pages
/// whose server buttons are created or wired up by JavaScript.
class DynamicSiteScanner {
  late final WebViewController controller;
  Completer<List<Map<String, dynamic>>>? _pending;
  Timer? _finishTimer;
  final Map<String, Map<String, dynamic>> _found = {};
  bool _pageLoading = false;

  DynamicSiteScanner() {
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..addJavaScriptChannel(
        'DynamicSiteScan',
        onMessageReceived: (message) => _receive(message.message),
      )
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          _pageLoading = true;
          _finishTimer?.cancel();
        },
        onPageFinished: (_) {
          _pageLoading = false;
          if (_pending != null) {
            _finishTimer?.cancel();
            _finishTimer = Timer(const Duration(seconds: 9), () {
              if (_pending != null && !_pending!.isCompleted && !_pageLoading) {
                _pending!.complete(_found.values.toList());
              }
            });
            controller.runJavaScript(_scanScript).catchError((_) {});
          }
        },
        onNavigationRequest: (request) {
          final uri = Uri.tryParse(request.url);
          if (uri == null ||
              (uri.scheme != 'http' && uri.scheme != 'https') ||
              !_isPublicHost(uri.host)) {
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ));
  }

  Widget buildView() => SizedBox(
        width: 1,
        height: 1,
        child: WebViewWidget(controller: controller),
      );

  Future<List<Map<String, dynamic>>> inspect(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        !_isPublicHost(uri.host)) {
      return [];
    }
    // The scanner has one WebView. Serialize callers to avoid page races.
    while (_pending != null) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    _found.clear();
    _finishTimer?.cancel();
    final completer = Completer<List<Map<String, dynamic>>>();
    _pending = completer;
    try {
      await controller.loadRequest(uri);
      return await completer.future.timeout(
        const Duration(seconds: 24),
        onTimeout: () => _found.values.toList(),
      );
    } catch (_) {
      return _found.values.toList();
    } finally {
      _finishTimer?.cancel();
      _pending = null;
    }
  }

  void _receive(String raw) {
    if (_pending == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final rows = decoded['items'];
        if (rows is List) {
          for (final row in rows.whereType<Map>()) {
            final url = row['url']?.toString().trim() ?? '';
            final uri = Uri.tryParse(url);
            if (uri == null ||
                (uri.scheme != 'http' && uri.scheme != 'https') ||
                !_isPublicHost(uri.host)) continue;
            final name = row['name']?.toString().trim() ?? '';
            final direct = RegExp(
              r'\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd|ts)(?:$|\?)',
              caseSensitive: false,
            ).hasMatch(uri.toString());
            _found[url] = {
              'url': url,
              'name': name.isEmpty ? uri.host : name,
              'kind': direct ? 'stream' : 'player_page',
            };
            if (_found.length >= 40) break;
          }
        }
      }
    } catch (_) {}
    _finishTimer?.cancel();
    // Allow mutations, iframe swaps and delayed server-button handlers to settle.
    _finishTimer = Timer(const Duration(milliseconds: 1200), () {
      if (_pending != null && !_pageLoading && !_pending!.isCompleted) {
        _pending!.complete(_found.values.toList());
      }
    });
  }

  static bool _isPublicHost(String host) {
    final value = host.toLowerCase();
    if (value.isEmpty ||
        value == 'localhost' ||
        value.endsWith('.localhost') ||
        value == '::1' ||
        value == '0.0.0.0' ||
        value.startsWith('127.') ||
        value.startsWith('10.') ||
        value.startsWith('192.168.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[0-1])\.').hasMatch(value)) {
      return false;
    }
    return true;
  }

  static const String _scanScript = r"""
(() => {
  const found = new Map();
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim().slice(0, 100);
  const absolute = (raw) => {
    try {
      const u = new URL(raw, location.href);
      return /^https?:$/.test(u.protocol) ? u.href : '';
    } catch (_) { return ''; }
  };
  const serverWords = /server|stream|player|embed|watch|play|video|quality|provider|host|سيرفر|مشاهدة|شاهد|جودة|تشغيل|مشغل|بث|voe|mixdrop|dood|streamtape|lulustream/i;
  const providerHost = /voe\.|mixdrop|doodstream|streamtape|lulustream|uqload|filemoon|vidhide|streamwish/i;
  const add = (raw, name, hint) => {
    const url = absolute(raw);
    if (!url) return;
    if (!serverWords.test((name || '') + ' ' + (hint || '') + ' ' + url) &&
        !providerHost.test(url)) return;
    if (!found.has(url)) found.set(url, {url, name: clean(name) || new URL(url).hostname});
  };
  const collect = () => {
    document.querySelectorAll('a,button,[role="button"],[data-server],[data-url],[data-href],iframe,video,source').forEach(el => {
      const name = clean(el.innerText || el.textContent || el.getAttribute('aria-label') ||
        el.getAttribute('title') || el.getAttribute('data-title'));
      const hint = [el.className, el.id, el.getAttribute('name'), el.getAttribute('data-server')].join(' ');
      ['href','src','data-src','data-url','data-href','data-embed','data-video','data-server-url','data-iframe','data-file'].forEach(k => {
        add(el.getAttribute(k), name, hint);
      });
    });
    document.querySelectorAll('video').forEach(v => {
      add(v.currentSrc || v.src, 'Video', 'video');
      v.querySelectorAll('source').forEach(s => add(s.src, 'Video', 'video'));
    });
  };
  collect();
  const controls = Array.from(document.querySelectorAll('a,button,[role="button"],[data-server]'))
    .filter(el => {
      const href = (el.getAttribute('href') || '').trim().toLowerCase();
      const label = clean(el.innerText || el.textContent) + ' ' +
        (el.className || '') + ' ' + (el.id || '') + ' ' +
        (el.getAttribute('data-server') || '');
      return serverWords.test(label) &&
        (el.tagName !== 'A' || !href || href === '#' || href.startsWith('javascript:'));
    })
    .slice(0, 12);
  (async () => {
    for (const el of controls) {
      try {
        const serverName = clean(el.innerText || el.textContent ||
          el.getAttribute('aria-label') || el.getAttribute('title'));
        const before = new Set(found.keys());
        el.click();
        await new Promise(resolve => setTimeout(resolve, 450));
        collect();
        for (const [url, row] of found.entries()) {
          if (!before.has(url) && (!row.name || row.name === new URL(url).hostname)) {
            row.name = serverName || row.name;
          }
        }
      } catch (_) {}
    }
    collect();
    if (window.DynamicSiteScan && window.DynamicSiteScan.postMessage) {
      window.DynamicSiteScan.postMessage(JSON.stringify({
        url: location.href,
        items: Array.from(found.values()).slice(0, 40)
      }));
    }
  })();
})();
""";

  void dispose() {
    _finishTimer?.cancel();
    if (_pending != null && !_pending!.isCompleted) {
      _pending!.complete(_found.values.toList());
    }
  }
}
