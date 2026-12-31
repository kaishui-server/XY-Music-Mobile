import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../src/music_platform/bilibili_qr_login.dart';
import '../../src/plugins/bilibili_pro_credentials.dart';
import '../../src/plugins/plugin_runtime.dart';
import '../../src/ui/external_link.dart';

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
                    _BilibiliNativeForm(
                      key: ValueKey(_method),
                      method: _method,
                      verificationHeight: formHeight,
                      onConfirmed: _save,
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

enum _LoginAction { sendSms, login }

class _BilibiliNativeForm extends StatefulWidget {
  const _BilibiliNativeForm({
    super.key,
    required this.method,
    required this.verificationHeight,
    required this.onConfirmed,
  });

  final BilibiliLoginMethod method;
  final double verificationHeight;
  final Future<void> Function(String) onConfirmed;

  @override
  State<_BilibiliNativeForm> createState() => _BilibiliNativeFormState();
}

class _BilibiliNativeFormState extends State<_BilibiliNativeForm> {
  final _account = TextEditingController();
  final _secret = TextEditingController();
  InAppWebViewController? _controller;
  Timer? _timer;
  int? _checkingGeneration;
  int _webViewGeneration = 0;
  bool _retriedInitialLoad = false;
  bool _ready = false;
  bool _loadFailed = false;
  bool _openingVerification = false;
  bool _awaitingConfirmation = false;
  bool _verification = false;
  bool _verificationPage = false;
  bool _hidePassword = true;
  _LoginAction? _action;
  DateTime? _loadStarted;
  DateTime? _submittedAt;
  String? _status;
  String? _sentPhone;
  String? _submittedPhone;
  int _smsSeconds = 0;
  String _dialCode = '86';
  Map<String, String> _dialCodes = const {'86': '中国大陆'};

  bool get _sms => widget.method == BilibiliLoginMethod.sms;

  @override
  void dispose() {
    _timer?.cancel();
    _account.dispose();
    _secret.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final controller = _controller;
    final generation = _webViewGeneration;
    if (_checkingGeneration == generation ||
        _loadFailed ||
        controller == null) {
      return;
    }
    bool active() => mounted && generation == _webViewGeneration;
    _checkingGeneration = generation;
    try {
      final url = await controller.getUrl().timeout(const Duration(seconds: 4));
      if (!active()) return;
      if (_action == _LoginAction.login &&
          !_awaitingConfirmation &&
          _isBilibiliLoginUrl(url)) {
        final cookies = await CookieManager.instance()
            .getCookies(url: WebUri(_cookieUrl))
            .timeout(const Duration(seconds: 4));
        if (!active() || _action != _LoginAction.login) return;
        final header = bilibiliCookieHeader({
          for (final cookie in cookies) cookie.name: cookie.value,
        });
        if (header != null) {
          try {
            await widget.onConfirmed(header);
            _timer?.cancel();
          } catch (_) {
            if (mounted) _finish('暂时无法保存登录信息');
          }
          return;
        }
      }
      if (_verificationPage) return;
      if (_isBilibiliLoginUrl(url) &&
          url?.host == 'passport.bilibili.com' &&
          (url?.path == '/login' || url?.path == '/login/')) {
        if (!_ready) {
          final ready = await controller
              .evaluateJavascript(source: _prepareOfficialForm(_sms))
              .timeout(const Duration(seconds: 4));
          if (!active()) return;
          if (ready == true || ready == 'ready' || ready == '"ready"') {
            setState(() => _ready = true);
          }
        }
        if (_ready &&
            (_action != null ||
                _smsSeconds > 0 ||
                (_sms && _dialCodes.length == 1))) {
          final result = await controller
              .evaluateJavascript(source: _officialStatus)
              .timeout(const Duration(seconds: 4));
          if (!active()) return;
          final decoded = result is String ? jsonDecode(result) : result;
          if (decoded is Map) _updateStatus(decoded);
        }
      }
    } catch (_) {
      // 导航期间 WebView 可能暂时无法读状态，下次轮询继续检查。
    } finally {
      if (_checkingGeneration == generation) _checkingGeneration = null;
      if (active() &&
          !_loadFailed &&
          !_ready &&
          !_verificationPage &&
          _elapsed(_loadStarted, const Duration(seconds: 20))) {
        _handleLoadFailure('B 站登录表单未能加载，请重试。');
      } else if (active() &&
          _action != null &&
          !_verification &&
          !_verificationPage &&
          !_awaitingConfirmation &&
          _elapsed(_submittedAt, const Duration(seconds: 30))) {
        _finish(
          _openingVerification
              ? 'B 站安全验证未加载，可重试或切换到扫码登录。'
              : _action == _LoginAction.sendSms
              ? 'B 站未确认验证码是否发送，请稍后重试。'
              : 'B 站登录服务响应超时，请重试。',
        );
      }
    }
  }

  bool _elapsed(DateTime? start, Duration limit) =>
      start != null && DateTime.now().difference(start) >= limit;

  void _updateStatus(Map status) {
    if (_awaitingConfirmation && status['confirmed'] == true) {
      setState(() {
        _awaitingConfirmation = false;
        _submittedAt = DateTime.now();
      });
    }
    final countries = status['countries'];
    if (_sms &&
        _dialCodes.length == 1 &&
        countries is Map &&
        countries.length > 1) {
      setState(() => _dialCodes = Map<String, String>.from(countries));
    }
    final seconds = status['smsSeconds'] as int? ?? 0;
    final verification = _action != null && status['verification'] == true;
    final wasVerifying = _verification;
    if (_smsSeconds != seconds || wasVerifying != verification) {
      setState(() {
        _smsSeconds = seconds;
        _verification = verification;
        if (verification) _openingVerification = false;
        if (wasVerifying && !verification) _submittedAt = DateTime.now();
      });
    }
    if (_action == _LoginAction.sendSms && seconds > 0) {
      _sentPhone = _submittedPhone;
      _finish('验证码已发送，请查收短信。');
      return;
    }
    if (_action == null || verification) return;
    final message = status['message'];
    if (message is String && message.isNotEmpty) {
      _finish(message);
    }
  }

  void _finish(String message) {
    setState(() {
      _action = null;
      _submittedAt = null;
      _openingVerification = false;
      _awaitingConfirmation = false;
      _verification = false;
      _verificationPage = false;
      _status = message;
    });
  }

  void _handleLoadFailure(String message, {bool retryable = true}) {
    if (!mounted || _loadFailed) return;
    if (retryable && _action == null && !_retriedInitialLoad) {
      _replaceWebView();
      return;
    }
    setState(() {
      _loadFailed = true;
      _status = message;
    });
  }

  void _reload() => _replaceWebView(resetAttempts: true);

  void _replaceWebView({bool resetAttempts = false}) {
    _timer?.cancel();
    _controller = null;
    setState(() {
      _webViewGeneration++;
      _retriedInitialLoad = !resetAttempts;
      _action = null;
      _status = null;
      _ready = false;
      _loadFailed = false;
      _openingVerification = false;
      _awaitingConfirmation = false;
      _verification = false;
      _verificationPage = false;
      _loadStarted = DateTime.now();
      _submittedAt = null;
      _smsSeconds = 0;
      _sentPhone = null;
    });
  }

  Future<void> _submit(_LoginAction action) async {
    final controller = _controller;
    if (!_ready || _action != null || controller == null) return;
    final account = _account.text.trim();
    final secret = _secret.text;
    final phone = '+$_dialCode $account';
    if (_sms &&
        (account.isEmpty ||
            (_dialCode == '86' &&
                !RegExp(r'^1[3-9]\d{9}$').hasMatch(account)))) {
      setState(() => _status = '请输入有效的手机号。');
      return;
    }
    if (_sms && action == _LoginAction.login) {
      if (phone != _sentPhone) {
        setState(() => _status = '请先为该手机号获取验证码。');
        return;
      }
      if (secret.length != 6) {
        setState(() => _status = '请输入 6 位短信验证码。');
        return;
      }
    } else if (!_sms && (account.isEmpty || secret.isEmpty)) {
      setState(() => _status = '请输入账号和密码。');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _action = action;
      _openingVerification = action == _LoginAction.sendSms || !_sms;
      _awaitingConfirmation = _openingVerification;
      _submittedPhone = _sms ? phone : null;
      _submittedAt = DateTime.now();
      _status = null;
    });
    // 先显示验证区域，再交给用户点击官方确认按钮。
    if (_openingVerification) await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _action != action) return;
    try {
      final result = await controller.callAsyncJavaScript(
        functionBody: _submitOfficialForm,
        arguments: {
          'sms': _sms,
          'sendSms': action == _LoginAction.sendSms,
          'requireConfirmation': _awaitingConfirmation,
          'account': account,
          'dialCode': _dialCode,
          'secret': action == _LoginAction.sendSms ? '' : secret,
        },
      );
      if (!mounted || _action != action) return;
      if (result?.value == true) return;
    } catch (_) {
      // 不记录带有账号或密码的 WebView 调用。
    }
    if (mounted && _action == action) {
      _finish('B 站暂时无法提交登录请求，请重试。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _ready && _action == null && !_loadFailed;
    final generation = _webViewGeneration;
    bool active() => mounted && _webViewGeneration == generation;
    final showVerification =
        !_loadFailed &&
        ((_ready && (_openingVerification || _verification)) ||
            _verificationPage);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !showVerification,
                child: ExcludeSemantics(
                  excluding: !showVerification,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: InAppWebView(
                      key: ValueKey(generation),
                      initialUrlRequest: URLRequest(
                        url: WebUri(_loginUrl),
                        headers: generation == 0
                            ? null
                            : {'Cache-Control': 'no-cache'},
                      ),
                      initialSettings: InAppWebViewSettings(
                        useShouldOverrideUrlLoading: true,
                        allowFileAccess: false,
                        allowContentAccess: false,
                        mixedContentMode:
                            MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
                        useWideViewPort: false,
                        loadWithOverviewMode: false,
                        preferredContentMode:
                            UserPreferredContentMode.RECOMMENDED,
                        supportMultipleWindows: false,
                        isInspectable: false,
                      ),
                      onWebViewCreated: (controller) {
                        if (!active()) return;
                        _controller = controller;
                        _loadStarted = DateTime.now();
                        _timer = Timer.periodic(
                          const Duration(milliseconds: 500),
                          (_) => unawaited(_check()),
                        );
                      },
                      shouldOverrideUrlLoading: (_, navigation) async =>
                          navigation.isForMainFrame &&
                              !_isBilibiliLoginUrl(navigation.request.url)
                          ? NavigationActionPolicy.CANCEL
                          : NavigationActionPolicy.ALLOW,
                      onLoadStart: (_, url) {
                        if (!active()) return;
                        final host = url?.host;
                        final path = url?.path;
                        final verificationPage =
                            _action != null &&
                            _isBilibiliLoginUrl(url) &&
                            (host == 'security.bilibili.com' ||
                                host == 'account.bilibili.com' ||
                                (host == 'passport.bilibili.com' &&
                                    path != null &&
                                    path != '/' &&
                                    !path.startsWith('/login') &&
                                    path != '/crossDomain' &&
                                    !path.contains('callback')));
                        setState(() {
                          _ready = false;
                          _verification = false;
                          _verificationPage = verificationPage;
                          _loadStarted = DateTime.now();
                        });
                      },
                      onLoadStop: (_, _) {
                        if (active()) unawaited(_check());
                      },
                      onReceivedError: (_, request, _) {
                        if (active() && request.isForMainFrame == true) {
                          _handleLoadFailure('无法加载 B 站登录页面，请检查网络后重试。');
                        }
                      },
                      onReceivedHttpError: (_, request, response) {
                        final code = response.statusCode;
                        if (!active() ||
                            request.isForMainFrame != true ||
                            code == null ||
                            code < 400)
                          return;
                        _handleLoadFailure(
                          'B 站登录页面暂不可用（HTTP $code），请稍后重试。',
                          retryable: code >= 500,
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
            if (showVerification)
              SizedBox(
                height: widget.verificationHeight,
                width: double.infinity,
              )
            else
              // 平台 WebView 留在可绘制区域，原生表单用不透明背景遮住它。
              ColoredBox(
                color: Theme.of(context).colorScheme.surface.withAlpha(255),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: _buildFields(enabled),
                ),
              ),
          ],
        ),
        if (showVerification) ...[
          if (_awaitingConfirmation)
            const Text('请点击上方按钮，继续 B 站安全验证。', textAlign: TextAlign.center)
          else if (_openingVerification && !_verificationPage)
            const Text('正在打开 B 站安全验证…', textAlign: TextAlign.center),
          TextButton(onPressed: _reload, child: const Text('取消验证，返回登录')),
        ],
        if (_status case final status?) ...[
          const SizedBox(height: 8),
          Text(status, textAlign: TextAlign.center),
        ],
        if (_loadFailed)
          TextButton(onPressed: _reload, child: const Text('重试')),
      ],
    );
  }

  Widget _buildFields(bool enabled) => AutofillGroup(
    onDisposeAction: AutofillContextAction.cancel,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _account,
          enabled: _action == null && !_loadFailed,
          keyboardType: _sms ? TextInputType.phone : TextInputType.emailAddress,
          autofillHints: [
            _sms
                ? AutofillHints.telephoneNumberNational
                : AutofillHints.username,
          ],
          inputFormatters: _sms
              ? [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(15),
                ]
              : null,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: _sms ? '手机号' : '手机号或邮箱',
            prefixIcon: _sms
                ? PopupMenuButton<String>(
                    tooltip: '选择国家或地区区号',
                    enabled: enabled && _dialCodes.length > 1,
                    onSelected: (value) => setState(() {
                      _dialCode = value;
                      _status = null;
                    }),
                    itemBuilder: (context) => [
                      for (final entry in _dialCodes.entries)
                        PopupMenuItem(
                          value: entry.key,
                          child: Text('${entry.value} +${entry.key}'),
                        ),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Text('+$_dialCode'),
                    ),
                  )
                : null,
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _secret,
                enabled: _action == null && !_loadFailed,
                obscureText: !_sms && _hidePassword,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: _sms
                    ? TextInputType.number
                    : TextInputType.visiblePassword,
                autofillHints: [
                  _sms ? AutofillHints.oneTimeCode : AutofillHints.password,
                ],
                inputFormatters: _sms
                    ? [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(6),
                      ]
                    : null,
                textInputAction: TextInputAction.done,
                onSubmitted: enabled
                    ? (_) => _submit(_LoginAction.login)
                    : null,
                decoration: InputDecoration(
                  labelText: _sms ? '短信验证码' : '密码',
                  border: const OutlineInputBorder(),
                  suffixIcon: _sms
                      ? null
                      : IconButton(
                          tooltip: _hidePassword ? '显示密码' : '隐藏密码',
                          onPressed: () =>
                              setState(() => _hidePassword = !_hidePassword),
                          icon: Icon(
                            _hidePassword
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                ),
              ),
            ),
            if (_sms) ...[
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: enabled && _smsSeconds == 0
                    ? () => _submit(_LoginAction.sendSms)
                    : null,
                child: Text(_smsSeconds > 0 ? '${_smsSeconds}s 后重发' : '获取验证码'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: enabled ? () => _submit(_LoginAction.login) : null,
          child: Text(
            _action == _LoginAction.sendSms
                ? '正在获取验证码…'
                : _action != null
                ? '正在登录…'
                : _ready || _loadFailed
                ? '登录'
                : '正在连接哔哩哔哩…',
          ),
        ),
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Text('登录即同意哔哩哔哩的'),
            TextButton(
              onPressed: () => openExternalUrl(
                'https://www.bilibili.com/protocal/licence.html',
              ),
              child: const Text('用户协议'),
            ),
            TextButton(
              onPressed: () => openExternalUrl(
                'https://www.bilibili.com/blackboard/privacy-pc.html',
              ),
              child: const Text('隐私政策'),
            ),
          ],
        ),
        if (_sms) ...[
          const SizedBox(height: 6),
          Text(
            '未注册的手机号将由哔哩哔哩自动注册。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ],
    ),
  );
}

