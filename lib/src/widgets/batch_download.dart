import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../core/settings.dart';
import '../library/library_provider.dart';
import '../player/android_storage.dart';
import '../player/batch_task_store.dart';
import '../player/download_history_store.dart';
import '../player/download_lyrics.dart';
import '../plugins/plugin_runtime.dart'
    show
        enabledMusicPluginsProvider,
        hasBilibiliOriginalAudio,
        pluginRuntimeProvider,
        qualityDisplayLabel;
import '../player/download_quality.dart';
import '../player/downloaded_song_store.dart';
import '../player/player_provider.dart';
import '../rust/api.dart';
import 'top_notice.dart' show XyNotice, XyNoticeType;

/// 批量下载选项（收藏页与歌单详情页共用）。
class BatchDownloadOptions {
  const BatchDownloadOptions({
    required this.directory,
    required this.quality,
    this.dontAskAgain = false,
    this.writeMetadata = true,
  });
  final String directory;
  final String quality;
  final bool dontAskAgain;

  /// 下载后向音频文件写入元数据标签（标题/艺术家/专辑/歌词/封面）。
  final bool writeMetadata;
}

/// 批量下载选项弹窗：选择下载位置与音质，可勾选“不再弹出”。
class BatchDownloadOptionsDialog extends StatefulWidget {
  const BatchDownloadOptionsDialog({
    super.key,
    required this.initialDirectory,
    required this.initialQuality,
    this.initialWriteMetadata = true,
    this.title = '批量下载',
    this.bilibiliOnly = false,
  });
  final String initialDirectory;
  final String initialQuality;
  final bool initialWriteMetadata;
  final String title;
  final bool bilibiliOnly;

  @override
  State<BatchDownloadOptionsDialog> createState() =>
      _BatchDownloadOptionsDialogState();
}

