import 'dart:async';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_soloud/flutter_soloud.dart';
import 'package:http/http.dart' as http;
import 'package:rxdart/rxdart.dart';
import '../models/player_state.dart';
import '../utils/logger.dart';

class _UserAgentClient extends http.BaseClient {
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (!kIsWeb) {
      request.headers['User-Agent'] =
          'MyStreamPodcastPlayer/1.0.0 (https://github.com/rstamand007/my_stream)';
    }
    return _inner.send(request);
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}

/// An [AudioHandler] that uses [SoLoud] to play audio.
/// This class bridges the Flutter app with the OS media notification and
/// lock-screen controls.
class MyStreamAudioHandler extends BaseAudioHandler {
  static const int _pullChunkSizeBytes = 128 * 1024; // 128 KB per HTTP Range request
  static const int _pullBufferSizeBytes = 5 * 1024 * 1024; // ~14s stereo f32 circular buffer
  static const double _pullBufferTriggerPosition = 0.75;
  static const int _pushMaxBufferSizeBytes = 200 * 1024 * 1024; // 200 MB cap
  static const double _pushBufferingTimeNeedsSeconds = 2.0;
  static const Duration _headTimeout = Duration(seconds: 5);

  final SoLoud _soloud = SoLoud.instance;
  final _UserAgentClient _httpClient = _UserAgentClient();

  AudioSource? _currentSource;
  SoundHandle? _currentHandle;
  StreamSubscription<StreamSoundEvent>? _soundEventSub;
  StreamSubscription<List<int>>? _pushStreamSub;
  Timer? _positionTimer;
  Timer? _duckTimer;
  Future<void>? _initFuture;

  int _loadGeneration = 0;
  bool _currentSourceIsPull = false;
  final Set<int> _pendingPullOffsets = <int>{};

  bool _isPlaying = false;
  ProcessingState _processingState = ProcessingState.idle;
  Duration _position = Duration.zero;
  Duration? _duration;
  double _speed = 1.0;
  double _volume = 1.0;
  bool _playInterrupted = false;

  final BehaviorSubject<Duration> _positionController =
      BehaviorSubject<Duration>.seeded(Duration.zero);
  final BehaviorSubject<Duration?> _durationController =
      BehaviorSubject<Duration?>.seeded(null);
  final BehaviorSubject<PlayerState> _playerStateController =
      BehaviorSubject<PlayerState>.seeded(
        const PlayerState(false, ProcessingState.idle),
      );
  final BehaviorSubject<double> _speedController =
      BehaviorSubject<double>.seeded(1.0);

  Stream<Duration> get positionStream => _positionController.stream;
  Stream<Duration?> get durationStream => _durationController.stream;
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;
  Stream<double> get speedStream => _speedController.stream;

  bool get isPlaying => _isPlaying;
  Duration get position => _position;
  Duration? get duration => _duration;
  double get speed => _speed;
  ProcessingState get processingState => _processingState;

  MyStreamAudioHandler() {
    logger.d('MyStreamAudioHandler constructor called');
    _initFuture = _init();
  }

  Future<void> _ensureInitialized() async {
    if (_soloud.isInitialized) return;
    _initFuture ??= _init();
    await _initFuture;
    if (!_soloud.isInitialized) {
      await _soloud.init(automaticCleanup: true);
    }
  }