// 官方页面负责验证码、登录请求和会话。表单本身不在应用界面显示。
String _prepareOfficialForm(bool sms) =>
    '''
(() => {
  if (location.origin !== 'https://passport.bilibili.com' ||
      !['/login', '/login/'].includes(location.pathname)) return false;
  if (!document.getElementById('xy-login-layout')) {
    const viewport = document.querySelector('meta[name="viewport"]') ||
      document.head.appendChild(document.createElement('meta'));
    viewport.name = 'viewport';
    viewport.content = 'width=device-width, initial-scale=1';
    const style = document.createElement('style');
    style.id = 'xy-login-layout';
    style.textContent = `
      #biliMainHeader, #biliMainFooter, .bread-cut_wp, .login-protocol,
      .login_mask, .login__main .main__left, .main__middle-line { display: none !important; }
      .main__right { visibility: hidden !important; }
      .main__right [data-xy-confirm-login] {
        visibility: visible !important;
        position: fixed !important;
        inset: 50% auto auto 50% !important;
        transform: translate(-50%, -50%) !important;
        z-index: 1000 !important;
        background: #006ecb !important;
        color: white !important;
        border-radius: 10px !important;
        min-width: 140px !important;
        width: auto !important;
        height: auto !important;
        line-height: 1.5 !important;
        padding: 12px 20px !important;
        text-align: center;
      }
      html, body, #app, #passport-app { min-width: 0 !important; }
      .login_wp { box-sizing: border-box; width: 100% !important; }
      .dialog__mask { position: fixed !important; inset: 0 !important; height: auto !important; }
      .dialog__outline {
        position: fixed !important;
        top: 50% !important;
        left: 50% !important;
        transform: translate(-50%, -50%);
        max-width: calc(100vw - 16px);
      }
    `;
    document.head.appendChild(style);
  }
  const right = document.querySelector('.login__main .main__right');
  if (!right) return false;
  const form = right.querySelector('.${sms ? 'tab-sms' : 'login-pwd'}');
  if (form?.querySelectorAll('.tab__form input').length >= 2 &&
      form.querySelector('.btn_primary')) return 'ready';
  const tabs = right.querySelector('.tabs_wp');
  const choices = [...(tabs?.children ?? [])];
  const labels = ${sms ? "['短信登录', 'sms login']" : "['密码登录', 'password login']"};
  const labeled = choices.filter(node => node.textContent.trim());
  const tab = labeled.find(node => labels.includes(node.textContent.trim().toLowerCase())) ??
    labeled[${sms ? 'labeled.length - 1' : '0'}];
  if (tab && !tab.classList.contains('tab_active')) tab.click();
  return false;
})()
''';

