---
status: draft        # draft → ready (YOU arm it) → done | blocked | partial | failed (runner sets)
after:               # id of the task this builds on; its branch becomes this one's base (stacked PR)
review: none         # review-crew specialists: none | security | database | infra | design | test | code (comma-separated)
branch:              # optional override; default dayshift/<this file's name>
---
# <Imperative title: one reviewable slice, about one PR>

## Task (as written in Asana)
<!-- Paste the parent task's title + description + acceptance criteria as they
     are. This is what the intent reviewer checks the diff against. -->

## This slice
<!-- Which part of the task THIS file delivers, in 2–4 lines. The files/modules
     it touches if that isn't obvious. -->

## Acceptance criteria
<!-- Checkable statements. Given/when/then with exact expected results, where
     the tests should live. -->
-

## Out of scope / do not touch
-

## Open questions
<!-- Anything unresolved here makes the agent BLOCK instead of guessing. Write
     "None" once they're all answered. -->
None
