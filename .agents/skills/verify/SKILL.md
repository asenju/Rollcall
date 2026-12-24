---
name: verify
description: Check a Rollcall change in the running app. Use after changing what the menu bar icon, tabs, rows, setup or settings show or do, or when asked to try Rollcall. Opens a test copy with sample threads.
---

# Verify Rollcall

1. Run `./script/check.sh`. Fix any failure before you open the app.
2. Start the test copy in the background and keep what it prints:

   ```sh
   .agents/skills/verify/open-test-copy.sh
   ```

   The copy is called **Rollcall Test**. It has its own app ID, its own home folder and three sample Claude Code threads. Always use this script. Changing `HOME` or the home folder alone isn't enough, because macOS would still save settings to the installed app.
3. After about 10 seconds, read `home/Rollcall/threads.json` in the printed folder. The running app writes it.

   | Sample thread | State |
   | --- | --- |
   | Test mobile checkout | Active |
   | Plan the spring launch | Needs input |
   | Write the release notes | Ended |

   To test another case, add a line to a file in `home/.claude/projects/-sample-storefront/` and read `threads.json` again.
4. If you can see and control the screen, click the test copy's checkmark in the menu bar. Now should show the first two threads and Recent the third. Try the thing you changed, close the menu, and open it again. Compare what you see with the pictures in `docs/`.
5. If you changed setup, start the script again with `--setup` to see the first-run screen.
6. Quit the test copy with `kill` and the printed process number. The script then deletes its settings and folder. Never quit the app named Rollcall. That's the person's own copy.

Leave alerts, opening at login and the keyboard shortcut off. They change macOS settings or can clash with the installed app. The sample has no Codex threads, so **Mark Read** needs a check by hand.

Report what you did, what you saw and what you couldn't check. The thread list shows that the app read the threads correctly. It doesn't show that the menu looks right, so if you couldn't see the screen, ask the person to look and tell them where.
