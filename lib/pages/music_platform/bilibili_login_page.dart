import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../src/plugins/bilibili_pro_credentials.dart';
import '../../src/plugins/plugin_runtime.dart';

const _loginUrl = 'https://passport.bilibili.com/login';
const _cookieUrl = 'https://api.bilibili.com/';
const _loginHosts = {
  'bilibili.com',
  'www.bilibili.com',
  'm.bilibili.com',
  'passport.bilibili.com',
  'account.bilibili.com',
  'security.bilibili.com',
  'api.bilibili.com',
};

bool get supportsBilibiliWebLogin =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

bool _isBilibiliLoginUrl(Uri? url) =>
    url != null &&
    url.scheme == 'https' &&
    url.port == 443 &&
    url.userInfo.isEmpty &&
    _loginHosts.contains(url.host.toLowerCase());

Future<void> clearBilibiliWebSession() async {
  if (!supportsBilibiliWebLogin) return;
  final manager = CookieManager.instance();
  for (final host in ['api', 'www', 'passport']) {
    final url = WebUri('https://$host.bilibili.com/');
    for (final name in ['SESSDATA', 'DedeUserID']) {
      await manager.deleteCookie(url: url, name: name, domain: '.bilibili.com');
      await manager.deleteCookie(url: url, name: name);
    }
  }
}

enum BilibiliLoginMethod {
  qr('扫码登录', '用哔哩哔哩 App 扫描网页上的二维码。'),
  sms('短信登录', '在网页上切换到「短信登录」，输入手机号和验证码。'),
  password('密码登录', '在网页上选择「密码登录」，输入账号和密码。');

  const BilibiliLoginMethod(this.label, this.hint);

  final String label;
  final String hint;
}

class BilibiliLoginPage extends ConsumerStatefulWidget {
  const BilibiliLoginPage({super.key, required this.method});

  final BilibiliLoginMethod method;

  @override
  ConsumerState<BilibiliLoginPage> createState() => _BilibiliLoginPageState();
}

class _BilibiliLoginPageState extends ConsumerState<BilibiliLoginPage> {
  Timer? _timer;
  bool _loaded = false;
  bool _checking = false;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_loaded) unawaited(_saveCookie());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _saveCookie({bool manually = false}) async {
    if (_checking || _saving) return;
    _checking = true;
    try {
      final cookies = await CookieManager.instance().getCookies(
        url: WebUri(_cookieUrl),
      );
      if (!mounted) return;
      final header = bilibiliCookieHeader({
        for (final cookie in cookies) cookie.name: cookie.value,
      });
      if (header == null) {
        if (manually) {
          setState(() => _error = '还没有检测到登录会话，请先完成网页登录。');
        }
        return;
      }
      setState(() {
        _saving = true;
        _error = null;
      });
      await saveBilibiliProCredentials({'cookie': header});
      if (!mounted) return;
      ref.invalidate(bilibiliLoginConfiguredProvider);
      ref.invalidate(pluginRuntimeProvider);
      ref.invalidate(enabledMusicPluginsProvider);
      _timer?.cancel();
      Navigator.of(context).pop(true);
    } catch (_) {
      if (!mounted) return;
      if (manually || _saving) {
        setState(() {
          _saving = false;
          _error = '暂时无法读取或保存 B 站登录会话，请重试。';
        });
      }
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('登录哔哩哔哩')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              _error ?? widget.method.hint,
              style: TextStyle(
                color: _error == null
                    ? Theme.of(context).colorScheme.onSurfaceVariant
                    : Theme.of(context).colorScheme.error,
              ),
            ),
          ),
          Expanded(
            child: InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(_loginUrl)),
              initialSettings: InAppWebViewSettings(
                useShouldOverrideUrlLoading: true,
                allowFileAccess: false,
                allowContentAccess: false,
                mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
                preferredContentMode: UserPreferredContentMode.DESKTOP,
                builtInZoomControls: true,
                displayZoomControls: false,
                supportMultipleWindows: false,
                isInspectable: false,
              ),
              shouldOverrideUrlLoading: (_, navigation) async {
                if (navigation.isForMainFrame &&
                    !_isBilibiliLoginUrl(navigation.request.url)) {
                  return NavigationActionPolicy.CANCEL;
                }
                return NavigationActionPolicy.ALLOW;
              },
              onLoadStop: (_, url) {
                _loaded = _isBilibiliLoginUrl(url);
                if (_loaded) unawaited(_saveCookie());
              },
              onReceivedError: (_, request, error) {
                if (request.isForMainFrame == true && mounted) {
                  setState(() => _error = '哔哩哔哩登录页加载失败，请返回后重试。');
                }
              },
            ),
          ),
          SafeArea(
            top: false,
            minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _saving ? null : () => _saveCookie(manually: true),
                child: Text(_saving ? '正在登录…' : '登录'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