  Future<void> _init() async {
    try {
      logger.d('MyStreamAudioHandler._init() starting');

      // Initialize SoLoud if needed
      if (!_soloud.isInitialized) {
        await _soloud.init(automaticCleanup: true);
        logger.d('SoLoud initialized');
      }

      // Configure audio session for speech/podcast playback with ducking (mobile/desktop)
      if (!kIsWeb) {
        final session = await AudioSession.instance;
        await session.configure(
          const AudioSessionConfiguration(
            avAudioSessionCategory: AVAudioSessionCategory.playback,
            avAudioSessionMode: AVAudioSessionMode.spokenAudio,
            androidAudioAttributes: AndroidAudioAttributes(
              contentType: AndroidAudioContentType.speech,
              flags: AndroidAudioFlags.none,
              usage: AndroidAudioUsage.media,
            ),
            androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
            androidWillPauseWhenDucked: false,
          ),
        );
        logger.d('AudioSession configured for speech playback with ducking');

        // Listen to audio focus and system interruptions
        session.interruptionEventStream.listen((event) async {
          logger.d(
            'Audio session interruption event: begin=${event.begin}, type=${event.type}',
          );
          if (event.begin) {
            switch (event.type) {
              case AudioInterruptionType.duck:
                _duckTimer?.cancel();
                await setVolume(0.2);
                _duckTimer = Timer(const Duration(seconds: 4), () {
                  if (_volume < 1.0) {
                    setVolume(1.0);
                  }
                });
                break;
              case AudioInterruptionType.pause:
                if (_isPlaying) {
                  logger.d('Player is playing, pausing due to interruption');
                  _playInterrupted = true;
                  await pause();
                }
                break;
              case AudioInterruptionType.unknown:
                if (_isPlaying) {
                  logger.d('Player is playing, pausing due to focus loss');
                  _playInterrupted = false;
                  await pause();
                }
                break;
            }
          } else {
            switch (event.type) {
              case AudioInterruptionType.duck:
                _duckTimer?.cancel();
                await setVolume(1.0);
                break;
              case AudioInterruptionType.pause:
                if (_playInterrupted) {
                  logger.d('Resuming playback after interruption ended');
                  _playInterrupted = false;
                  await play();
                }
                break;
              case AudioInterruptionType.unknown:
                _playInterrupted = false;
                break;
            }
          }
        });

        // Handle headphone unplugged (Becoming noisy)
        session.becomingNoisyEventStream.listen((_) async {
          logger.d(
            'Audio becoming noisy (headphones unplugged), pausing playback',
          );
          await pause();
        });
      }

      _updatePlaybackState();
      logger.d('MyStreamAudioHandler._init() completed');
    } catch (e, st) {
      logger.e(
        'ERROR in MyStreamAudioHandler._init()',
        error: e,
        stackTrace: st,
      );
    }
  }

  Future<void> loadSource(
    String urlOrPath, {
    Duration? startPosition,
    Duration? initialDuration,
  }) async {
    final stopwatch = Stopwatch()..start();
    await _cleanupCurrentSource();
    final generation = _loadGeneration;

    _setProcessingState(ProcessingState.loading);
    _position = startPosition ?? Duration.zero;
    _positionController.add(_position);
    _duration = initialDuration;
    _durationController.add(initialDuration);

    try {
      await _ensureInitialized();
      if (generation != _loadGeneration) return;

      if (urlOrPath.startsWith('http://') || urlOrPath.startsWith('https://')) {
        await _loadRemoteSource(
          generation: generation,
          url: urlOrPath,
          startPosition: startPosition,
          stopwatch: stopwatch,
        );
      } else {
        await _loadLocalSource(
          generation: generation,
          path: urlOrPath,
          startPosition: startPosition,
          stopwatch: stopwatch,
        );
      }
    } catch (e, st) {
      if (generation != _loadGeneration) return;
      logger.e(
        'Error loading audio source in SoLoud',
        error: e,
        stackTrace: st,
      );
      _setProcessingState(ProcessingState.idle);
      rethrow;
    }
  }

  Future<void> _loadLocalSource({
    required int generation,
    required String path,
    required Duration? startPosition,
    required Stopwatch stopwatch,
  }) async {
    final AudioSource source;
    if (kIsWeb) {
      source = await _soloud.loadAsset(path, mode: LoadMode.memory);
    } else {
      source = await _soloud.loadFile(path, mode: LoadMode.disk);
    }
    if (generation != _loadGeneration) {
      await _safeDisposeSource(source);
      return;
    }

    _attachSource(
      source: source,
      generation: generation,
      isPull: false,
      startPosition: startPosition,
      totalDuration: _soloud.getLength(source),
    );
    _setProcessingState(ProcessingState.ready);
    logger.d('Loaded local source in ${stopwatch.elapsedMilliseconds}ms');
  }

