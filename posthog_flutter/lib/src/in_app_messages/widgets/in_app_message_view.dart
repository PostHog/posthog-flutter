import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../in_app_message.dart';

/// Resolves the colors for [message] from the device's brightness.
PostHogInAppMessagePalette resolveInAppPalette(
  BuildContext context,
  PostHogInAppMessage message,
) =>
    message.theme.resolve(MediaQuery.platformBrightnessOf(context));

double inAppCornerRadius(PostHogInAppMessage message, {double fallback = 12}) =>
    message.theme.cornerRadius ?? fallback;

/// A message's pages with its buttons. Multiple pages become a swipeable
/// carousel with dots.
class InAppMessageView extends StatefulWidget {
  const InAppMessageView({
    super.key,
    required this.message,
    required this.onButton,
    required this.onLink,
    this.onClose,
    this.carouselHeight = 320,
    this.expand = false,
    this.padding = const EdgeInsets.all(20),
  });

  final PostHogInAppMessage message;
  final ValueChanged<PostHogInAppMessageButton> onButton;
  final ValueChanged<String> onLink;

  /// Shows a close button when set.
  final VoidCallback? onClose;

  /// Height of the carousel when the view is not [expand]ed.
  final double carouselHeight;

  /// Fill the available height, for full screen messages.
  final bool expand;
  final EdgeInsets padding;

  @override
  State<InAppMessageView> createState() => _InAppMessageViewState();
}

class _InAppMessageViewState extends State<InAppMessageView> {
  final _controller = PageController();
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final palette = resolveInAppPalette(context, message);
    final pages = message.pages;

    Widget pageAt(int index) => _InAppPage(
          page: pages[index],
          palette: palette,
          fontFamily: message.theme.fontFamily,
          radius: inAppCornerRadius(message),
          onButton: widget.onButton,
          onLink: widget.onLink,
          buttonAlignment: message.buttonAlignment,
          // Leave room for the close button on the first line.
          titleEndInset: widget.onClose == null ? 0 : 28,
        );

    Widget content;
    if (pages.length == 1) {
      content = widget.expand
          ? SingleChildScrollView(padding: widget.padding, child: pageAt(0))
          : Padding(padding: widget.padding, child: pageAt(0));
    } else {
      final carousel = PageView.builder(
        key: const ValueKey('posthog-in-app-carousel'),
        controller: _controller,
        itemCount: pages.length,
        onPageChanged: (index) => setState(() => _page = index),
        itemBuilder: (context, index) => SingleChildScrollView(
          padding: widget.padding,
          child: pageAt(index),
        ),
      );
      content = Column(
        mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
        children: [
          if (widget.expand)
            Expanded(child: carousel)
          else
            SizedBox(height: widget.carouselHeight, child: carousel),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: _Dots(
              count: pages.length,
              current: _page,
              color: palette.text!,
              onTap: (index) => _controller.animateToPage(
                index,
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeOut,
              ),
            ),
          ),
        ],
      );
    }

    final onClose = widget.onClose;
    if (onClose == null) return content;
    return Stack(
      children: [
        content,
        Positioned(
          top: 4,
          right: 4,
          child: IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            icon: Icon(Icons.close, color: palette.text, size: 20),
            onPressed: onClose,
          ),
        ),
      ],
    );
  }
}

class _InAppPage extends StatelessWidget {
  const _InAppPage({
    required this.page,
    required this.palette,
    required this.fontFamily,
    required this.radius,
    required this.onButton,
    required this.onLink,
    required this.titleEndInset,
    this.buttonAlignment,
  });

  final PostHogInAppMessagePage page;
  final String? buttonAlignment;
  final PostHogInAppMessagePalette palette;
  final String? fontFamily;
  final double radius;
  final ValueChanged<PostHogInAppMessageButton> onButton;
  final ValueChanged<String> onLink;
  final double titleEndInset;

  @override
  Widget build(BuildContext context) {
    final textColor = palette.text!;
    final imageUrl = page.imageUrl;
    final title = page.title;
    final body = page.body;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (imageUrl != null)
          Padding(
            padding: EdgeInsets.only(bottom: 12, right: titleEndInset),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(radius / 2),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 180),
                child: Image.network(
                  imageUrl,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        if (title != null)
          Padding(
            padding: EdgeInsets.only(
              right: imageUrl == null ? titleEndInset : 0,
              bottom: 8,
            ),
            child: Text(
              title,
              style: TextStyle(
                color: textColor,
                fontFamily: fontFamily,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        if (body != null)
          InAppMarkdownText(
            body,
            style: TextStyle(
              color: textColor,
              fontFamily: fontFamily,
              fontSize: 15,
              height: 1.4,
            ),
            onLink: onLink,
          ),
        if (page.buttons.isNotEmpty) const SizedBox(height: 16),
        if (_wrapAlignment(buttonAlignment) case final alignment?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              alignment: alignment,
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final button in page.buttons)
                  _InAppButton(
                    button: button,
                    palette: palette,
                    fontFamily: fontFamily,
                    radius: radius,
                    fitted: true,
                    onPressed: () => onButton(button),
                  ),
              ],
            ),
          )
        else
          for (final button in page.buttons)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _InAppButton(
                button: button,
                palette: palette,
                fontFamily: fontFamily,
                radius: radius,
                onPressed: () => onButton(button),
              ),
            ),
      ],
    );
  }
}

