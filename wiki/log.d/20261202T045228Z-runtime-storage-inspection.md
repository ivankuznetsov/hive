---
title: Distinguish inaccessible Hive storage from temporary inspection failures
type: log
created: 2026-12-02
tags: [runtime, doctor, setup, sqlite, btrfs]
---

[[commands/doctor]] waits briefly for active writers and identifies the source
database in integrity errors. It reports temporary storage failures separately
from access failures at the state root. [[commands/setup]] emits one advisory
per root and outcome, including the original reason when preparation fails.
