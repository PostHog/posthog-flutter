import 'dart:ui' show Brightness;

import 'package:flutter/painting.dart';

/// How an in-app message is laid out on screen.
enum PostHogInAppMessageFormat {
  modal,
  banner,
  bottomSheet,
  fullScreen,
  tooltip,
  inline,
  unknown;

  static PostHogInAppMessageFormat parse(Object? value) => switch (value) {
        'modal' => modal,
        'banner' => banner,
        'bottom_sheet' => bottomSheet,
        'full_screen' => fullScreen,
        'tooltip' => tooltip,
        'inline' => inline,
        _ => unknown,
      };

  /// The value the server uses, sent back in `$in_app_message_format`.
  String get wireName => switch (this) {
        modal => 'modal',
        banner => 'banner',
        bottomSheet => 'bottom_sheet',
        fullScreen => 'full_screen',
        tooltip => 'tooltip',
        inline => 'inline',
        unknown => 'unknown',
      };
}

/// Where a message is offered: as a popup, in the inbox, or both.
enum PostHogInAppMessagePlacement {
  popup,
  inbox,
  both;

  static PostHogInAppMessagePlacement parse(Object? value) => switch (value) {
        'inbox' => inbox,
        'both' => both,
        _ => popup,
      };

  bool get showsAsPopup => this != inbox;
  bool get showsInInbox => this != popup;
}

/// What a button does when tapped.
enum PostHogInAppButtonAction {
  dismiss,
  url,
  deepLink;

  static PostHogInAppButtonAction parse(Object? value) => switch (value) {
        'url' => url,
        'deep_link' => deepLink,
        _ => dismiss,
      };

  String get wireName => switch (this) {
        dismiss => 'dismiss',
        url => 'url',
        deepLink => 'deep_link',
      };
}

/// When a popup message may show.
enum PostHogInAppDisplayTrigger {
  nextOpen,
  screen,
  url;

  static PostHogInAppDisplayTrigger parse(Object? value) => switch (value) {
        'screen' => screen,
        'url' => url,
        _ => nextOpen,
      };
}

class PostHogInAppMessageButton {
  const PostHogInAppMessageButton({
    required this.id,
    required this.label,
    required this.action,
    this.url,
    this.isSecondary = false,
  });

  final String id;
  final String label;
  final PostHogInAppButtonAction action;
  final String? url;
  final bool isSecondary;

  static PostHogInAppMessageButton? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = _string(json['id']);
    final label = _string(json['label']);
    if (id == null || label == null) return null;
    return PostHogInAppMessageButton(
      id: id,
      label: label,
      action: PostHogInAppButtonAction.parse(json['action']),
      url: _string(json['url']),
      isSecondary: json['style'] == 'secondary',
    );
  }
}

class PostHogInAppMessagePage {
  const PostHogInAppMessagePage({
    this.title,
    this.body,
    this.imageUrl,
    this.buttons = const [],
  });

  final String? title;
  final String? body;
  final String? imageUrl;
  final List<PostHogInAppMessageButton> buttons;

  static PostHogInAppMessagePage? fromJson(Object? json) {
    if (json is! Map) return null;
    final buttons = json['buttons'];
    return PostHogInAppMessagePage(
      title: _string(json['title']),
      body: _string(json['body']),
      imageUrl: _string(json['image_url']),
      buttons: buttons is List
          ? buttons
              .map(PostHogInAppMessageButton.fromJson)
              .whereType<PostHogInAppMessageButton>()
              .toList(growable: false)
          : const [],
    );
  }
}

/// Colors for one color scheme. Unset values fall back to the defaults.
class PostHogInAppMessagePalette {
  const PostHogInAppMessagePalette({
    this.background,
    this.text,
    this.buttonBackground,
    this.buttonText,
  });

  final Color? background;
  final Color? text;
  final Color? buttonBackground;
  final Color? buttonText;

  static const light = PostHogInAppMessagePalette(
    background: Color(0xFFFFFFFF),
    text: Color(0xFF151515),
    buttonBackground: Color(0xFF151515),
    buttonText: Color(0xFFFFFFFF),
  );

