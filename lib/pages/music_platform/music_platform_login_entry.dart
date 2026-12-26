import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../src/music_platform/platform_session.dart';
import '../../src/plugins/bilibili_pro_credentials.dart';

class MusicPlatformLoginEntry extends ConsumerWidget {
  const MusicPlatformLoginEntry({super.key, this.onTap});

  final void Function(BuildContext)? onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final accounts =
        ref.watch(musicPlatformSessionsProvider).valueOrNull?.accounts ??
        const {};
    final bilibiliConfigured =
        ref.watch(bilibiliLoginConfiguredProvider).valueOrNull ?? false;
    final loggedIn = [
      for (final platform in MusicPlatform.values)
        if (accounts[platform] != null) platform.label,
      if (bilibiliConfigured) '哔哩哔哩',
    ];
    return InkWell(
      onTap: () {
        if (onTap case final callback?) {
          callback(context);
        } else {
          context.push('/account/music-platform');
        }
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
        child: Row(
          children: [
            Icon(Icons.library_music_rounded, size: 24, color: scheme.primary),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '第三方音乐平台登录',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    loggedIn.isEmpty
                        ? '网易云音乐、QQ音乐、酷狗音乐、哔哩哔哩'
                        : '已登录：${loggedIn.join('、')}',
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
            Icon(Icons.chevron_right_rounded, size: 20, color: scheme.outline),
          ],
        ),
      ),
    );
  }
}