const _submitOfficialForm = r'''
if (location.origin !== 'https://passport.bilibili.com' ||
    !['/login', '/login/'].includes(location.pathname) ||
    !document.getElementById('xy-login-layout')) return false;
const form = document.querySelector('.main__right ' + (sms ? '.tab-sms' : '.login-pwd'));
const inputs = form?.querySelectorAll('.tab__form input');
if (!inputs || inputs.length < 2) return false;
const button = form.querySelector(sendSms ? '.clickable' : '.btn_primary');
if (!button) return false;
const currentDialCode = form.querySelector('.tab-sms__cid')?.textContent.trim();
if (sms && currentDialCode !== '+' + dialCode) {
  const option = Array.from(form.querySelectorAll('.area-code-select .option'))
    .find(node => node.lastElementChild?.textContent.trim() === '+' + dialCode);
  if (!option) return false;
  option.click();
}
const setValue = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
setValue.call(inputs[0], account);
inputs[0].dispatchEvent(new Event('input', {bubbles: true}));
if (!sendSms) {
  setValue.call(inputs[1], secret);
  inputs[1].dispatchEvent(new Event('input', {bubbles: true}));
}
await Promise.resolve();
if (button.classList.contains('disabled') ||
    ['true', 'disabled', ''].includes(button.getAttribute('disabled'))) return false;
window.xyPreviousLoginToast = document.querySelector('.toast__content');
window.xyPreviousLoginToastText = window.xyPreviousLoginToast?.textContent;
window.xyLoginConfirmed = false;
if (!requireConfirmation) {
  button.click();
  return true;
}
button.setAttribute('data-xy-confirm-login', '');
button.setAttribute('role', 'button');
button.setAttribute('tabindex', '0');
button.addEventListener('click', function confirm(event) {
  if (!event.isTrusted) {
    event.stopImmediatePropagation();
    return;
  }
  button.removeEventListener('click', confirm, true);
  button.removeAttribute('data-xy-confirm-login');
  window.xyLoginConfirmed = true;
}, true);
return true;
''';

