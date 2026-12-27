import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';
import 'package:my_stream/l10n/app_localizations.dart';
import 'package:provider/provider.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../models/podcast.dart';
import '../providers/podcast_provider.dart';
import '../widgets/episode_tile.dart';
import '../widgets/neumorphic_icon_button.dart';
import '../theme/app_theme.dart';

class PodcastDetailScreen extends StatefulWidget {
  final Podcast podcast;

  const PodcastDetailScreen({super.key, required this.podcast});

  @override
  State<PodcastDetailScreen> createState() => _PodcastDetailScreenState();
}

class _PodcastDetailScreenState extends State<PodcastDetailScreen> {
  bool _filterUnreadOnly = false;

  @override
  void initState() {
    super.initState();
    // Schedule episode loading after the first frame to avoid calling setState during build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadEpisodes();
    });
  }

  Future<void> _loadEpisodes() async {
    final provider = context.read<PodcastProvider>();
    final isSubscribed = provider.isPodcastSubscribed(widget.podcast.id);
    if (isSubscribed) {
      await provider.loadEpisodes(widget.podcast.id);
    } else {
      await provider.fetchEpisodes(widget.podcast.id, widget.podcast.feedUrl);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: () => context.read<PodcastProvider>().refreshEpisodes(
            widget.podcast.id,
            widget.podcast.feedUrl,
          ),
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              // App bar with podcast artwork
              SliverAppBar(
                expandedHeight: 300,
                pinned: true,
                leading: Center(
                  child: NeumorphicIconButton(
                    icon: Icons.arrow_back_rounded,
                    onPressed: () => Navigator.of(context).pop(),
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).backButtonTooltip,
                  ),
                ),
                flexibleSpace: FlexibleSpaceBar(
                  background: Stack(
                    fit: StackFit.expand,
                    children: [
                      CachedNetworkImage(
                        imageUrl: widget.podcast.artworkUrl,
                        fit: BoxFit.cover,
                        placeholder: (context, url) => Container(
                          color: Theme.of(context).colorScheme.surface,
                          child: const Center(
                            child: CircularProgressIndicator(),
                          ),
                        ),
                        errorWidget: (context, url, error) => Container(
                          color: Theme.of(context).colorScheme.surface,
                          child: const Icon(Icons.podcasts, size: 40),
                        ),
                      ),
                      // Gradient overlay
                      Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              Theme.of(
                                context,
                              ).scaffoldBackgroundColor.withValues(alpha: 0.7),
                              Theme.of(context).scaffoldBackgroundColor,
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                actions: [
                  Consumer<PodcastProvider>(
                    builder: (context, provider, child) {
                      return Padding(
                        padding: const EdgeInsets.only(right: 8.0),
                        child: Center(
                          child: NeumorphicIconButton(
                            icon: Icons.refresh_rounded,
                            tooltip: l10n.refresh,
                            onPressed: provider.isLoading
                                ? null
                                : () => provider.refreshEpisodes(
                                    widget.podcast.id,
                                    widget.podcast.feedUrl,
                                  ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(4),
                  child: Consumer<PodcastProvider>(
                    builder: (context, provider, child) {
                      return provider.isLoading
                          ? const LinearProgressIndicator(minHeight: 4)
                          : const SizedBox(height: 4);
                    },
                  ),
                ),
              ),

              // Podcast info
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.podcast.title,
                        style: Theme.of(context).textTheme.headlineMedium,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        widget.podcast.author,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 8),
                      Consumer<PodcastProvider>(
                        builder: (context, provider, child) {
                          // Try to get updated podcast from provider (for lastUpdatedAt)
                          final podcast = provider.subscribedPodcasts
                              .firstWhere(
                                (p) => p.id == widget.podcast.id,
                                orElse: () => widget.podcast,
                              );

                          if (podcast.lastUpdatedAt == null) {
                            return const SizedBox.shrink();
                          }

                          final dateStr = DateFormat.yMMMd().add_Hm().format(
                            podcast.lastUpdatedAt!,
                          );
                          return Text(
                            l10n.lastUpdated(dateStr),
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  fontStyle: FontStyle.italic,
                                  color: Theme.of(context).hintColor,
                                ),
                          );
                        },
                      ),
                      const SizedBox(height: 16),

                      // Subscribe button
                      Consumer<PodcastProvider>(
                        builder: (context, provider, child) {
                          final isSubscribed = provider.isPodcastSubscribed(
                            widget.podcast.id,
                          );

                          return SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              onPressed: () async {
                                if (isSubscribed) {
                                  await provider.unsubscribeFromPodcast(
                                    widget.podcast.id,
                                  );
                                } else {
                                  await provider.subscribeToPodcast(
                                    widget.podcast,
                                  );
                                }
                              },
                              icon: Icon(
                                isSubscribed
                                    ? Icons.check_rounded
                                    : Icons.add_circle_outline_rounded,
                              ),
                              label: Text(
                                isSubscribed ? l10n.subscribed : l10n.subscribe,
                                style: const TextStyle(fontSize: 16),
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: isSubscribed
                                    ? (Theme.of(context)
                                              .extension<AppThemeExtension>()
                                              ?.success ??
                                          Colors.green)
                                    : Theme.of(context).colorScheme.primary,
                                foregroundColor: Theme.of(
                                  context,
                                ).colorScheme.onPrimary,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 16,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          );
                        },
                      ),

                      const SizedBox(height: 16),

                      // Description
                      if (widget.podcast.description.isNotEmpty) ...[
                        Text(
                          l10n.about,
                          style: Theme.of(
                            context,
                          ).textTheme.headlineMedium?.copyWith(fontSize: 18),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          widget.podcast.description,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 24),
                      ],

                      Consumer<PodcastProvider>(
                        builder: (context, provider, child) {
                          final allEpisodes = provider.getEpisodes(
                            widget.podcast.id,
                          );
                          final unreadCount = allEpisodes
                              .where((e) => !e.isPlayed)
                              .length;

                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    l10n.episodes,
                                    style: Theme.of(context)
                                        .textTheme
                                        .headlineMedium
                                        ?.copyWith(fontSize: 18),
                                  ),
                                  if (allEpisodes.isNotEmpty)
                                    PopupMenuButton<String>(
                                      icon: const Icon(
                                        Icons.more_horiz_rounded,
                                      ),
                                      tooltip: l10n.episodes,
                                      onSelected: (value) async {
                                        if (value == 'mark_all_played') {
                                          await provider
                                              .setAllEpisodesPlayedStatus(
                                                widget.podcast.id,
                                                true,
                                              );
                                        } else if (value ==
                                            'mark_all_unplayed') {
                                          await provider
                                              .setAllEpisodesPlayedStatus(
                                                widget.podcast.id,
                                                false,
                                              );
                                        }
                                      },
                                      itemBuilder: (context) => [
                                        PopupMenuItem(
                                          value: 'mark_all_played',
                                          child: Row(
                                            children: [
                                              const Icon(
                                                Icons.done_all_rounded,
                                                size: 20,
                                              ),
                                              const SizedBox(width: 8),
                                              Text(l10n.markAllAsPlayed),
                                            ],
                                          ),
                                        ),
                                        PopupMenuItem(
                                          value: 'mark_all_unplayed',
                                          child: Row(
                                            children: [
                                              const Icon(
                                                Icons.remove_done_rounded,
                                                size: 20,
                                              ),
                                              const SizedBox(width: 8),
                                              Text(l10n.markAllAsUnplayed),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                ],
                              ),
                              if (allEpisodes.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    ChoiceChip(
                                      key: const ValueKey('filter_all_chip'),
                                      label: Text(
                                        '${l10n.all} (${allEpisodes.length})',
                                      ),
                                      selected: !_filterUnreadOnly,
                                      onSelected: (selected) {
                                        if (selected) {
                                          setState(
                                            () => _filterUnreadOnly = false,
                                          );
                                        }
                                      },
                                    ),
                                    const SizedBox(width: 8),
                                    ChoiceChip(
                                      key: const ValueKey('filter_unread_chip'),
                                      avatar: _filterUnreadOnly
                                          ? const Icon(Icons.check, size: 16)
                                          : null,
                                      label: Text(
                                        '${l10n.unread} ($unreadCount)',
                                      ),
                                      selected: _filterUnreadOnly,
                                      onSelected: (selected) {
                                        setState(
                                          () => _filterUnreadOnly = selected,
                                        );
                                      },
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),

              // Episodes list
              Consumer<PodcastProvider>(
                builder: (context, provider, child) {
                  final allEpisodes = provider.getEpisodes(widget.podcast.id);

                  if (provider.isLoading && allEpisodes.isEmpty) {
                    return const SliverFillRemaining(
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }

                  if (allEpisodes.isEmpty) {
                    return SliverFillRemaining(
                      child: Center(
                        child: Text(
                          l10n.noEpisodes,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    );
                  }

                  final episodes = _filterUnreadOnly
                      ? allEpisodes.where((e) => !e.isPlayed).toList()
                      : allEpisodes;

                  if (episodes.isEmpty && _filterUnreadOnly) {
                    return SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24.0),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.done_all_rounded,
                                size: 64,
                                color:
                                    Theme.of(
                                      context,
                                    ).extension<AppThemeExtension>()?.success ??
                                    Colors.green,
                              ),
                              const SizedBox(height: 16),
                              Text(
                                l10n.allEpisodesPlayed,
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineMedium
                                    ?.copyWith(fontSize: 18),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 12),
                              TextButton.icon(
                                onPressed: () {
                                  setState(() {
                                    _filterUnreadOnly = false;
                                  });
                                },
                                icon: const Icon(Icons.visibility_rounded),
                                label: Text(l10n.showAllEpisodes),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }

                  return SliverList(
                    delegate: SliverChildBuilderDelegate((context, index) {
                      return EpisodeTile(
                        key: ValueKey(episodes[index].id),
                        episode: episodes[index],
                      );
                    }, childCount: episodes.length),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
