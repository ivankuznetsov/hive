---
title: Keep task pages available across a stage promotion
type: change
date: 2026-11-29
tags: [web, status]
---

The [[commands/web|web task resolver]] retries the project-scoped slug lookup
once when the selected stage folder disappears before status can read its row.
A regression test moves the task between the two reads and checks that the
new stage has no recovery receipt from the old folder.
