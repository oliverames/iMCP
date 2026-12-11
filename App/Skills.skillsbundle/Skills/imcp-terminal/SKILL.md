---
name: imcp-terminal
description: Run a read-only command-line tool on this computer through iMCP+. Use when the user asks to inspect git status, search code, or run a read-only program registered in iMCP+ Terminal. Each program is one tool, terminal_<program>.
---

# Terminal

- Discover programs with List Tools for the terminal area, or Run Tool `terminal_discover`; each program is a tool `terminal_<program>` (for example `terminal_git`, `terminal_xcodebuild`).
- A tool takes arguments as `args`, one per item, with no shell.
- Only read-only Terminal commands are allowed through Siri; commands that make changes are refused by policy and must be run outside Siri.
- Run a command through Run Tool with the terminal tool name and `{"args":[...]}`. A call has under a minute, so a long command may time out; say so rather than retrying.