  Future<void> _loadRemoteSource({
    required int generation,
    required String url,
    required Duration? startPosition,
    required Stopwatch stopwatch,
  }) async {
    // M4A/MP4 containers are not supported by SoLoud chunk-streaming APIs.
    if (_isMp4ContainerUrlOrType(url, null)) {
      logger.d('Detected MP4/M4A URL, falling back to loadUrl()');
      await _loadWithLoadUrl(
        generation: generation,
        url: url,
        startPosition: startPosition,
        stopwatch: stopwatch,
      );
      return;
    }

    String resolvedUrl = url;
    int totalBytes = 0;
    bool acceptsRanges = false;
    String? contentType;

    try {
      final headResponse = await _httpClient
          .head(Uri.parse(url))
          .timeout(_headTimeout);
      if (generation != _loadGeneration) return;

      if (headResponse.statusCode >= 200 && headResponse.statusCode < 300) {
        resolvedUrl = headResponse.request?.url.toString() ?? url;
        contentType = headResponse.headers['content-type'];
        acceptsRanges =
            headResponse.headers['accept-ranges']?.toLowerCase() == 'bytes';
        totalBytes =
            int.tryParse(headResponse.headers['content-length'] ?? '') ?? 0;
        logger.d(
          'HEAD ${headResponse.statusCode} in ${stopwatch.elapsedMilliseconds}ms '
          '(bytes=$totalBytes, ranges=$acceptsRanges, type=$contentType)',
        );
      } else {
        logger.d('HEAD returned ${headResponse.statusCode}; using push stream');
      }
    } catch (e) {
      if (generation != _loadGeneration) return;
      logger.d('HEAD failed ($e); falling back to push stream');
    }

    if (_isMp4ContainerUrlOrType(resolvedUrl, contentType)) {
      logger.d('Detected MP4/M4A content type, falling back to loadUrl()');
      await _loadWithLoadUrl(
        generation: generation,
        url: resolvedUrl,
        startPosition: startPosition,
        stopwatch: stopwatch,
      );
      return;
    }

    if (acceptsRanges && totalBytes > 0) {
      try {
        await _loadWithPullStream(
          generation: generation,
          url: resolvedUrl,
          totalBytes: totalBytes,
          startPosition: startPosition,
          stopwatch: stopwatch,
        );
        return;
      } catch (e) {
        if (generation != _loadGeneration) return;
        logger.w(
          'Pull buffer stream failed ($e); falling back to push stream',
        );
      }
    }

    await _loadWithPushStream(
      generation: generation,
      url: resolvedUrl,
      startPosition: startPosition,
      stopwatch: stopwatch,
    );
  }

  Future<void> _loadWithPullStream({
    required int generation,
    required String url,
    required int totalBytes,
    required Duration? startPosition,
    required Stopwatch stopwatch,
  }) async {
    _pendingPullOffsets.clear();
    final durationReady = Completer<void>();
    late final AudioSource source;

    source = _soloud.setPullBufferStream(
      bufferSizeBytes: _pullBufferSizeBytes,
      bufferTriggerPosition: _pullBufferTriggerPosition,
      audioSizeBytes: totalBytes,
      format: BufferType.auto,
      onBuffering: (isBuffering, handle, time) {
        if (generation != _loadGeneration) return;
        if (_processingState == ProcessingState.completed ||
            _processingState == ProcessingState.idle) {
          return;
        }
        _setProcessingState(
          isBuffering ? ProcessingState.buffering : ProcessingState.ready,
        );
      },
      onAudioDuration: (seconds) {
        if (generation != _loadGeneration) return;
        if (seconds > 0) {
          final dur = Duration(milliseconds: (seconds * 1000).round());
          _duration = dur;
          _durationController.add(dur);
        }
        if (!durationReady.isCompleted) {
          durationReady.complete();
        }
      },
      onMoreDataIsNeeded: (offset) {
        if (generation != _loadGeneration) return;
        unawaited(
          _fetchPullChunk(
            generation: generation,
            source: source,
            url: url,
            offset: offset,
            totalBytes: totalBytes,
          ),
        );
      },
    );

    _attachSource(
      source: source,
      generation: generation,
      isPull: true,
      startPosition: null,
      totalDuration: _duration,
    );
    _setProcessingState(ProcessingState.buffering);

    if (startPosition != null && startPosition > Duration.zero) {
      // Wait briefly for initial header/duration parsing so seek maps to byte offset.
      await durationReady.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () {},
      );
      if (generation != _loadGeneration) return;
      final handle = _currentHandle;
      if (handle != null && _soloud.getIsValidVoiceHandle(handle)) {
        _pendingPullOffsets.clear();
        _soloud.seek(handle, startPosition);
        _position = startPosition;
        _positionController.add(startPosition);
      }
    }

