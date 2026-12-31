import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Reposition after the viewport has laid out, including when a Scaffold
/// consumes viewInsets and only the keyboard height changes.
class ProfileNumberField extends StatefulWidget {
  const ProfileNumberField({
    super.key,
    this.inputKey,
    this.suggestion,
    required this.controller,
    required this.keyboardType,
    required this.decoration,
    required this.onChanged,
    this.next,
    this.node,
    this.inputFormatters,
    this.style,
  });
  final Key? inputKey;
  final String? suggestion;
  final TextEditingController controller;
  final TextInputType keyboardType;
  final InputDecoration decoration;
  final ValueChanged<String> onChanged;
  final FocusNode? node;
  final FocusNode? next;
  final List<TextInputFormatter>? inputFormatters;
  final TextStyle? style;

  @override
  State<ProfileNumberField> createState() => _ProfileNumberFieldState();
}

class _ProfileNumberFieldState extends State<ProfileNumberField>
    with WidgetsBindingObserver {
  final _own = FocusNode();
  FocusNode get _focus => widget.node ?? _own;
  bool _queued = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _focus.addListener(_reveal);
  }

  @override
  void didUpdateWidget(ProfileNumberField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.node != widget.node) {
      (oldWidget.node ?? _own).removeListener(_reveal);
      _focus.addListener(_reveal);
    }
    if (oldWidget.decoration.errorText != widget.decoration.errorText) {
      _reveal();
    }
  }

  @override
  void didChangeMetrics() => _reveal();

  void _reveal() {
    if (_queued || !_focus.hasFocus) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (!mounted ||
          !_focus.hasFocus ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      Scrollable.ensureVisible(
        context,
        alignment: MediaQuery.orientationOf(context) == Orientation.landscape
            ? .94
            : .45,
      );
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _focus.removeListener(_reveal);
    _own.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final labels = Translations.of(context).record.weight;
    final next = widget.next;
    return TextField(
      key: widget.inputKey,
      controller: widget.controller,
      focusNode: _focus,
      scrollPadding: const EdgeInsets.fromLTRB(16, 60, 16, 8),
      keyboardType: widget.keyboardType,
      inputFormatters: widget.inputFormatters,
      onChanged: widget.onChanged,
      style: widget.style,
      textInputAction: next == null
          ? TextInputAction.done
          : TextInputAction.next,
      onEditingComplete: next == null ? _focus.unfocus : next.requestFocus,
      decoration: widget.decoration.copyWith(
        errorMaxLines: 3,
        suffixIcon: widget.suggestion != null
            ? WeightSuggestion(
                controller: widget.controller,
                value: widget.suggestion!,
                onChanged: widget.onChanged,
              )
            : ListenableBuilder(
                listenable: _focus,
                builder: (context, _) => !_focus.hasFocus
                    ? const SizedBox.shrink()
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (next != null)
                            IconButton(
                              tooltip: labels.nextField,
                              icon: const Icon(Icons.arrow_forward_rounded),
                              onPressed: next.requestFocus,
                            ),
                          IconButton(
                            tooltip: labels.hideKeys,
                            icon: const Icon(Icons.keyboard_hide_outlined),
                            onPressed: _focus.unfocus,
                          ),
                        ],
                      ),
              ),
      ),
    );
  }
}

class WeightSuggestion extends StatelessWidget {
  const WeightSuggestion({
    super.key,
    required this.controller,
    required this.value,
    required this.onChanged,
  });
  final TextEditingController controller;
  final String value;
  final ValueChanged<String> onChanged;
  @override
  Widget build(BuildContext context) {
    final source = controller.text;
    return TextFieldTapRegion(
      child: TextButton.icon(
        key: const ValueKey('weight.suggestion'),
        onPressed: () {
          if (controller.text != source ||
              !controller.value.composing.isCollapsed) {
            return;
          }
          controller.value = TextEditingValue(
            text: value,
            selection: TextSelection.collapsed(offset: value.length),
          );
          onChanged(value);
        },
        icon: const Icon(Icons.edit_outlined, size: 16),
        label: Text(
          value,
          semanticsLabel:
              '${Translations.of(context).onboarding.profile.useSuggested} $value',
        ),
      ),
    );
  }
}
