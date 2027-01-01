import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../pages/music_platform/bilibili_login_page.dart';
import '../plugins/bilibili_pro_credentials.dart';

class BilibiliLoginHint extends ConsumerWidget {
  const BilibiliLoginHint({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(bilibiliLoginConfiguredProvider).valueOrNull != false) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '登录哔哩哔哩账号可使用更多功能，也有助于提升加载稳定性。',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          TextButton(
            onPressed: supportsBilibiliWebLogin
                ? () => showBilibiliLoginSheet(context)
                : null,
            child: const Text('前往哔哩哔哩登录'),
          ),
        ],
      ),
    );
  }
}
