---
title: Hive::DecisionClient
type: module
source: lib/hive/decision_client.rb, lib/hive/decision_client/
created: 2026-11-28
updated: 2026-11-29
tags: [module, decisions, openai, receipts, replay, usage]
---

`Hive::DecisionClient` sends a named batch to OpenAI Decisions when the project enables it. This release exposes the Ruby client for future callers. Existing Hive decision points continue to use their own decision logic.

## Calling the client

```ruby
require "hive/decision_client"

client = Hive::DecisionClient.new(config: Hive::Config.load(project_path))
questions = [
  { type: "predicate", name: "complete", instructions: "Is the form complete?" },
  { type: "choice", name: "category", instructions: "Choose the category.",
    choices: [{ value: "question", description: "Requests information" },
              { value: "change", description: "Requests a change" }] },
  { type: "score", name: "urgency", instructions: "Rate urgency.",
    levels: [{ label: "low", description: "Can wait" },
             { label: "high", description: "Requires attention today" }] }
]
result = client.call(state: evidence, questions: questions, images: [],
                     project_slug: project_name, task_slug: task_name, stage: stage)
probability = result&.dig("answers", "complete", "probability")
```

A successful result contains `answers` keyed by the original question names, `model`, and normalized `usage`. A predicate returns its probability. A choice preserves the selected string or Boolean, and a score can fall between its zero-based level indices. Choice and score entries include confidence and the reported probabilities in request order, including sparse distributions. A refusal or invalid answer anywhere in the batch returns `nil` for the whole call. Callers supply their own fallback.

**Use static templates for question names, instructions, option values, level labels, and descriptions.** Hive persists this text and applies credential-pattern redaction. Put all variable and state-derived content in `state` or an image input. The receipt omits both input fields, including URLs and embedded bytes. [Secret redaction](secret_patterns.md)

State accepts text, a JSON object, or an array of objects with nested JSON values. String and symbol object keys normalize to strings. A collision, cycle, nonfinite number, or invalid UTF-8 rejects the request. The API accepts up to 400 questions and limits inline JSON to 262,144 compact UTF-8 bytes, 32 container levels, and 10,000 values. Template field lengths count Unicode characters. Two Hive policies apply to this interface. Question names must be unique and nonempty so each answer has a key. For images, pass a credential-free HTTPS URL or strict base64 data URL using `image/png`, `image/jpeg`, `image/webp`, or `image/gif`. The API schema permits an empty name and specifies no data-URL media-type allowlist. Hive counts each image URL as sent in the JSON body. OpenAI handles hosted-image retrieval. [Create reference](https://developers.openai.com/api/reference/resources/decisions/methods/create)

## Live dispatch and storage

The `decision_model` configuration defaults to disabled, model `gpt-6-luna`, a 15-second HTTP deadline, and a 1,048,576-byte serialized request limit. Set `OPENAI_API_KEY` in the calling process. Each eligible invocation sends a fresh request. Disabled configuration, an unusable key, invalid or oversized input, or unavailable private storage returns `nil` before dispatch. [Project configuration](config.md)

`max_input_bytes` counts the entire compact UTF-8 request, including model, questions, image URLs and inline base64. Configure it between 1 and 16,777,216 bytes. Text state accepts up to 10,485,760 Unicode characters and each question name accepts up to 1,048,576. Both the character and byte limits must fit. The HTTP deadline accepts whole seconds from 1 through 600. [Create reference](https://developers.openai.com/api/reference/resources/decisions/methods/create)

To check an enabled project, run `hive status --operational --project NAME` from the process environment that will make the call. Its warning line distinguishes an unset or whitespace-only key from a malformed key. A usable key must be valid UTF-8, occupy at most 4,096 bytes, and contain no whitespace or ASCII control characters. A “present” result confirms only the local shape. [Doctor diagnostics](../commands/doctor.md)

Receipts live in host state under `decision-receipts/v1`. An unattributed call uses `unattributed/`. A project uses `projects/` followed by its basename encoded as lowercase UTF-8 hex in 120-byte chunks. Nonfinal components start with `part-` and the final component starts with `hex-`. Project names, including whitespace, map to distinct paths. Pass `receipt_root:` to select a specific corpus directory. Operators can archive these files according to their retention needs.

Hive verifies each receipt-owned directory using `lstat`, its owner UID, and its private permission bits. New directories use mode `0700`. Before dispatch Hive writes and fsyncs a disposable file inside `.probe/`, then probes hard-link publication inside the target digest directory. Both probes clean up their temporary files. Every handled dispatch attempts to publish a new `<sha256>/<uuid>.json` via `AtomicFile.create`, mode `0600`. The SHA-256 covers the exact canonical request body. The UUID identifies both the receipt and its usage session. A failed receipt write suppresses the answer even when the API returned valid usage. The receipt records elapsed time, typed positional answers, redacted templates, models, usage, estimated cost, and a closed outcome. [Atomic file publication](atomic_file.md) · [Usage accounting](../token-usage.md)

## Offline replay

```ruby
offline = Hive::DecisionClient.new(config: config, project_slug: project_name, replay: true)
replayed = offline.call(state: evidence, questions: questions)
```

Select the project or `receipt_root:` **when constructing** the replay client. Construction snapshots the committed digest/UUID entries in memory. Probe and staging files are skipped. A corrupt canonical entry invalidates its digest. Each lookup validates the caller's request and byte limit, then selects the newest receipt by UTC timestamp and UUID. A miss or selected failure returns `nil`. Replay reconstructs answer names and choice values from the matching caller request and checks numeric and positional bounds. Disk changes become visible when a new client is constructed. Replay works with the feature disabled and the key unset, and performs no HTTP, receipt writes, or usage recording.
