---
title: Honor cleanup during bench judge startup and output capture
type: change
date: 2026-11-29
tags: [bench, judge, workflows]
---

The [[modules/workflows|bench judge supervisor]] checks the deadline before
launch, prioritizes pending cleanup over start, and forwards TERM if it
arrives during spawn. An output read failure preserves the capture error and
allows the worker to be reaped. Claude and Codex diagnostics retain signal
numbers and configured duration units. The bench tests now check that two
overlapping timeouts leave an unrelated process alive.
