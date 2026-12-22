# Rollcall

Track local Codex and Claude Code threads from the macOS menu bar. See what’s running, which questions need an answer, and what finished while you were away.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/rollcall-light.png">
    <img src="docs/rollcall.png" width="450" alt="Now shows Codex waiting for input on the Storefront v2.4 release notes and Claude Code testing mobile checkout with two of four steps done.">
  </picture>
</p>

## Install from source

You need macOS 14 or later and Apple’s build tools with Swift 5.9 or later and the macOS 14 SDK or newer. If you don’t have the tools, run `xcode-select --install` in Terminal and finish [Apple’s installation steps](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/).

Run these commands in Terminal.

```sh
git clone https://github.com/asenju/Rollcall.git
cd Rollcall
./install.sh
```

The script builds and signs Rollcall locally, then opens it. For a new install, it uses `/Applications` if you can write there or `~/Applications` otherwise. You don’t need an Apple developer account.

To update, get the latest source and run `./install.sh` again. The installer updates your existing copy in either Applications folder and preserves your settings. It also upgrades Task Watch in place. If it finds multiple copies, it lists their paths and stops before replacing either one.

## Start watching

Click the checkmark in your menu bar. Choose Codex or Claude Code, then click **Start Watching**. Turn on **Tell me when a thread needs me** if you want a notification when a thread asks a question or is blocked. You can choose other alerts in **Settings → Alerts**. If you have no active work, start a local thread in a selected tool. You can revisit setup in **Settings → Sources**.

- **Now** shows active threads and requests for input. Expand a row for the current checklist. If Codex hasn’t reported steps, Rollcall shows recorded tool activity after five minutes by default. Tool activity can include failed attempts.
- **Changes** shows completed steps, blockers, questions, failures and unread results. Rollcall can’t tell whether you’ve read a Claude thread, so a finished one stays in Changes until you see it there. When you switch tabs or close the menu, Rollcall clears the steps and finished Claude threads you saw. New steps and rows you haven’t seen stay in Changes.
- **Recent** lists finished and quiet threads regardless of read status. Expand a thread to see its checklist and files. Select **Automations** to see automation runs. **Mark All as Read** applies only to eligible runs in those results.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/changes-light.png">
    <img src="docs/changes.png" width="372" alt="Changes shows a question, two newly completed steps and an unread build report with a Mark Read button.">
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/recent-light.png">
    <img src="docs/recent.png" width="372" alt="Recent lists six threads by title, source and time, with an Automations filter and an Expand All button.">
  </picture>
</p>

If you use Task Master, enable **Show saved Task Master checklists** in **Settings → Sources**. Rollcall looks for `.taskmaster/tasks/tasks.json` in project folders and shows the saved roadmap in matching threads in Recent and Changes. You can skip this entirely for live thread progress.

## Local data and compatibility

Rollcall reads local session records under `~/.codex`, `~/.claude` and Claude’s Application Support folders for the tools you enable. It uses activity metadata, visible Codex updates and questions, task lists and document links in final replies. Settings, thread identifiers and progress checkpoints stay on your Mac.

**Settings → General → Save thread list to a file** is off by default. When it’s on, Rollcall saves thread titles, projects, states, step counts and times to `threads.json` in `~/Rollcall` and `~/Library/Application Support/Rollcall`, so a widget or script can read them. Hidden threads are left out. Private mode doesn’t change the file. Turning the setting off deletes it.

**Mark Seen** only affects Rollcall. **Mark Read** can update Codex through its local app server. For automations, Rollcall writes the read timestamp directly to the selected runs in Codex’s local inbox database.

Rollcall relies on local file formats that can change between app versions. Checklist completeness depends on what the tool records. Some live permission prompts may not appear. Direct conversation links and read receipts depend on compatible desktop apps. No hook is required or installed.