  static const dark = PostHogInAppMessagePalette(
    background: Color(0xFF1F2024),
    text: Color(0xFFF3F4F6),
    buttonBackground: Color(0xFFF3F4F6),
    buttonText: Color(0xFF151515),
  );

  PostHogInAppMessagePalette mergedOver(PostHogInAppMessagePalette base) =>
      PostHogInAppMessagePalette(
        background: background ?? base.background,
        text: text ?? base.text,
        buttonBackground: buttonBackground ?? base.buttonBackground,
        buttonText: buttonText ?? base.buttonText,
      );

  static PostHogInAppMessagePalette? fromJson(Object? json) {
    if (json is! Map) return null;
    return PostHogInAppMessagePalette(
      background: parseHexColor(json['background']),
      text: parseHexColor(json['text']),
      buttonBackground: parseHexColor(json['button_background']),
      buttonText: parseHexColor(json['button_text']),
    );
  }
}

enum PostHogInAppColorScheme { light, dark, auto }

class PostHogInAppMessageTheme {
  const PostHogInAppMessageTheme({
    this.colorScheme = PostHogInAppColorScheme.auto,
    this.light,
    this.dark,
    this.cornerRadius,
    this.fontFamily,
  });

  final PostHogInAppColorScheme colorScheme;
  final PostHogInAppMessagePalette? light;
  final PostHogInAppMessagePalette? dark;
  final double? cornerRadius;
  final String? fontFamily;

  /// The colors to draw with, given the device's [platformBrightness].
  PostHogInAppMessagePalette resolve(Brightness platformBrightness) {
    final isDark = switch (colorScheme) {
      PostHogInAppColorScheme.light => false,
      PostHogInAppColorScheme.dark => true,
      PostHogInAppColorScheme.auto => platformBrightness == Brightness.dark,
    };
    return isDark
        ? (dark ?? const PostHogInAppMessagePalette())
            .mergedOver(PostHogInAppMessagePalette.dark)
        : (light ?? const PostHogInAppMessagePalette())
            .mergedOver(PostHogInAppMessagePalette.light);
  }

  static PostHogInAppMessageTheme fromJson(Object? json) {
    if (json is! Map) return const PostHogInAppMessageTheme();
    final radius = json['corner_radius'];
    return PostHogInAppMessageTheme(
      colorScheme: switch (json['color_scheme']) {
        'light' => PostHogInAppColorScheme.light,
        'dark' => PostHogInAppColorScheme.dark,
        _ => PostHogInAppColorScheme.auto,
      },
      light: PostHogInAppMessagePalette.fromJson(json['light']),
      dark: PostHogInAppMessagePalette.fromJson(json['dark']),
      cornerRadius: radius is num && radius >= 0 ? radius.toDouble() : null,
      fontFamily: _string(json['font_family']),
    );
  }
}

class PostHogInAppMessageDisplay {
  const PostHogInAppMessageDisplay({
    this.trigger = PostHogInAppDisplayTrigger.nextOpen,
    this.screenName,
    this.delaySeconds,
  });

  final PostHogInAppDisplayTrigger trigger;
  final String? screenName;
  final double? delaySeconds;

  static PostHogInAppMessageDisplay fromJson(Object? json) {
    if (json is! Map) return const PostHogInAppMessageDisplay();
    final delay = json['delay_seconds'];
    return PostHogInAppMessageDisplay(
      trigger: PostHogInAppDisplayTrigger.parse(json['trigger']),
      screenName: _string(json['screen_name']),
      delaySeconds: delay is num ? delay.toDouble() : null,
    );
  }
}

/// The workflow step that sent a message, echoed back on every event.
class PostHogInAppMessageAttribution {
  const PostHogInAppMessageAttribution({
    this.workflowId,
    this.actionId,
    this.invocationId,
    this.parentRunId,
  });

  final String? workflowId;
  final String? actionId;
  final String? invocationId;
  final String? parentRunId;

  static PostHogInAppMessageAttribution fromJson(Object? json) {
    if (json is! Map) return const PostHogInAppMessageAttribution();
    return PostHogInAppMessageAttribution(
      workflowId: _string(json['workflow_id']),
      actionId: _string(json['action_id']),
      invocationId: _string(json['invocation_id']),
      parentRunId: _string(json['parent_run_id']),
    );
  }
}

