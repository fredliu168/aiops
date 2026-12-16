part of 'main.dart';

/// Explicit desktop paste bindings, including Ctrl+V on macOS.
/// The native text field keeps its normal editing actions and context menu.
class ClipboardTextField extends StatefulWidget {
  const ClipboardTextField({
    super.key,
    required this.controller,
    required this.decoration,
    this.keyboardType,
    this.obscureText = false,
    this.autofocus = false,
    this.style,
    this.maxLines = 1,
    this.onChanged,
  });
  final TextEditingController controller;
  final InputDecoration decoration;
  final TextInputType? keyboardType;
  final bool obscureText;
  final bool autofocus;
  final TextStyle? style;
  final int maxLines;
  final ValueChanged<String>? onChanged;
  @override
  State<ClipboardTextField> createState() => _ClipboardTextFieldState();
}

class _ClipboardTextFieldState extends State<ClipboardTextField> {
  final focus = FocusNode();
  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  Future<void> paste() async {
    if (!focus.hasFocus) return;
    final controller = widget.controller;
    final before = controller.value;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted ||
        !focus.hasFocus ||
        widget.controller != controller ||
        controller.value != before ||
        data?.text == null ||
        data!.text!.isEmpty) {
      return;
    }
    final text = data.text!;
    final selection = before.selection;
    final start = selection.isValid
        ? selection.start.clamp(0, before.text.length)
        : before.text.length;
    final end = selection.isValid
        ? selection.end.clamp(0, before.text.length)
        : before.text.length;
    controller.value = TextEditingValue(
      text: before.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
      composing: TextRange.empty,
    );
    widget.onChanged?.call(controller.text);
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyV, meta: true): paste,
      const SingleActivator(LogicalKeyboardKey.keyV, control: true): paste,
    },
    child: TextField(
      controller: widget.controller,
      focusNode: focus,
      autofocus: widget.autofocus,
      style: widget.style,
      minLines: 1,
      maxLines: widget.maxLines,
      onChanged: widget.onChanged,
      decoration: widget.decoration,
      keyboardType: widget.keyboardType,
      obscureText: widget.obscureText,
      autocorrect: !widget.obscureText,
      enableSuggestions: !widget.obscureText,
    ),
  );
}
