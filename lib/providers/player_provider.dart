import 'package:material_ui/material_ui.dart';
import '../models/player_state.dart';
import '../models/episode.dart';
import '../services/audio_player_service.dart';
import '../services/database_service.dart';
import '../utils/logger.dart';

class PlayerProvider with ChangeNotifier {
  final AudioPlayerService _audioService;
  final DatabaseService _db;

  Episode? _currentEpisode;
  bool _isPlaying = false;
  ProcessingState _processingState = ProcessingState.idle;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _speed = 1.0;
  String? _error;
  List<Episode>? _queue;
  int _queueIndex = -1;
  bool _handlingCompletion = false;

  PlayerProvider({
    AudioPlayerService? audioService,
    DatabaseService? databaseService,
  }) : _audioService = audioService ?? AudioPlayerService.instance,
       _db = databaseService ?? DatabaseService.instance;

  Future<void> Function(String episodeId, int position)?
  onPlaybackPositionChanged;

  Future<void> Function(String episodeId, bool isPlayed)?
  onEpisodePlayedStatusChanged;

  // Getters
  Episode? get currentEpisode => _currentEpisode;
  bool get isPlaying => _isPlaying;
  ProcessingState get processingState => _processingState;
  bool get isLoading =>
      _processingState == ProcessingState.loading ||
      (_isPlaying && _processingState == ProcessingState.buffering);
  Duration get position => _position;
  Duration get duration => _duration;
  double get speed => _speed;
  String? get error => _error;
  bool get hasEpisode => _currentEpisode != null;
  bool get hasError => _error != null;
  bool get hasPlaybackQueue => _queue != null;

  double get progress {
    if (_duration.inMilliseconds > 0) {
      return _position.inMilliseconds / _duration.inMilliseconds;
    }
    return 0.0;
  }

  // Initialize
  Future<void> init() async {
    await _audioService.init();
    _setupListeners();
  }

  // Autoplay hook
  Future<void> Function()? onEpisodeEnded;

  void _setupListeners() {
    // Listen to player state changes
    _audioService.playerStateStream.listen((state) async {
      _isPlaying = state.playing;
      _processingState = state.processingState;

      // Handle completion: transition to stop state
      if (state.processingState == ProcessingState.completed) {
        if (_handlingCompletion) return;
        _handlingCompletion = true;
        if (_currentEpisode != null) {
          final completedEpisodeId = _currentEpisode!.id;
          await markEpisodeAsPlayed(completedEpisodeId, true);
        }
        if (onEpisodeEnded != null) {
          await onEpisodeEnded!();
        } else {
          await stop();
        }
      } else {
        _handlingCompletion = false;
        notifyListeners();
      }
    });

    // Listen to position changes
    _audioService.positionStream.listen((position) {
      _position = position;
      notifyListeners();

      // Check if position reached the end
      if (_currentEpisode != null &&
          _duration > Duration.zero &&
          position >= _duration) {
        if (!_currentEpisode!.isPlayed) {
          markEpisodeAsPlayed(_currentEpisode!.id, true);
        }
      }

      // Save position every 5 seconds
      if (_currentEpisode != null && position.inSeconds % 5 == 0) {
        _savePlaybackPosition();
      }
    });

    // Listen to duration changes
    _audioService.durationStream.listen((duration) {
      if (duration != null) {
        _duration = duration;
        notifyListeners();
      }
    });

    // Listen to speed changes
    _audioService.speedStream.listen((speed) {
      _speed = speed;
      notifyListeners();
    });
  }

  // Play episode
  Future<void> playEpisode(Episode episode) async {
    _queue = null;
    _queueIndex = -1;
    await _playEpisode(episode);
  }

  Future<void> playQueue(List<Episode> episodes, {int startIndex = 0}) async {
    if (episodes.isEmpty || startIndex < 0 || startIndex >= episodes.length) {
      return;
    }
    _queue = List.of(episodes);
    _queueIndex = startIndex;
    await _playEpisode(_queue![_queueIndex]);
  }

  Future<bool> playNextQueuedEpisode() async {
    final queue = _queue;
    if (queue == null || _queueIndex + 1 >= queue.length) {
      _queue = null;
      _queueIndex = -1;
      return false;
    }
    _queueIndex++;
    await _playEpisode(queue[_queueIndex]);
    return true;
  }

  Future<void> _playEpisode(Episode episode) async {
    try {
      _error = null;
      _currentEpisode = episode;
      _processingState = ProcessingState.loading;
      notifyListeners();

      await _audioService.playEpisode(episode);
    } catch (e) {
      _error = 'Failed to play episode: ${e.toString()}';
      _processingState = ProcessingState.idle;
      logger.e('Error playing episode', error: e);
      notifyListeners();
    }
  }

  // Toggle play/pause
  Future<void> togglePlayPause() async {
    await _audioService.togglePlayPause();
  }

  // Play
  Future<void> play() async {
    await _audioService.play();
  }

  // Pause
  Future<void> pause() async {
    await _audioService.pause();
  }

  // Stop
  Future<void> stop() async {
    await _audioService.stop();
    _currentEpisode = null;
    _isPlaying = false;
    _processingState = ProcessingState.idle;
    _position = Duration.zero;
    _duration = Duration.zero;
    notifyListeners();
  }

  // Seek
  Future<void> seek(Duration position) async {
    await _audioService.seek(position);
  }

  // Skip forward
  Future<void> skipForward() async {
    await _audioService.skipForward();
  }

  // Skip backward
  Future<void> skipBackward() async {
    await _audioService.skipBackward();
  }

  // Set playback speed
  Future<void> setSpeed(double speed) async {
    await _audioService.setSpeed(speed);
    _speed = speed;
    notifyListeners();
  }

  // Save playback position to database
  Future<void> _savePlaybackPosition() async {
    final episode = _currentEpisode;
    if (episode == null) {
      return;
    }

    final position = _position;
    final bool isEnded = _duration > Duration.zero && position >= _duration;
    try {
      await _db.savePlaybackPosition(
        episode.id,
        position.inSeconds,
      );
      if (isEnded && _currentEpisode?.id == episode.id && !episode.isPlayed) {
        _currentEpisode = episode.copyWith(isPlayed: true);
        notifyListeners();
        await onEpisodePlayedStatusChanged?.call(episode.id, true);
      }
    } catch (e) {
      logger.e('Error saving playback position', error: e);
    }

    if (_currentEpisode?.id == episode.id) {
      await onPlaybackPositionChanged?.call(
        episode.id,
        position.inSeconds,
      );
    }
  }

  // Mark episode as played
  Future<void> markEpisodeAsPlayed(String episodeId, bool isPlayed) async {
    try {
      await _db.updateEpisodePlayedStatus(episodeId, isPlayed);
      if (_currentEpisode?.id == episodeId) {
        _currentEpisode = _currentEpisode!.copyWith(
          isPlayed: isPlayed,
          playbackPosition: isPlayed ? 0 : _currentEpisode!.playbackPosition,
        );
        notifyListeners();
      }
      await onEpisodePlayedStatusChanged?.call(episodeId, isPlayed);
    } catch (e) {
      logger.e('Error marking episode as played', error: e);
    }
  }

  @override
  void dispose() {
    _savePlaybackPosition();
    super.dispose();
  }
}
