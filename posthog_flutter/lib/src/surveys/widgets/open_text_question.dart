import 'package:flutter/material.dart';

import '../models/survey_appearance.dart';
import '../models/posthog_display_survey_text_content_type.dart';
import 'question_header.dart';
import 'survey_button.dart';

class OpenTextQuestion extends StatefulWidget {
  const OpenTextQuestion({
    super.key,
    required this.question,
    required this.description,
    this.descriptionContentType,
    required this.onSubmit,
    this.buttonText = 'Submit',
    this.optional = false,
    this.appearance = SurveyAppearance.defaultAppearance,
  });

  final String? question;
  final String? description;
  final PostHogDisplaySurveyTextContentType? descriptionContentType;
  final String buttonText;
  final bool optional;
  final SurveyAppearance appearance;
  final void Function(String?) onSubmit;

  @override
  State<OpenTextQuestion> createState() => _OpenTextQuestionState();
}

class _OpenTextQuestionState extends State<OpenTextQuestion> {
  String? _response;

  bool get _canSubmit {
    final response = _response;
    if (response == null) return false;
    return widget.optional ? response.trim().isNotEmpty : response.isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final mediaQuery = MediaQuery.of(context);
        final availableHeight = mediaQuery.size.height -
            mediaQuery.viewInsets.bottom -
            mediaQuery.padding.bottom;

        // Reserve space for header and button (approximate)
        final reservedSpace = 150.0;
        final textFieldMaxHeight = ((availableHeight - reservedSpace) * 0.7)
            .clamp(80.0, double.infinity);

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            QuestionHeader(
              question: widget.question,
              description: widget.description,
              descriptionContentType: widget.descriptionContentType,
              appearance: widget.appearance,
            ),
            const SizedBox(height: 16),
            Container(
              constraints: BoxConstraints(
                maxHeight: textFieldMaxHeight,
                minHeight: 80,
              ),
              decoration: BoxDecoration(
                color: widget.appearance.inputBackgroundColor,
                border: Border.all(color: widget.appearance.borderColor),
                borderRadius: BorderRadius.circular(6),
              ),
              child: SingleChildScrollView(
                child: TextField(
                  maxLines: null,
                  minLines: 2,
                  textAlignVertical: TextAlignVertical.top,
                  decoration: InputDecoration(
                    hintText: widget.appearance.inputPlaceholder,
                    hintStyle: TextStyle(
                      color: widget.appearance.inputPlaceholderColor,
                    ),
                    contentPadding: const EdgeInsets.all(12),
                    border: InputBorder.none,
                    filled: false,
                  ),
                  style: TextStyle(color: widget.appearance.inputTextColor),
                  onChanged: (value) {
                    setState(() {
                      _response = value;
                    });
                  },
                ),
              ),
            ),
            const SizedBox(height: 16),
            SurveyButton(
              onPressed: () => widget.onSubmit(_response?.trim() ?? ""),
              text: widget.buttonText,
              appearance: widget.appearance,
              enabled: _canSubmit,
            ),
            if (widget.optional)
              SurveySkipButton(
                onPressed: () => widget.onSubmit(null),
                appearance: widget.appearance,
              ),
          ],
        );
      },
    );
  }
}
