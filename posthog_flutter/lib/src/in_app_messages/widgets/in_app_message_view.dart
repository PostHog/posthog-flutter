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
          InAppBodyText(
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

// Kept in step with the browser and React Native SDKs and the PostHog editor
// preview, so a body looks the same everywhere. It draws bold, italic, http(s)
// links and line breaks, shows the text of any other tag, and drops the content
// of tags that hold no text for people.
final _bodyToken = RegExp(
  r'''<!--[\s\S]*?(?:-->|$)|<(/?)([A-Za-z][^\s/>]*)((?:[^>"']|"[^"]*"|'[^']*')*)>|([^<]+|<)''',
);
final _hrefAttribute = RegExp(
  r'''\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))''',
  caseSensitive: false,
);
final _entity = RegExp(r'&(#x[0-9a-f]+|#\d+|[a-z]+);', caseSensitive: false);
final _whitespace = RegExp(r'[\t\n\r ]+');
final _webLink = RegExp(r'^https?://\S+$', caseSensitive: false);
const _blockTags = {
  'p',
  'div',
  'li',
  'ul',
  'ol',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'blockquote',
  'pre',
};
const _hiddenTags = {'script', 'style', 'template', 'title', 'head'};
const _namedEntities = {
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': ' ',
};

/// One run of styled text in a message body.
typedef InAppTextRun = ({String text, bool bold, bool italic, String? link});

String _decodeEntities(String text) {
  return text.replaceAllMapped(_entity, (match) {
    final name = match.group(1)!.toLowerCase();
    final code = name.startsWith('#x')
        ? int.tryParse(name.substring(2), radix: 16)
        : name.startsWith('#')
            ? int.tryParse(name.substring(1))
            : null;
    if (code != null) {
      return code > 0 && code <= 0x10ffff ? String.fromCharCode(code) : '';
    }
    return _namedEntities[name] ?? match.group(0)!;
  });
}

String? _webHref(String attributes) {
  final match = _hrefAttribute.firstMatch(attributes);
  final href = _decodeEntities(
          match?.group(1) ?? match?.group(2) ?? match?.group(3) ?? '')
      .trim();
  return _webLink.hasMatch(href) ? href : null;
}

/// Splits a message body's HTML into lines of styled runs. Links to anything
/// other than http(s) render as plain text.
List<List<InAppTextRun>> parseInAppBodyHtml(String html) {
  final lines = <List<InAppTextRun>>[[]];
  final blockStarts = <int>[];
  final links = <String?>[];
  var bold = 0;
  var italic = 0;
  var endsWithBlockBreak = false;
  var position = 0;

  while (position < html.length) {
    final match = _bodyToken.matchAsPrefix(html, position)!;
    position = match.end;
    final line = lines.last;
    final text = match.group(4);
    if (text != null) {
      final value = _decodeEntities(text).replaceAll(_whitespace, ' ');
      // Whitespace between blocks is layout in the source, not text.
      if (value.isEmpty || (value == ' ' && line.isEmpty)) {
        continue;
      }
      final InAppTextRun run = (
        text: value,
        bold: bold > 0,
        italic: italic > 0,
        link: links.isEmpty ? null : links.last,
      );
      final last = line.isEmpty ? null : line.last;
      if (last != null &&
          last.bold == run.bold &&
          last.italic == run.italic &&
          last.link == run.link) {
        line[line.length - 1] = (
          text: last.text + run.text,
          bold: run.bold,
          italic: run.italic,
          link: run.link,
        );
      } else {
        line.add(run);
      }
      endsWithBlockBreak = false;
      continue;
    }
    final rawName = match.group(2);
    if (rawName == null) {
      continue;
    }
    final name = rawName.toLowerCase();
    final closing = match.group(1) == '/';
    if (_hiddenTags.contains(name) && !closing) {
      final end = html.toLowerCase().indexOf('</$name', position);
      position = end < 0 ? html.length : end;
      continue;
    }
    if (name == 'br') {
      lines.add([]);
      endsWithBlockBreak = false;
    } else if (name == 'strong' || name == 'b') {
      bold = closing ? (bold > 0 ? bold - 1 : 0) : bold + 1;
    } else if (name == 'em' || name == 'i') {
      italic = closing ? (italic > 0 ? italic - 1 : 0) : italic + 1;
    } else if (name == 'a') {
      if (!closing) {
        links.add(_webHref(match.group(3) ?? ''));
      } else if (links.isNotEmpty) {
        links.removeLast();
      }
    } else if (_blockTags.contains(name)) {
      if (!closing) {
        if (line.isNotEmpty) {
          lines.add([]);
        }
        blockStarts.add(lines.length - 1);
      } else {
        final start = blockStarts.isEmpty ? null : blockStarts.removeLast();
        // An empty paragraph is a blank line; a list that already ended its
        // last line adds none.
        if (lines.last.isNotEmpty || start == lines.length - 1) {
          lines.add([]);
          endsWithBlockBreak = true;
        }
      }
    }
  }
  if (endsWithBlockBreak && lines.length > 1 && lines.last.isEmpty) {
    lines.removeLast();
  }
  return lines;
}

/// Renders a message body's HTML as styled text.
class InAppBodyText extends StatefulWidget {
  const InAppBodyText(
    this.source, {
    super.key,
    required this.style,
    required this.onLink,
  });

  final String source;
  final TextStyle style;
  final ValueChanged<String> onLink;

  @override
  State<InAppBodyText> createState() => _InAppBodyTextState();
}

class _InAppBodyTextState extends State<InAppBodyText> {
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
    final lines = parseInAppBodyHtml(widget.source);
    for (var lineIndex = 0; lineIndex < lines.length; lineIndex++) {
      if (lineIndex > 0) {
        spans.add(const TextSpan(text: '\n'));
      }
      for (final run in lines[lineIndex]) {
        final link = run.link;
        TapGestureRecognizer? recognizer;
        if (link != null) {
          recognizer = TapGestureRecognizer()
            ..onTap = () => widget.onLink(link);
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
    }
    return Text.rich(TextSpan(style: widget.style, children: spans));
  }
}
