import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../src/music_platform/bilibili_qr_login.dart';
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
  qr('扫码登录'),
  sms('短信登录'),
  password('密码登录');

  const BilibiliLoginMethod(this.label);

  final String label;
}

class BilibiliLoginSheet extends ConsumerStatefulWidget {
  const BilibiliLoginSheet({super.key});

  @override
  ConsumerState<BilibiliLoginSheet> createState() => _BilibiliLoginSheetState();
}

class _BilibiliLoginSheetState extends ConsumerState<BilibiliLoginSheet> {
  BilibiliLoginMethod _method = BilibiliLoginMethod.qr;
  bool _saving = false;
  String? _error;

  Future<void> _save(String cookie) async {
    if (_saving || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await saveBilibiliProCredentials({'cookie': cookie});
      if (!mounted) return;
      ref.invalidate(bilibiliLoginConfiguredProvider);
      ref.invalidate(pluginRuntimeProvider);
      ref.invalidate(enabledMusicPluginsProvider);
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(true);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = '暂时无法保存 B 站登录会话，请重试。');
      }
      rethrow;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final formHeight = math.min(
              365.0,
              math.max(140.0, constraints.maxHeight - 125),
            );
            return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('登录哔哩哔哩', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 16),
                  SegmentedButton<BilibiliLoginMethod>(
                    showSelectedIcon: false,
                    segments: [
                      for (final method in BilibiliLoginMethod.values)
                        ButtonSegment(value: method, label: Text(method.label)),
                    ],
                    selected: {_method},
                    onSelectionChanged: _saving
                        ? null
                        : (methods) => setState(() {
                            _method = methods.single;
                            _error = null;
                          }),
                  ),
                  const SizedBox(height: 16),
                  if (_method == BilibiliLoginMethod.qr)
                    _BilibiliQrPanel(onConfirmed: _save)
                  else
                    SizedBox(
                      height: formHeight,
                      child: _BilibiliWebForm(
                        key: ValueKey(_method),
                        method: _method,
                        onConfirmed: _save,
                      ),
                    ),
                  if (_error case final error?)
                    Text(
                      error,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _BilibiliQrPanel extends ConsumerStatefulWidget {
  const _BilibiliQrPanel({required this.onConfirmed});

  final Future<void> Function(String) onConfirmed;

  @override
  ConsumerState<_BilibiliQrPanel> createState() => _BilibiliQrPanelState();
}

class _BilibiliQrPanelState extends ConsumerState<_BilibiliQrPanel> {
  Timer? _pollTimer;
  BilibiliQrCode? _code;
  String _status = '正在获取二维码…';
  bool _canRefresh = false;
  int _pollFailures = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_generate());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _generate() async {
    _pollTimer?.cancel();
    setState(() {
      _code = null;
      _canRefresh = false;
      _pollFailures = 0;
      _status = '正在获取二维码…';
    });
    try {
      final code = await ref.read(bilibiliQrLoginProvider).generate();
      if (!mounted) return;
      setState(() {
        _code = code;
        _status = '请用哔哩哔哩 App 扫码';
      });
      _schedulePoll(code);
    } catch (_) {
      if (mounted) _refreshRequired('暂时无法获取二维码');
    }
  }

  void _schedulePoll(BilibiliQrCode code) {
    _pollTimer = Timer(
      const Duration(seconds: 2),
      () => unawaited(_poll(code)),
    );
  }

  Future<void> _poll(BilibiliQrCode code) async {
    BilibiliQrResult result;
    try {
      result = await ref.read(bilibiliQrLoginProvider).poll(code.key);
    } catch (_) {
      if (!mounted) return;
      if (++_pollFailures < 3) {
        _schedulePoll(code);
      } else {
        _refreshRequired('暂时无法查询扫码状态');
      }
      return;
    }
    if (!mounted) return;
    _pollFailures = 0;
    switch (result.status) {
      case BilibiliQrStatus.waiting:
        _schedulePoll(code);
      case BilibiliQrStatus.scanned:
        setState(() => _status = '扫码成功，请在手机上确认');
        _schedulePoll(code);
      case BilibiliQrStatus.expired:
        _refreshRequired('二维码已过期');
      case BilibiliQrStatus.confirmed:
        setState(() => _status = '正在保存登录信息…');
        try {
          await widget.onConfirmed(result.cookie!);
        } catch (_) {
          if (mounted) _refreshRequired('登录会话保存失败');
        }
    }
  }

  void _refreshRequired(String status) => setState(() {
    _status = status;
    _code = null;
    _canRefresh = true;
  });

  @override
  Widget build(BuildContext context) {
    final code = _code;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 192,
          height: 192,
          child: code != null
              ? QrImageView(
                  data: code.url,
                  backgroundColor: Colors.white,
                  semanticsLabel: '哔哩哔哩登录二维码',
                )
              : Center(
                  child: _canRefresh
                      ? OutlinedButton(
                          onPressed: _generate,
                          child: const Text('刷新二维码'),
                        )
                      : const CircularProgressIndicator(),
                ),
        ),
        const SizedBox(height: 10),
        Text(_status, textAlign: TextAlign.center),
      ],
    );
  }
}

class _BilibiliWebForm extends StatefulWidget {
  const _BilibiliWebForm({
    super.key,
    required this.method,
    required this.onConfirmed,
  });

  final BilibiliLoginMethod method;
  final Future<void> Function(String) onConfirmed;

  @override
  State<_BilibiliWebForm> createState() => _BilibiliWebFormState();
}

