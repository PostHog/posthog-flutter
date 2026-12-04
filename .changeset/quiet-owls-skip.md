---
"posthog_flutter": minor
---

Optional open text, rating, single choice and multiple choice survey questions now show a separate Skip button below Submit, and Submit stays disabled until the question is answered. Skip sends the empty response (`""` for open text, no answer for the other types) and discards any answer already entered. Optional questions that submit automatically also show Skip. The Skip label comes from the survey's `skipButtonText` appearance setting and defaults to "Skip".
