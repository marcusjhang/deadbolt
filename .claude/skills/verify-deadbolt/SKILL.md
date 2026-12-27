---
name: verify-deadbolt
description: Check a change in deadbolt by using the product the way its user does. Use after the project check passes and before a PR, as someone who did not build the change.
---

# Verify deadbolt

This file belongs to the repo. When you work out something the next person needs (a start command, a login, a seed step),
write it here.

You did not build this change. Your job is to find where it fails for a user, not to confirm that it works.

## This app
- Build the app with `bash scripts/make-app.sh` (`build/Deadbolt.app`) and the command with `swift build` (`deadboltctl`).
- **Never test against the real machine state: a lock quits apps.** Before starting anything, set all of these:
  - `DEADBOLT_STATE_DIR` and `DEADBOLT_LAUNCH_AGENTS_DIR`: temporary folders.
  - `DEADBOLT_HOSTS_PATH`: an existing, writable temporary file, not a folder.
  - `DEADBOLT_LAUNCHCTL`: a harmless stub script, or `agent install` and `uninstall` touch the real helper.
  - `DEADBOLT_FAKE_DEVICES`: a JSON fixture (`scripts/e2e.sh` shows one).
- Start the app by its binary, `build/Deadbolt.app/Contents/MacOS/Deadbolt`, so it gets these variables.
- Block only an app nobody is using, such as Calculator. Enrol a fake key first, so you can unlock before you finish. A
  timed lock cannot be ended early: use a short one.

## 1. Plan
Read the request and `git diff <base>...HEAD`. Write down the user flows it changes and the flows next to them that use
the same data. For each, note what a user should see.

## 2. Run it
Build and open the real app, not only its tests, with throwaway settings and data. Drive it as a user would (UI tests,
`osascript`, or by hand). Capture its window with `screencapture -x -o -l <window id> app-<flow>.png`. Look at every screenshot. Quit and
reopen it, and check that what should be kept is kept. Try light and dark mode when the change is visible.

## 3. Try to break it
For each changed flow, do what fits:
- the normal path from start to finish, then the same thing a second time
- nothing there yet, one item, many items, very long text, text with `<`, quotes and emoji
- wrong or missing input; stop halfway; restart and look again
- change or undo what you just did, and check that every other place showing it agrees
- limits: exactly at, just below and just above; dates near midnight and in another time zone when dates matter
- someone who should not be allowed, when there are users
Compare results with the request and with your own arithmetic, not with what the code says it does.

## 4. Report
Verdict: **PASS**, **PASS+NOTES** (only small things) or **FAIL** (a user would get a wrong result, lose data, get stuck or
see something broken). For each flow: what you did, what you expected, what happened. For each problem: the exact steps.
Say what you could not check. Put the evidence in a folder outside the repo.
Name each screenshot `<surface>-<flow>.png`. Every surface needs one: app.