const _officialStatus = r'''
(() => {
  if (location.origin !== 'https://passport.bilibili.com' ||
      !['/login', '/login/'].includes(location.pathname)) return null;
  const visible = node => {
    for (let element = node; element; element = element.parentElement) {
      const style = getComputedStyle(element);
      if (style.display === 'none' || style.visibility === 'hidden' ||
          Number(style.opacity) === 0) return false;
    }
    const bounds = node.getBoundingClientRect();
    return bounds.width > 0 && bounds.height > 0 &&
      bounds.bottom > 0 && bounds.right > 0 &&
      bounds.top < window.innerHeight && bounds.left < window.innerWidth;
  };
  const codeButton = document.querySelector('.tab-sms .clickable');
  const seconds = codeButton?.textContent?.match(/[（(](\d+)[)）]/);
  const toast = document.querySelector('.toast__content');
  const message = toast && (toast !== window.xyPreviousLoginToast ||
    toast.textContent !== window.xyPreviousLoginToastText) && visible(toast) &&
    !toast.previousElementSibling?.classList.contains('toast__img_loading')
    ? toast.textContent.trim() : '';
  return JSON.stringify({
    confirmed: window.xyLoginConfirmed === true,
    smsSeconds: seconds ? Number(seconds[1]) : 0,
    countries: Object.fromEntries(Array.from(document.querySelectorAll('.tab-sms .area-code-select .option'))
      .map(node => [node.lastElementChild.textContent.trim().slice(1), node.firstElementChild.textContent.trim()])
      .filter(([code]) => /^\d+$/.test(code))),
    message,
    verification: Array.from(document.querySelectorAll(
      '.dialog__mask .body__captcha-input, .geetest_panel, .geetest_holder, ' +
      '.geetest_box, .geetest_captcha, [class*="geetest_popup_wrap"], ' +
      '[class*="geetest_panel_"], [class*="geetest_captcha_"], iframe[src*="geetest"]'
    )).some(visible),
  });
})()
''';
