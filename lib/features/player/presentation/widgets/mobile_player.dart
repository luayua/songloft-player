import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/backend/run_mode_provider.dart';
import '../../../../core/theme/app_dimensions.dart';
import '../../../../core/utils/color_extraction.dart';
import '../../../../core/utils/url_helper.dart';
import '../../../settings/presentation/providers/song_cache_provider.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/models/song.dart';
import '../../../../shared/widgets/favorite_button.dart';
import '../../domain/player_state.dart';
import '../providers/player_provider.dart';
import '../queue_page.dart';
import '../providers/audio_track_provider.dart';
import 'audio_track_control.dart';
import 'lyrics_view.dart';
import 'player_backdrop.dart';
import 'lyrics_screen_awake.dart';
import 'play_controls.dart';
import 'popup_controls.dart';
import '../../../dlna/presentation/widgets/cast_button.dart';
import 'progress_bar.dart';
import 'equalizer_panel.dart';
import '../utils/full_player_route.dart';
import '../utils/player_song_actions.dart';
import 'video_player_surface.dart';
import 'video_stage.dart';
import 'vinyl_ring.dart';
import 'volume_control.dart';

/// 移动端全屏播放器
class MobilePlayer extends ConsumerStatefulWidget {
  /// 初始展示的 PageView 页（0: 封面，1: 歌词）。
  /// 「打开后自动进入歌词」会传 1 直接落在歌词页。
  final int initialPage;

  const MobilePlayer({super.key, this.initialPage = 0});

  @override
  ConsumerState<MobilePlayer> createState() => _MobilePlayerState();
}

