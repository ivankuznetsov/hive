# Decisions fixtures

`recorded_response.json` comes from the first row of the pinned benchmark's
`decision-bench/results/plan_review_level/results-openai.jsonl`. Only the raw
`response` field was retained. Question names were replaced with numbered
names. Probabilities and usage are recorded observations, including 7,729
cache-write tokens and zero output tokens. The runner's `normalize_openai`
drops the write counter. [Benchmark revision 88f119e](https://github.com/ivankuznetsov/hive-bench/tree/88f119e5d879805fd694966da9ddff0f63f0afc0/decision-bench)

`questions.json` and `mixed_response.json` are synthetic contract examples for
one batch. They exercise a null answer name, typed choice identity, fractional
scores, and sparse probability entries in a different order from the request.
The reference permits empty probability arrays and gives no numeric tolerance
or explicit sum guarantee for returned entries. The request limits and wire
fields were checked on 2026-11-28. [Create a decision](https://developers.openai.com/api/reference/resources/decisions/methods/create) · [Decisions guide](https://developers.openai.com/api/docs/guides/decisions)
