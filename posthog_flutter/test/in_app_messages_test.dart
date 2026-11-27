import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/in_app_messages/in_app_message.dart';
import 'package:posthog_flutter/src/in_app_messages/in_app_message_selection.dart';
import 'package:posthog_flutter/src/in_app_messages/platform/in_app_platform.dart';
import 'package:posthog_flutter/src/in_app_messages/posthog_in_app_messages.dart';
import 'package:posthog_flutter/src/in_app_messages/widgets/in_app_message_view.dart';
import 'package:posthog_flutter/src/in_app_messages/widgets/posthog_in_app_inbox.dart';
import 'package:posthog_flutter/src/in_app_messages/widgets/posthog_in_app_slot.dart';
import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/posthog_observer.dart';

import 'posthog_flutter_platform_interface_fake.dart';

const _host = 'https://example.com';

Map<String, Object?> messageJson(
  String id, {
  String createdAt = '2026-01-01T00:00:00Z',
  String format = 'modal',
  String? placement,
  String? shownAt,
  String? expiresAt,
  String? slotId,
  Map<String, Object?>? display,
  List<Map<String, Object?>>? pages,
  bool? dismissible,
  String? buttonAlignment,
}) =>
    {
      'id': id,
      'created_at': createdAt,
      'expires_at': expiresAt,
      'shown_at': shownAt,
      'read_at': null,
      'clicked_at': null,
      'format': format,
      if (placement != null) 'placement': placement,
      if (slotId != null) 'slot_id': slotId,
      if (display != null) 'display': display,
      if (dismissible != null) 'dismissible': dismissible,
      if (buttonAlignment != null) 'button_alignment': buttonAlignment,
      'pages': pages ??
          [
            {
              'title': 'Title $id',
              'body': 'Body $id',
              'buttons': [
                {
                  'id': 'open',
                  'label': 'Open',
                  'action': 'url',
                  'url': 'https://example.com/plans',
                },
                {
                  'id': 'later',
                  'label': 'Later',
                  'action': 'dismiss',
                  'style': 'secondary',
                },
              ],
            },
          ],
      'attribution': {
        'workflow_id': 'wf-1',
        'action_id': 'action-1',
        'invocation_id': 'inv-$id',
        'parent_run_id': 'run-1',
      },
    };

PostHogInAppMessage message(
  String id, {
  String createdAt = '2026-01-01T00:00:00Z',
  String format = 'modal',
  String? placement,
  String? shownAt,
  String? expiresAt,
  Map<String, Object?>? display,
}) =>
    PostHogInAppMessage.fromJson(messageJson(
      id,
      createdAt: createdAt,
      format: format,
      placement: placement,
      shownAt: shownAt,
      expiresAt: expiresAt,
      display: display,
    ))!;

class FakeHost extends InAppMessagesHost {
  final requests = <({Uri url, Map<String, Object?>? body})>[];
  final cache = <String, String>{};
  final captured = <({String event, Map<String, Object> properties})>[];
  final opened = <String>[];
  int flushes = 0;
  String distinct = 'person-1';
  String? screen;
  DateTime clock = DateTime.utc(2026, 1, 2);
  Object? config = {'inAppMessages': true};
  List<Map<String, Object?>> inbox = [];
  bool identityRequired = false;
  int eventStatus = 200;
  Completer<void>? listGate;

  List<({Uri url, Map<String, Object?>? body})> get listRequests =>
      requests.where((r) => r.url.path == '/api/in_app_messages/').toList();

  List<({Uri url, Map<String, Object?>? body})> get eventRequests => requests
      .where((r) => r.url.path == '/api/in_app_messages/events/')
      .toList();

  @override
  Future<InAppHttpResponse> request(
    Uri url, {
    Map<String, Object?>? jsonBody,
  }) async {
    requests.add((url: url, body: jsonBody));
    if (url.path.endsWith('/config')) return (status: 200, body: config);
    if (url.path == '/api/in_app_messages/') {
      await listGate?.future;
      if (identityRequired && jsonBody?['identity_token'] == null) {
        return (
          status: 200,
          body: {'messages': <Object>[], 'identity_required': true},
        );
      }
      return (status: 200, body: {'messages': inbox});
    }
    return (status: eventStatus, body: {'first': true});
  }