/// A message sent to this person by a workflow's in-app step.
class PostHogInAppMessage {
  PostHogInAppMessage._(
    this._json, {
    required this.id,
    required this.createdAt,
    required this.format,
    required this.pages,
    required this.placement,
    required this.theme,
    required this.display,
    required this.attribution,
    this.expiresAt,
    this.shownAt,
    this.readAt,
    this.clickedAt,
    this.position,
    this.slotId,
    this.anchor,
    this.dismissible = true,
    this.buttonAlignment,
  });

  final Map<String, Object?> _json;
  final String id;
  final DateTime createdAt;
  final DateTime? expiresAt;
  final DateTime? shownAt;
  final DateTime? readAt;
  final DateTime? clickedAt;
  final PostHogInAppMessageFormat format;

  /// `top` or `bottom` for banners.
  final String? position;
  final String? slotId;
  final String? anchor;
  final List<PostHogInAppMessagePage> pages;
  final bool dismissible;

  /// `left`, `center` or `right`. Null or `full` stretches buttons to the full width.
  final String? buttonAlignment;
  final PostHogInAppMessagePlacement placement;
  final PostHogInAppMessageTheme theme;
  final PostHogInAppMessageDisplay display;
  final PostHogInAppMessageAttribution attribution;

  bool get isRead => readAt != null;

  bool isExpired(DateTime now) =>
      expiresAt != null && !now.isBefore(expiresAt!);

  /// Returns null when [json] is not a usable message.
  static PostHogInAppMessage? fromJson(Object? json) {
    if (json is! Map) return null;
    final map = json.map((key, value) => MapEntry(key.toString(), value));
    final id = _string(map['id']);
    final createdAt = _date(map['created_at']);
    if (id == null || createdAt == null) return null;
    final rawPages = map['pages'];
    final pages = rawPages is List
        ? rawPages
            .map(PostHogInAppMessagePage.fromJson)
            .whereType<PostHogInAppMessagePage>()
            .toList(growable: false)
        : const <PostHogInAppMessagePage>[];
    if (pages.isEmpty) return null;
    return PostHogInAppMessage._(
      map,
      id: id,
      createdAt: createdAt,
      expiresAt: _date(map['expires_at']),
      shownAt: _date(map['shown_at']),
      readAt: _date(map['read_at']),
      clickedAt: _date(map['clicked_at']),
      format: PostHogInAppMessageFormat.parse(map['format']),
      position: _string(map['position']),
      slotId: _string(map['slot_id']),
      anchor: _string(map['anchor']),
      pages: pages,
      dismissible: map['dismissible'] != false,
      buttonAlignment: _string(map['button_alignment']),
      placement: PostHogInAppMessagePlacement.parse(map['placement']),
      theme: PostHogInAppMessageTheme.fromJson(map['theme']),
      display: PostHogInAppMessageDisplay.fromJson(map['display']),
      attribution: PostHogInAppMessageAttribution.fromJson(map['attribution']),
    );
  }

  /// The message as the server sent it, with local timestamp changes applied.
  Map<String, Object?> toJson() => Map.of(_json);

  /// A copy with a timestamp field (`shown_at`, `read_at`, `clicked_at`) set.
  PostHogInAppMessage withTimestamp(String field, DateTime value) =>
      fromJson({..._json, field: value.toUtc().toIso8601String()})!;
}

/// Parses `#rgb`, `#rrggbb` and `#rrggbbaa`.
Color? parseHexColor(Object? value) {
  if (value is! String) return null;
  var hex = value.trim();
  if (hex.startsWith('#')) hex = hex.substring(1);
  if (hex.length == 3) {
    hex = hex.split('').map((c) => '$c$c').join();
  }
  if (hex.length == 6) hex = '${hex}ff';
  if (hex.length != 8) return null;
  final rgba = int.tryParse(hex, radix: 16);
  if (rgba == null) return null;
  return Color(((rgba & 0xff) << 24) | (rgba >> 8));
}

String? _string(Object? value) {
  if (value is! String) return null;
  return value.isEmpty ? null : value;
}

DateTime? _date(Object? value) =>
    value is String ? DateTime.tryParse(value) : null;
