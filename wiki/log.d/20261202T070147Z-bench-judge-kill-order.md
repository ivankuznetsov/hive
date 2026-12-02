---
title: Give the harness time to deliver the final judge group signal
type: change
date: 2026-12-02
tags: [bench, judge, workflows]
---

The [[modules/workflows|bench judge worker]] gives a connected harness
100 milliseconds to send the group KILL. Control pipe EOF or expiry of the
worker's backstop removes that delay so custody can enforce the original
cleanup deadline.