/// Null for full width, which is also what a message without the field gets.
WrapAlignment? _wrapAlignment(String? alignment) => switch (alignment) {
      'left' => WrapAlignment.start,
      'center' => WrapAlignment.center,
      'right' => WrapAlignment.end,
      _ => null,
    };

class _InAppButton extends StatelessWidget {
  const _InAppButton({
    required this.button,
    required this.palette,
    required this.fontFamily,
    required this.radius,
    required this.onPressed,
    this.fitted = false,
  });

  /// Sized to its label instead of the full width.
  final bool fitted;

  final PostHogInAppMessageButton button;
  final PostHogInAppMessagePalette palette;
  final String? fontFamily;
  final double radius;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(radius / 1.5),
    );
    final label = Text(button.label, style: TextStyle(fontFamily: fontFamily));
    if (button.isSecondary) {
      return OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          foregroundColor: palette.text,
          backgroundColor: Colors.transparent,
          side: BorderSide(color: palette.text!, width: 1),
          shape: shape,
          minimumSize: fitted ? const Size(64, 44) : const Size.fromHeight(44),
        ),
        child: label,
      );
    }
    return FilledButton(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        foregroundColor: palette.buttonText,
        backgroundColor: palette.buttonBackground,
        shape: shape,
        minimumSize: fitted ? const Size(64, 44) : const Size.fromHeight(44),
      ),
      child: label,
    );
  }
}

class _Dots extends StatelessWidget {
  const _Dots({
    required this.count,
    required this.current,
    required this.color,
    required this.onTap,
  });

  final int count;
  final int current;
  final Color color;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          GestureDetector(
            onTap: () => onTap(i),
            child: Semantics(
              label: 'Page ${i + 1} of $count',
              selected: i == current,
              child: Container(
                key: ValueKey('posthog-in-app-dot-$i'),
                width: 8,
                height: 8,
                margin: const EdgeInsets.symmetric(horizontal: 4),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: i == current ? color : color.withValues(alpha: 0.3),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

final _markdownPattern = RegExp(
  r'\*\*(.+?)\*\*|(?<![A-Za-z0-9])_(.+?)_(?![A-Za-z0-9])|\[([^\]]+)\]\(((?:[^()\s]|\([^()\s]*\))+)\)',
);

/// One run of styled text parsed from a message body.
typedef InAppTextRun = ({String text, bool bold, bool italic, String? link});

/// Parses the body's **bold**, _italic_ and [label](https://...) markup.
/// Links to anything other than http(s) render as plain text.
List<InAppTextRun> parseInAppMarkdown(String source) {
  final runs = <InAppTextRun>[];
  var index = 0;
  for (final match in _markdownPattern.allMatches(source)) {
    if (match.start > index) {
      runs.add((
        text: source.substring(index, match.start),
        bold: false,
        italic: false,
        link: null,
      ));
    }
    if (match.group(1) != null) {
      runs.add((text: match.group(1)!, bold: true, italic: false, link: null));
    } else if (match.group(2) != null) {
      runs.add((text: match.group(2)!, bold: false, italic: true, link: null));
    } else {
      final url = match.group(4)!;
      final scheme = Uri.tryParse(url)?.scheme.toLowerCase();
      runs.add((
        text: match.group(3)!,
        bold: false,
        italic: false,
        link: scheme == 'http' || scheme == 'https' ? url : null,
      ));
    }
    index = match.end;
  }
  if (index < source.length) {
    runs.add((
      text: source.substring(index),
      bold: false,
      italic: false,
      link: null,
    ));
  }
  return runs;
}

/// Renders a message body with its inline markup.
class InAppMarkdownText extends StatefulWidget {
  const InAppMarkdownText(
    this.source, {
    super.key,
    required this.style,
    required this.onLink,
  });

  final String source;
  final TextStyle style;
  final ValueChanged<String> onLink;

  @override
  State<InAppMarkdownText> createState() => _InAppMarkdownTextState();
}

class _InAppMarkdownTextState extends State<InAppMarkdownText> {
  final _recognizers = <TapGestureRecognizer>[];

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final spans = <InlineSpan>[];
    for (final run in parseInAppMarkdown(widget.source)) {
      final link = run.link;
      TapGestureRecognizer? recognizer;
      if (link != null) {
        recognizer = TapGestureRecognizer()..onTap = () => widget.onLink(link);
        _recognizers.add(recognizer);
      }
      spans.add(TextSpan(
        text: run.text,
        recognizer: recognizer,
        style: TextStyle(
          fontWeight: run.bold ? FontWeight.w700 : null,
          fontStyle: run.italic ? FontStyle.italic : null,
          decoration: link != null ? TextDecoration.underline : null,
        ),
      ));
    }
    return Text.rich(TextSpan(style: widget.style, children: spans));
  }
}
