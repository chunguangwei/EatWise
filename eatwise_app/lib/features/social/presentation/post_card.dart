import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/analytics/analytics_context.dart';
import 'package:eatwise/core/analytics/exposure_tracker.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/social/application/feed_controller.dart';
import 'package:eatwise/features/social/data/social_api.dart';
import 'package:eatwise/features/social/domain/social_avatars.dart';
import 'package:eatwise/features/social/presentation/pinned_post_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 相对时间（打卡卡时间戳；测试经 [socialNowProvider] 固定）。
String relativeTime(
  Translations$social$feed$zh_CN t,
  DateTime createdAtUtc,
  DateTime now,
) {
  final diff = now.toUtc().difference(createdAtUtc);
  if (diff.inMinutes < 1) return t.justNow;
  if (diff.inHours < 1) return t.minutesAgo(n: diff.inMinutes);
  if (diff.inDays < 1) return t.hoursAgo(n: diff.inHours);
  return t.daysAgo(n: diff.inDays);
}

String communityName(String fallback, String? id) => id == null || id.isEmpty
    ? fallback
    : '$fallback · ${anonymizedContentId(id).substring(2, 8).toUpperCase()}';

String postName(Translations t, ServerPost post) {
  if (post.anonymous && !post.isAuthor) return t.social.feed.anonymousPoster;
  final name = post.authorNickname?.trim();
  if (name != null && name.isNotEmpty) return name;
  if (post.anonymous) return t.social.feed.myAnonymous;
  return communityName(t.social.feed.anonymous, post.authorId);
}

/// 打卡卡（设计稿 §3.2 社区单列卡片：头像/昵称/时间/图文/连续天数徽章/
/// 轻互动点赞/举报入口；四态规范 4.1 正文 3 行截断 + 展开）。
class PostCard extends ConsumerStatefulWidget {
  const PostCard({
    required this.item,
    this.initiallyExpanded = false,
    this.onExpansionChanged,
    super.key,
  });
  final bool initiallyExpanded;
  final ValueChanged<bool>? onExpansionChanged;

  final FeedItem item;

  @override
  ConsumerState<PostCard> createState() => _PostCardState();
}

