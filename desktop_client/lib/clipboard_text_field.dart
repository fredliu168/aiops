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
  });
  final TextEditingController controller;
  final InputDecoration decoration;
  final TextInputType? keyboardType;
  final bool obscureText;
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
      decoration: widget.decoration,
      keyboardType: widget.keyboardType,
      obscureText: widget.obscureText,
      autocorrect: !widget.obscureText,
      enableSuggestions: !widget.obscureText,
    ),
  );
}

/// Dialog pop resolves before the route's exit animation. Retain controllers
/// until the text fields have actually been removed from the widget tree.
class _DialogTextControllers extends StatefulWidget {
  const _DialogTextControllers({
    required this.controllers,
    required this.child,
  });
  final List<TextEditingController> controllers;
  final Widget child;
  @override
  State<_DialogTextControllers> createState() => _DialogTextControllersState();
}

class _DialogTextControllersState extends State<_DialogTextControllers> {
  @override
  void dispose() {
    for (final controller in widget.controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
