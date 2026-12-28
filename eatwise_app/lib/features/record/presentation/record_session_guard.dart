import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Root navigator sheets outlive their caller. Hide a stale editor immediately,
/// then remove only its own route, even when another dialog is on top.
class RecordSessionGuard extends ConsumerWidget {
  const RecordSessionGuard({
    required this.owner,
    required this.child,
    super.key,
  });
  final RecordRepository owner;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (identical(owner, ref.watch(recordRepositoryProvider))) return child;
    final route = ModalRoute.of(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    });
    return const SizedBox.shrink();
  }
}
