import 'dart:async';
import 'dart:io' show Platform;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/audio/stream_models.dart';
import '../../features/innertube/innertube_api.dart';
import '../../features/player/playback_service.dart';
import '../../features/player/player_state.dart';

/// The music video is a separate, strictly silent renderer. It never opens
/// an audio endpoint, changes audio filters, or replaces the music stream.
Future<void> showMusicVideoDialog(
  BuildContext context,
  PlayableTrack track,
) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _MusicVideoDialog(track: track),
  );
}

/// Keep a single native video texture for the lifetime of the app. The
/// existing animated artwork renderer documents a Windows texture teardown
/// crash; reuse and serialize rather than repeatedly destroying textures.
final _musicVideoSessionProvider = Provider<_MusicVideoSession>((ref) {
  final session = _MusicVideoSession();
  ref.onDispose(() => unawaited(session.dispose()));
  return session;
});

class _MusicVideoSession {
  Player? _player;
  VideoController? _controller;
  Future<void> _tail = Future<void>.value();
  int _lease = 0;
  bool _disposed = false;

  int acquire() => ++_lease;

  bool owns(int lease) => !_disposed && _lease == lease;

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _tail.then((_) => task());
    // An error in one video must not poison future opens or cleanup.
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> _ensurePlayer() async {
    if (_player != null && _controller != null) return;
    MediaKit.ensureInitialized();
    final player = _player ??= Player(
      configuration: const PlayerConfiguration(
        muted: true,
        title: 'LastWave Music Video',
        bufferSize: 8 * 1024 * 1024,
      ),
    );
    // Fail closed: if the video cannot be made silent, do not open it.
    final dynamic native = player.platform;
    await native.setProperty('ao', 'null');
    await native.setProperty('aid', 'no');
    await player.setVolume(0);
    _controller ??= VideoController(
      player,
      configuration: VideoControllerConfiguration(
        width: 1280,
        height: 720,
        enableHardwareAcceleration: false,
        hwdec: Platform.isWindows ? 'd3d11va-copy' : 'no',
      ),
    );
    await _controller!.platform.future.timeout(const Duration(seconds: 10));
  }

  VideoController? get controller => _controller;
  Stream<String>? get errors => _player?.stream.error;

  Future<void> open(int lease, MusicVideoStream video) => _enqueue(() async {
    if (!owns(lease)) return;
    await _ensurePlayer();
    if (!owns(lease)) return;
    final player = _player!;
    await player.open(
      Media(video.url, httpHeaders: video.requestHeaders),
      play: false,
    );
    if (!owns(lease)) await player.stop();
  });

  Future<void> sync(
    int lease,
    PlayerSnapshot audio,
    {required bool forceSeek, required int offsetMs}
  ) => _enqueue(() async {
    final video = _player;
    if (!owns(lease) || video == null) return;
    final wanted = audio.position + Duration(milliseconds: offsetMs);
    final target = wanted.isNegative ? Duration.zero : wanted;
    final duration = video.state.duration;
    // Do not loop or replay after the video ends. Audio remains the master.
    if (duration > Duration.zero && target >= duration) {
      if (video.state.playing) await video.pause();
      return;
    }
    final shouldPlay = audio.isPlaying && !audio.isBuffering;
    if (!shouldPlay && video.state.playing) await video.pause();
    if (video.state.rate != audio.speed) await video.setRate(audio.speed);
    final drift = (video.state.position - target).inMilliseconds.abs();
    if (forceSeek || (drift > 750 && !video.state.buffering)) {
      await video.seek(target);
    }
    if (!owns(lease)) return;
    if (shouldPlay && !video.state.playing) await video.play();
  });

  Future<void> release(int lease) {
    if (!owns(lease)) return Future<void>.value();
    ++_lease;
    return _enqueue(() async {
      await _player?.stop();
    });
  }

  Future<void> dispose() {
    _disposed = true;
    ++_lease;
    return _enqueue(() async {
      await _player?.dispose();
      _player = null;
      _controller = null;
    });
  }
}

class _MusicVideoDialog extends ConsumerStatefulWidget {
  final PlayableTrack track;
  const _MusicVideoDialog({required this.track});

  @override
  ConsumerState<_MusicVideoDialog> createState() => _MusicVideoDialogState();
}

class _MusicVideoDialogState extends ConsumerState<_MusicVideoDialog> {
  late final _MusicVideoSession _session;
  late final int _lease;
  Timer? _timer;
  StreamSubscription<String>? _errors;
  bool _ready = false;
  bool _syncing = false;
  bool _forceSeek = true;
  String? _message;
  String _quality = '';
  int _offsetMs = 0;

  @override
  void initState() {
    super.initState();
    _session = ref.read(_musicVideoSessionProvider);
    _lease = _session.acquire();
    unawaited(_load());
  }

  bool _sameTrack(PlayerSnapshot snapshot) =>
      snapshot.current?.mediaId == widget.track.mediaId;

