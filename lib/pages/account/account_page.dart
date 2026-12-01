import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../src/auth/auth_provider.dart';
import '../../src/core/settings.dart';
import '../../src/favorites/favorites_provider.dart';
import '../../src/home/home_providers.dart';
import '../../src/music_platform/platform_session.dart';
import '../../src/navigation/sidebar_controller.dart';
import '../../src/playlists/playlists_provider.dart';
import '../../src/sync/account_cloud_sync.dart';
import '../../src/ui/xy_surface.dart';
import '../../src/widgets/top_notice.dart';
import '../../src/widgets/user_avatar_image.dart';
import '../../src/navigation/paged_transition.dart';
import '../../src/navigation/settings_expand_transition.dart';

/// 账号认证页：未登录时展示登录/注册，已登录时展示个人资料。
class AccountPage extends ConsumerStatefulWidget {
  const AccountPage({super.key, this.showSidebarButton = true});

  final bool showSidebarButton;

  @override
  ConsumerState<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends ConsumerState<AccountPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tab;
  final _nicknameCtrl = TextEditingController();
  final _idCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  final _emailCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  bool _obscure = true;
  int _countdown = 0;
  bool _cloudSyncing = false;

  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 2, vsync: this);
    // 切换登录/注册时清空内联错误，避免旧错误残留。
    _tab.addListener(() {
      if (_tab.indexIsChanging) {
        ref.read(authProvider.notifier).clearError();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncProfile());
  }

  @override
  void dispose() {
    _tab.dispose();
    _nicknameCtrl.dispose();
    _idCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmCtrl.dispose();
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  void _startCountdown() {
    setState(() => _countdown = 60);
    Future.doWhile(() async {
      if (_countdown <= 0) return false;
      await Future.delayed(const Duration(seconds: 1));
      if (!mounted) return false;
      setState(() => _countdown--);
      return true;
    });
  }

  Future<void> _sendCode() async {
    final email = _emailCtrl.text.trim();
    if (!email.contains('@')) {
      _toast('请输入正确的邮箱');
      return;
    }
    // 发送验证码前先过人机验证。
    final captcha = await _requestHumanCaptcha(
      title: '发送验证码前验证',
      description: '完成验证后将向邮箱发送注册验证码。',
    );
    if (captcha == null || !mounted) return;
    final notifier = ref.read(authProvider.notifier);
    try {
      final msg = await notifier.sendCode(email, 'register', captcha: captcha);
      if (!mounted) return;
      _toast(msg);
      if (msg.toLowerCase().contains('失败') || msg.contains('错误')) return;
      _startCountdown();
    } catch (e) {
      if (!mounted) return;
      _toast(e is AuthException ? e.message : '验证码发送失败');
    }
  }

  void _toast(String msg) {
    XyNotice.show(context, message: msg, duration: const Duration(seconds: 2));
  }

  Future<void> _submit() async {
    final notifier = ref.read(authProvider.notifier);
    final isLogin = _tab.index == 0;

    // 注册时先做本地密码一致性校验，避免无谓的人机验证。
    if (!isLogin && _passwordCtrl.text != _confirmCtrl.text) {
      notifier.setError('两次输入的密码不一致');
      return;
    }

    // 注册仍需人机验证；登录完全不请求、不弹出也不提交人机验证字段。
    HumanCaptchaPayload? captcha;
    if (!isLogin) {
      captcha = await _requestHumanCaptcha(
        title: '注册前验证',
        description: '完成验证后将继续创建账号。',
      );
      if (captcha == null || !mounted) return;
    }

    if (isLogin) {
      await notifier.login(
        xymusicId: _idCtrl.text,
        password: _passwordCtrl.text,
      );
    } else {
      final notice = await notifier.register(
        xymusicId: _idCtrl.text,
        nickname: _nicknameCtrl.text,
        password: _passwordCtrl.text,
        email: _emailCtrl.text,
        code: _codeCtrl.text,
        captcha: captcha,
      );
      if (notice != null && mounted) _toast(notice);
    }
    if (isLogin && ref.read(authProvider).isLoggedIn) {
      await _handleCloudSyncAfterLogin();
    }
    // 错误已通过 authProvider.error 反映到内联错误条，无需再弹 SnackBar。
  }

  Future<void> _forgotPassword() async {
    final emailCtrl = TextEditingController(text: _emailCtrl.text.trim());
    final email = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('找回密码'),
        content: TextField(
          controller: emailCtrl,
          keyboardType: TextInputType.emailAddress,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '注册邮箱',
            prefixIcon: Icon(Icons.mail_outline),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, emailCtrl.text.trim()),
            child: const Text('发送验证码'),
          ),
        ],
      ),
    );
    emailCtrl.dispose();
    if (email == null || !email.contains('@') || !mounted) return;

    final sendCaptcha = await _requestHumanCaptcha(
      title: '发送验证码前验证',
      description: '完成验证后将向注册邮箱发送找回密码验证码。',
    );
    if (sendCaptcha == null || !mounted) return;
    try {
      await ref
          .read(authProvider.notifier)
          .sendCode(email, 'reset_password', captcha: sendCaptcha);
      if (!mounted) return;
      _toast('验证码已发送，请查收邮件');
    } catch (error) {
      if (mounted) _toast(error.toString());
      return;
    }

    final codeCtrl = TextEditingController();
    final passwordCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    final values = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设置新密码'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: codeCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '邮箱验证码'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: passwordCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: '新密码（至少 6 位）'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: confirmCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: '确认新密码'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, [
              codeCtrl.text.trim(),
              passwordCtrl.text,
              confirmCtrl.text,
            ]),
            child: const Text('重置密码'),
          ),
        ],
      ),
    );
    codeCtrl.dispose();
    passwordCtrl.dispose();
    confirmCtrl.dispose();
    if (values == null || !mounted) return;
    if (values[1] != values[2]) {
      _toast('两次输入的密码不一致');
      return;
    }
    final resetCaptcha = await _requestHumanCaptcha(
      title: '重置密码前验证',
      description: '完成最后一次验证后将修改账号密码。',
    );
    if (resetCaptcha == null || !mounted) return;
    try {
      final message = await ref
          .read(authProvider.notifier)
          .resetPassword(
            email: email,
            code: values[0],
            newPassword: values[1],
            captcha: resetCaptcha,
          );
      if (mounted) _toast(message);
    } catch (error) {
      if (mounted) _toast(error.toString());
    }
  }

  /// 进入账号页时从服务端拉取最新资料，并启动云同步自动上传。
  /// 头像人工审核通过后，旧的本地凭证不能继续作为唯一数据源。
  Future<void> _syncProfile() async {
    if (!ref.read(authProvider).isLoggedIn) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final auth = ref.read(authProvider.notifier);
    final playlists = ref.read(playlistsProvider.notifier);
    try {
      await auth.refreshProfile();
    } catch (_) {
      // 网络暂时不可用时保留本地资料。
    }
    if (!mounted) return;
    await AccountCloudSync.startAutoUpload(
      auth,
      playlists,
      container,
      favorites: ref.read(favoritesProvider.notifier),
    );
  }

  Future<void> _handleCloudSyncAfterLogin() async {
    final accountId = ref.read(authProvider).user?.xymusicId?.trim() ?? '';
    if (accountId.isEmpty || !mounted) return;
    final container = ProviderScope.containerOf(context, listen: false);
    if (await AccountCloudSync.isEnabled(accountId)) {
      await _runCloudSync();
      await AccountCloudSync.startAutoUpload(
        // 登录流程结束页面可能立即被销毁，await 后不能用 ref（否则
        // "Cannot use ref after the widget was disposed" 崩溃），统一
        // 经应用级 ProviderContainer 读取。
        container.read(authProvider.notifier),
        container.read(playlistsProvider.notifier),
        container,
        favorites: container.read(favoritesProvider.notifier),
      );
      return;
    }
    if (await AccountCloudSync.hasPrompted(accountId) || !mounted) return;
    final enabled = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _CloudSyncPromptDialog(),
    );
    if (enabled == null) return;
    await AccountCloudSync.markPrompted(accountId);
    await AccountCloudSync.setEnabled(accountId, enabled);
    if (enabled && mounted) {
      await _runCloudSync();
      await AccountCloudSync.startAutoUpload(
        container.read(authProvider.notifier),
        container.read(playlistsProvider.notifier),
        container,
        favorites: container.read(favoritesProvider.notifier),
      );
    }
  }

  Future<void> _runCloudSync() async {
    if (_cloudSyncing || !mounted) return;
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _cloudSyncing = true);
    try {
      final auth = container.read(authProvider.notifier);
      final playlists = container.read(playlistsProvider.notifier);
      final result = await AccountCloudSync.syncAll(
        auth,
        playlists,
        container,
        favorites: container.read(favoritesProvider.notifier),
      );
      if (mounted) {
        final suffix = result.pluginErrors.isEmpty
            ? ''
            : '；插件失败 ${result.pluginErrors.length} 个，请稍后重试';
        _toast(
          result.noChange
              ? '云同步完成：歌单和插件没有变化，未重复上传$suffix'
              : '云同步完成：插件下载 ${result.downloadedPlugins} 个、上传 ${result.uploadedPlugins} 个；歌单上传 ${result.uploadedPlaylists} 个、下载 ${result.downloadedPlaylists} 个$suffix',
        );
      }
    } catch (error) {
      if (mounted) {
        _toast(
          error is AuthException ? '云同步失败：${error.message}' : '云同步失败：$error',
        );
      }
    } finally {
      if (mounted) setState(() => _cloudSyncing = false);
    }
  }

  /// 弹出人机验证弹窗，返回验证通过的 payload；取消返回 null。
  Future<HumanCaptchaPayload?> _requestHumanCaptcha({
    required String title,
    required String description,
  }) {
    return showDialog<HumanCaptchaPayload>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _HumanCaptchaDialog(
        title: title,
        description: description,
        notifier: ref.read(authProvider.notifier),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authProvider);
    final sidebarOnRight = ref.watch(
      settingsProvider.select(
        (value) => value.valueOrNull?.sidebarPosition == SidebarPosition.right,
      ),
    );
    return Scaffold(
      // 页面底保持透明：半透明只做在分组卡片与身份卡上（见
      // [_ProfileCardGroup]、[_ProfileIdentityCard]）。
      appBar: AppBar(
        automaticallyImplyLeading: !widget.showSidebarButton || !sidebarOnRight,
        leading: widget.showSidebarButton && !sidebarOnRight
            ? const AppSidebarMenuButton()
            : widget.showSidebarButton
            ? null
            : const BackButton(),
        title: Text(auth.isLoggedIn ? '我的' : '账号'),
        centerTitle: true,
        actions: [
          // 第三方音乐平台（QQ/网易/酷狗）登录入口：仅登录后显示在
          // 「账号云同步」之前；登录页不再展示。
          if (widget.showSidebarButton && sidebarOnRight)
            const AppSidebarMenuButton(),
        ],
      ),
      body: auth.isLoggedIn
          ? _ProfileView(
              user: auth.user!,
              onEditAccount: () => context.push('/account/edit'),
              onCloudSync: () => context.push('/account/cloud-sync'),
              cloudSyncing: _cloudSyncing,
              onLogout: () => _confirmLogout(context),
            )
          : _buildAuthForm(context, auth),
    );
  }

  Future<void> _confirmLogout(BuildContext context) async {
    final router = GoRouter.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出登录'),
        content: const Text('确定要退出当前账号吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (ok == true) {
      AccountCloudSync.stopAutoUpload();
      await ref.read(authProvider.notifier).logout();
      // 从侧边栏直达账号页时，退出登录只应清空账号状态，不应让外层 StatefulShell 把路由切回设置。
      // 显式保持在账号页，让用户可直接切换到登录/注册。
      if (mounted) {
        router.go(
          widget.showSidebarButton ? '/account' : '/account?from=settings',
        );
      }
    }
  }

  Widget _buildAuthForm(BuildContext context, AuthState auth) {
    final scheme = Theme.of(context).colorScheme;
    // 键盘弹出时收起品牌头部并收紧 Tab 上下留白，把高度让给表单。
    // 此前固定头部会把 Expanded(TabBarView) 挤到接近 0 高度，小屏设备
    // 上表现为“一输入、页面就变空白”。
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Column(
      children: [
        // 品牌头部（键盘弹出时收起）
        if (!keyboardOpen) _brandHeader(context, scheme),
        // 分段式 Tab
        Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 24,
            vertical: keyboardOpen ? 4 : 12,
          ),
          child: Container(
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            padding: const EdgeInsets.all(4),
            child: TabBar(
              controller: _tab,
              dividerColor: Colors.transparent,
              indicatorSize: TabBarIndicatorSize.tab,
              indicator: BoxDecoration(
                color: scheme.primary,
                borderRadius: BorderRadius.circular(9),
              ),
              labelColor: scheme.onPrimary,
              unselectedLabelColor: scheme.onSurfaceVariant,
              labelStyle: const TextStyle(fontWeight: FontWeight.w600),
              tabs: const [
                Tab(text: '登录'),
                Tab(text: '注册'),
              ],
            ),
          ),
        ),
        Expanded(
          // 底部留白计入悬浮底栏与系统安全区（原第三方平台登录卡
          // 移除后由这里承担避让）。
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom,
            ),
            child: XyTabBarView(
              controller: _tab,
              children: [
                _loginForm(context, auth),
                _registerForm(context, auth),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 登录/注册页顶部的品牌标识区。键盘弹出时会被收起以给表单让出高度。
  Widget _brandHeader(BuildContext context, ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [scheme.primary, scheme.primary.withValues(alpha: 0.7)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(18),
              boxShadow: [
                BoxShadow(
                  color: scheme.primary.withValues(alpha: 0.3),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Icon(Icons.music_note, size: 34, color: scheme.onPrimary),
          ),
          const SizedBox(height: 12),
          const Text(
            'XY Music',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 2),
          Text(
            '登录后可在多端共享歌单等信息',
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _loginForm(BuildContext context, AuthState auth) {
    return _formScroll(
      children: [
        _field(_idCtrl, '账号', hint: '请输入账号', icon: Icons.tag),
        _field(
          _passwordCtrl,
          '密码',
          hint: '请输入密码',
          icon: Icons.lock,
          obscure: _obscure,
        ),
        _errorBanner(context, auth),
        _submitButton(context, auth, '登录'),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: auth.loading ? null : _forgotPassword,
            child: const Text('忘记密码？'),
          ),
        ),
      ],
    );
  }

  Widget _registerForm(BuildContext context, AuthState auth) {
    return _formScroll(
      children: [
        _field(_idCtrl, '账号', hint: '6-20 位数字/字母', icon: Icons.tag),
        _field(_nicknameCtrl, '昵称（可选）', hint: '留空使用默认昵称', icon: Icons.badge),
        _field(
          _passwordCtrl,
          '密码',
          hint: '设置登录密码',
          icon: Icons.lock,
          obscure: _obscure,
        ),
        _field(
          _confirmCtrl,
          '确认密码',
          hint: '再次输入密码',
          icon: Icons.lock,
          obscure: _obscure,
        ),
        _field(
          _emailCtrl,
          '邮箱',
          hint: '用于接收验证码',
          icon: Icons.mail,
          keyboard: TextInputType.emailAddress,
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _field(
                _codeCtrl,
                '邮箱验证码',
                hint: '请输入验证码',
                icon: Icons.verified,
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: SizedBox(
                height: 56,
                child: OutlinedButton(
                  onPressed: _countdown > 0 ? null : _sendCode,
                  child: Text(_countdown > 0 ? '${_countdown}s' : '发送验证码'),
                ),
              ),
            ),
          ],
        ),
        _errorBanner(context, auth),
        _submitButton(context, auth, '注册'),
      ],
    );
  }

  Widget _formScroll({required List<Widget> children}) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [...children, const SizedBox(height: 8)],
      ),
    );
  }

  /// 内联错误条：登录/注册失败时在提交按钮上方显示，不会一闪而过。
  Widget _errorBanner(BuildContext context, AuthState auth) {
    final scheme = Theme.of(context).colorScheme;
    final error = auth.error;
    if (error == null || error.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.errorContainer,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline, size: 18, color: scheme.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                error,
                style: TextStyle(fontSize: 13, color: scheme.onErrorContainer),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _field(
    TextEditingController ctrl,
    String label, {
    String? hint,
    IconData? icon,
    bool obscure = false,
    TextInputType? keyboard,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: TextField(
        controller: ctrl,
        obscureText: obscure,
        keyboardType: keyboard,
        autocorrect: false,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          filled: true,
          prefixIcon: icon == null ? null : Icon(icon, size: 20),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(
              color: Theme.of(context).colorScheme.primary,
              width: 2,
            ),
          ),
          suffixIcon: obscure
              ? IconButton(
                  icon: Icon(
                    _obscure ? Icons.visibility : Icons.visibility_off,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                )
              : null,
        ),
      ),
    );
  }

  Widget _submitButton(BuildContext context, AuthState auth, String label) {
    return FilledButton(
      onPressed: auth.loading ? null : _submit,
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      child: auth.loading
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(
              label,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
    );
  }
}

/// 入口行跳转：先把被点击行的屏幕矩形登记为「卡片展开」转场起点再 push。
/// 动画本体复用设置页已实现的那套实现（见 settings_expand_transition.dart），
/// 交互与动效与设置页完全一致。
void _openExpandRoute(BuildContext rowContext, String route) {
  SettingsExpandOriginRegistry.capture(rowContext);
  GoRouter.of(rowContext).push(route);
}

/// 已登录资料视图。
///
/// 版式对齐 CurrentMusicX「我的」页的视觉语言：顶部横幅 + 压边头像的身份卡，
/// 下方入口按分组排成圆角卡片，行内为「图标 + 标题 + 副标题 + 右侧箭头」。
/// 内容仍只有 XY 原有的项，不新增任何入口。
class _ProfileView extends ConsumerWidget {
  const _ProfileView({
    required this.user,
    required this.onEditAccount,
    required this.onCloudSync,
    required this.cloudSyncing,
    required this.onLogout,
  });
  final AuthUser user;
  final VoidCallback onEditAccount;
  final VoidCallback onCloudSync;
  final bool cloudSyncing;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final platformAccounts =
        ref.watch(musicPlatformSessionsProvider).valueOrNull?.accounts ??
        const <MusicPlatform, MusicPlatformAccount>{};
    // 「喜欢 / 歌单」数量：都取 XY 现有真实数据，不写死。
    // 喜欢 = 本机收藏路径集合的大小（favoritesProvider）；
    // 歌单 = 本机歌单列表长度（playlistsProvider）。
    final likedCount = ref.watch(favoritesProvider).length;
    final playlistCount = ref.watch(playlistsProvider).length;
    // 「听歌天数 / 听歌时长」不写死，直接复用首页同一份真实统计：
    // listenDays = statsGetListenDurations 的 days（本地播放记录覆盖的自然日天数），
    // listenDuration = statsGetListenDurations 的 total（秒）。
    // 详见 home_providers.dart。统计尚未就绪时为 null，卡片显示「--」，不伪造数字。
    final stats = ref.watch(homeStatisticsProvider).valueOrNull;
    final listenSeconds = stats?.listenDuration;
    final listenDays = stats?.listenDays;
    // 第三方平台登录行的副标题：汇总已登录的平台（原有逻辑）。
    final loggedInPlatforms = MusicPlatform.values
        .where((platform) => platformAccounts[platform] != null)
        .map((platform) => platform.label)
        .join('、');
    // 底部留白计入悬浮底栏与系统安全区（Shell 已把二者注入
    // MediaQuery.padding.bottom），避免退出登录按钮被底栏遮挡。
    return ListView(
      padding: EdgeInsets.fromLTRB(
        16,
        8,
        16,
        MediaQuery.paddingOf(context).bottom + 32,
      ),
      children: [
        // 顶部身份卡：点击头像或右下角按钮进入「账号与安全」页修改头像。
        _ProfileIdentityCard(
          user: user,
          onTapAvatar: onEditAccount,
          likedCount: likedCount,
          playlistCount: playlistCount,
        ),
        const SizedBox(height: 12),
        // 两个并列矮卡片：听歌天数（左）/ 听歌时长（右），文案在上、数据在下。
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _ProfileMetricTile(
                  label: '听歌天数',
                  value: listenDays == null ? '--' : '$listenDays 天',
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _ProfileMetricTile(
                  label: '听歌时长',
                  value: listenSeconds == null
                      ? '--'
                      : _formatListenDuration(listenSeconds),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        _ProfileCardGroup(
          title: '我的音乐',
          children: [
            _ProfileEntryRow(
              icon: Icons.cloud_outlined,
              title: '音乐云盘',
              subtitle: '百度网盘、阿里云盘、夸克等',
              onTap: (rowContext) =>
                  _openExpandRoute(rowContext, '/cloud-bind'),
            ),
            _ProfileEntryRow(
              icon: Icons.timer_outlined,
              title: '听歌时长',
              subtitle: '本机听歌足迹与统计',
              onTap: (rowContext) =>
                  _openExpandRoute(rowContext, '/settings/statistics'),
            ),
          ],
        ),
        _ProfileCardGroup(
          title: '账号',
          children: [
            _ProfileEntryRow(
              icon: Icons.library_music_rounded,
              title: '第三方平台登录',
              subtitle: loggedInPlatforms.isEmpty
                  ? '网易云音乐、QQ音乐、酷狗音乐'
                  : '已登录：$loggedInPlatforms',
              onTap: (rowContext) =>
                  _openExpandRoute(rowContext, '/account/music-platform'),
            ),
            // 修改头像、昵称、密码与刷新资料统一并入此入口。
            _ProfileEntryRow(
              icon: Icons.shield_outlined,
              title: '账号与安全',
              subtitle: '修改头像、昵称、密码，刷新账号资料',
              onTap: (rowContext) =>
                  _openExpandRoute(rowContext, '/account/edit'),
            ),
            _ProfileEntryRow(
              icon: Icons.cloud_sync_outlined,
              title: '账号云同步',
              subtitle: cloudSyncing ? '正在上传和同步歌单…' : '设置自动上传频率或手动同步',
              trailing: cloudSyncing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : null,
              onTap: cloudSyncing
                  ? null
                  : (rowContext) =>
                        _openExpandRoute(rowContext, '/account/cloud-sync'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // 退出登录（原有功能保留）
        OutlinedButton.icon(
          onPressed: onLogout,
          icon: Icon(Icons.logout, color: scheme.error),
          label: Text('退出登录', style: TextStyle(color: scheme.error)),
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 14),
            side: BorderSide(color: scheme.error.withValues(alpha: 0.5)),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
      ],
    );
  }
}

/// 头像：XY 原有的白色圆环头像框，尺寸与描边从 67dbe4f 之前的实现原样找回。
///
/// 96dp 正方形 + 3px 白色圆环 + 黑色投影，内层单独裁圆；不改尺寸、不改描边。
class _Avatar extends StatelessWidget {
  const _Avatar({required this.user});

  final AuthUser user;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final avatar = user.avatar;
    final hasAvatar = avatar != null && avatar.isNotEmpty;
    final fallbackChar = user.nickname.isEmpty
        ? '?'
        : String.fromCharCode(user.nickname.runes.first);
    // 头像必须始终在一个正方形约束内按比例裁剪，否则服务端返回的
    // 竖图/横图会按自身尺寸参与布局，导致圆形框四周留白不一致。
    // 外层白色圆环固定为 3px，内层再单独裁成圆形，保证上下左右一致。
    return Container(
      width: 96,
      height: 96,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.2),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: ClipOval(
        child: SizedBox.expand(
          child: hasAvatar
              ? UserAvatarImage(
                  source: avatar,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) =>
                      _fallback(fallbackChar, scheme.onPrimary),
                )
              : ColoredBox(
                  color: scheme.primary,
                  child: _fallback(fallbackChar, scheme.onPrimary),
                ),
        ),
      ),
    );
  }

  Widget _fallback(String char, Color color) {
    return Center(
      child: Text(
        char,
        style: TextStyle(
          fontSize: 34,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

/// 顶部身份卡：整块圆角卡片（与下方分组卡同底色），内部依次为
/// 「头像 + 昵称 / 账号 / 邮箱」同一行，以及「喜欢 / 歌单」两个纯文字统计。
///
/// 版式取值依据（参考项目 D:\GITHUB项目\CurrentMusicX 源码）：
/// - 头像框沿用 XY 原有实现（96dp 白环 3px + 阴影），不改尺寸。
/// - 昵称位于头像右侧列首行：22sp / 行高 28sp、SemiBold、最多 2 行
///   （ProfileScreen.kt L296-297），左对齐。
/// - 账号、邮箱为昵称下方两行次要信息：13sp / 行高 19sp、onSurfaceVariant
///   （同 ProfileScreen.kt L300-305 资料行字号）。
/// - 「喜欢 / 歌单」按需求去掉圆角框与底色，改为纯文字排布：数值 21sp /
///   行高 26sp（ProfileScreen.kt L232）、标签 12sp / 行高 16sp 次要色，均靠左。
/// - 卡片底色与 [_ProfileCardGroup] 一致：xyTranslucentCardColor 优先，
///   否则 surfaceContainerHigh；圆角 20，内边距 18 / 18 / 18 / 16。
class _ProfileIdentityCard extends StatelessWidget {
  const _ProfileIdentityCard({
    required this.user,
    required this.onTapAvatar,
    required this.likedCount,
    required this.playlistCount,
  });

  final AuthUser user;
  final VoidCallback onTapAvatar;

  /// 「喜欢」数量：收藏歌曲数，来自 [favoritesProvider] 的真实数据。
  final int likedCount;

  /// 「歌单」数量：本机歌单数，来自 [playlistsProvider] 的真实数据。
  final int playlistCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final email = user.email.isEmpty ? '未绑定邮箱' : user.email;
    final accountId = user.xymusicId?.trim() ?? '';
    final account = accountId.isEmpty ? '账号未设置' : '账号 $accountId';
    return Material(
      color: xyTranslucentCardColor(context) ?? scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 头像在左、昵称与账号邮箱在右，同一行。
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 右下角编辑按钮沿用原有实现（right/bottom -2、内边距 8、图标 16）。
                GestureDetector(
                  onTap: onTapAvatar,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      _Avatar(user: user),
                      Positioned(
                        right: -2,
                        bottom: -2,
                        child: Material(
                          color: scheme.primary,
                          shape: const CircleBorder(),
                          child: InkWell(
                            onTap: onTapAvatar,
                            customBorder: const CircleBorder(),
                            child: Padding(
                              padding: const EdgeInsets.all(8),
                              child: Icon(
                                Icons.edit_rounded,
                                size: 16,
                                color: scheme.onPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          user.nickname.isEmpty ? '未命名用户' : user.nickname,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.left,
                          style: const TextStyle(
                            fontSize: 22,
                            height: 28 / 22,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          account,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.left,
                          style: TextStyle(
                            fontSize: 13,
                            height: 19 / 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          email,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.left,
                          style: TextStyle(
                            fontSize: 13,
                            height: 19 / 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            // 「喜欢 / 歌单」：纯文字，数值在上、标签在下，背后无框无底色。
            // 两项各占整行一半、各自在所属半区内水平居中（不加图标、不加间隔）。
            Row(
              children: [
                Expanded(
                  child: Center(
                    child: _ProfileStatText(
                      label: '喜欢',
                      value: '$likedCount',
                    ),
                  ),
                ),
                Expanded(
                  child: Center(
                    child: _ProfileStatText(
                      label: '歌单',
                      value: '$playlistCount',
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 纯文字统计项：数值 21sp / 行高 26 SemiBold，标签 12sp / 行高 16 次要色，
/// 数值与标签水平居中（外层由 Expanded 各占半行），不包任何底色或边框。
class _ProfileStatText extends StatelessWidget {
  const _ProfileStatText({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 21,
            height: 26 / 21,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            height: 16 / 12,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// 矮统计卡：文案在上（副标题样式，13sp / 行高 19，不加粗）、数据在下
/// （20sp / 行高 26，SemiBold），整体靠左；圆角 16、内边距 14 / 12 / 14 / 14，
/// 卡片高度明显低于上方身份大卡。
class _ProfileMetricTile extends StatelessWidget {
  const _ProfileMetricTile({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: xyTranslucentCardColor(context) ?? scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.left,
              style: TextStyle(
                fontSize: 13,
                height: 19 / 13,
                fontWeight: FontWeight.w400,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.left,
              style: const TextStyle(
                fontSize: 20,
                height: 26 / 20,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 听歌时长格式化，口径与首页 `_formatLongDuration`（home_page.dart）完全一致，
/// 入参为 statsGetListenDurations 返回的秒数。
String _formatListenDuration(int seconds) {
  if (seconds <= 0) return '0 分钟';
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (hours > 0 && minutes > 0) return '$hours 小时 $minutes 分';
  if (hours > 0) return '$hours 小时';
  return '${minutes.clamp(1, 59)} 分钟';
}

/// 分组卡片：小字分组标题 + 圆角卡片，组内相邻行之间插细分隔线
/// （左右内缩 54，对齐标题文字起点）。
class _ProfileCardGroup extends StatelessWidget {
  const _ProfileCardGroup({required this.title, required this.children});
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        rows.add(
          Divider(
            height: 1,
            thickness: .6,
            indent: 54,
            endIndent: 16,
            color: scheme.outlineVariant,
          ),
        );
      }
      rows.add(children[i]);
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Material(
            color:
                xyTranslucentCardColor(context) ?? scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(20),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            ),
          ),
        ],
      ),
    );
  }
}

/// 组内入口行：图标 24 + 标题 + 副标题 + 右侧箭头，整行可点。
/// [onTap] 拿到行自身的 context，用于登记展开转场的起点矩形。
class _ProfileEntryRow extends StatelessWidget {
  const _ProfileEntryRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.trailing,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final void Function(BuildContext rowContext)? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Builder(
      builder: (rowContext) => InkWell(
        onTap: onTap == null ? null : () => onTap!(rowContext),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
          child: Row(
            children: [
              Icon(icon, size: 24, color: scheme.primary),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              trailing ??
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: scheme.outline,
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 登录成功后的账号云同步选择弹窗。
class _CloudSyncPromptDialog extends StatefulWidget {
  const _CloudSyncPromptDialog();

  @override
  State<_CloudSyncPromptDialog> createState() => _CloudSyncPromptDialogState();
}

class _CloudSyncPromptDialogState extends State<_CloudSyncPromptDialog> {
  Timer? _timer;
  int _remaining = 3;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remaining <= 1) {
        _timer?.cancel();
        setState(() => _remaining = 0);
      } else {
        setState(() => _remaining--);
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _remaining == 0;
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('是否启用账号云同步？'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '开启后您可在多端共享歌单等信息',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          Text(
            '如您关闭，后续您可在账号页手动进行上传',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          if (!enabled) ...[
            const SizedBox(height: 16),
            Center(
              child: Text(
                '请等待 $_remaining 秒后选择',
                style: TextStyle(fontSize: 13, color: scheme.primary),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: enabled ? () => Navigator.pop(context, false) : null,
          child: const Text('暂不上传'),
        ),
        FilledButton(
          onPressed: enabled ? () => Navigator.pop(context, true) : null,
          child: const Text('开启'),
        ),
      ],
    );
  }
}

/// 人机验证弹窗（内置算术题模式）。
/// 加载题目 → 输入答案 → 预校验通过后返回 [HumanCaptchaPayload]。
class _HumanCaptchaDialog extends StatefulWidget {
  const _HumanCaptchaDialog({
    required this.title,
    required this.description,
    required this.notifier,
  });
  final String title;
  final String description;
  final AuthNotifier notifier;

  @override
  State<_HumanCaptchaDialog> createState() => _HumanCaptchaDialogState();
}

class _HumanCaptchaDialogState extends State<_HumanCaptchaDialog> {
  final _answerCtrl = TextEditingController();
  HumanCaptcha? _captcha;
  bool _loading = false;
  bool _verifying = false;
  String? _error;
  int _refreshToken = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _answerCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final refreshToken = ++_refreshToken;
    setState(() {
      _loading = true;
      _error = null;
      _answerCtrl.clear();
    });
    try {
      final c = await widget.notifier.fetchCaptcha();
      if (!mounted || refreshToken != _refreshToken) return;
      setState(() {
        _captcha = c;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || refreshToken != _refreshToken) return;
      setState(() {
        _captcha = null;
        _loading = false;
        _error = e is AuthException ? e.message : '验证题加载失败，请稍后重试';
      });
    }
  }

  Future<void> _submit() async {
    final captcha = _captcha;
    if (captcha == null || captcha.captchaId.isEmpty) {
      setState(() => _error = '请先加载验证题');
      return;
    }
    final answer = _answerCtrl.text.trim();
    if (answer.isEmpty) {
      setState(() => _error = '请输入验证答案');
      return;
    }
    setState(() {
      _verifying = true;
      _error = null;
    });
    final payload = HumanCaptchaPayload(
      captchaId: captcha.captchaId,
      captchaAnswer: answer,
    );
    try {
      await widget.notifier.verifyCaptcha(payload);
      if (!mounted) return;
      Navigator.pop(context, payload);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _verifying = false;
        _error = e is AuthException ? e.message : '人机验证失败，请重试';
        _answerCtrl.clear();
      });
      // 验证失败后自动换一题（旧题可能已失效）。
      _refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.description,
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          // 题目区
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _loading
                        ? '正在加载验证题…'
                        : (_captcha?.question.isNotEmpty == true
                              ? _captcha!.question
                              : '验证题加载失败'),
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: _loading || _verifying ? null : _refresh,
                  child: Text(_loading ? '刷新中…' : '换一题'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _answerCtrl,
            keyboardType: TextInputType.number,
            autofocus: true,
            enabled: !_loading && !_verifying && _captcha != null,
            decoration: InputDecoration(
              labelText: '验证答案',
              hintText: '请输入答案',
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onSubmitted: (_) => _submit(),
          ),
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(_error!, style: TextStyle(fontSize: 13, color: scheme.error)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _verifying ? null : () => Navigator.pop(context, null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: (_loading || _verifying || _captcha == null)
              ? null
              : _submit,
          child: _verifying
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('验证并继续'),
        ),
      ],
    );
  }
}