  @override
  Future<String?> readCache(String key) async => cache[key];

  @override
  Future<void> writeCache(String key, String value) async => cache[key] = value;

  @override
  Future<String> distinctId() async => distinct;

  @override
  String? currentScreen() => screen;

  @override
  Future<void> capture(String event, Map<String, Object> properties) async =>
      captured.add((event: event, properties: properties));

  @override
  Future<void> flush() async => flushes++;

  @override
  Future<void> openUrl(String url) async => opened.add(url);

  @override
  DateTime now() => clock;
}

/// Records popups and lets the test decide how each one closes.
class FakePresenter {
  final shown = <String>[];
  final _open = <String, Completer<PostHogInAppMessageButton?>>{};
  bool hasNavigator = true;

  Future<PostHogInAppMessageButton?>? call(
    PostHogInAppMessage message,
    PostHogInAppMessages controller,
  ) {
    if (!hasNavigator) return null;
    shown.add(message.id);
    return (_open[message.id] = Completer()).future;
  }

  void close(String id, [PostHogInAppMessageButton? button]) =>
      _open.remove(id)!.complete(button);
}

PostHogConfig testConfig() => PostHogConfig('phc_test')..host = _host;

Future<void> settle() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('selection', () {
    final now = DateTime.utc(2026, 1, 2);

    test('picks the newest message that has not popped up yet', () {
      final picked = nextPopup(
        [
          message('old', createdAt: '2026-01-01T00:00:00Z'),
          message('new', createdAt: '2026-01-01T12:00:00Z'),
          message('newest-seen', createdAt: '2026-01-01T13:00:00Z'),
          message('newest-shown',
              createdAt: '2026-01-01T14:00:00Z',
              shownAt: '2026-01-01T14:01:00Z'),
          message('inbox-only',
              createdAt: '2026-01-01T15:00:00Z', placement: 'inbox'),
          message('expired',
              createdAt: '2026-01-01T16:00:00Z',
              expiresAt: '2026-01-01T23:00:00Z'),
          message('inline',
              createdAt: '2026-01-01T17:00:00Z', format: 'inline'),
          message('tooltip',
              createdAt: '2026-01-01T18:00:00Z', format: 'tooltip'),
        ],
        seenOnDevice: {'newest-seen'},
        currentScreen: null,
        now: now,
      );
      expect(picked?.id, 'new');
    });

    test('a screen trigger matches only its screen', () {
      final m = message('s',
          display: {'trigger': 'screen', 'screen_name': 'Checkout'});
      expect(matchesScreen(m, 'Checkout'), isTrue);
      expect(matchesScreen(m, 'checkout'), isFalse);
      expect(matchesScreen(m, null), isFalse);
      final root =
          message('r', display: {'trigger': 'screen', 'screen_name': '/'});
      expect(matchesScreen(root, "root ('/')"), isTrue);
      expect(matchesScreen(message('n'), 'Anything'), isTrue);
      expect(matchesScreen(message('u', display: {'trigger': 'url'}), 'Home'),
          isFalse);
    });

    test('caps and clamps the popup delay', () {
      expect(popupDelay(message('a', display: {'delay_seconds': 1.5})),
          const Duration(milliseconds: 1500));
      expect(popupDelay(message('b', display: {'delay_seconds': -3})),
          Duration.zero);
      expect(popupDelay(message('c', display: {'delay_seconds': 999999})),
          const Duration(days: 1));
    });

    test('opens only web links for url buttons and no script links', () {
      const url = PostHogInAppButtonAction.url;
      const deepLink = PostHogInAppButtonAction.deepLink;
      expect(isOpenableLink(url, 'https://example.com/a'), isTrue);
      expect(isOpenableLink(url, 'myapp://home'), isFalse);
      expect(isOpenableLink(url, 'javascript:alert(1)'), isFalse);
      expect(isOpenableLink(deepLink, 'myapp://home'), isTrue);
      expect(isOpenableLink(deepLink, 'JavaScript:alert(1)'), isFalse);
      expect(isOpenableLink(deepLink, 'data:text/html,hi'), isFalse);
      expect(isOpenableLink(deepLink, null), isFalse);
    });
  });

  group('parsing', () {
    test('drops messages without an id, a date or a page', () {
      expect(PostHogInAppMessage.fromJson({'id': 'x'}), isNull);
      expect(
          PostHogInAppMessage.fromJson(
              {...messageJson('x'), 'pages': <Object>[]}),
          isNull);
      expect(PostHogInAppMessage.fromJson('nope'), isNull);
    });

    test('reads body HTML into lines and keeps unsafe links as plain text', () {
      final lines =
          parseInAppBodyHtml('<p>Hi <strong>there <em>you</em></strong>, see '
              '<a href="https://example.com/p?a=1&amp;b=2">plan</a> or '
              '<a href="javascript:alert(1)">bad</a> 🎉</p>\n<p></p>'
              '<p><u>new</u> &lt;tag&gt;<br>end</p><script>x</script>');
      expect(lines.length, 4);
      expect(
          lines[0].where((r) => r.bold).map((r) => r.text).join(), 'there you');
      expect(lines[0].where((r) => r.italic).single.text, 'you');
      expect(lines[0].where((r) => r.link != null).single.link,
          'https://example.com/p?a=1&b=2');
      expect(lines[0].map((r) => r.text).join(),
          'Hi there you, see plan or bad 🎉');
      expect(lines[1], isEmpty);
      expect(lines[2].single.text, 'new <tag>');
      expect(lines[3].single.text, 'end');
    });

    test('resolves the theme from the device brightness and overrides', () {
      final theme = PostHogInAppMessageTheme.fromJson({
        'color_scheme': 'auto',
        'dark': {'background': '#000000'},
      });
      final dark = theme.resolve(Brightness.dark);
      expect(dark.background, const Color(0xFF000000));
      expect(dark.text, const Color(0xFFF3F4F6));
      final light = theme.resolve(Brightness.light);
      expect(light.background, const Color(0xFFFFFFFF));
      expect(light.buttonBackground, const Color(0xFF151515));
      expect(
          PostHogInAppMessageTheme.fromJson({'color_scheme': 'dark'})
              .resolve(Brightness.light)
              .background,
          const Color(0xFF1F2024));
      expect(parseHexColor('#f00'), const Color(0xFFFF0000));
      expect(parseHexColor('#11223380'), const Color(0x80112233));
      expect(parseHexColor('red'), isNull);
    });
  });

  group('controller', () {
    late FakeHost host;
    late FakePresenter presenter;
    late PostHogInAppMessages controller;

    setUp(() {
      host = FakeHost();
      presenter = FakePresenter();
      controller = PostHogInAppMessages(host: host, presenter: presenter.call);
    });

    tearDown(() => controller.stop());

    test('fetches and pops up the newest message, then the next one', () async {
      host.inbox = [
        messageJson('m1', createdAt: '2026-01-01T00:00:00Z'),
        messageJson('m2', createdAt: '2026-01-01T01:00:00Z'),
      ];
      await controller.start(testConfig());
      await settle();

      expect(
          host.requests.first.url.toString(), '$_host/array/phc_test/config');
      expect(host.listRequests.single.body,
          {'token': 'phc_test', 'distinct_id': 'person-1'});
      expect(presenter.shown, ['m2']);

      final shown = host.captured.single;
      expect(shown.event, r'$in_app_message_shown');
      expect(shown.properties, {
        r'$in_app_message_id': 'm2',
        r'$in_app_workflow_id': 'wf-1',
        r'$in_app_action_id': 'action-1',
        r'$in_app_invocation_id': 'inv-m2',
        r'$in_app_parent_run_id': 'run-1',
        r'$in_app_message_format': 'modal',
      });
      expect(host.eventRequests.single.body, {
        'token': 'phc_test',
        'distinct_id': 'person-1',
        'message_id': 'm2',
        'event': 'shown',
      });
      expect(host.flushes, 1);

      presenter.close('m2');
      await settle();
      await settle();
      expect(host.captured.map((c) => c.event), [
        r'$in_app_message_shown',
        r'$in_app_message_dismissed',
        r'$in_app_message_shown',
      ]);
      expect(presenter.shown, ['m2', 'm1']);
    });

    test('never pops the same message twice on this device', () async {
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await settle();
      presenter.close('m1');
      await settle();

      // The server has not recorded the show yet, and the app restarts.
      final restarted = PostHogInAppMessages(
        host: host,
        presenter: presenter.call,
      );
      await restarted.start(testConfig());
      await settle();
      expect(presenter.shown, ['m1']);
      restarted.stop();
    });

    test('shares one request between concurrent reloads', () async {
      await controller.start(testConfig());
      host.requests.clear();
      host.listGate = Completer();
      final first = controller.reload();
      final second = controller.reload();
      controller.onScreen();
      expect(identical(first, second), isTrue);
      host.listGate!.complete();
      await first;
      expect(host.listRequests, hasLength(1));
    });

    test('does nothing when remote config turns in-app messages off', () async {
      host.config = {'inAppMessages': false};
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await controller.reload();
      expect(controller.isEnabled, isFalse);
      expect(host.listRequests, isEmpty);
    });

    test('does nothing when the config option is off', () async {
      await controller.start(testConfig()..inAppMessages = false);
      expect(host.requests, isEmpty);
    });

    test('stops fetching until an identity token is set', () async {
      host.identityRequired = true;
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await controller.reload();
      expect(host.listRequests, hasLength(1));
      expect(presenter.shown, isEmpty);

      await controller.setIdentityToken('signed-token');
      await settle();
      expect(host.listRequests, hasLength(2));
      expect(host.listRequests.last.body?['identity_token'], 'signed-token');
      expect(presenter.shown, ['m1']);
      expect(host.eventRequests.single.body?['identity_token'], 'signed-token');
    });

    test('drops a message the server no longer has', () async {
      host.eventStatus = 404;
      host.inbox = [messageJson('m1', placement: 'inbox')];
      await controller.start(testConfig());
      expect(controller.getMessages(), hasLength(1));
      await controller.markRead(controller.getMessages().single);
      expect(controller.getMessages(), isEmpty);
    });

    test('lets the app suppress the built-in popup', () async {
      final offered = <String>[];
      controller.onMessage = (m) {
        offered.add(m.id);
        return false;
      };
      host.inbox = [
        messageJson('m1'),
        messageJson('m2', createdAt: '2026-01-01T01:00:00Z')
      ];
      await controller.start(testConfig());
      await settle();
      controller.onScreen();
      await settle();
      expect(offered, ['m2', 'm1']);
      expect(presenter.shown, isEmpty);
    });

    test('records the button and opens its link after flushing', () async {
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await settle();
      final button = controller.getMessages().single.pages.single.buttons.first;
      presenter.close('m1', button);
      await settle();
      await settle();

      final clicked = host.captured.last;
      expect(clicked.event, r'$in_app_message_clicked');
      expect(clicked.properties[r'$in_app_button_id'], 'open');
      expect(clicked.properties[r'$in_app_button_action'], 'url');
      expect(host.flushes, 2);
      expect(host.opened, ['https://example.com/plans']);
      expect(host.eventRequests.last.body?['event'], 'clicked');
    });

    test('lets the app handle a link button instead', () async {
      controller.onButtonAction = (m, b) => true;
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await settle();
      final button = controller.getMessages().single.pages.single.buttons.first;
      await controller.handleButton(controller.getMessages().single, button);
      expect(host.opened, isEmpty);
      expect(host.captured.last.event, r'$in_app_message_clicked');
    });

    test('a dismiss button records the click and the dismissal', () async {
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await settle();
      final message = controller.getMessages().single;
      presenter.close('m1', message.pages.single.buttons.last);
      await settle();
      await settle();
      expect(host.captured.map((c) => c.event), [
        r'$in_app_message_shown',
        r'$in_app_message_clicked',
        r'$in_app_message_dismissed',
      ]);
      expect(controller.isDismissed('m1'), isTrue);
    });

    test('waits for the matching screen', () async {
      host.inbox = [
        messageJson('m1',
            display: {'trigger': 'screen', 'screen_name': 'Checkout'}),
      ];
      host.screen = 'Home';
      await controller.start(testConfig());
      await settle();
      expect(presenter.shown, isEmpty);

      host.screen = 'Checkout';
      controller.onScreen();
      await settle();
      expect(presenter.shown, ['m1']);
    });

    test('retries once the app has a navigator', () async {
      presenter.hasNavigator = false;
      host.inbox = [messageJson('m1')];
      await controller.start(testConfig());
      await settle();
      expect(host.captured, isEmpty);

      presenter.hasNavigator = true;
      controller.onContextAvailable();
      expect(presenter.shown, ['m1']);
    });

    test('clears the previous person\'s messages when the person changes',
        () async {
      host.inbox = [messageJson('m1', placement: 'inbox')];
      await controller.start(testConfig());
      expect(controller.getMessages(), hasLength(1));

      host.distinct = 'person-2';
      host.inbox = [];
      host.listGate = Completer();
      controller.onPersonChanged();
      await settle();
      expect(controller.getMessages(), isEmpty);
      host.listGate!.complete();
      await settle();
      expect(host.listRequests.last.body?['distinct_id'], 'person-2');
    });

    test('reloads after more than a minute in the background', () async {
      await controller.start(testConfig());
      final before = host.listRequests.length;

      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.clock = host.clock.add(const Duration(seconds: 30));
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await settle();
      expect(host.listRequests.length, before);

      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.clock = host.clock.add(const Duration(seconds: 61));
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await settle();
      expect(host.listRequests.length, before + 1);
    });

    test('uses the cached inbox and setting when offline', () async {
      host.inbox = [messageJson('m1', placement: 'inbox')];
      await controller.start(testConfig());
      controller.stop();

      final offline = _OfflineHost()..cache.addAll(host.cache);
      final restarted = PostHogInAppMessages(
        host: offline,
        presenter: presenter.call,
      );
      await restarted.start(testConfig());
      expect(restarted.isEnabled, isTrue);
      expect(restarted.getMessages().single.id, 'm1');
      expect(jsonDecode(offline.cache.values.single), isA<Map>());
      restarted.stop();
    });
  });

  group('widgets', () {
    late FakeHost host;
    late PostHogInAppMessages controller;

    setUp(() {
      PosthogFlutterPlatformInterface.instance = PosthogFlutterPlatformFake();
      host = FakeHost();
      controller = PostHogInAppMessages(host: host);
    });

    tearDown(() {
      controller.stop();
      PosthogObserver.clearCurrentContext();
    });

    Future<void> pumpApp(WidgetTester tester, {Widget? home}) async {
      await tester.pumpWidget(MaterialApp(
        navigatorObservers: [PosthogObserver()],
        home: home ?? const Scaffold(body: Text('Home')),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('shows a modal and records the button tap', (tester) async {
      host.inbox = [messageJson('m1')];
      await pumpApp(tester);
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('Title m1'), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.pump();

      expect(find.byType(Dialog), findsNothing);
      expect(host.captured.map((c) => c.event), [
        r'$in_app_message_shown',
        r'$in_app_message_clicked',
      ]);
      expect(host.opened, ['https://example.com/plans']);
    });

    testWidgets('stretches buttons unless the message aligns them',
        (tester) async {
      for (final (alignment, expected) in [
        (null, null),
        ('right', WrapAlignment.end),
      ]) {
        host.inbox = [messageJson('m-$alignment', buttonAlignment: alignment)];
        await pumpApp(tester);
        unawaited(controller.start(testConfig()));
        await tester.pumpAndSettle();
        final wraps =
            find.ancestor(of: find.text('Open'), matching: find.byType(Wrap));
        if (expected == null) {
          expect(wraps, findsNothing);
        } else {
          expect(tester.widget<Wrap>(wraps).alignment, expected);
        }
        controller.stop();
        controller = PostHogInAppMessages(host: host);
      }
    });

    testWidgets('a non-dismissible modal has no close button', (tester) async {
      host.inbox = [messageJson('m1', dismissible: false)];
      await pumpApp(tester);
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.close), findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
    });

    testWidgets('swipes through a carousel', (tester) async {
      host.inbox = [
        messageJson('m1', format: 'bottom_sheet', pages: [
          {'title': 'First page', 'body': 'One'},
          {
            'title': 'Second page',
            'body': 'Two',
            'buttons': [
              {'id': 'done', 'label': 'Done', 'action': 'dismiss'},
            ],
          },
        ]),
      ];
      await pumpApp(tester);
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();

      expect(find.text('First page'), findsOneWidget);
      expect(
          find.byKey(const ValueKey('posthog-in-app-dot-1')), findsOneWidget);

      await tester.drag(find.byKey(const ValueKey('posthog-in-app-carousel')),
          const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('Second page'), findsOneWidget);

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(find.text('Second page'), findsNothing);
      expect(host.captured.last.event, r'$in_app_message_dismissed');
    });

    testWidgets('shows a banner at the top and closes it', (tester) async {
      host.inbox = [
        {...messageJson('m1', format: 'banner'), 'position': 'top'},
      ];
      await pumpApp(tester);
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();

      final banner = find.byKey(const ValueKey('posthog-in-app-banner'));
      expect(banner, findsOneWidget);
      expect(tester.getTopLeft(banner).dy, lessThan(100));
      expect(find.text('Home'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(banner, findsNothing);
      expect(host.captured.last.event, r'$in_app_message_dismissed');
    });

    testWidgets('uses the dark palette on a dark device', (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      host.inbox = [messageJson('m1')];
      await pumpApp(tester);
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();
      final dialog = tester.widget<Dialog>(find.byType(Dialog));
      expect(dialog.backgroundColor, const Color(0xFF1F2024));
    });

    testWidgets('the inbox marks a message read when tapped', (tester) async {
      host.inbox = [
        messageJson('m1', placement: 'inbox'),
        messageJson('p1', placement: 'popup', shownAt: '2026-01-01T00:00:00Z'),
      ];
      await pumpApp(tester,
          home: Scaffold(body: PosthogInAppInbox(controller: controller)));
      expect(find.text('No messages yet'), findsOneWidget);
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();

      expect(find.text('Title m1'), findsOneWidget);
      expect(find.text('Title p1'), findsNothing);

      await tester.tap(find.text('Title m1'));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(host.captured.single.event, r'$in_app_message_read');
      expect(controller.getMessages().first.isRead, isTrue);
      expect(find.byType(Dialog), findsOneWidget);
    });

    testWidgets('a slot renders its inline message until dismissed',
        (tester) async {
      host.inbox = [
        messageJson('i1', format: 'inline', slotId: 'home_top'),
        messageJson('i2', format: 'inline', slotId: 'other'),
      ];
      await pumpApp(tester,
          home: Scaffold(
            body: PosthogInAppSlot(id: 'home_top', controller: controller),
          ));
      unawaited(controller.start(testConfig()));
      await tester.pumpAndSettle();
      await tester.pump();

      expect(find.text('Title i1'), findsOneWidget);
      expect(find.text('Title i2'), findsNothing);
      expect(host.captured.single.event, r'$in_app_message_shown');

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(find.text('Title i1'), findsNothing);
      expect(host.captured.last.event, r'$in_app_message_dismissed');
    });

    testWidgets('waits for the popup delay', (tester) async {
      host.inbox = [
        messageJson('m1', display: {'delay_seconds': 2}),
      ];
      await pumpApp(tester);
      unawaited(controller.start(testConfig()));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(Dialog), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
    });
  });
}

class _OfflineHost extends FakeHost {
  @override
  Future<InAppHttpResponse> request(
    Uri url, {
    Map<String, Object?>? jsonBody,
  }) async {
    throw Exception('offline');
  }
}
