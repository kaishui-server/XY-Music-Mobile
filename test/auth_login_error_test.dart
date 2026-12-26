import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/auth/auth_provider.dart';
import 'package:xy_music/src/core/db_path.dart';
import 'package:xy_music/src/rust/frb_generated.dart';

class _AuthApi implements RustLibApi {
  int clearCount = 0;

  @override
  Future<String> crateApiAuthAuthedRequest({
    required String dataDir,
    required String action,
    required String bodyJson,
    BigInt? fetchTimeoutMs,
  }) async => jsonEncode({
    'code': 401,
    'msg': action == 'user_login' ? 'XY账号/邮箱或密码错误' : '令牌已过期',
  });

  @override
  Future<void> crateApiAuthClearCredentials({required String dataDir}) async {
    clearCount++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('登录失败保留服务端提示，已登录请求的 401 才清除会话', () async {
    final api = _AuthApi();
    RustLib.initMock(api: api);
    final container = ProviderContainer(
      overrides: [
        appDataDirProvider.overrideWith((ref) async => 'mock-app-data'),
      ],
    );
    addTearDown(container.dispose);
    final auth = container.read(authProvider.notifier);
    await auth.ready;

    await expectLater(
      auth.requestBackendAction('user_login', {}),
      throwsA(
        isA<AuthException>().having(
          (error) => error.message,
          'message',
          'XY账号/邮箱或密码错误',
        ),
      ),
    );
    expect(api.clearCount, 0);

    await expectLater(
      auth.requestBackendAction('get_user_info', {}),
      throwsA(
        isA<AuthException>().having(
          (error) => error.message,
          'message',
          '登录已过期，请重新登录',
        ),
      ),
    );
    expect(api.clearCount, 1);
  });
}