class _PostCardState extends ConsumerState<PostCard> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final now = ref.read(socialNowProvider)();
    final item = widget.item;
    final post = item.post;
    // 匿名帖对他人显示「匿名伙伴」（服务端已抹除昵称，这里再兜一层）；
    // 作者本人保留真实昵称，便于在流里认出自己的匿名帖。
    final nickname = postName(t, post);
    final showTag =
        !post.anonymous &&
        (post.authorNickname?.trim().isEmpty ?? true) &&
        (post.authorId?.isNotEmpty ?? false);
    final ownAvatar =
        post.isAuthor &&
            !post.anonymous &&
            !item.pendingSync &&
            post.authorId != null &&
            post.authorId == ref.watch(authUserIdProvider)
        ? ref.watch(userMeProvider).valueOrNull?.avatarUrl
        : null;

    // 打卡流卡片曝光（community_post_expose〔新增事件〕；§4.1 列表类曝光：
    // 逐条按 post_id 去重，重进重计，单卡可视 <500ms 不计）。
    final postIdHash = anonymizedContentId(post.id);
    return ExposureTracker(
      eventName: 'community_post_expose',
      dedupeKey: 'community:post:$postIdHash',
      properties: <String, Object?>{
        'post_id_hash': postIdHash,
        'is_own_post': post.isAuthor,
        'has_image': post.imageUrls.isNotEmpty,
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: AppSpacing.s3),
        decoration: AppSurfaces.card(
          colors,
          Theme.of(context).extension<AppShadows>()!,
        ),
        padding: const EdgeInsets.all(AppSpacing.s4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 头部：头像占位 + 昵称（1 行截断，4.1）+ 相对时间 + 举报入口。
            Row(
              children: <Widget>[
                // 头像：匿名帖用发帖时选定的预设头像（微信/QQ 式纯色圆底 +
                // 图标）。个人资料头像只在自己的非匿名帖本机显示。
                Builder(
                  builder: (context) {
                    if (ownAvatar != null && ownAvatar.isNotEmpty) {
                      return ClipOval(
                        child: SizedBox.square(
                          dimension: 40,
                          child: PinnedPostImage(
                            url: ref
                                .watch(apiConfigProvider)
                                .resolveUrl(ownAvatar),
                          ),
                        ),
                      );
                    }
                    final avatar = post.anonymous
                        ? socialAvatarOf(post.avatarId)
                        : null;
                    return CircleAvatar(
                      radius: 20,
                      backgroundColor:
                          avatar?.background ??
                          colors.brandPrimary.withValues(alpha: 0.16),
                      child: Icon(
                        avatar?.icon ?? Icons.person_rounded,
                        color: avatar == null
                            ? colors.brandPrimary
                            : readableForeground(avatar.background),
                      ),
                    );
                  },
                ),
                const SizedBox(width: AppSpacing.s2),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        showTag ? t.social.feed.anonymous : nickname,
                        style: textStyles.textBase,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (showTag)
                        Text(
                          nickname.split(' · ').last,
                          style: textStyles.textSm,
                        ),
                      Text(
                        post.isAuthor &&
                                post.anonymous &&
                                nickname != t.social.feed.myAnonymous
                            ? '${t.social.feed.myAnonymous} · ${relativeTime(t.social.feed, post.createdAtUtc, now)}'
                            : relativeTime(
                                t.social.feed,
                                post.createdAtUtc,
                                now,
                              ),
                        style: textStyles.textXs.copyWith(
                          color: colors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                if (post.isAuthor) ...<Widget>[
                  // 本人帖：删除入口（待确认卡在途不可互动，不显示）。
                  if (!item.pendingSync)
                    IconButton(
                      icon: Icon(
                        Icons.delete_rounded,
                        color: colors.textSecondary,
                      ),
                      tooltip: t.social.feed.delete,
                      onPressed: () => _confirmDelete(context),
                    ),
                ] else ...<Widget>[
                  // 屏蔽作者（App Store 条例 1.2）：匿名帖作者身份已被服务端
                  // 抹除（authorId 为 null），不提供屏蔽入口。
                  if (post.authorId != null)
                    IconButton(
                      icon: Icon(
                        Icons.block_rounded,
                        color: colors.textSecondary,
                      ),
                      tooltip: t.social.feed.block,
                      onPressed: item.pendingSync
                          ? null
                          : () => _confirmBlock(context),
                    ),
                  IconButton(
                    icon: Icon(Icons.flag_rounded, color: colors.textSecondary),
                    tooltip: t.social.feed.report,
                    onPressed: () => _confirmReport(context),
                  ),
                ],
              ],
            ),
            const SizedBox(height: AppSpacing.s2),
            // 徽章行：连续天数徽章（0/空不显示，四态规范 4.2）+ 审核中标记（D-17）。
            Wrap(
              spacing: AppSpacing.s2,
              runSpacing: AppSpacing.s1,
              children: <Widget>[
                if ((post.streakDaysAtPost ?? 0) > 0)
                  _Badge(
                    icon: Icons.local_fire_department,
                    label: t.social.feed.streakBadge(
                      days: post.streakDaysAtPost!,
                    ),
                    color: colors.brandAccent,
                  ),
                if (item.pendingSync || post.auditStatus == 'pending')
                  _Badge(
                    icon: Icons.hourglass_top,
                    label: t.social.feed.pendingBadge,
                    color: colors.textSecondary,
                  ),
                if (!item.pendingSync &&
                    post.isAuthor &&
                    post.auditStatus == 'rejected')
                  _Badge(
                    icon: Icons.visibility_off_outlined,
                    label: t.social.feed.notPublicBadge,
                    color: colors.textPrimary,
                  ),
              ],
            ),
            if (!item.pendingSync &&
                post.isAuthor &&
                post.auditStatus == 'rejected') ...<Widget>[
              const SizedBox(height: AppSpacing.s2),
              Text(
                post.auditReason(english: t.$meta.locale == AppLocale.en) ??
                    t.social.feed.reviewReasonUnavailable,
                style: textStyles.textSm.copyWith(color: colors.textSecondary),
              ),
            ],
            const SizedBox(height: AppSpacing.s2),
            // 正文：3 行截断 + 展开（4.1 打卡正文行数上限）。
            _CollapsibleText(
              text: post.text,
              style: textStyles.textBase,
              maxLines: 3,
              expanded: _expanded,
              expandLabel: t.social.feed.expand,
              collapseLabel: t.social.feed.collapse,
              linkColor: colors.brandPrimary,
              onToggle: () {
                setState(() => _expanded = !_expanded);
                widget.onExpansionChanged?.call(_expanded);
              },
            ),
            // 图片：服务端回相对路径（/v1/uploads/<id>），渲染前补 origin；
            // 走带证书锁定的 dio 拉字节（`Image.network` 裸 HttpClient 不挂
            // pinning，生产自签证书握手必败）；加载失败 → 占位图（§3.2.4）。
            if (post.imageUrls.isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.s2),
              ClipRRect(
                borderRadius: radii.rLg,
                child: AspectRatio(
                  aspectRatio: 4 / 3,
                  child: PinnedPostImage(
                    url: ref
                        .read(apiConfigProvider)
                        .resolveUrl(post.imageUrls.first),
                  ),
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.s2),
            // 轻互动：点赞 + 计数（乐观更新；触控区 ≥44px，M8）。
            Row(
              children: <Widget>[
                Semantics(
                  button: true,
                  selected: post.likedByMe,
                  label: t.social.feed.like,
                  child: InkWell(
                    onTap: item.pendingSync
                        ? null
                        : () => ref
                              .read(feedControllerProvider.notifier)
                              .toggleLike(post.id),
                    borderRadius: radii.rLg,
                    child: Container(
                      constraints: const BoxConstraints(
                        minWidth: 44,
                        minHeight: 44,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s2,
                      ),
                      alignment: Alignment.centerLeft,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            post.likedByMe
                                ? Icons.favorite
                                : Icons.favorite_border_rounded,
                            size: 22,
                            color: post.likedByMe
                                ? colors.signalRed
                                : colors.textSecondary,
                          ),
                          const SizedBox(width: AppSpacing.s1),
                          Text(
                            '${post.likeCount}',
                            style: textStyles.textSm.copyWith(
                              color: post.likedByMe
                                  ? colors.signalRed
                                  : colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmReport(BuildContext context) async {
    final t = Translations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Text(t.social.feed.reportConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t.common.action.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t.social.feed.report),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final ok = await ref
        .read(feedControllerProvider.notifier)
        .report(widget.item.post.id);
    messenger.showSnackBar(
      SnackBar(
        content: Text(ok ? t.social.feed.reported : t.social.feed.reportFailed),
      ),
    );
  }

  Future<void> _confirmBlock(BuildContext context) async {
    final t = Translations.of(context);
    final authorId = widget.item.post.authorId;
    if (authorId == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Text(t.social.feed.blockConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t.common.action.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t.social.feed.block),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final ok = await ref
        .read(feedControllerProvider.notifier)
        .blockAuthor(authorId);
    messenger.showSnackBar(
      SnackBar(
        content: Text(ok ? t.social.feed.blocked : t.social.feed.blockFailed),
      ),
    );
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final t = Translations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Text(t.social.feed.deleteConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t.common.action.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t.social.feed.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final ok = await ref
        .read(feedControllerProvider.notifier)
        .delete(widget.item.post.id);
    messenger.showSnackBar(
      SnackBar(
        content: Text(ok ? t.social.feed.deleted : t.social.feed.deleteFailed),
      ),
    );
  }
}

/// 徽章（三重编码思路：图标 + 文字，不只靠颜色）。
class _Badge extends StatelessWidget {
  const _Badge({required this.icon, required this.label, required this.color});

  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s2,
        vertical: AppSpacing.s1,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: radii.rSm,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 14, color: color),
          const SizedBox(width: AppSpacing.s1),
          Flexible(
            child: Text(label, style: textStyles.textXs.copyWith(color: color)),
          ),
        ],
      ),
    );
  }
}

/// 可折叠正文：超过 [maxLines] 显示「展开/收起」（4.1：超出显示展开按钮）。
class _CollapsibleText extends StatelessWidget {
  const _CollapsibleText({
    required this.text,
    required this.style,
    required this.maxLines,
    required this.expanded,
    required this.expandLabel,
    required this.collapseLabel,
    required this.linkColor,
    required this.onToggle,
  });

  final String text;
  final TextStyle style;
  final int maxLines;
  final bool expanded;
  final String expandLabel;
  final String collapseLabel;
  final Color linkColor;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: maxLines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: constraints.maxWidth);
        final overflows = painter.didExceedMaxLines;
        painter.dispose();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              text,
              style: style,
              maxLines: expanded ? null : maxLines,
              overflow: expanded ? null : TextOverflow.ellipsis,
            ),
            if (overflows)
              // InkWell 带水波纹（走查：裸 GestureDetector 无按下反馈，
              // 读起来像正文不像链接）。
              Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: onToggle,
                  child: Container(
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.s1,
                    ),
                    alignment: Alignment.centerLeft,
                    child: Text(
                      expanded ? collapseLabel : expandLabel,
                      style: style.copyWith(color: linkColor),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
