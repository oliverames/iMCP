---
name: imcp-terminal
description: Run a command-line tool on the Mac. Use when the user asks to run a program, a build, git, or a script on the Mac. Each program is one tool, terminal_<program>.
---

# Mac Terminal

- Discover programs with List My Mac's Tools for the terminal area, or Run Mac Tool `terminal_discover`; each program is a tool `terminal_<program>` (for example `terminal_git`, `terminal_xcodebuild`).
- A tool takes any arguments as `args`, one per item, with no shell. Only read-only Terminal commands are allowed through Siri; commands that make changes are refused by policy and run only from the Mac.
- Run a read-only command through the Run Mac Tool tool with the terminal tool name and `{"args":[...]}`. A call has under a minute, so a long build or script may time out; say so rather than retrying.
- Never run a destructive command without the user's explicit request.