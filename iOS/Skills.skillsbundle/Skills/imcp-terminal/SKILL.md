---
name: imcp-terminal
description: Run a command-line tool on the Mac. Use when the user asks to run a program, a build, git, or a script on the Mac. Each program is one tool, terminal_<program>.
---

# Mac Terminal

- Discover programs with Call Mac Tool `terminal_discover`; each program is a tool `terminal_<program>` (for example `terminal_git`, `terminal_xcodebuild`).
- A tool takes any arguments as `args`, one per item, with no shell. Read-only commands run without asking; anything else needs Allow tools that make changes and the user's approval.
- Run through Call Mac Tool with the terminal tool name and `{"args":[...]}`. It is a Long-Running Intent, so slow commands are not killed.
- Never run a destructive command without the user's explicit request.