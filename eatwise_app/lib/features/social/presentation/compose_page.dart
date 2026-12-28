import 'dart:async';
import 'dart:typed_data';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/network/api_exception.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/busy_filled_button.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/record/recognition/data/photo_picker_gateway.dart';
import 'package:eatwise/features/social/application/feed_controller.dart';
import 'package:eatwise/features/social/application/post_polish_providers.dart';
import 'package:eatwise/features/social/application/post_polish_service.dart';
import 'package:eatwise/features/social/data/draft_store.dart';
import 'package:eatwise/features/social/data/post_retry_store.dart';
import 'package:eatwise/features/social/domain/social_avatars.dart';
import 'package:eatwise/features/streak/application/streak_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 打卡配图选择（复用 M3 拍照/相册抽象，便于测试注入 fake）。
final composePhotoPickerProvider = Provider<PhotoPickerGateway>((ref) {
  return ImagePickerPhotoGateway();
});

/// 打卡发布页（M5：文字 ≤500 字计数 + 配图 + streak 徽章 + 乐观发布）。
///
/// 配图链路：选图即上传（POST /uploads，U1）→ 拿到 `/v1/uploads/<id>` →
/// 发布时作为 imageUrls 上行。上传中禁用发布（避免发出缺图帖），失败提供
/// 就地重试，且发布时可选「不带图发布」（失败不阻断文字发布）；预览恒用
/// 本地字节。AI 润色（端侧视觉模型，结合配图）回填输入框，可一键撤销。
class ComposePage extends ConsumerWidget {
  const ComposePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      _AccountDraft(key: ValueKey(ref.watch(authUserIdProvider)));
}

class _AccountDraft extends ConsumerStatefulWidget {
  const _AccountDraft({required super.key});
  @override
  ConsumerState<_AccountDraft> createState() => _ComposePageState();
}

