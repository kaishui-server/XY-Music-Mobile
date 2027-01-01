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
import '../../src/widgets/top_notice.dart';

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

Future<void> showBilibiliLoginSheet(BuildContext context) async {
  final saved = await showModalBottomSheet<bool>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const BilibiliLoginSheet(),
  );
  if (context.mounted && saved == true) {
    XyNotice.show(
      context,
      message: '账户信息已保存至哔哩哔哩Pro',
      type: XyNoticeType.success,
    );
  }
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
      minimum: _method == BilibiliLoginMethod.qr
          ? const EdgeInsets.fromLTRB(20, 0, 20, 16)
          : const EdgeInsets.fromLTRB(8, 0, 8, 16),
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final formHeight = math.min(
              445.0,
              math.max(140.0, constraints.maxHeight - 155),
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
                      child: _BilibiliWebLogin(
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

class _BilibiliWebLogin extends StatefulWidget {
  const _BilibiliWebLogin({
    super.key,
    required this.method,
    required this.onConfirmed,
  });

  final BilibiliLoginMethod method;
  final Future<void> Function(String) onConfirmed;

  @override
  State<_BilibiliWebLogin> createState() => _BilibiliWebLoginState();
}

class _BilibiliWebLoginState extends State<_BilibiliWebLogin> {
  InAppWebViewController? _controller;
  Timer? _pollTimer;
  int _generation = 0;
  int? _probingGeneration;
  bool _saving = false;
  bool _saved = false;
  bool _initialTabSelected = false;
  int _progress = 0;
  String? _loadError;

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _probe() async {
    final generation = _generation;
    final controller = _controller;
    if (controller == null ||
        _probingGeneration == generation ||
        _saved ||
        _saving)
      return;
    _probingGeneration = generation;
    bool active() => mounted && generation == _generation;
    try {
      final url = await controller.getUrl().timeout(const Duration(seconds: 4));
      if (!active() || !_isBilibiliLoginUrl(url)) return;
      final cookies = await CookieManager.instance()
          .getCookies(url: WebUri(_cookieUrl))
          .timeout(const Duration(seconds: 4));
      if (!active()) return;
      final session = bilibiliCookieHeader({
        for (final cookie in cookies) cookie.name: cookie.value,
      });
      if (session != null) {
        if (_saving || _saved) return;
        _saving = true;
        try {
          await widget.onConfirmed(session);
          _saved = true;
          _pollTimer?.cancel();
        } catch (_) {
          if (active()) setState(() => _loadError = '登录会话保存失败，请重试。');
        } finally {
          _saving = false;
        }
        return;
      }

      // 只调整官方页布局和初始标签。表单、提交和验证均由 B 站处理。
      if (!_initialTabSelected &&
          url?.host == 'passport.bilibili.com' &&
          (url?.path == '/login' || url?.path == '/login/')) {
        final selected = await controller
            .evaluateJavascript(
              source: _layoutOfficialLogin(
                widget.method == BilibiliLoginMethod.sms,
              ),
            )
            .timeout(const Duration(seconds: 4));
        if (active() && (selected == true || selected == 'true')) {
          _initialTabSelected = true;
        }
      }
    } catch (_) {
      // 页面导航期间可能读不到 WebView，后续轮询继续探测会话。
    } finally {
      if (_probingGeneration == generation) _probingGeneration = null;
    }
  }

  void _retry() {
    _pollTimer?.cancel();
    _controller = null;
    setState(() {
      _generation++;
      _initialTabSelected = false;
      _loadError = null;
      _progress = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final generation = _generation;
    bool active() => mounted && generation == _generation;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Stack(
        fit: StackFit.expand,
        children: [
          InAppWebView(
            key: ValueKey(generation),
            initialUrlRequest: URLRequest(url: WebUri(_loginUrl)),
            initialSettings: InAppWebViewSettings(
              useShouldOverrideUrlLoading: true,
              allowFileAccess: false,
              allowContentAccess: false,
              mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
              supportMultipleWindows: false,
              isInspectable: false,
            ),
            onWebViewCreated: (controller) {
              if (!active()) return;
              _controller = controller;
              _pollTimer = Timer.periodic(
                const Duration(seconds: 1),
                (_) => unawaited(_probe()),
              );
            },
            shouldOverrideUrlLoading: (_, navigation) async =>
                navigation.isForMainFrame &&
                    !_isBilibiliLoginUrl(navigation.request.url)
                ? NavigationActionPolicy.CANCEL
                : NavigationActionPolicy.ALLOW,
            onLoadStart: (_, url) {
              if (!active()) return;
              _initialTabSelected = false;
              setState(() {
                _loadError = null;
                _progress = 0;
              });
            },
            onProgressChanged: (_, progress) {
              if (active()) setState(() => _progress = progress);
            },
            onLoadStop: (_, _) {
              if (active()) unawaited(_probe());
            },
            onReceivedError: (_, request, _) {
              if (active() && request.isForMainFrame == true) {
                setState(() => _loadError = '无法打开 B 站官方登录页，请检查网络。');
              }
            },
            onReceivedHttpError: (_, request, response) {
              final code = response.statusCode;
              if (active() &&
                  request.isForMainFrame == true &&
                  code != null &&
                  code >= 400) {
                setState(() => _loadError = 'B 站登录页暂不可用（HTTP $code）。');
              }
            },
          ),
          if (_loadError case final error?)
            ColoredBox(
              color: Theme.of(context).colorScheme.surface,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(error, textAlign: TextAlign.center),
                    TextButton(onPressed: _retry, child: const Text('重试')),
                  ],
                ),
              ),
            )
          else if (_progress < 100)
            Align(
              alignment: Alignment.topCenter,
              child: LinearProgressIndicator(
                value: _progress == 0 ? null : _progress / 100,
              ),
            ),
        ],
      ),
    );
  }
}