  Future<void> _load() async {
    try {
      final options = await ref.read(innerTubeProvider)
          .resolveMusicVideo(widget.track.videoId)
          .timeout(const Duration(seconds: 45));
      if (!mounted || !_session.owns(_lease)) return;
      if (!_sameTrack(ref.read(playbackServiceProvider))) {
        _fail('The track changed. Open the video for the current song.');
        return;
      }
      if (options.isEmpty) {
        _fail('No playable video is available for this track.');
        return;
      }
      // The software video surface is 720p. Avoid needlessly requesting 4K.
      final selected = options.firstWhere(
        (option) => option.height <= 720,
        orElse: () => options.last,
      );
      await _session.open(_lease, selected);
      if (!mounted || !_session.owns(_lease)) return;
      _errors = _session.errors?.listen((_) {
        if (mounted && _session.owns(_lease)) {
          _fail('The video could not be played. Your audio is unchanged.');
        }
      });
      setState(() {
        _ready = true;
        _quality = selected.label;
      });
      await _sync();
      if (mounted && _ready) {
        _timer = Timer.periodic(const Duration(milliseconds: 350), (_) {
          unawaited(_sync());
        });
      }
    } catch (_) {
      if (mounted) _fail('Video unavailable. Your audio is unchanged.');
    }
  }

  void _fail(String message) {
    if (!mounted || _message != null) return;
    _timer?.cancel();
    unawaited(_session.release(_lease).catchError((Object _) {}));
    setState(() {
      _ready = false;
      _message = message;
    });
  }

  Future<void> _sync() async {
    if (!mounted || !_ready || _syncing) return;
    final snapshot = ref.read(playbackServiceProvider);
    if (!_sameTrack(snapshot)) {
      _fail('The track changed. Open the video for the current song.');
      return;
    }
    _syncing = true;
    final force = _forceSeek;
    _forceSeek = false;
    try {
      await _session.sync(
        _lease,
        snapshot,
        forceSeek: force,
        offsetMs: _offsetMs,
      );
    } catch (_) {
      if (mounted) _fail('Video sync failed. Your audio is unchanged.');
    } finally {
      _syncing = false;
    }
  }

  void _adjustOffset(int delta) {
    setState(() {
      _offsetMs = (_offsetMs + delta).clamp(-30000, 30000).toInt();
      _forceSeek = true;
    });
    unawaited(_sync());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _errors?.cancel();
    unawaited(_session.release(_lease).catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _session.controller;
    final audio = ref.watch(playbackServiceProvider.select(
      (snapshot) => snapshot.isPlaying,
    ));
    final stillCurrent = ref.watch(playbackServiceProvider.select(
      (snapshot) => _sameTrack(snapshot),
    ));
    final width = (MediaQuery.sizeOf(context).width - 100)
        .clamp(240.0, 780.0).toDouble();
    return ContentDialog(
      constraints: BoxConstraints(maxWidth: width + 48),
      title: Text('Music video · ${widget.track.title}',
        maxLines: 1, overflow: TextOverflow.ellipsis),
      content: SizedBox(
        width: width,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: ColoredBox(
                color: const Color(0xFF000000),
                child: _ready && controller != null && stillCurrent
                    ? ColorFiltered(
                        // SW pixel-buffer textures may carry zero alpha.
                        colorFilter: const ColorFilter.matrix(<double>[
                          1, 0, 0, 0, 0,
                          0, 1, 0, 0, 0,
                          0, 0, 1, 0, 0,
                          0, 0, 0, 0, 255,
                        ]),
                        child: Video(
                          controller: controller,
                          controls: NoVideoControls,
                          fit: BoxFit.contain,
                          fill: const Color(0xFF000000),
                          filterQuality: FilterQuality.low,
                          wakelock: false,
                          pauseUponEnteringBackgroundMode: false,
                          resumeUponEnteringForegroundMode: false,
                        ),
                      )
                    : Center(
                        child: _message == null && stillCurrent
                            ? const ProgressRing()
                            : Padding(
                                padding: const EdgeInsets.all(16),
                                child: Text(
                                  _message ?? 'The track changed.',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(color: Color(0xFFFFFFFF)),
                                ),
                              ),
                      ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _quality.isEmpty
                  ? 'Original audio continues independently.'
                  : '$_quality · Original audio continues independently.',
            ),
            if (_ready && stillCurrent) ...[
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 4,
                children: [
                  Button(
                    onPressed: () => _adjustOffset(-250),
                    child: const Text('−0.25 s'),
                  ),
                  Text('Video offset: ${(_offsetMs / 1000).toStringAsFixed(2)} s'),
                  Button(
                    onPressed: () => _adjustOffset(250),
                    child: const Text('+0.25 s'),
                  ),
                  Button(
                    onPressed: () => _adjustOffset(-_offsetMs),
                    child: const Text('Reset'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (stillCurrent)
          Button(
            onPressed: () async {
              final playback = ref.read(playbackServiceProvider.notifier);
              if (audio) {
                await playback.pause();
              } else {
                await playback.play();
              }
            },
            child: Text(audio ? 'Pause music' : 'Play music'),
          ),
        Button(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close video'),
        ),
      ],
    );
  }
}