    logger.d(
      'Pull buffer stream initialized in ${stopwatch.elapsedMilliseconds}ms',
    );
  }

  Future<void> _fetchPullChunk({
    required int generation,
    required AudioSource source,
    required String url,
    required int offset,
    required int totalBytes,
  }) async {
    if (generation != _loadGeneration) return;
    if (offset < 0 || offset >= totalBytes) return;
    if (!_pendingPullOffsets.add(offset)) return;

    try {
      final end = (offset + _pullChunkSizeBytes - 1).clamp(0, totalBytes - 1);
      final request = http.Request('GET', Uri.parse(url))
        ..headers['Range'] = 'bytes=$offset-$end';
      final response = await _httpClient.send(request);

      if (generation != _loadGeneration) return;
      if (response.statusCode != 206 && response.statusCode != 200) {
        logger.w(
          'Pull stream range request failed with HTTP ${response.statusCode} '
          'for bytes=$offset-$end',
        );
        return;
      }

      if (response.statusCode == 200 &&
          (response.contentLength ?? 0) > _pullChunkSizeBytes * 2) {
        logger.w(
          'Server ignored Range header (HTTP 200, length=${response.contentLength}); '
          'skipping oversized pull chunk',
        );
        return;
      }

      final bytes = await response.stream.toBytes();
      if (generation != _loadGeneration || bytes.isEmpty) return;

      try {
        _soloud.addPullBufferDataStream(source, bytes, offset: offset);
      } catch (e) {
        logger.w('Error feeding pull buffer stream at offset $offset: $e');
      }
    } catch (e) {
      if (generation == _loadGeneration) {
        logger.w('Pull stream chunk fetch failed at offset $offset: $e');
      }
    } finally {
      if (generation == _loadGeneration) {
        _pendingPullOffsets.remove(offset);
      }
    }
  }

  Future<void> _loadWithPushStream({
    required int generation,
    required String url,
    required Duration? startPosition,
    required Stopwatch stopwatch,
  }) async {
    final request = http.Request('GET', Uri.parse(url));
    final streamedResponse = await _httpClient.send(request);
    if (generation != _loadGeneration) {
      return;
    }

    if (streamedResponse.statusCode < 200 ||
        streamedResponse.statusCode >= 300) {
      throw SoLoudNetworkStatusCodeException(
        streamedResponse.statusCode,
        'Failed to stream episode from URL: $url',
      );
    }

    final resolvedUrl = streamedResponse.request?.url.toString() ?? url;
    final contentType = streamedResponse.headers['content-type'];
    if (_isMp4ContainerUrlOrType(resolvedUrl, contentType)) {
      logger.d('GET returned MP4/M4A content type, falling back to loadUrl()');
      unawaited(streamedResponse.stream.drain<void>().catchError((_) {}));
      await _loadWithLoadUrl(
        generation: generation,
        url: resolvedUrl,
        startPosition: startPosition,
        stopwatch: stopwatch,
      );
      return;
    }

    final source = _soloud.setBufferStream(
      maxBufferSizeBytes: _pushMaxBufferSizeBytes,
      bufferingType: BufferingType.preserved,
      bufferingTimeNeeds: _pushBufferingTimeNeedsSeconds,
      format: BufferType.auto,
      onBuffering: (isBuffering, handle, time) {
        if (generation != _loadGeneration) return;
        if (_processingState == ProcessingState.completed ||
            _processingState == ProcessingState.idle) {
          return;
        }
        _setProcessingState(
          isBuffering ? ProcessingState.buffering : ProcessingState.ready,
        );
      },
    );

    _attachSource(
      source: source,
      generation: generation,
      isPull: false,
      startPosition: startPosition,
      totalDuration: _duration,
    );
    _setProcessingState(ProcessingState.buffering);

    bool streamEnded = false;
    _pushStreamSub = streamedResponse.stream.listen(
      (chunk) {
        if (generation != _loadGeneration || streamEnded || chunk.isEmpty) {
          return;
        }
        try {
          _soloud.addAudioDataStream(source, Uint8List.fromList(chunk));
        } on SoLoudStreamEndedAlreadyCppException catch (e) {
          logger.w('Push stream buffer reached max capacity: $e');
          streamEnded = true;
          unawaited(_pushStreamSub?.cancel());
          _pushStreamSub = null;
        } catch (e) {
          logger.w('Error feeding push buffer stream: $e');
          streamEnded = true;
          unawaited(_pushStreamSub?.cancel());
          _pushStreamSub = null;
        }
      },
      onError: (Object error) {
        if (generation != _loadGeneration) return;
        logger.e('Push stream HTTP error', error: error);
        if (!streamEnded) {
          streamEnded = true;
          try {
            _soloud.setDataIsEnded(source);
          } catch (_) {}
        }
      },
      onDone: () {
        if (generation != _loadGeneration) return;
        if (!streamEnded) {
          streamEnded = true;
          try {
            _soloud.setDataIsEnded(source);
          } catch (e) {
            logger.w('Error marking push stream ended: $e');
          }
        }
      },
      cancelOnError: true,
    );

    logger.d(
      'Push buffer stream started in ${stopwatch.elapsedMilliseconds}ms',
    );
  }

  Future<void> _loadWithLoadUrl({
    required int generation,
    required String url,
    required Duration? startPosition,
    required Stopwatch stopwatch,
  }) async {
    final source = await _soloud.loadUrl(
      url,
      mode: LoadMode.disk,
      httpClient: _httpClient,
    );
    if (generation != _loadGeneration) {
      await _safeDisposeSource(source);
      return;
    }

    _attachSource(
      source: source,
      generation: generation,
      isPull: false,
      startPosition: startPosition,
      totalDuration: _soloud.getLength(source),
    );
    _setProcessingState(ProcessingState.ready);
    logger.d('Loaded URL via loadUrl() in ${stopwatch.elapsedMilliseconds}ms');
  }

  void _attachSource({
    required AudioSource source,
    required int generation,
    required bool isPull,
    required Duration? startPosition,
    required Duration? totalDuration,
  }) {
    _currentSource = source;
    _currentSourceIsPull = isPull;

    if (totalDuration != null && totalDuration > Duration.zero) {
      _duration = totalDuration;
      _durationController.add(totalDuration);
    }

    final handle = _soloud.play(
      source,
      volume: _volume,
      scale: _speed,
      paused: true,
    );
    _currentHandle = handle;

    if (startPosition != null && startPosition > Duration.zero) {
      _soloud.seek(handle, startPosition);
    }

    _soundEventSub?.cancel();
    _soundEventSub = source.soundEvents.listen((event) {
      if (generation != _loadGeneration) return;
      if (event.event == SoundEventType.handleIsNoMoreValid) {
        if (_currentHandle != null && event.handle == _currentHandle) {
          _onPlaybackEnded();
        }
      }
    });
  }

  bool _isMp4ContainerUrlOrType(String url, String? contentType) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    if (path.endsWith('.m4a') || path.endsWith('.mp4')) {
      return true;
    }
    final ct = contentType?.toLowerCase().split(';').first.trim();
    return ct == 'audio/mp4' ||
        ct == 'audio/x-m4a' ||
        ct == 'audio/m4a' ||
        ct == 'video/mp4' ||
        ct == 'application/mp4';
  }

  @override
  Future<void> play() async {
    _playInterrupted = false;
    if (!kIsWeb) {
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);
      } catch (e) {
        logger.w('Failed to activate AudioSession: $e');
      }
    }

    if (_currentHandle != null &&
        _soloud.getIsValidVoiceHandle(_currentHandle!)) {
      if (_processingState == ProcessingState.completed) {
        if (_currentSourceIsPull) {
          _pendingPullOffsets.clear();
        }
        _soloud.seek(_currentHandle!, Duration.zero);
        _position = Duration.zero;
        _positionController.add(Duration.zero);
        _setProcessingState(ProcessingState.ready);
      }
      _soloud.setPause(_currentHandle!, false);
      _isPlaying = true;
      if (_processingState == ProcessingState.buffering &&
          _currentSourceIsPull &&
          _currentSource != null) {
        final range = _soloud.getPullBufferTimeRange(_currentSource!);
        if (range.endTime > range.startTime) {
          _processingState = ProcessingState.ready;
        }
      }
      _startPositionTimer();
      _updatePlaybackState();
      _playerStateController.add(PlayerState(_isPlaying, _processingState));
    }
  }

  @override
  Future<void> pause() async {
    _playInterrupted = false;
    if (_currentHandle != null &&
        _soloud.getIsValidVoiceHandle(_currentHandle!)) {
      _soloud.setPause(_currentHandle!, true);
    }
    _isPlaying = false;
    _stopPositionTimer();
    _updatePlaybackState();
    _playerStateController.add(PlayerState(_isPlaying, _processingState));
  }

  @override
  Future<void> seek(Duration position) async {
    if (_currentHandle != null &&
        _soloud.getIsValidVoiceHandle(_currentHandle!)) {
      if (_currentSourceIsPull && _currentSource != null) {
        final range = _soloud.getPullBufferTimeRange(_currentSource!);
        final isInBuffer =
            range.endTime > Duration.zero &&
            position >= range.startTime &&
            position <= range.endTime;
        if (!isInBuffer) {
          _pendingPullOffsets.clear();
        }
      }
      _soloud.seek(_currentHandle!, position);
    }
    _position = position;
    _positionController.add(position);
    _updatePlaybackState();
  }

  @override
  Future<void> stop() async {
    _playInterrupted = false;
    _duckTimer?.cancel();
    _isPlaying = false;
    await _cleanupCurrentSource();
    _position = Duration.zero;
    _positionController.add(_position);
    _setProcessingState(ProcessingState.idle);
    _updatePlaybackState();
    _playerStateController.add(PlayerState(_isPlaying, _processingState));

    if (!kIsWeb) {
      try {
        final session = await AudioSession.instance;
        await session.setActive(false);
      } catch (e) {
        logger.w('Failed to deactivate AudioSession: $e');
      }
    }
    return super.stop();
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
    if (_currentHandle != null &&
        _soloud.getIsValidVoiceHandle(_currentHandle!)) {
      _soloud.setRelativePlaySpeed(_currentHandle!, speed);
    }
    _speedController.add(speed);
    _updatePlaybackState();
  }

  Future<void> setVolume(double volume) async {
    _volume = volume;
    if (_currentHandle != null &&
        _soloud.getIsValidVoiceHandle(_currentHandle!)) {
      _soloud.setVolume(_currentHandle!, volume);
    }
  }

  @override
  Future<dynamic> customAction(
    String name, [
    Map<String, dynamic>? extras,
  ]) async {
    if (name == 'dispose') {
      _duckTimer?.cancel();
      await _cleanupCurrentSource();
      _httpClient.close();
      if (_soloud.isInitialized) {
        _soloud.deinit();
      }
    }
  }

  void _onPlaybackEnded() {
    _stopPositionTimer();
    _isPlaying = false;
    if (_duration != null) {
      _position = _duration!;
      _positionController.add(_position);
    }
    _setProcessingState(ProcessingState.completed);
    _updatePlaybackState();
  }

  void _startPositionTimer() {
    _stopPositionTimer();
    _positionTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (_currentHandle != null &&
          _soloud.getIsValidVoiceHandle(_currentHandle!)) {
        final pos = _soloud.getPosition(_currentHandle!);
        if (_processingState == ProcessingState.buffering &&
            _isPlaying &&
            pos > Duration.zero &&
            pos != _position) {
          _processingState = ProcessingState.ready;
          _playerStateController.add(PlayerState(_isPlaying, _processingState));
        }
        _position = pos;
        _positionController.add(pos);
        _updatePlaybackState();
      }
    });
  }

  void _stopPositionTimer() {
    _positionTimer?.cancel();
    _positionTimer = null;
  }

  Future<void> _cleanupCurrentSource() async {
    _loadGeneration++;
    _stopPositionTimer();
    _soundEventSub?.cancel();
    _soundEventSub = null;
    await _pushStreamSub?.cancel();
    _pushStreamSub = null;
    _pendingPullOffsets.clear();

    if (_currentHandle != null) {
      if (_soloud.getIsValidVoiceHandle(_currentHandle!)) {
        _soloud.stop(_currentHandle!);
      }
      _currentHandle = null;
    }

    final previousSource = _currentSource;
    final wasPull = _currentSourceIsPull;
    _currentSource = null;
    _currentSourceIsPull = false;

    if (previousSource != null) {
      // On web, disposing an active pull-buffer source while the audio thread
      // processes it can crash/deadlock; stale callbacks are gated by generation.
      if (!kIsWeb || !wasPull) {
        await _safeDisposeSource(previousSource);
      }
    }
  }

  Future<void> _safeDisposeSource(AudioSource source) async {
    try {
      await _soloud.disposeSource(source);
    } catch (e) {
      logger.w('Error disposing previous audio source: $e');
    }
  }

  void _setProcessingState(ProcessingState state) {
    _processingState = state;
    _playerStateController.add(PlayerState(_isPlaying, _processingState));
    _updatePlaybackState();
  }

  void _updatePlaybackState() {
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.rewind,
          if (_isPlaying) MediaControl.pause else MediaControl.play,
          MediaControl.stop,
          MediaControl.fastForward,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 3],
        processingState:
            const {
              ProcessingState.idle: AudioProcessingState.idle,
              ProcessingState.loading: AudioProcessingState.loading,
              ProcessingState.buffering: AudioProcessingState.buffering,
              ProcessingState.ready: AudioProcessingState.ready,
              ProcessingState.completed: AudioProcessingState.completed,
            }[_processingState] ??
            AudioProcessingState.idle,
        playing: _isPlaying,
        updatePosition: _position,
        bufferedPosition: _position,
        speed: _speed,
      ),
    );
  }
}
