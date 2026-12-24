# Working on Rollcall

`README.md` explains what the app does. These rules are for anyone, or any AI tool, changing it.

- Run `./script/check.sh` before you call a change finished. Pull requests run the same script.
- If the change affects what people see or click, also follow [the verify skill](.agents/skills/verify/SKILL.md). It opens a separate test copy with sample threads.
- Don't try out changes with `./install.sh` or `./script/build_and_run.sh` without `--build`. Both use the real app's settings and threads.
- Work from a folder outside `/tmp`. macOS shortens those paths, and one document-link test fails there.
