import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class HealthPermission extends ConsumerWidget {
  const HealthPermission({this.sheet = false, super.key});
  final bool sheet;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    return Column(
      mainAxisSize: sheet ? MainAxisSize.min : MainAxisSize.max,
      children: [
        Flexible(
          fit: sheet ? FlexFit.loose : FlexFit.tight,
          child: ListView(
            shrinkWrap: sheet,
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
            children: [
              Text(
                t.legal.consent.healthTitle,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 12),
              Text(t.legal.consent.healthBody),
            ],
          ),
        ),
        if (sheet)
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t.record.pending.later),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 12),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: () => ref
                  .read(privacyConsentControllerProvider.notifier)
                  .setHealthDataGranted(true),
              child: Text(t.settings.privacy.allowHealth),
            ),
          ),
        ),
      ],
    );
  }
}
