import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_stream/models/episode.dart';
import 'package:my_stream/models/player_state.dart';
import 'package:my_stream/providers/player_provider.dart';
import 'package:my_stream/services/audio_player_service.dart';
import 'package:my_stream/services/database_service.dart';

class FakeAudioPlayerService implements AudioPlayerService {
  final StreamController<PlayerState> playerStates =
      StreamController<PlayerState>.broadcast();
  final List<Episode> playedEpisodes = [];

  @override
  Stream<PlayerState> get playerStateStream => playerStates.stream;

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Stream<Duration?> get durationStream => const Stream<Duration?>.empty();

  @override
  Stream<double> get speedStream => const Stream<double>.empty();

  @override
  Future<void> init() async {}

  @override
  Future<void> playEpisode(Episode episode, {Duration? startPosition}) async {
    playedEpisodes.add(episode);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeDatabaseService implements DatabaseService {
  @override
  Future<void> updateEpisodePlayedStatus(
    String episodeId,
    bool isPlayed,
  ) async {}

  @override
  Future<void> savePlaybackPosition(String episodeId, int position) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'duplicate completion events advance a playlist queue only once',
    () async {
      final audioService = FakeAudioPlayerService();
      final provider = PlayerProvider(
        audioService: audioService,
        databaseService: FakeDatabaseService(),
      );
      await provider.init();
      provider.onEpisodeEnded = () async {
        await provider.playNextQueuedEpisode();
      };

      final episodes = [
        for (var index = 1; index <= 3; index++)
          Episode(
            id: 'episode-$index',
            podcastId: 'podcast',
            title: 'Episode $index',
            description: '',
            audioUrl: 'https://example.com/$index.mp3',
            duration: 60,
            publishDate: DateTime(2026, 1, index),
          ),
      ];

      await provider.playQueue(episodes);
      audioService.playerStates.add(
        const PlayerState(false, ProcessingState.completed),
      );
      audioService.playerStates.add(
        const PlayerState(false, ProcessingState.completed),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(audioService.playedEpisodes.map((episode) => episode.id), [
        'episode-1',
        'episode-2',
      ]);
      expect(provider.currentEpisode?.id, 'episode-2');

      provider.dispose();
      await audioService.playerStates.close();
    },
  );
}