/// 改版找不到标签时仍展示完整官方页，用户可以在网页内切换登录方式。
String _layoutOfficialLogin(bool sms) =>
    '''
(() => {
  if (location.origin !== 'https://passport.bilibili.com' ||
      !['/login', '/login/'].includes(location.pathname)) return false;
  const tabs = document.querySelector('.login__main .tabs_wp');
  if (!tabs) return false;
  if (!document.getElementById('xy-bili-web-layout')) {
    const style = document.createElement('style');
    style.id = 'xy-bili-web-layout';
    style.textContent = `
      #biliMainHeader, #biliMainFooter, .bread-cut_wp,
      .login__main .main__left, .login__main .main__middle-line {
        display: none !important;
      }
      html, body, #app, #passport-app { min-width: 0 !important; }
      .login_wp { box-sizing: border-box; width: 100% !important; padding: 12px 8px !important; }
      .login__main { display: block !important; }
      .login__main .main__right,
      .main__right .tab-sms,
      .main__right .login-pwd,
      .main__right .tab__form,
      .main__right .btn_wp { box-sizing: border-box; width: 100% !important; }
      .main__right .form__item { padding-inline: 8px !important; }
      .main__right .form__item input { min-width: 0 !important; }
      .main__right .clickable { flex-shrink: 0; }
      .login-protocol { margin-top: 16px !important; }
      .dialog__outline {
        position: fixed !important;
        inset: 50% auto auto 50% !important;
        transform: translate(-50%, -50%);
        max-width: calc(100vw - 16px);
      }
    `;
    document.head.appendChild(style);
  }
  const labels = ${sms ? "['短信登录', 'sms login']" : "['密码登录', 'password login']"};
  const selected = Array.from(tabs.children).find(
    tab => labels.includes(tab.textContent.trim().toLowerCase())
  );
  if (!selected) return false;
  if (!selected.classList.contains('tab_active')) selected.click();
  return true;
})()
''';