class _BatchDownloadOptionsDialogState
    extends State<BatchDownloadOptionsDialog> {
  late final TextEditingController _directoryController;
  late String _directoryValue;
  late String _quality;
  bool _dontAskAgain = false;
  String? _error;
  bool _choosing = false;

  /// 音质档位与设置页“下载音质”一致（低 → 高，共 14 档，含 Baka[T]
  /// 插件声明的 dts / atmos_pro）；实际能否下载到该档位取决于插件支持，
  /// 失败时自动降级。
  static const _qualities = [
    '96k',
    '128k',
    '192k',
    '320k',
    'flac',
    'flac24bit',
    'hires',
    'vinyl',
    'dts',
    'dolby',
    'atmos',
    'atmos_plus',
    'atmos_pro',
    'master',
  ];

  @override
  void initState() {
    super.initState();
    _directoryValue = widget.initialDirectory;
    _directoryController = TextEditingController(
      text: AndroidStorage.displayPath(widget.initialDirectory),
    );
    _quality = widget.bilibiliOnly
        ? bilibiliOriginalAudioQuality
        : _normalize(widget.initialQuality);
  }

  @override
  void dispose() {
    _directoryController.dispose();
    super.dispose();
  }

  Future<void> _chooseDirectory() async {
    if (_choosing) return;
    setState(() => _choosing = true);
    try {
      final selected = Platform.isAndroid
          ? await AndroidStorage.pickDirectory()
          : await FilePicker.platform.getDirectoryPath();
      if (!mounted || selected == null) return;
      _directoryValue = selected;
      _directoryController.text = AndroidStorage.displayPath(selected);
      setState(() => _error = null);
    } catch (error) {
      if (mounted) setState(() => _error = '选择文件夹失败：$error');
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  void _submit() {
    final directory = _directoryValue.trim();
    if (directory.isEmpty) {
      setState(() => _error = '请输入或选择可访问的下载文件夹');
      return;
    }
    Navigator.pop(
      context,
      BatchDownloadOptions(
        directory: directory,
        quality: _quality,
        dontAskAgain: _dontAskAgain,
        writeMetadata: widget.initialWriteMetadata,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 360,
        height: 276,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '下载位置',
                style: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _directoryController,
                      maxLines: 1,
                      style: const TextStyle(fontSize: 13),
                      onChanged: (value) => _directoryValue = value,
                      decoration: const InputDecoration(
                        isDense: true,
                        prefixIcon: Icon(Icons.folder_outlined, size: 19),
                        prefixIconConstraints: BoxConstraints(minWidth: 38),
                        hintText: '/storage/emulated/0/Music',
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 11,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 40,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                      ),
                      onPressed: _choosing ? null : _chooseDirectory,
                      icon: _choosing
                          ? const SizedBox.square(
                              dimension: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.folder_open_rounded, size: 18),
                      label: Text(
                        _choosing ? '选择中' : '选择',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Text(
                '下载音质',
                style: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 5,
                children: [
                  for (final quality in widget.bilibiliOnly
                      ? const [bilibiliOriginalAudioQuality]
                      : _qualities)
                    ChoiceChip(
                      label: Text(
                        _qualityLabel(quality),
                        style: const TextStyle(fontSize: 12),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      selected: _quality == quality,
                      onSelected: (_) => setState(() => _quality = quality),
                    ),
                ],
              ),
              CheckboxListTile(
                value: _dontAskAgain,
                onChanged: (value) =>
                    setState(() => _dontAskAgain = value == true),
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('不再弹出此窗口', style: TextStyle(fontSize: 13)),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('开始下载')),
      ],
    );
  }

  static String _normalize(String value) =>
      switch (value.trim().toLowerCase()) {
        '96k' => '96k',
        '128k' || 'standard' => '128k',
        '192k' => '192k',
        '320k' || 'high' => '320k',
        'flac' || 'lossless' || 'sq' => 'flac',
        'flac24bit' => 'flac24bit',
        'hires' || 'hi-res' => 'hires',
        'vinyl' => 'vinyl',
        'dts' || 'dtshd' => 'dts',
        'dolby' => 'dolby',
        'atmos' => 'atmos',
        'atmos_plus' => 'atmos_plus',
        'atmos_pro' => 'atmos_pro',
        'master' => 'master',
        _ => '320k',
      };

  static String _qualityLabel(String quality) => qualityDisplayLabel(quality);
}

/// 确保 SAF 下载目录仍可写：授权失效（重装应用/恢复备份/系统回收后
/// 持久化授权丢失）时引导用户重新选择目录，并同步更新下载路径设置。
///
/// 返回可用于本次下载的目录（授权正常时原样返回 [directory]，重新选择
/// 后返回新目录）；用户取消或选择失败时返回 null，调用方应中止下载。
Future<String?> ensureSafDirectoryAccess(
  BuildContext context,
  WidgetRef ref,
  String directory,
) async {
  // 授权校验与目录选择包含多次 await，期间调用方页面可能已销毁，先取
  // ProviderContainer，避免 widget 销毁后再触碰 `ref`。
  final container = ProviderScope.containerOf(context, listen: false);
  if (!AndroidStorage.isTreeUri(directory)) return directory;
  if (await AndroidStorage.hasDirectoryGrant(directory)) return directory;
  if (!context.mounted) return null;
  final ok = await showDialog<bool>(
    context: context,
    useRootNavigator: true,
    builder: (dialogContext) => AlertDialog(
      title: const Text('下载目录授权失效'),
      content: const Text(
        '当前下载目录（SAF 文件夹）的访问授权已丢失，通常发生在重装应用或'
        '恢复备份之后。\n\n请重新选择下载目录，选择同一文件夹即可保留原目录。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('重新选择'),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return null;
  final picked = await AndroidStorage.pickDirectory();
  final trimmed = picked?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  await container.read(settingsProvider.notifier).setDownloadPath(trimmed);
  return trimmed;
}

/// 批量下载选中的歌曲（收藏页与歌单详情页共用）。
///
/// 歌曲数 ≥ 2 时先创建一条批量任务（任务管理页「批量任务」可见进度、
/// 可暂停 / 提前结束），逐首解析音源并下载，进度写回批量任务而不进入
/// 「单项任务」；歌曲数为 1 时按单项下载写入下载历史（「单项任务」）。
bool _isBilibiliSong(Song song) => hasBilibiliOriginalAudio(
  pluginId: song.pluginId,
  rawData: song.pluginData,
);

Future<void> runBatchDownload(
  BuildContext context,
  WidgetRef ref, {
  required List<Song> songs,
  String? qualityOverride,
}) async {
  // 批量下载会持续数十秒到数分钟，用户中途离开收藏页 / 歌单页后 widget 已
  // 销毁，此时再调 `ref.read` 会抛 Bad state: Cannot use 'ref' after the
  // widget was disposed!，把正在下载的任务误记为失败。因此先抓住
  // ProviderContainer，整条下载链路都通过它读写 provider。
  final container = ProviderScope.containerOf(context, listen: false);
  final settings = container.read(settingsProvider).valueOrNull;
  final bilibiliOnly = songs.isNotEmpty && songs.every(_isBilibiliSong);
  final initialQuality = bilibiliOnly
      ? bilibiliOriginalAudioQuality
      : settings?.downloadQuality ?? '320k';
  final initialDirectory = await resolveMusicDownloadDirectory(settings);
  if (!context.mounted) return;
  // 指定音质（通用批量面板已选档位）时跳过选项对话框：直接用已保存的
  // 下载目录与该音质下载，不再重复询问。
  final options = qualityOverride != null
      ? BatchDownloadOptions(
          directory: initialDirectory,
          quality: qualityOverride,
          writeMetadata: settings?.downloadWriteMetadata ?? true,
        )
      : settings?.askDownloadDetails ?? true
      ? await showDialog<BatchDownloadOptions>(
          context: context,
          useRootNavigator: true,
          builder: (context) => BatchDownloadOptionsDialog(
            initialDirectory: initialDirectory,
            initialQuality: initialQuality,
            bilibiliOnly: bilibiliOnly,
            initialWriteMetadata: settings?.downloadWriteMetadata ?? true,
          ),
        )
      : BatchDownloadOptions(
          directory: initialDirectory,
          quality: initialQuality,
          writeMetadata: settings?.downloadWriteMetadata ?? true,
        );
  if (!context.mounted || options == null) return;
  final settingsNotifier = container.read(settingsProvider.notifier);
  await settingsNotifier.setDownloadPath(options.directory.trim());
  if (!bilibiliOnly && options.quality != bilibiliOriginalAudioQuality) {
    await settingsNotifier.setDownloadQuality(options.quality);
  }
  await settingsNotifier.setDownloadWriteMetadata(options.writeMetadata);
  if (options.dontAskAgain) {
    await settingsNotifier.setAskDownloadDetails(false);
  }
  if (!context.mounted) return;
  // SAF 目录授权校验：重装应用或恢复备份后持久化授权会丢失，直接写入
  // 会被系统以 MANAGE_DOCUMENTS 权限拒绝；失效时引导重新选择目录。
  final downloadDirectory = await ensureSafDirectoryAccess(
    context,
    ref,
    options.directory.trim(),
  );
  if (downloadDirectory == null) {
    if (context.mounted) {
      XyNotice.show(
        context,
        message: '已取消下载：下载目录未授权',
        type: XyNoticeType.warning,
      );
    }
    return;
  }
  final batchNotifier = container.read(batchTaskProvider.notifier);
  final historyNotifier = container.read(downloadHistoryProvider.notifier);
  // 批量下载在开始执行时就创建任务（运行中），执行期间可见进度、可暂停 /
  // 提前结束；歌曲数不足 2 首视为单项下载，只写入下载历史。
  final batchTaskId = songs.length >= 2
      ? batchNotifier.create(
          kind: BatchTaskKind.download,
          songs: [
            for (final song in songs)
              BatchTaskSong(
                title: song.title,
                artist: song.artist,
                album: song.album,
                status: BatchTaskSongStatus.pending,
              ),
          ],
        )
      : null;
  var success = 0;
  var skipped = 0;
  var failed = 0;
  var completed = 0;
  final total = songs.length;
  final downgraded = <String>[];
  final failureReasons = <String>[];
  var index = 0;
  // 在 finish 清除取消标记前捕获，供收尾提示区分「提前结束 / 完成」。
  var wasCancelled = false;
  if (batchTaskId != null && context.mounted) {
    XyNotice.show(context, message: '开始下载 $total 首…', compact: true);
  }
  try {
    final usesSafDirectory = AndroidStorage.isTreeUri(downloadDirectory);
    final workDirectory = usesSafDirectory
        ? await resolveDownloadStagingDirectory()
        : downloadDirectory;
    await Directory(workDirectory).create(recursive: true);
    final notifier = container.read(playerProvider.notifier);
    while (index < songs.length) {
      // 提前结束：不再开始后续歌曲。
      if (batchTaskId != null && batchNotifier.isCancelled(batchTaskId)) break;
      // 暂停：当前歌曲完成后挂起，恢复后再继续下一首。
      if (batchTaskId != null &&
          !await batchNotifier.waitWhilePaused(batchTaskId)) {
        break;
      }
      final song = songs[index];
      final quality = _isBilibiliSong(song)
          ? bilibiliOriginalAudioQuality
          : options.quality;
      final failedBefore = failed;
      if (playbackSourceTypeFor(song.toQueueItem()) ==
          PlaybackSourceType.localFile) {
        skipped++;
        completed++;
        if (batchTaskId != null) {
          batchNotifier.updateSong(
            batchTaskId,
            index,
            status: BatchTaskSongStatus.skipped,
            detail: '已是本地文件',
          );
        }
        index++;
        continue;
      }
      // 同一音源已有单项下载进行中：跳过，避免重复下载。
      if (batchTaskId == null && historyNotifier.hasActiveDownload(song.path)) {
        skipped++;
        completed++;
        index++;
        continue;
      }
      String? historyId;
      if (batchTaskId != null) {
        batchNotifier.updateSong(
          batchTaskId,
          index,
          status: BatchTaskSongStatus.processing,
        );
      } else {
        historyId = historyNotifier.begin(
          title: song.title,
          artist: song.artist,
          album: song.album,
          quality: quality,
          durationMs: song.duration * 1000,
          sourcePath: song.path,
          pluginId: song.pluginId,
          pluginData: song.pluginData,
          coverUrl: song.coverUrl,
        );
      }
      try {
        final source = await notifier.resolveDownloadSourceFor(
          song.toQueueItem(),
          quality,
        );
        // 文件名按设置页命名模板渲染（默认「歌手 - 标题」，与旧行为一致）。
        final filenameBase = renderDownloadFilename(
          settings?.downloadFilenameTemplate ??
              kDefaultDownloadFilenameTemplate,
          title: song.title,
          artist: song.artist,
          album: song.album,
          quality: quality,
          platform: song.pluginId ?? '',
          pluginData: song.pluginData,
        );
        final destination = await resolveDownloadFullPath(
          directory: workDirectory,
          title: filenameBase,
          artist: '',
          album: '',
          url: source.url,
          quality: quality,
          keepSourceFilename: false,
          fileNameStyle: 'artist-title',
          overwriteExisting: false,
        );
        final savedPath = await trackDownloadProgress(
          sink: batchTaskId != null
              ? batchNotifier.progressSink(batchTaskId, index)
              : historyProgressSink(historyNotifier, historyId!),
          url: source.url,
          headers: source.headers,
          destPath: destination,
          download: () => downloadOnlineSong(
            url: source.url,
            destPath: destination,
            ekey: source.ekey,
            headersJson: jsonEncode(source.headers),
          ),
        );
        // 校验真实音质：magic bytes 检测实际格式，纠正扩展名并记录降级。
        final verified = await verifyDownloadedAudioQuality(
          savedPath: savedPath,
          selectedQuality: quality,
          durationSec: song.duration,
          songTitle: song.title,
        );
        if (verified.warning != null) downgraded.add(verified.warning!);
        // 列表歌曲的 lyricsRaw 多为空（歌词只在播放时加载），音源解析
        // 返回的歌词兜底；仍为空时走统一获取入口（本插件 getLyrics →
        // 跨插件兜底同名词取词）。QRC/KRC 密文解码为标准 LRC 再落盘。
        var lyrics = '';
        // 两个开关管的是不同产物：「下载歌词」写 .lrc 旁车文件，「写入元
        // 数据」把歌词塞进音频标签。任一开启都需要取歌词——原实现只认前
        // 一个开关，用户只开「写入元数据」时下载出来的文件没有内嵌歌词。
        final wantLyricsFile = settings?.downloadLyrics ?? true;
        final wantEmbedLyrics = options.writeMetadata;
        if (wantLyricsFile || wantEmbedLyrics) {
          final rawLyrics = song.lyricsRaw?.trim().isNotEmpty == true
              ? song.lyricsRaw!.trim()
              : source.lyrics.trim();
          if (rawLyrics.isNotEmpty) {
            lyrics = await normalizeLyricsForDownload(rawLyrics);
          }
          if (lyrics.isEmpty) {
            lyrics = await fetchLyricsForDownload(
              runtime: container.read(pluginRuntimeProvider),
              plugins: await container.read(enabledMusicPluginsProvider.future),
              pluginId: song.pluginId?.trim(),
              pluginData: song.pluginData,
              title: song.title,
              artist: song.artist,
            );
          }
        }
        final coverUrl = song.coverUrl?.trim() ?? '';
        await finalizeDownloadExtras(
          requestJson: jsonEncode({
            if (wantLyricsFile && lyrics.isNotEmpty) 'lyricsText': lyrics,
            if (wantLyricsFile && lyrics.isNotEmpty)
              'lyricsPath': p.setExtension(verified.path, '.lrc'),
            if (coverUrl.startsWith('http://') ||
                coverUrl.startsWith('https://'))
              'coverUrl': coverUrl,
            'embedCover': options.writeMetadata,
            if (options.writeMetadata)
              'metadata': {
                'filePath': verified.path,
                'title': song.title,
                'artist': song.artist,
                'album': song.album,
                if (lyrics.isNotEmpty) 'lyrics': lyrics,
              },
          }),
        );
        var finalPath = verified.path;
        if (usesSafDirectory) {
          finalPath = await AndroidStorage.copyFileToDirectory(
            directoryUri: downloadDirectory,
            sourcePath: verified.path,
            fileName: p.basename(verified.path),
            mimeType: 'audio/*',
          );
          final lrcPath = p.setExtension(verified.path, '.lrc');
          if (await File(lrcPath).exists()) {
            await AndroidStorage.copyFileToDirectory(
              directoryUri: downloadDirectory,
              sourcePath: lrcPath,
              fileName: p.basename(lrcPath),
              mimeType: 'text/plain',
            );
          }
          try {
            await File(verified.path).delete();
            if (await File(lrcPath).exists()) await File(lrcPath).delete();
          } catch (_) {}
        }
        await rememberDownloadedSongSnapshot(
          DownloadedSongSnapshot(
            path: finalPath,
            title: song.title,
            artist: song.artist,
            album: song.album,
            durationMs: song.duration * 1000,
            downloadedAt: DateTime.now().millisecondsSinceEpoch,
            sourcePath: song.path,
            quality: verified.quality,
            coverUrl: song.coverUrl,
            lyricsRaw: lyrics.isEmpty ? null : lyrics,
          ),
        );
        if (batchTaskId != null) {
          batchNotifier.updateSong(
            batchTaskId,
            index,
            status: BatchTaskSongStatus.success,
            detail: verified.warning,
            progress: 1,
          );
        } else {
          historyNotifier.complete(
            historyId!,
            savedPath: finalPath,
            actualQuality: verified.quality,
          );
        }
        success++;
      } catch (error) {
        if (error is DownloadPausedSignal) {
          // 用户在任务管理页提前结束了批量任务：停止后续歌曲。
          skipped++;
          if (batchTaskId != null) {
            batchNotifier.updateSong(
              batchTaskId,
              index,
              status: BatchTaskSongStatus.skipped,
              detail: '已取消',
            );
            break;
          }
        } else {
          failed++;
          failureReasons.add('${song.title}：$error');
          if (batchTaskId != null) {
            batchNotifier.updateSong(
              batchTaskId,
              index,
              status: BatchTaskSongStatus.failed,
              detail: error.toString(),
            );
          } else {
            historyNotifier.fail(historyId!, error.toString());
          }
        }
      }
      completed++;
      // 逐首提示只用于单项下载；批量下载仅保留开始与全部完成提示，
      // 避免连续弹窗干扰。
      if (batchTaskId == null && context.mounted) {
        final reason = failed > failedBefore
            ? '：${failureReasons.last.split('：').skip(1).join('：')}'
            : '';
        XyNotice.show(
          context,
          message:
              '${failed > failedBefore ? '歌曲《${song.title}》下载失败$reason' : '歌曲《${song.title}》下载完成'}（$completed/$total）',
          type: failed > failedBefore
              ? XyNoticeType.error
              : XyNoticeType.success,
          compact: true,
        );
      }
      index++;
    }
    // 收尾：未处理的剩余歌曲标记为跳过（提前结束或页面销毁中断），
    // 并把任务置为已完成，避免卡片停留在“进行中”。
    if (batchTaskId != null) {
      wasCancelled = batchNotifier.isCancelled(batchTaskId);
      for (var rest = index; rest < songs.length; rest++) {
        batchNotifier.updateSong(
          batchTaskId,
          rest,
          status: BatchTaskSongStatus.skipped,
          detail: wasCancelled ? '已取消' : '未完成',
        );
      }
      batchNotifier.finish(batchTaskId);
    }
    if (context.mounted) {
      final summary =
          '${wasCancelled ? '批量下载已提前结束' : '批量下载完成'}：成功 $success 首'
          '${skipped > 0 ? '，跳过 $skipped 首' : ''}'
          '${failed > 0 ? '，失败 $failed 首' : ''}'
          '${downgraded.isNotEmpty ? '，${downgraded.length} 首低于所选音质' : ''}';
      final details = <String>[
        if (failureReasons.isNotEmpty) '失败原因：${failureReasons.join('；')}',
        if (downgraded.isNotEmpty) downgraded.first,
      ].join('\n');
      XyNotice.show(
        context,
        message: details.isEmpty ? summary : '$summary\n$details',
        type: failed > 0 || downgraded.isNotEmpty
            ? XyNoticeType.warning
            : XyNoticeType.success,
        duration: details.isEmpty
            ? const Duration(milliseconds: 2600)
            : const Duration(milliseconds: 6000),
      );
    }
  } finally {
    // 异常退出时兜底收尾，避免批量任务卡片停留在“进行中”。
    if (batchTaskId != null) batchNotifier.finish(batchTaskId);
  }
}