class _ComposePageState extends ConsumerState<_AccountDraft>
    with WidgetsBindingObserver {
  String? _message;
  bool _unconfirmed = false;
  String? get _failure => _unconfirmed
      ? Translations.of(context).social.compose.publishUnconfirmed
      : _message;
  set _failure(String? value) {
    _message = value;
    _unconfirmed = false;
  }

  static const int maxChars = 500;

  final TextEditingController _controller = TextEditingController();
  Uint8List? _photo;
  String? _photoUrl;
  bool _uploading = false;

  /// 上传失败文案（服务端本地化 message 优先，网络类失败用本地兜底文案）。
  String? _uploadError;

  /// 上传代际：移除/换图后丢弃在途回调，避免旧图 URL 覆盖新图。
  int _uploadSeq = 0;

  /// AI 润色在途标志 + 当前阶段（null = 不在润色）。
  bool _polishing = false;
  PostPolishPhase? _polishPhase;
  int _textRevision = 0;

  /// 润色前原文（撤销用；一次撤销后清空，再润色重新快照）。
  String? _prePolishText;

  /// 匿名发布开关 + 预设头像选择（开启匿名时才可见/上行）。
  bool _anonymous = false;
  int _avatarId = 0;

  late final String _uid;
  late final DraftStore _cache;
  Timer? _saveTimer;
  bool _storageError = false;
  bool _changed = false;
  bool _review = false;
  bool _checking = false;
  bool _needsCandidate = false;
  String? _markedText;

  final _optionsKey = GlobalKey();
  bool _revealOptions = false;
  void _showOptions() {
    _revealOptions = true;
    FocusScope.of(context).unfocus();
  }

  TextEditingValue? _suspended;
  bool get _composing =>
      _controller.value.isComposingRangeValid &&
      !_controller.value.composing.isCollapsed;
  void _inputChanged() {
    if (_suspended != null) return;
    final marked = _markedText;
    // Some keyboards end composition on rotation without replacing the text.
    if (marked != null && !_composing && marked == _controller.text) {
      _review = true;
    }
    _markedText = _composing ? _controller.text : null;
    if (!_composing) _needsCandidate = false;
    if ((marked != null) != _composing && mounted) setState(() {});
    _scheduleSave();
  }

  void _scheduleSave() {
    if (_finished || _uid == 'anonymous') return;
    _changed = true;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 350), _flush);
  }

  void _flush() {
    if (!_changed || _finished) return;
    final ok = _remember();
    if (mounted && _storageError == ok) setState(() => _storageError = !ok);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final original = _suspended;
      if (original != null) {
        if (_controller.text != original.text) {
          _controller.value = TextEditingValue(
            text: original.text,
            selection: original.selection,
          );
          _review = true;
        }
        _suspended = null;
        if (!_composing) {
          _markedText = null;
          _review = true;
          _scheduleSave();
        }
        if (mounted) setState(() {});
      }
    } else {
      if (_composing && _suspended == null) {
        _changed = true;
        _flush();
        _suspended = _controller.value;
      } else {
        _flush();
      }
    }
  }

  bool get _dirty => _controller.text.isNotEmpty || _photo != null;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _uid = ref.read(authUserIdProvider);
    _cache = ref.read(draftStoreProvider);
    WidgetsBinding.instance.addObserver(this);
    PostDraft? draft;
    try {
      draft = _cache.read(_uid);
    } on Object {
      _storageError = true;
    }
    if (draft != null) _controller.text = draft.text;
    _controller.addListener(_inputChanged);
    if (draft == null) return;
    _photo = draft.photo;
    _photoUrl = draft.url;
    _anonymous = draft.anonymous;
    _avatarId = draft.avatar;
    _unconfirmed = draft.uncertain;
    _review = draft.composing;
  }

  bool _remember() {
    _saveTimer?.cancel();
    if (_finished || _uid == 'anonymous' || !_changed) return true;
    try {
      if (!_dirty && _suspended == null) {
        _cache.remove(_uid);
        _changed = false;
        return true;
      }
      _cache.save(_uid, (
        text: _suspended?.text ?? _controller.text,
        photo: _photo,
        url: _photoUrl,
        anonymous: _anonymous,
        avatar: _avatarId,
        uncertain: _unconfirmed,
        composing: _review || _composing || _suspended != null,
      ));
      _changed = false;
      return true;
    } on Object {
      return false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _remember();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _pickPhoto() async {
    if (_submitting) return;
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final bytes = await ref
          .read(composePhotoPickerProvider)
          .pick(PhotoSource.gallery);
      if (bytes == null || !mounted || _submitting) return;
      setState(() {
        _failure = null;
        _photo = bytes;
        _scheduleSave();
        _photoUrl = null;
      });
      await _uploadPhoto(bytes);
    } on PhotoPermissionDeniedException {
      // 权限拒绝不阻断文字发布（§4.3 降级）。
    }
  }

  /// 上传图片（U1）。失败只影响配图，不阻断文字发布路径。
  Future<void> _uploadPhoto(Uint8List bytes) async {
    if (_submitting) return;
    final seq = ++_uploadSeq;
    setState(() {
      _failure = null;
      _uploading = true;
      _uploadError = null;
    });
    try {
      final uploaded = await ref.read(uploadApiProvider).uploadImage(bytes);
      if (!mounted || seq != _uploadSeq) return;
      setState(() {
        _photoUrl = uploaded.url;
        _scheduleSave();
        _uploading = false;
      });
    } on ApiException catch (e) {
      if (!mounted || seq != _uploadSeq) return;
      // 业务错误（超限/非法类型）直接上屏服务端双语 message（D-15）。
      setState(() {
        _uploading = false;
        _uploadError = e.message;
      });
    } on Object {
      if (!mounted || seq != _uploadSeq) return;
      setState(() {
        _uploading = false;
        _uploadError = Translations.of(
          context,
        ).social.compose.photoUploadFailed;
      });
    }
  }

  /// AI 润色：端侧视觉模型结合原文 + 配图生成文案，成功回填输入框。
  /// 撤销入口为输入区旁的常驻「撤销润色」按钮（非 snackbar——黑色条会压着
  /// 键盘长期占屏，且过期快照会在用户继续编辑后覆盖新文字）；
  /// 任何后续编辑即作废旧快照。
  Future<void> _polish() async {
    final t = Translations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final service = ref.read(postPolishServiceProvider);
    final text = _controller.text.trim();
    if (service == null || _polishing || _submitting || text.isEmpty) return;
    final revision = _textRevision;
    // 润色期间收键盘：模型推理可能持续数秒，键盘悬空占屏。
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _polishing = true;
      _polishPhase = null;
    });
    service.onPhaseChanged = (phase) {
      if (mounted) setState(() => _polishPhase = phase);
    };
    PostPolishResult result;
    try {
      result = await service.polish(text, imageBytes: _photo);
    } finally {
      service.onPhaseChanged = null;
    }
    if (!mounted) return;
    if (revision != _textRevision) {
      setState(() {
        _polishing = false;
        _polishPhase = null;
      });
      return;
    }
    switch (result) {
      case PostPolishOk(:final text):
        setState(() {
          _prePolishText = _controller.text;
          _failure = null;
          _controller.value = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          );
          _polishing = false;
          _polishPhase = null;
        });
        messenger.showSnackBar(
          SnackBar(
            content: Text(t.social.compose.polishDone),
            duration: const Duration(seconds: 2),
          ),
        );
      case PostPolishUnavailable():
        setState(() {
          _polishing = false;
          _polishPhase = null;
        });
        messenger.showSnackBar(
          SnackBar(content: Text(t.social.compose.polishFailed)),
        );
    }
  }

  /// 撤销润色：回填润色前原文（输入区旁常驻「撤销润色」按钮触发）。
  /// 快照在任何后续编辑时作废（onChanged），不会覆盖用户新文字。
  void _undoPolish() {
    if (_submitting) return;
    final original = _prePolishText;
    if (original == null) return;
    setState(() {
      _prePolishText = null;
      _failure = null;
      _controller.value = TextEditingValue(
        text: original,
        selection: TextSelection.collapsed(offset: original.length),
      );
    });
  }

  Future<void> _publish() async {
    if (_checking ||
        _submitting ||
        _polishing ||
        _uploading ||
        _suspended != null) {
      return;
    }
    final t = Translations.of(context);
    if (_composing) {
      setState(() => _needsCandidate = true);
      return;
    }
    if (_review && _controller.text.trim().isNotEmpty) {
      final snapshot = _controller.text;
      final epoch = ref.read(tokenStoreProvider).sessionEpoch;
      final route = ModalRoute.of(context);
      _checking = true;
      bool? confirmed;
      try {
        confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => Consumer(
            builder: (ctx, ref, _) {
              if (!mounted || ref.watch(authUserIdProvider) != _uid) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
                    Navigator.pop(ctx, false);
                  }
                });
                return const SizedBox.shrink();
              }
              return AlertDialog(
                scrollable: true,
                title: Text(t.social.compose.reviewInput),
                content: Text(snapshot),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(t.social.compose.editInput),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(t.social.compose.confirmInput),
                  ),
                ],
              );
            },
          ),
        );
      } finally {
        _checking = false;
      }
      if (!mounted ||
          confirmed != true ||
          route?.isCurrent == false ||
          _controller.text != snapshot ||
          _composing ||
          _suspended != null ||
          _submitting ||
          _uploading ||
          _polishing ||
          ref.read(authUserIdProvider) != _uid ||
          ref.read(tokenStoreProvider).sessionEpoch != epoch) {
        return;
      }
      setState(() => _review = false);
      _scheduleSave();
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final text = _controller.text.trim();
    final messenger = ScaffoldMessenger.of(context);
    if (text.isEmpty) {
      messenger.showSnackBar(
        SnackBar(content: Text(t.social.compose.emptyText)),
      );
      return;
    }

    // Freeze every submitted field before the first await, including the
    // confirmation that permits publishing after an image upload failed.
    final hasPhoto = _photo != null;
    final imageUrl = _photoUrl;
    final anonymous = _anonymous;
    final avatarId = anonymous ? _avatarId : null;
    _failure = null;
    final uid = ref.read(authUserIdProvider);
    final epoch = ref.read(tokenStoreProvider).sessionEpoch;
    bool sessionChanged() =>
        epoch != ref.read(tokenStoreProvider).sessionEpoch ||
        uid != ref.read(authUserIdProvider);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    final streakDays = ref.read(streakControllerProvider).currentStreak;
    _flush();
    setState(() => _submitting = true);
    try {
      if (hasPhoto && imageUrl == null) {
        final dropPhoto = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            content: Text(t.social.compose.photoUploadFailedBody),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(t.common.action.cancel),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(t.social.compose.publishWithoutPhoto),
              ),
            ],
          ),
        );
        if (!mounted || route?.isCurrent == false || dropPhoto != true) return;
        // Omit the image only from this request; a failed publication must
        // preserve the original photo and upload retry controls in the draft.
      }
      if (sessionChanged()) return;
      final retries = ref.read(postRetryStoreProvider);
      final PostAttempt attempt;
      try {
        attempt = await retries.prepare(
          uid: uid,
          text: text,
          anonymous: anonymous,
          avatarId: avatarId,
          imageUrl: imageUrl,
          photo: _photo,
        );
      } on Object {
        _failure = t.social.compose.publishFailed;
        return;
      }
      if (!mounted || route?.isCurrent == false || sessionChanged()) {
        return;
      }
      final url = attempt.imageUrl;
      final result = await ref
          .read(feedControllerProvider.notifier)
          .publish(
            clientRequestId: attempt.id,
            text: text,
            imageUrls: url == null ? const <String>[] : <String>[url],
            streakDays: streakDays > 0 ? streakDays : null,
            anonymous: anonymous,
            avatarId: avatarId,
          );
      if (result is! PublishFailed || !result.unconfirmed) {
        try {
          await retries.resolve(attempt);
        } on Object {
          // A confirmed response remains authoritative if cleanup fails.
        }
      }
      if (result is PublishOk) {
        try {
          final stored = _cache.read(uid);
          if (stored != null &&
              stored.text.trim() == text &&
              identical(stored.photo, _photo) &&
              stored.anonymous == anonymous &&
              (!anonymous || stored.avatar == avatarId)) {
            _cache.remove(uid);
          }
        } on Object {
          _storageError = true;
        }
        if (mounted && !sessionChanged() && route?.isCurrent == false) {
          _controller.clear();
          _photo = null;
          _photoUrl = null;
          _anonymous = false;
          _avatarId = 0;
          _prePolishText = null;
          _failure = null;
        }
      }
      if (!mounted || route?.isCurrent == false || sessionChanged()) {
        return;
      }
      switch (result) {
        case PublishOk(:final post):
          _finished = true;
          if (_storageError) {
            messenger.showSnackBar(
              SnackBar(content: Text(t.social.compose.storageError)),
            );
          }
          navigator.pop();
          if (post.auditStatus == 'pending') {
            messenger.showSnackBar(
              SnackBar(content: Text(t.social.compose.submittedForReview)),
            );
          }
        case PublishRejected(:final message):
          _failure = message;
        case PublishFailed(:final unconfirmed):
          _failure = unconfirmed
              ? t.social.compose.publishUnconfirmed
              : t.social.compose.publishFailed;
          _unconfirmed = unconfirmed;
          _scheduleSave();
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  bool _submitting = false;
  bool _leaving = false;
  Future<void> _confirmExit(Translations t) async {
    if (_leaving || _submitting || !_dirty) return;
    _leaving = true;
    final route = ModalRoute.of(context);
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        content: Text(
          _uid == 'anonymous'
              ? t.social.compose.leaveDraft
              : t.social.compose.keepPrompt,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t.common.action.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t.social.compose.discardDraft),
          ),
          if (_uid != 'anonymous')
            FilledButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(t.social.compose.keepDraft),
            ),
        ],
      ),
    );
    _leaving = false;
    if (discard != null &&
        mounted &&
        route?.isCurrent == true &&
        !_submitting &&
        _dirty) {
      try {
        if (discard) {
          _cache.remove(_uid);
        } else if (!_remember()) {
          setState(() => _storageError = true);
          return;
        }
      } on Object {
        setState(() => _storageError = true);
        return;
      }
      _finished = true;
      Navigator.pop(context);
    }
  }

  /// 配图区：本地预览（上传前）→ 网络图（上传后）+ 上传态/失败重试。
  Widget _buildPhotoSection(Translations t) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final photo = _photo;
    if (photo == null) {
      return OutlinedButton.icon(
        onPressed: _submitting ? null : _pickPhoto,
        icon: const Icon(Icons.photo_library_rounded),
        label: Text(t.social.compose.addPhoto),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(AppSpacing.s12),
        ),
      );
    }

    return Column(
      children: <Widget>[
        Stack(
          children: <Widget>[
            ClipRRect(
              borderRadius: radii.rMd,
              // 预览恒用本地字节：选图即刻可见，上传成功切网络图在
              // 自签证书下反而引入加载失败面（无收益）。
              child: Image.memory(
                photo,
                height: 180,
                width: double.infinity,
                fit: BoxFit.cover,
              ),
            ),
            if (_uploading)
              Positioned.fill(
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.45),
                  child: Center(
                    child: Semantics(
                      label: t.social.compose.photoUploading,
                      child: const SizedBox(
                        height: 28,
                        width: 28,
                        child: CircularProgressIndicator(strokeWidth: 3),
                      ),
                    ),
                  ),
                ),
              ),
            Positioned(
              top: AppSpacing.s1,
              right: AppSpacing.s1,
              child: IconButton.filled(
                icon: const Icon(Icons.close),
                tooltip: t.social.compose.removePhoto,
                onPressed: _submitting
                    ? null
                    : () => setState(() {
                        // 递增代际作废在途上传，已上传的图不回收（帖子里可复用）。
                        _uploadSeq++;
                        _scheduleSave();
                        _failure = null;
                        _photo = null;
                        _photoUrl = null;
                        _uploading = false;
                        _uploadError = null;
                      }),
              ),
            ),
          ],
        ),
        if (_uploadError != null ||
            (!_uploading && _photoUrl == null)) ...<Widget>[
          const SizedBox(height: AppSpacing.s2),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  _uploadError ?? t.social.compose.photoUploadFailed,
                  style: textStyles.textSm.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _submitting ? null : () => _uploadPhoto(photo),
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(t.social.compose.retryUpload),
              ),
            ],
          ),
        ],
      ],
    );
  }

  /// 匿名区：开关 + 开启后展开预设头像横选（微信/QQ 式默认头像，
  /// 发帖时选定即固定跟帖）。关闭匿名则整段收起，发布不带匿名参数。
  Widget _buildAnonymousSection(
    Translations t,
    AppColors colors,
    AppTextStyles textStyles,
  ) {
    return Column(
      children: <Widget>[
        SwitchListTile.adaptive(
          value: _anonymous,
          onChanged: _submitting
              ? null
              : (v) => setState(() {
                  _failure = null;
                  _anonymous = v;
                  _scheduleSave();
                }),
          title: Text(t.social.compose.anonymous, style: textStyles.textBase),
          subtitle: Text(
            t.social.feed.anonymousPoster,
            style: textStyles.textXs.copyWith(color: colors.textSecondary),
          ),
          activeThumbColor: colors.brandPrimary,
          contentPadding: EdgeInsets.zero,
        ),
        if (_anonymous) ...<Widget>[
          const SizedBox(height: AppSpacing.s1),
          Text(
            t.social.compose.pickAvatar,
            style: textStyles.textXs.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: AppSpacing.s2),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: <Widget>[
                for (var i = 0; i < kSocialAvatars.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: AppSpacing.s2),
                    child: Semantics(
                      button: true,
                      selected: _avatarId == i,
                      // 头像无语义名（纯图形），无障碍按序号播报。
                      label: '${t.social.compose.pickAvatar} ${i + 1}',
                      child: InkWell(
                        onTap: _submitting
                            ? null
                            : () => setState(() {
                                _failure = null;
                                _avatarId = i;
                                _scheduleSave();
                              }),
                        customBorder: const CircleBorder(),
                        child: CircleAvatar(
                          radius: 22,
                          backgroundColor: kSocialAvatars[i].background,
                          child: Icon(
                            kSocialAvatars[i].icon,
                            color: readableForeground(
                              kSocialAvatars[i].background,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    final streak = ref.watch(streakControllerProvider);

    final compact =
        MediaQuery.viewInsetsOf(context).bottom > 0 &&
        MediaQuery.sizeOf(context).height -
                MediaQuery.viewInsetsOf(context).bottom <
            320;
    if (!compact && _revealOptions) {
      _revealOptions = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final anchor = _optionsKey.currentContext;
        if (anchor != null) {
          unawaited(Scrollable.ensureVisible(anchor, alignment: 0.12));
        }
      });
    }
    return PopScope(
      canPop: !_submitting && !_dirty,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _dirty && !_submitting) unawaited(_confirmExit(t));
      },
      child: Scaffold(
        backgroundColor: colors.bgPrimary,
        appBar: compact
            ? null
            : AppBar(
                backgroundColor: colors.bgPrimary,
                title: Text(t.social.compose.title, style: textStyles.textXl),
              ),
        body: SafeArea(
          child: Row(
            children: [
              Expanded(
                child: ListView(
                  padding: EdgeInsets.all(compact ? 4 : AppSpacing.s4),
                  children: <Widget>[
                    if (!compact)
                      // streak 徽章（D-12：打卡带连续天数；0 不显示数字徽章，改引导文案 4.2）。
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.s3),
                        decoration: BoxDecoration(
                          color: colors.brandAccent.withValues(alpha: 0.12),
                          borderRadius: radii.rMd,
                        ),
                        child: Row(
                          children: <Widget>[
                            Icon(
                              Icons.local_fire_department,
                              color: colors.brandAccent,
                            ),
                            const SizedBox(width: AppSpacing.s2),
                            Expanded(
                              child: Text(
                                streak.currentStreak > 0
                                    ? t.social.compose.streakBadge(
                                        days: streak.currentStreak,
                                      )
                                    : t.social.compose.noStreak,
                                style: textStyles.textSm,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (!compact) const SizedBox(height: AppSpacing.s4),
                    // 输入卡（白卡承载：正文输入 + AI 润色 + 配图 + 匿名开关；
                    // 输入框装饰由主题 inputDecorationTheme 统一 rMd 填充描边）。
                    // Material 在外（ListTile 水波纹/背景需要 Material 祖先，与
                    // _ProfileHeaderCard 同构），阴影走内层 Container 装饰。
                    Material(
                      key: const ValueKey('compose-editor'),
                      color: colors.bgSecondary,
                      borderRadius: radii.rLg,
                      child: Container(
                        padding: EdgeInsets.all(compact ? 4 : AppSpacing.s4),
                        decoration: AppSurfaces.card(
                          colors,
                          shadows,
                          onMaterial: true,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            // 文字输入（≤500 字计数，契约 §3.9 C1）。
                            TextField(
                              controller: _controller,
                              readOnly: _submitting,
                              minLines: compact ? 1 : 6,
                              maxLines: compact
                                  ? (_review || _composing ? 2 : 3)
                                  : 6,
                              scrollPadding: EdgeInsets.all(compact ? 4 : 20),
                              maxLength: maxChars,
                              buildCounter:
                                  (
                                    context, {
                                    required currentLength,
                                    required isFocused,
                                    maxLength,
                                  }) => compact
                                  ? null
                                  : Text(
                                      t.social.compose.charCount(
                                        n: currentLength,
                                      ),
                                      style: textStyles.textXs.copyWith(
                                        color: colors.textSecondary,
                                      ),
                                    ),
                              // 点输入框外任意处收键盘（iOS 无返回手势收起，缺它键盘关不掉）。
                              onTapOutside: (_) =>
                                  FocusManager.instance.primaryFocus?.unfocus(),
                              // 任何编辑作废润色前快照（撤销入口随之消失，不会覆盖新文字）。
                              onChanged: (_) {
                                if (_suspended != null) return;
                                _review = false;
                                _failure = null;
                                _textRevision++;
                                _prePolishText = null;
                                setState(() {});
                              },
                              decoration: InputDecoration(
                                isDense: compact,
                                contentPadding: compact
                                    ? const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 6,
                                      )
                                    : null,
                                errorText: _storageError
                                    ? t.social.compose.storageError
                                    : null,
                                helperText: _composing
                                    ? (_needsCandidate
                                          ? t.social.compose.finishInput
                                          : t.social.compose.imeHint)
                                    : _review
                                    ? t.social.compose.reviewInput
                                    : null,
                                helperMaxLines: 2,
                                hintText: t.social.compose.hint,
                              ),
                            ),
                            // AI 润色（端侧视觉模型；服务为 null = 开关关/模型未就绪 →
                            // 隐藏入口）；润色成功后出现常驻「撤销润色」，继续编辑即消失。
                            if (!compact &&
                                ref.watch(postPolishServiceProvider) !=
                                    null) ...<Widget>[
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton.icon(
                                  onPressed:
                                      _polishing ||
                                          _submitting ||
                                          _controller.text.trim().isEmpty
                                      ? null
                                      : _polish,
                                  icon: _polishing
                                      ? const SizedBox(
                                          height: 14,
                                          width: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Icon(
                                          Icons.auto_fix_high_rounded,
                                          size: 18,
                                        ),
                                  label: Text(switch ((
                                    _polishing,
                                    _polishPhase,
                                  )) {
                                    (true, PostPolishPhase.loadingModel) =>
                                      t.social.compose.polishLoadingModel,
                                    (true, _) =>
                                      t.social.compose.polishInferring,
                                    (false, _) => t.social.compose.polish,
                                  }),
                                ),
                              ),
                              if (_prePolishText != null)
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: TextButton.icon(
                                    onPressed: _submitting ? null : _undoPolish,
                                    icon: const Icon(Icons.undo, size: 18),
                                    label: Text(t.social.compose.polishUndo),
                                  ),
                                ),
                            ],
                            if (!compact) ...[
                              const SizedBox(height: AppSpacing.s2),
                              // 配图：选图即上传，上传中禁用发布；失败可重试或不带图发布。
                              KeyedSubtree(
                                key: _optionsKey,
                                child: _buildPhotoSection(t),
                              ),
                              if (_photo != null)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    top: AppSpacing.s2,
                                  ),
                                  child: Text(
                                    t.social.compose.photoReviewHint,
                                    style: textStyles.textSm.copyWith(
                                      color: colors.textSecondary,
                                    ),
                                  ),
                                ),
                              const SizedBox(height: AppSpacing.s2),
                              // 匿名发布 + 默认头像选择。
                              _buildAnonymousSection(t, colors, textStyles),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (!compact) ...[
                      const SizedBox(height: AppSpacing.s6),
                      TextFieldTapRegion(
                        child: BusyFilledButton(
                          label: _unconfirmed
                              ? t.social.compose.retryDraft
                              : _photo != null
                              ? t.social.compose.submitForReview
                              : t.social.compose.publish,
                          busyLabel: _photo != null
                              ? t.social.compose.submitForReview
                              : t.social.compose.publish,
                          busy: _submitting || _uploading || _polishing,
                          onPressed: _publish,
                        ),
                      ),
                    ],
                    if (_failure != null)
                      Semantics(
                        liveRegion: true,
                        child: Padding(
                          padding: const EdgeInsets.only(top: AppSpacing.s3),
                          child: Text(
                            _failure!,
                            style: textStyles.textSm.copyWith(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      ),
                    if (_unconfirmed)
                      Text(
                        t.social.compose.leaveDraft,
                        style: textStyles.textSm.copyWith(
                          color: colors.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              if (compact)
                SizedBox(
                  width: MediaQuery.sizeOf(context).width > 500 ? 152 : 100,
                  child: SingleChildScrollView(
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      children: [
                        IconButton.filledTonal(
                          tooltip: t.record.weight.hideKeys,
                          icon: const Icon(Icons.keyboard_hide_outlined),
                          onPressed: () => FocusScope.of(context).unfocus(),
                        ),
                        IconButton(
                          tooltip: t.social.compose.options,
                          icon: Icon(
                            _anonymous
                                ? Icons.visibility_off_outlined
                                : Icons.tune,
                          ),
                          onPressed: _showOptions,
                        ),
                        TextFieldTapRegion(
                          child: IconButton.filled(
                            tooltip: _unconfirmed
                                ? t.social.compose.retryDraft
                                : _photo != null
                                ? t.social.compose.submitForReview
                                : t.social.compose.publish,
                            icon: const Icon(Icons.send_outlined),
                            onPressed: _submitting || _uploading || _polishing
                                ? null
                                : _publish,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
