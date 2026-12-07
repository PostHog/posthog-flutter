import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/surveys/models/posthog_display_survey.dart';
import 'package:posthog_flutter/src/surveys/models/survey_appearance.dart';
import 'package:posthog_flutter/src/surveys/models/survey_callbacks.dart';
import 'package:posthog_flutter/src/surveys/widgets/survey_bottom_sheet.dart';

Map<String, Object?> openText({bool optional = true}) => {
      'type': 'open',
      'question': 'Question',
      'isOptional': optional,
    };

Map<String, Object?> rating({bool optional = true, bool? autoSubmit}) => {
      'type': 'rating',
      'question': 'Question',
      'isOptional': optional,
      if (autoSubmit != null) 'skipSubmitButton': autoSubmit,
      'ratingType': 0,
      'scaleLowerBound': 1,
      'scaleUpperBound': 5,
      'lowerBoundLabel': 'Low',
      'upperBoundLabel': 'High',
    };

Map<String, Object?> choice(
  String type, {
  bool optional = true,
  bool? autoSubmit,
  bool openChoice = false,
}) =>
    {
      'type': type,
      'question': 'Question',
      'isOptional': optional,
      if (autoSubmit != null) 'skipSubmitButton': autoSubmit,
      'choices': openChoice ? ['A', 'Other'] : ['A', 'B'],
      'hasOpenChoice': openChoice,
      'shuffleOptions': false,
    };

