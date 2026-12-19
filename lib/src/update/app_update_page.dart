import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth/auth_provider.dart';
import '../navigation/animated_page_route.dart';
import 'app_update.dart';

Future<void> showAppUpdatePage(
  BuildContext context, {
  BackendRelease? release,
  String? currentVersion,
}) => Navigator.of(context, rootNavigator: true).push<void>(
  XyAnimatedPageRoute<void>(
    builder: (_) =>
        AppUpdatePage(release: release, currentVersion: currentVersion),
  ),
);

class AppUpdatePage extends ConsumerStatefulWidget {
  const AppUpdatePage({super.key, this.release, this.currentVersion});

  final BackendRelease? release;
  final String? currentVersion;

  @override
  ConsumerState<AppUpdatePage> createState() => _AppUpdatePageState();
}

class _AppUpdatePageState extends ConsumerState<AppUpdatePage> {
  late Future<({String current, BackendRelease? release})> _update;
  bool _downloading = false;

  @override
  void initState() {
    super.initState();
    _update = _load(useProvidedRelease: true);
  }

  Future<({String current, BackendRelease? release})> _load({
    bool useProvidedRelease = false,
  }) async {
    if (useProvidedRelease &&
        widget.release != null &&
        widget.currentVersion != null) {
      return (current: widget.currentVersion!, release: widget.release);
    }
    final backend = ref.read(authProvider.notifier);
    final (current, release) = await (
      backend.currentAppVersion(),
      backend.fetchLatestRelease(),
    ).wait;
    return (current: current, release: release);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('软件更新')),
      body: SafeArea(
        top: false,
        child: FutureBuilder(
          future: _update,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            final update = snapshot.data;
            if (update == null) {
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('暂时无法检查更新'),
                    TextButton(
                      onPressed: () => setState(() => _update = _load()),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              );
            }
            final theme = Theme.of(context);
            final release = update.release;
            final latest = release?.version ?? update.current;
            final newer = compareAppVersions(latest, update.current) > 0;
            final canDownload =
                newer &&
                release != null &&
                release.downloadUrl.trim().isNotEmpty;
            final notes = release?.content.trim() ?? '';
            return Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
                  children: [
                    Icon(
                      Icons.system_update_rounded,
                      size: 40,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      newer ? latest : '已是最新版本',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineMedium,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '当前版本 ${update.current}',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    if (release != null) ...[
                      const SizedBox(height: 32),
                      Text('更新说明', style: theme.textTheme.titleMedium),
                      if (release.publishedAt.trim().isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          release.publishedAt,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                      const SizedBox(height: 12),
                      SelectableText(
                        notes.isEmpty ? '暂无更新说明' : notes,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          height: 1.6,
                        ),
                      ),
                    ],
                    if (newer) ...[
                      const SizedBox(height: 24),
                      FilledButton.icon(
                        onPressed:
                            !canDownload || _downloading || release == null
                            ? null
                            : () async {
                                setState(() => _downloading = true);
                                try {
                                  await downloadAndInstallRelease(
                                    context,
                                    release,
                                  );
                                } finally {
                                  if (mounted)
                                    setState(() => _downloading = false);
                                }
                              },
                        icon: const Icon(Icons.download_rounded),
                        label: Text(canDownload ? '下载安装' : '安装包暂不可用'),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