class _BilibiliWebFormState extends State<_BilibiliWebForm> {
  InAppWebViewController? _controller;
  Timer? _timer;
  bool _checking = false;
  bool _ready = false;
  String? _error;
  int _readinessChecks = 0;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    final controller = _controller;
    if (_checking || _error != null || controller == null) return;
    _checking = true;
    try {
      final url = await controller.getUrl();
      if (!mounted || !_isBilibiliLoginUrl(url)) return;
      final cookies = await CookieManager.instance().getCookies(
        url: WebUri(_cookieUrl),
      );
      if (!mounted) return;
      final header = bilibiliCookieHeader({
        for (final cookie in cookies) cookie.name: cookie.value,
      });
      if (header != null) {
        try {
          await widget.onConfirmed(header);
          _timer?.cancel();
        } catch (_) {
          if (mounted) setState(() => _error = '暂时无法保存登录信息');
        }
        return;
      }
      if (_ready) return;
      if (url?.host == 'passport.bilibili.com' && url?.path == '/login') {
        final method = widget.method;
        final ready = await controller.evaluateJavascript(
          source: _officialFormScript(method == BilibiliLoginMethod.sms),
        );
        if (!mounted || method != widget.method) return;
        if (ready == true) {
          setState(() => _ready = true);
        } else if (++_readinessChecks >= 15) {
          setState(() => _error = 'B 站登录表单加载超时');
        }
      }
    } catch (_) {
      if (mounted && !_ready && ++_readinessChecks >= 15) {
        setState(() => _error = 'B 站登录表单加载失败');
      }
    } finally {
      _checking = false;
    }
  }

  void _reload() {
    setState(() {
      _error = null;
      _ready = false;
      _readinessChecks = 0;
    });
    unawaited(
      _controller?.loadUrl(urlRequest: URLRequest(url: WebUri(_loginUrl))),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Stack(
        fit: StackFit.expand,
        children: [
          InAppWebView(
            initialUrlRequest: URLRequest(url: WebUri(_loginUrl)),
            initialSettings: InAppWebViewSettings(
              useShouldOverrideUrlLoading: true,
              allowFileAccess: false,
              allowContentAccess: false,
              mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
              preferredContentMode: UserPreferredContentMode.DESKTOP,
              supportMultipleWindows: false,
              isInspectable: false,
            ),
            onWebViewCreated: (controller) {
              _controller = controller;
              _timer = Timer.periodic(const Duration(seconds: 1), (_) {
                if (mounted) unawaited(_check());
              });
            },
            shouldOverrideUrlLoading: (_, navigation) async =>
                navigation.isForMainFrame &&
                    !_isBilibiliLoginUrl(navigation.request.url)
                ? NavigationActionPolicy.CANCEL
                : NavigationActionPolicy.ALLOW,
            onLoadStart: (_, url) {
              if (!mounted) return;
              final verificationPage =
                  url?.host == 'security.bilibili.com' ||
                  url?.host == 'account.bilibili.com' ||
                  (url?.host == 'passport.bilibili.com' &&
                      url?.path != '/login');
              setState(() => _ready = verificationPage);
            },
            onLoadStop: (_, _) => unawaited(_check()),
            onReceivedError: (_, request, _) {
              if (request.isForMainFrame == true && mounted) {
                setState(() => _error = 'B 站登录表单加载失败');
              }
            },
          ),
          if (!_ready || _error != null)
            ColoredBox(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              child: Center(
                child: _error == null
                    ? const CircularProgressIndicator()
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_error!),
                          TextButton(
                            onPressed: _reload,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
              ),
            ),
        ],
      ),
    );
  }
}

// 仅在 B 站登录页选择表单和调整布局。输入、验证码及提交由官方表单处理。
String _officialFormScript(bool sms) =>
    '''
(() => {
  if (location.origin !== 'https://passport.bilibili.com' ||
      location.pathname !== '/login') return false;
  const tabs = document.querySelector('.main__right .tabs_wp');
  if (!tabs) return false;
  const tab = tabs.querySelector(':scope > div:${sms ? 'last-child' : 'first-child'}');
  if (!tab) return false;
  if (!tab.classList.contains('tab_active')) {
    tab.click();
    return false;
  }
  if (!document.querySelector('.main__right .${sms ? "tab-sms" : "login-pwd"} .tab__form input')) return false;
  if (!document.getElementById('xy-login-layout')) {
    const viewport = document.querySelector('meta[name="viewport"]') ||
      document.head.appendChild(document.createElement('meta'));
    viewport.name = 'viewport';
    viewport.content = 'width=device-width, initial-scale=1';
    const style = document.createElement('style');
    style.id = 'xy-login-layout';
    style.textContent = `
      #biliMainHeader, #biliMainFooter, .bread-cut_wp, .login__main .main__left,
      .main__middle-line, .main__right .tabs_wp, .third-party-login-wrapper,
      .btn_wp .btn_other { display: none !important; }
      html, body, #passport-app { min-width: 0 !important; }
      .login_wp { box-sizing: border-box; width: 100% !important; padding: 18px 10px !important; }
      .login__main { display: block !important; width: 100% !important; }
      .login__main .main__right { width: 100% !important; }
      .main__right .tab-sms, .main__right .login-pwd, .main__right .tab__form, .main__right .btn_wp {
        box-sizing: border-box; width: min(400px, 100%) !important;
      }
      .main__right .tab__form .form__item { padding-left: 10px; padding-right: 10px; }
      .main__right .tab__form .form__item div:not(:last-child) { margin-right: 8px; }
      .main__right input { min-width: 0; }
      .main__right .clickable { flex-shrink: 0; }
      .main__right .btn_wp .btn_primary { width: 100% !important; }
      .login-protocol { margin-top: 24px; }
      .login-protocol p { flex-wrap: wrap; }
    `;
    document.head.appendChild(style);
  }
  return true;
})()
''';
