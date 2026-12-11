import 'package:flutter/material.dart';
import '../models/survey_appearance.dart';

class SurveySkipButton extends StatelessWidget {
  const SurveySkipButton({
    super.key,
    required this.onPressed,
    this.appearance = SurveyAppearance.defaultAppearance,
  });

  final VoidCallback onPressed;
  final SurveyAppearance appearance;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: appearance.questionTextColor,
        minimumSize: const Size.fromHeight(44),
      ),
      child: Opacity(
        opacity: 0.7,
        child: Text(
          appearance.skipButtonText,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 13,
            color: appearance.questionTextColor,
            fontFamily: appearance.fontFamily,
            decoration: TextDecoration.underline,
            decorationColor: appearance.questionTextColor,
          ),
        ),
      ),
    );
  }
}

class SurveyButton extends StatelessWidget {
  const SurveyButton({
    super.key,
    required this.onPressed,
    required this.text,
    this.appearance = SurveyAppearance.defaultAppearance,
    this.enabled = true,
  });

  final VoidCallback? onPressed;
  final String text;
  final SurveyAppearance appearance;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return ElevatedButton(
      onPressed: enabled ? onPressed : null,
      style: ElevatedButton.styleFrom(
        backgroundColor: appearance.submitButtonColor,
        foregroundColor: appearance.submitButtonTextColor,
        padding: const EdgeInsets.symmetric(vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        disabledBackgroundColor: appearance.submitButtonColor.withValues(
          alpha: 0.5,
        ),
        disabledForegroundColor: appearance.submitButtonTextColor.withValues(
          alpha: 0.5,
        ),
      ),
      child: Text(
        text,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      ),
    );
  }
}