Future<List<Object?>> pumpQuestion(
  WidgetTester tester,
  Map<String, Object?> question, {
  Map<String, Object?>? appearance,
}) async {
  final responses = <Object?>[];
  final survey = PostHogDisplaySurvey.fromDict({
    'id': 'skip-survey',
    'name': 'Skip',
    'questions': [question],
    if (appearance != null) 'appearance': appearance,
  });
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SurveyBottomSheet(
        survey: survey,
        appearance: SurveyAppearance.fromPostHog(survey.appearance),
        onShown: (_) {},
        onClosed: (_) {},
        onResponse: (_, index, response) async {
          responses.add(response);
          return PostHogSurveyNextQuestion(
            questionIndex: index,
            isSurveyCompleted: true,
          );
        },
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return responses;
}

bool isSubmitEnabled(WidgetTester tester) {
  final submit = find.widgetWithText(ElevatedButton, 'Submit');
  return tester.widget<ElevatedButton>(submit).onPressed != null;
}

Future<void> answer(WidgetTester tester, String type) async {
  switch (type) {
    case 'open':
      await tester.enterText(find.byType(TextField), 'hello');
    case 'rating':
      await tester.tap(find.text('3'));
    default:
      await tester.tap(find.text('A'));
  }
  await tester.pumpAndSettle();
}

void main() {
  final cases = <(String, Map<String, Object?>, Object?)>[
    ('open', openText(), null),
    ('rating', rating(), null),
    ('single_choice', choice('single_choice'), null),
    ('multiple_choice', choice('multiple_choice'), null),
  ];

  for (final (type, question, emptyValue) in cases) {
    group(type, () {
      testWidgets('submit is disabled until answered', (tester) async {
        await pumpQuestion(tester, question);
        expect(isSubmitEnabled(tester), isFalse);

        await answer(tester, type);
        expect(isSubmitEnabled(tester), isTrue);
      });

      testWidgets('skip sends the empty value', (tester) async {
        final responses = await pumpQuestion(tester, question);

        await tester.tap(find.text('Skip'));
        await tester.pumpAndSettle();

        expect(responses, [emptyValue]);
      });

      testWidgets('skip after answering discards the answer', (tester) async {
        final responses = await pumpQuestion(tester, question);
        await answer(tester, type);
        expect(find.text('Skip'), findsOneWidget);

        await tester.tap(find.text('Skip'));
        await tester.pumpAndSettle();

        expect(responses, [emptyValue]);
      });

      testWidgets('custom skip label replaces the default', (tester) async {
        await pumpQuestion(
          tester,
          question,
          appearance: {'skipButtonText': 'Not now'},
        );

        expect(find.text('Not now'), findsOneWidget);
        expect(find.text('Skip'), findsNothing);
      });

      testWidgets('empty skip label falls back to Skip', (tester) async {
        await pumpQuestion(
          tester,
          question,
          appearance: {'skipButtonText': ''},
        );

        expect(find.text('Skip'), findsOneWidget);
      });

      testWidgets('required question has no skip button', (tester) async {
        await pumpQuestion(tester, {...question, 'isOptional': false});

        expect(find.text('Skip'), findsNothing);
        expect(isSubmitEnabled(tester), isFalse);
      });
    });
  }

  testWidgets('whitespace-only optional open text keeps submit disabled',
      (tester) async {
    await pumpQuestion(tester, openText());

    await tester.enterText(find.byType(TextField), '   ');
    await tester.pumpAndSettle();

    expect(isSubmitEnabled(tester), isFalse);
  });

  testWidgets('optional open text submit sends the trimmed answer',
      (tester) async {
    final responses = await pumpQuestion(tester, openText());

    await tester.enterText(find.byType(TextField), '  hello  ');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Submit'));
    await tester.pumpAndSettle();

    expect(responses, ['hello']);
  });

  group('auto-submit', () {
    testWidgets('optional rating shows skip without a submit button',
        (tester) async {
      final responses = await pumpQuestion(tester, rating(autoSubmit: true));

      expect(find.text('Submit'), findsNothing);
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();

      expect(responses, [null]);
    });

    testWidgets('optional single choice shows skip without a submit button',
        (tester) async {
      final responses = await pumpQuestion(
        tester,
        choice('single_choice', autoSubmit: true),
      );

      expect(find.text('Submit'), findsNothing);
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();

      expect(responses, [null]);
    });

    testWidgets('required auto-submit rating has no skip button',
        (tester) async {
      await pumpQuestion(tester, rating(optional: false, autoSubmit: true));

      expect(find.text('Skip'), findsNothing);
    });
  });

  group('skipButtonText parsing', () {
    test('reads the appearance map key', () {
      final survey = PostHogDisplaySurvey.fromDict({
        'id': 'survey',
        'name': 'Survey',
        'questions': [openText()],
        'appearance': {'skipButtonText': 'Pass'},
      });

      expect(survey.appearance?.skipButtonText, 'Pass');
      expect(SurveyAppearance.fromPostHog(survey.appearance).skipButtonText,
          'Pass');
    });

    test('is null when the key is absent and resolves to Skip', () {
      final survey = PostHogDisplaySurvey.fromDict({
        'id': 'survey',
        'name': 'Survey',
        'questions': [openText()],
        'appearance': {'submitButtonText': 'Send'},
      });

      expect(survey.appearance?.skipButtonText, isNull);
      expect(SurveyAppearance.fromPostHog(survey.appearance).skipButtonText,
          'Skip');
      expect(SurveyAppearance.fromPostHog(null).skipButtonText, 'Skip');
    });
  });

  testWidgets('whitespace-only skip label falls back to Skip', (tester) async {
    await pumpQuestion(tester, openText(),
        appearance: {'skipButtonText': '   '});

    expect(find.text('Skip'), findsOneWidget);
  });

  for (final type in ['single_choice', 'multiple_choice']) {
    group('optional $type with an open choice', () {
      testWidgets('submit stays disabled until the open choice has text',
          (tester) async {
        await pumpQuestion(tester, choice(type, openChoice: true));

        await tester.tap(find.text('Other:'));
        await tester.pumpAndSettle();
        expect(isSubmitEnabled(tester), isFalse);
        expect(find.text('Skip'), findsOneWidget);

        await tester.enterText(find.byType(TextFormField), '   ');
        await tester.pumpAndSettle();
        expect(isSubmitEnabled(tester), isFalse);

        await tester.enterText(find.byType(TextFormField), 'Custom');
        await tester.pumpAndSettle();
        expect(isSubmitEnabled(tester), isTrue);
      });

      testWidgets('skip discards the open choice text', (tester) async {
        final responses =
            await pumpQuestion(tester, choice(type, openChoice: true));

        await tester.tap(find.text('Other:'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextFormField), 'Custom');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip'));
        await tester.pumpAndSettle();

        expect(responses, [null]);
      });
    });
  }

  testWidgets(
      'optional auto-submit single choice with an open choice shows submit and skip',
      (tester) async {
    await pumpQuestion(
        tester, choice('single_choice', autoSubmit: true, openChoice: true));

    expect(isSubmitEnabled(tester), isFalse);
    expect(find.text('Skip'), findsOneWidget);
  });

  testWidgets('deselecting an optional rating disables submit again',
      (tester) async {
    await pumpQuestion(tester, rating());

    await tester.tap(find.text('3'));
    await tester.pumpAndSettle();
    expect(isSubmitEnabled(tester), isTrue);

    await tester.tap(find.text('3'));
    await tester.pumpAndSettle();
    expect(isSubmitEnabled(tester), isFalse);
    expect(find.text('Skip'), findsOneWidget);
  });

  testWidgets('deselecting an optional choice disables submit again',
      (tester) async {
    await pumpQuestion(tester, choice('single_choice'));

    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(isSubmitEnabled(tester), isTrue);

    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(isSubmitEnabled(tester), isFalse);
    expect(find.text('Skip'), findsOneWidget);
  });

  testWidgets('optional link question has no skip button', (tester) async {
    await pumpQuestion(tester, {
      'type': 'link',
      'question': 'Check this out',
      'isOptional': true,
      'link': 'https://posthog.com',
      'buttonText': 'Submit',
    });

    expect(find.text('Skip'), findsNothing);
    expect(isSubmitEnabled(tester), isTrue);
  });
}
