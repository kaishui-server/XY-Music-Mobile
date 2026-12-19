import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xy_music/src/auth/auth_provider.dart';
import 'package:xy_music/src/update/app_update_page.dart';
import 'package:xy_music/src/widgets/top_notice.dart';

void main() {
  testWidgets('更新提示关闭后打开详情，显示更新说明和下载入口', (tester) async {
    const release = BackendRelease(
      version: '2.8.6+5782',
      downloadUrl: 'https://example.com/update.apk',
      content: '修复换歌时歌词跳转',
      status: 'published',
    );
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  final confirmed = await showTopUpdateNotice(
                    context,
                    title: '软件有新版本',
                    content: release.content,
                    publishedAt: '',
                    primaryLabel: '查看详情/下载',
                    dismissible: false,
                  );
                  if (confirmed == true && context.mounted) {
                    await showAppUpdatePage(
                      context,
                      release: release,
                      currentVersion: '2.8.6+5781',
                    );
                  }
                },
                child: const Text('打开更新提示'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开更新提示'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看详情/下载'));
    await tester.pumpAndSettle();
    expect(find.text('软件更新'), findsOneWidget);
    expect(find.text(release.content), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '下载安装'))
          .onPressed,
      isNotNull,
    );
    expect(find.text('查看详情/下载'), findsNothing);
  });
}
