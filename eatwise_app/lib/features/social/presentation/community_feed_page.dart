import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/network/api_error_text.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/state_views.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/social/application/feed_controller.dart';
import 'package:eatwise/features/social/data/draft_store.dart';
import 'package:eatwise/features/social/presentation/post_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// 社区 Tab：单列打卡流（设计稿 §3.2；四态规范 §3.2.4 社区·打卡流：
/// 骨架 3 卡 / 空态引导发布 / 错误重试 / 成功单列卡片流）。
class CommunityFeedPage extends ConsumerStatefulWidget {
  const CommunityFeedPage({super.key});

  @override
  ConsumerState<CommunityFeedPage> createState() => _CommunityFeedPageState();
}

class _CommunityFeedPageState extends ConsumerState<CommunityFeedPage> {
  Future<void>? _refreshing;
  Future<void> _refresh() => _refreshing ??= ref
      .read(feedControllerProvider.notifier)
      .refresh()
      .whenComplete(() => _refreshing = null);

  String? _selectedId;
  bool _wasSplit = false;
  String? _anchor;
  final _anchorKey = GlobalKey();
  final _expanded = <String>{};

  // The selected item can be outside the lazy viewport. Walk by viewport
  // heights until it mounts, then align it without assuming a fixed card size.
  void _restore(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _anchor != id || _wasSplit || !_scroll.hasClients) return;
      if (!ref
          .read(feedControllerProvider)
          .items
          .any((item) => item.post.id == id)) {
        return;
      }
      final target = _anchorKey.currentContext;
      final position = _scroll.position;
      if (target != null) {
        position.ensureVisible(target.findRenderObject()!);
      } else if (position.extentAfter > 0 && position.viewportDimension > 0) {
        _scroll.jumpTo(
          (position.pixels + position.viewportDimension).clamp(
            0.0,
            position.maxScrollExtent,
          ),
        );
        _restore(id);
      }
    });
  }

  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_maybeLoadMore);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _maybeLoadMore() {
    if (!_scroll.hasClients) return;
    if (_scroll.positions.length == 1 && _scroll.position.extentAfter < 200) {
      ref.read(feedControllerProvider.notifier).loadMore();
    }
  }

  Future<void> _inspectDraft(String uid, DraftStore store) async {
    final t = Translations.of(context);
    bool current() => mounted && ref.read(authUserIdProvider) == uid;
    try {
      final draft = store.read(uid);
      final edited = store.updated(uid);
      if (draft == null || edited == null) return;
      final l = MaterialLocalizations.of(context);
      final time =
          '${l.formatMediumDate(edited)} ${l.formatTimeOfDay(TimeOfDay.fromDateTime(edited))}';
      final action = await showDialog<bool>(
        context: context,
        builder: (ctx) => Consumer(
          builder: (ctx, ref, _) {
            if (ref.watch(authUserIdProvider) != uid) {
              return const SizedBox.shrink();
            }
            return AlertDialog(
              scrollable: true,
              title: Text(t.social.compose.manage),
              content: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${t.social.compose.editedAt} · $time',
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    draft.text.isEmpty
                        ? t.social.compose.photoOnly
                        : draft.text,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (draft.photo != null && draft.text.isNotEmpty)
                    Text(t.social.compose.photoOnly),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(t.social.compose.discardDraft),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(t.social.compose.resume),
                ),
              ],
            );
          },
        ),
      );
      if (!mounted || !current() || action == null) return;
      if (action) {
        await context.push<void>('/community/compose');
        return;
      }
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(t.social.compose.removePrompt),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t.common.action.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(t.social.compose.discardDraft),
            ),
          ],
        ),
      );
      if (discard == true && current() && store.updated(uid) == edited) {
        store.remove(uid);
      }
    } on Object {
      if (mounted && current()) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(t.social.compose.storageError)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final feed = ref.watch(feedControllerProvider);

    _expanded.removeWhere(
      (id) => !feed.items.any((item) => item.post.id == id),
    );
    if (feed.status == FeedStatus.loading) _selectedId = null;
    return Scaffold(
      backgroundColor: colors.bgPrimary,
      appBar: AppBar(
        backgroundColor: colors.bgPrimary,
        title: Text(t.social.feed.title, style: textStyles.textXl),
        actions: [
          if (feed.status == FeedStatus.ready)
            IconButton(
              tooltip: t.common.action.retry,
              onPressed: _refresh,
              icon: const Icon(Icons.refresh),
            ),
          Consumer(
            builder: (context, ref, _) {
              final uid = ref.watch(authUserIdProvider);
              final store = ref.watch(draftStoreProvider);
              return StreamBuilder<String>(
                stream: store.changes.stream,
                builder: (context, _) {
                  final resume = store.has(uid);
                  return Padding(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                    child: resume
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: t.social.compose.manage,
                                onPressed: () => _inspectDraft(uid, store),
                                icon: const Icon(Icons.more_horiz),
                              ),
                              TextButton(
                                onPressed: () =>
                                    context.push('/community/compose'),
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth:
                                        MediaQuery.sizeOf(context).width * .27,
                                  ),
                                  child: Text(
                                    t.social.compose.resume,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                            ],
                          )
                        : SizedBox.square(
                            dimension: 48,
                            child: FloatingActionButton.small(
                              heroTag: 'community-compose',
                              backgroundColor: colors.actionPrimary,
                              foregroundColor: colors.onActionPrimary,
                              tooltip: t.social.compose.title,
                              onPressed: () =>
                                  context.push('/community/compose'),
                              child: Icon(
                                Icons.add,
                                color: colors.onActionPrimary,
                              ),
                            ),
                          ),
                  );
                },
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, bounds) {
            final split =
                bounds.maxWidth >= 820 &&
                MediaQuery.textScalerOf(context).scale(16) <= 21 &&
                feed.status == FeedStatus.ready &&
                feed.items.isNotEmpty;
            if (_wasSplit &&
                !split &&
                _selectedId != null &&
                feed.items.any((i) => i.post.id == _selectedId)) {
              _anchor = _selectedId;
              _expanded.add(_selectedId!);
              _restore(_selectedId!);
            }
            _wasSplit = split;
            final list = _buildBody(context, feed, split: split);
            if (!split) {
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: list,
                ),
              );
            }
            final item = _selection(feed);
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 2, child: list),
                Expanded(
                  flex: 3,
                  child: ListView(
                    key: ValueKey('detail-${item.post.id}'),
                    primary: false,
                    padding: const EdgeInsets.fromLTRB(8, 16, 16, 96),
                    children: [
                      PostCard(
                        item: item,
                        key: ValueKey(item.post.id),
                        initiallyExpanded: true,
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  FeedItem _selection(FeedState feed) => feed.items.firstWhere(
    (item) => item.post.id == _selectedId,
    orElse: () => feed.items.first,
  );
  Widget _buildBody(
    BuildContext context,
    FeedState feed, {
    required bool split,
  }) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;

    switch (feed.status) {
      case FeedStatus.loading:
        return ListView(
          padding: const EdgeInsets.all(AppSpacing.s4),
          children: const <Widget>[
            _SkeletonCard(),
            _SkeletonCard(),
            _SkeletonCard(),
          ],
        );
      case FeedStatus.error:
        return AppStateView(
          icon: Icons.cloud_off_rounded,
          title: t.social.feed.errorTitle,
          subtitle: feed.error == null
              ? null
              : apiErrorDisplayMessage(t, feed.error!),
          ctaLabel: t.common.action.retry,
          onCta: _refresh,
        );
      case FeedStatus.ready:
        if (feed.items.isEmpty) {
          return AppStateView(
            icon: Icons.restaurant_menu_rounded,
            title: t.social.feed.emptyTitle,
            subtitle: t.social.feed.emptySubtitle,
            ctaLabel: t.social.feed.emptyCta,
            onCta: () => context.push('/community/compose'),
          );
        }
        return Column(
          children: [
            if (feed.error != null)
              TextButton.icon(
                onPressed: _refresh,
                icon: const Icon(Icons.refresh),
                label: Text(t.social.feed.refreshFailed),
              ),
            Expanded(
              child: RefreshIndicator(
                color: colors.brandPrimary,
                onRefresh: _refresh,
                child: ListView.builder(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.s4,
                    AppSpacing.s4,
                    AppSpacing.s4,
                    16,
                  ),
                  itemCount: feed.items.length + (feed.loadingMore ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index >= feed.items.length) {
                      return const Padding(
                        padding: EdgeInsets.all(AppSpacing.s4),
                        child: Center(child: CircularProgressIndicator()),
                      );
                    }
                    if (split) {
                      final post = feed.items[index].post;
                      final selected = post.id == _selection(feed).post.id;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Material(
                          color: selected
                              ? colors.actionPrimary.withValues(alpha: .12)
                              : colors.bgSecondary,
                          borderRadius: BorderRadius.circular(16),
                          clipBehavior: Clip.antiAlias,
                          child: ListTile(
                            selected: selected,
                            selectedColor: colors.actionPrimary,
                            title: Text(
                              postName(t, post),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              post.text,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Icon(
                              post.imageUrls.isNotEmpty
                                  ? Icons.photo_outlined
                                  : Icons.chevron_right,
                            ),
                            onTap: () => setState(() => _selectedId = post.id),
                          ),
                        ),
                      );
                    }
                    final item = feed.items[index];
                    final id = item.post.id;
                    final card = PostCard(
                      key: ValueKey(id),
                      item: item,
                      initiallyExpanded: _expanded.contains(id),
                      onExpansionChanged: (expanded) {
                        if (expanded) {
                          _expanded.add(id);
                        } else {
                          _expanded.remove(id);
                        }
                      },
                    );
                    return _anchor == id
                        ? KeyedSubtree(key: _anchorKey, child: card)
                        : card;
                  },
                ),
              ),
            ),
          ],
        );
    }
  }
}

/// 骨架卡（四态规范：骨架 = 3 张打卡卡占位，色块走 fillSubtle 暗色兼容）。
class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    // 骨架色块走 fillSubtle（暗色兼容；原硬编码 #E4EAE8 仅亮色可用）。
    final block = colors.fillSubtle;
    Widget bar(double width, double height) => Container(
      width: width,
      height: height,
      decoration: BoxDecoration(color: block, borderRadius: radii.rSm),
    );
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.s3),
      padding: const EdgeInsets.all(AppSpacing.s4),
      decoration: BoxDecoration(
        color: colors.bgSecondary,
        borderRadius: radii.rLg,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              CircleAvatar(radius: 20, backgroundColor: block),
              const SizedBox(width: AppSpacing.s2),
              bar(120, 16),
            ],
          ),
          const SizedBox(height: AppSpacing.s3),
          bar(double.infinity, 14),
          const SizedBox(height: AppSpacing.s2),
          bar(200, 14),
        ],
      ),
    );
  }
}