class _MobilePlayerState extends ConsumerState<MobilePlayer>
    with SingleTickerProviderStateMixin, FullPlayerAutoExit {
  /// 竖向 PageView 控制器（一首歌曲一页，上下滑动切歌）
  late final PageController _swipeController;

  /// 每首歌页内「封面/歌词」横向 PageView 控制器
  final Map<int, PageController> _pageControllers = {};

  /// 当前竖向页索引（跟随播放队列 currentIndex）
  late int _swipePage;

  /// 当前横向子页索引（0: 封面, 1: 歌词），全局共享以保持切换状态一致
  late int _currentPage;

  /// 唱片环旋转动画控制器
  late final AnimationController _rotationController;

  /// 是否正在响应 programmatic 跳页（切歌后跟随 currentIndex），
  /// 用于抑制 onPageChanged 里因跳页触发重复切歌。
  bool _programmaticJump = false;

  @override
  void initState() {
    super.initState();
    _currentPage = widget.initialPage;
    final index = ref.read(playerStateProvider).currentIndex;
    _swipePage = index >= 0 ? index : 0;
    _swipeController = PageController(initialPage: _swipePage);
    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 28),
    );
    // Web 冷加载 /player 但无队列可恢复时，短暂等待异步恢复；仍无歌曲则退出。
    scheduleFullPlayerAutoExit();
  }

  @override
  void dispose() {
    _swipeController.dispose();
    for (final controller in _pageControllers.values) {
      controller.dispose();
    }
    _pageControllers.clear();
    _rotationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(activePlaybackStateProvider);
    final notifier = ref.read(playerStateProvider.notifier);
    final theme = Theme.of(context);
    final size = MediaQuery.sizeOf(context);

    // 播放列表被清空时，自动关闭全屏播放器并返回上一页
    ref.listen<PlayerState>(playerStateProvider, (previous, next) {
      if (previous?.hasSong == true && !next.hasSong) {
        debugPrint('[Player] MobilePlayer: playlist cleared, closing player');
        dismissFullPlayer(context, ref);
      }
      // 异步恢复出歌曲后，取消冷加载兜底退出
      if (next.hasSong) cancelFullPlayerAutoExit();
      // 控制唱片环旋转动画
      if (next.isPlaying && !_rotationController.isAnimating) {
        _rotationController.repeat();
      } else if (!next.isPlaying && _rotationController.isAnimating) {
        _rotationController.stop();
      }
      // 当前歌曲索引变化（切歌 / 恢复）时，竖向 PageView 跟随到对应页。
      // 用户滑动触发切歌后 currentIndex 会变回来，此时 _swipePage 已对齐，
      // 用 _programmaticJump 标记避免重复触发。
      if (next.currentIndex != previous?.currentIndex &&
          next.currentIndex >= 0 &&
          next.playlist.isNotEmpty) {
        _followCurrentIndex(next.currentIndex);
      }
    });

    // 初始播放状态动画（listen 只响应变化，初始状态需要手动处理）
    if (state.isPlaying && !_rotationController.isAnimating) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && state.isPlaying && !_rotationController.isAnimating) {
          _rotationController.repeat();
        }
      });
    }

    if (!state.hasSong) {
      debugPrint('[Player] MobilePlayer: no song, hiding');
      return const SizedBox.shrink();
    }

    final song = state.currentSong!;

    // 视频/MV:切到视频播放器界面(画面铺满 + 叠加控制层 + 字幕),
    // 不走下面的封面/歌词音乐布局。
    if (song.isVideo) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: VideoPlayerSurface(song: song),
      );
    }

    final playlist = state.playlist;

    return Scaffold(
      backgroundColor: theme.colorScheme.surface,
      body: PageView.builder(
        controller: _swipeController,
        scrollDirection: Axis.vertical,
        itemCount: playlist.length,
        onPageChanged: _onSwipePageChanged,
        itemBuilder: (context, index) {
          final itemSong = playlist[index];
          return _buildSongPage(
            context,
            state,
            notifier,
            theme,
            size,
            index,
            itemSong,
          );
        },
      ),
    );
  }

  /// 竖向 PageView 落定到新页时触发。
  /// 直接播放滑到的那一首（playAt），与浏览顺序一致，不受播放模式影响。
  void _onSwipePageChanged(int index) {
    if (_programmaticJump) return;
    _swipePage = index;
    final state = ref.read(playerStateProvider);
    if (index == state.currentIndex) {
      return;
    }
    if (state.playlist.isEmpty || index < 0 || index >= state.playlist.length) {
      return;
    }
    final notifier = ref.read(playerStateProvider.notifier);
    debugPrint(
      '[Player] Swipe to index $index -> ${state.playlist[index].title}',
    );
    unawaited(notifier.playAt(index));
  }

  /// 让竖向 PageView 跟随当前播放索引（切歌成功 / 恢复播放后）。
  void _followCurrentIndex(int index) {
    if (index < 0) return;
    if (_swipePage == index) {
      return;
    }
    _programmaticJump = true;
    _swipePage = index;
    if (_swipeController.hasClients) {
      _swipeController.animateToPage(
        index,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    }
    // 动画结束后解除标记，允许后续用户滑动再次触发切歌。
    Future.delayed(const Duration(milliseconds: 350), () {
      if (mounted) _programmaticJump = false;
    });
  }

  /// 构建单首歌曲的整页（封面/歌词 + 信息 + 进度 + 控制）。
  Widget _buildSongPage(
    BuildContext context,
    PlayerState state,
    PlayerNotifier notifier,
    ThemeData theme,
    Size size,
    int index,
    Song song,
  ) {
    final isCurrent = index == state.currentIndex;
    final coverUrl = song.coverUrl;
    final paletteAsync = ref.watch(coverColorsProvider(coverUrl));
    final palette = paletteAsync.value;

    // 每首歌一个独立的横向 PageController（封面 / 歌词）。
    final pageController = _pageControllers.putIfAbsent(
      index,
      () => PageController(initialPage: _currentPage),
    );

    return PlayerBackdrop(
      palette: palette,
      child: SafeArea(
        child: Column(
          children: [
            _buildTopBar(context, notifier, state),
            const SizedBox(height: 16),
            // 封面/歌词横向 PageView（页内切换，保留原 initialPage 语义）
            Expanded(
              flex: 4,
              child: Column(
                children: [
                  Expanded(
                    child: PageView(
                      controller: pageController,
                      onPageChanged: (page) {
                        setState(() {
                          _currentPage = page;
                        });
                      },
                      children: [
                        Center(
                          child: VideoStage(
                            song: song,
                            width: size.width * 0.75,
                            height: size.width * 0.75,
                            fallback: VinylRing(
                              rotationAnimation: _rotationController,
                              child: _buildCover(
                                context,
                                coverUrl,
                                size.width * 0.75,
                                palette: palette,
                              ),
                            ),
                          ),
                        ),
                        // 仅当前歌曲显示实时歌词；非当前页显示静态歌词视图。
                        LyricsScreenAwake(
                          visible: _currentPage == 1 && isCurrent,
                          child: LyricsView(
                            currentPosition: state.currentTime,
                            onSeek: notifier.seek,
                            song: song,
                            editable: true,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  _buildPageIndicator(theme),
                ],
              ),
            ),
            const SizedBox(height: 12),
            // 歌曲信息
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
              child: Column(
                children: [
                  Text(
                    song.title,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    song.artist ??
                        AppLocalizations.of(context).playerUnknownArtist,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            // 进度条
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
              child: PlayerProgressBar(
                position: isCurrent ? state.currentTime : Duration.zero,
                duration:
                    isCurrent
                        ? state.duration
                        : Duration(
                          milliseconds: (song.duration * 1000).toInt(),
                        ),
                onSeek: notifier.seek,
              ),
            ),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
              child: PlayControls(
                isPlaying: state.isPlaying && isCurrent,
                hasPrev: state.hasPrev,
                hasNext: state.hasNext,
                isBuffering: state.showBufferingIndicator && isCurrent,
                onPlay: notifier.togglePlay,
                onPause: notifier.togglePlay,
                onPrev: notifier.playPrev,
                onNext: notifier.playNext,
                onSeekBy: notifier.seekBy,
                canSeek: state.canSeek,
                size: 76,
                showGlow: true,
                useRoundedRect: true,
              ),
            ),
            const SizedBox(height: 20),
            _buildToolBar(context, state, notifier),
            const SizedBox(height: AppSpacing.md),
          ],
        ),
      ),
    );
  }

  /// 构建页面指示器（小圆点）
  Widget _buildPageIndicator(ThemeData theme) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(2, (index) {
        final isActive = index == _currentPage;
        return Container(
          width: isActive ? 8 : 6,
          height: isActive ? 8 : 6,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color:
                isActive
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurface.withValues(alpha: 0.3),
          ),
        );
      }),
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    PlayerNotifier notifier,
    PlayerState state,
  ) {
    final song = state.currentSong;
    final topBarColor = Theme.of(context).colorScheme.onSurface;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // 返回按钮
          IconButton(
            onPressed: () => dismissFullPlayer(context, ref),
            icon: const Icon(Icons.keyboard_arrow_down_rounded),
            iconSize: 32,
            color: topBarColor,
            tooltip: AppLocalizations.of(context).playerCollapse,
          ),
          // 歌曲信息（专辑名）
          if (song?.album != null && song!.album!.isNotEmpty)
            Expanded(
              child: Text(
                song.album!,
                style: TextStyle(
                  color: topBarColor.withValues(alpha: 0.9),
                  fontSize: 14,
                ),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            )
          else
            const Spacer(),
          // 更多操作
          PopupMenuButton<String>(
            icon: Icon(
              Icons.more_horiz_rounded,
              color:
                  state.sleepTimer != null
                      ? Theme.of(context).colorScheme.primary
                      : topBarColor,
            ),
            onSelected: (value) {
              switch (value) {
                case 'equalizer':
                  showEqualizerSheet(context);
                case 'audio_track':
                  showAudioTrackSheet(context, ref);
                case 'sleep_timer':
                  SleepTimerSheet.show(
                    context,
                    status: state.sleepTimer,
                    isLive: state.currentSong?.isLive ?? false,
                    onSetDuration: notifier.setSleepTimerByDuration,
                    onSetAfterSongs: notifier.setSleepTimerAfterSongs,
                    onCancel: notifier.cancelSleepTimer,
                  );
                case 'cache_song':
                  final song = state.currentSong;
                  if (song == null) break;
                  if (ref.read(songCacheProvider.notifier).isCached(song.id)) {
                    removeSongFromDevice(context, ref, song);
                  } else {
                    cacheSongToDevice(context, ref, song);
                  }
                case 'song_info':
                  final song = state.currentSong;
                  if (song != null) {
                    showSongInfoDialog(
                      context,
                      ref,
                      song,
                      playbackSource: state.playbackSource,
                    );
                  }
                case 'delete':
                  deleteCurrentSongFromPlayer(context, ref);
              }
            },
            itemBuilder: (context) {
              final colorScheme = Theme.of(context).colorScheme;
              final hasTimer = state.sleepTimer != null;
              final song = state.currentSong;
              // watch 修订号：缓存增删后菜单文案（缓存/从缓存删除）即时切换。
              ref.watch(songCacheProvider);
              final runMode = ref.watch(runModeProvider);
              final canCache =
                  song != null && canCacheLocally(song, runMode: runMode);
              final isCached =
                  song != null &&
                  ref.read(songCacheProvider.notifier).isCached(song.id);
              return [
                // 均衡器依赖 libmpv，Web 无 libmpv 不生效，故 Web 隐藏
                if (!kIsWeb)
                  PopupMenuItem(
                    value: 'equalizer',
                    child: ListTile(
                      leading: const Icon(Icons.equalizer_rounded),
                      title: Text(AppLocalizations.of(context).playerEqualizer),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                // 音轨切换：多音轨时才显示（与均衡器同为次要功能，统一收进菜单）
                if (ref.read(audioTrackProvider).hasMultiple)
                  PopupMenuItem(
                    value: 'audio_track',
                    child: ListTile(
                      leading: const Icon(Icons.multitrack_audio_rounded),
                      title: Text(
                        AppLocalizations.of(context).playerAudioTrack,
                      ),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                PopupMenuItem(
                  value: 'sleep_timer',
                  child: ListTile(
                    leading: Icon(
                      Icons.bedtime_outlined,
                      color: hasTimer ? colorScheme.primary : null,
                    ),
                    title: Text(
                      hasTimer
                          ? AppLocalizations.of(context).playerSleepTimerOn
                          : AppLocalizations.of(context).playerSleepTimer,
                    ),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                if (song != null)
                  PopupMenuItem(
                    value: 'song_info',
                    child: ListTile(
                      leading: const Icon(Icons.info_outline_rounded),
                      title: Text(AppLocalizations.of(context).songCacheInfo),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                if (canCache)
                  PopupMenuItem(
                    value: 'cache_song',
                    child: ListTile(
                      leading: Icon(
                        isCached
                            ? Icons.download_done_rounded
                            : Icons.download_for_offline_outlined,
                      ),
                      title: Text(
                        isCached
                            ? AppLocalizations.of(context).songCacheRemove
                            : AppLocalizations.of(context).songCacheCacheSong,
                      ),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: 'delete',
                  child: ListTile(
                    leading: Icon(
                      Icons.delete_outline,
                      color: colorScheme.error,
                    ),
                    title: Text(
                      AppLocalizations.of(context).playerDeleteCurrentSong,
                      style: TextStyle(color: colorScheme.error),
                    ),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ];
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCover(
    BuildContext context,
    String? coverUrl,
    double size, {
    CoverPalette? palette,
  }) {
    final theme = Theme.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decodeWidth = (size * dpr).clamp(64.0, 1024.0).round();

    final glowColor = palette?.vibrantColor ?? palette?.dominantColor;

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: AppRadius.xlAll,
        color: theme.colorScheme.surfaceContainerHighest,
        boxShadow:
            glowColor != null
                ? AppEffects.primaryGlow(glowColor)
                : AppEffects.softGlow(theme.colorScheme.onSurface),
      ),
      clipBehavior: Clip.antiAlias,
      child:
          coverUrl != null
              ? ExcludeSemantics(
                child: Image.network(
                  UrlHelper.buildCoverUrl(coverUrl, width: decodeWidth),
                  fit: BoxFit.cover,
                  cacheWidth: decodeWidth,
                  errorBuilder: (_, _, _) => _buildPlaceholder(theme, size),
                ),
              )
              : _buildPlaceholder(theme, size),
    );
  }

  Widget _buildPlaceholder(ThemeData theme, double size) {
    return Icon(
      Icons.music_note_rounded,
      size: size * 0.4,
      color: theme.colorScheme.onSurfaceVariant,
    );
  }

  Widget _buildToolBar(
    BuildContext context,
    PlayerState state,
    PlayerNotifier notifier,
  ) {
    final song = state.currentSong!;
    final tools = <Widget>[
      PopupPlayModeControl(
        playMode: state.playMode,
        onPlayModeChanged: notifier.setPlayMode,
      ),
      if (!kIsWeb) const CastButton(iconSize: 20),
      PopupVolumeControl(
        volume: state.volume,
        onVolumeChanged: notifier.setVolume,
      ),
      PopupSpeedControl(speed: state.speed, onSpeedChanged: notifier.setSpeed),
      IconButton(
        onPressed: () => QueueBottomSheet.show(context),
        icon: const Icon(Icons.queue_music_rounded, size: 20),
        tooltip: AppLocalizations.of(context).playerQueueTitle,
      ),
      FavoriteButton(songId: song.id, songType: song.type, size: 24),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      child: Row(
        children: [
          for (final tool in tools) Expanded(child: Center(child: tool)),
        ],
      ),
    );
  }
}
