## 2026-12-08 - Security review fixes

- **Hub**: each Mac signs its grant snapshot and setting changes with its own Keychain key; a Mac takes them only from a Mac whose key it pinned (once, automatically, for the two bootstrap Macs; otherwise Trust in Settings, Remote Access, which shows each fingerprint). Snapshots carry a signed stamp against replay. The hub key was rotated; a build whose bootstrap has a new key replaces the stored one.
- **OAuth approval**: the owner types the browser's six-digit code on the Mac or iPhone (five tries); no seal or renaming for a known redirect host; read-only by default; anonymous prompt and registration budgets; refresh tokens end after 90 idle days.
- **Tools**: capture tools, `shortcuts_run`, Home writes and `notes_show*` are changes, and the first three ask each time. A Terminal run is read-only only as a current catalog form whose paths are inside Files' shared folders and outside credential folders; network forms, `git status`/`diff`, `xcodebuild -list`, `brew` and `gh` ask. Tools that take any arguments need Terminal's "Allow tools that make changes".
- **Build**: Release has no `get-task-allow` and engines get the hardened runtime; `Scripts/verify-install.sh` checks an app before install; iMCP Helper checks its own seal before running engines; every release step checks for a public app; the bootstrap no longer turns on Approve automatically; only the bundled cloudflared runs.
- **iPhone**: a pairing link or code asks first and a failed attempt keeps the current Mac; file protection for the activity history and call log; http endpoints only on local addresses.
- **Verified**: imcp-serverTests 1823 of 1830 (five expect "iMCP Helper" where main now says "iMCP+ Helper", two NotesWrite timing tests ran over under load); hub tests 21/21; hub deployed; signed Release installed on both Macs after `verify-install.sh`; each Mac pinned the other's key and took the new hub key; Home, Notes, Reminders and Mail tools answer; imcp.dev `/` 200, `/mcp` 401.
- **Not verified**: the code field and Trust rows on screen; the capture, Shortcuts and Home confirmation windows in a live client; the iPhone pairing alert on a device.
- **Open**: `/macs` order and pause are unsigned at the hub; the bundled cloudflared is unpinned; engine config outside the bundle isn't sealed. Details are in the private audit issue.

## 2026-12-08 - Notes action cards; cards say MCP Pro
## 2026-12-08 - Live test of upstream #419 in Claude Desktop

- Built `feat/result-cards` (7518f7e) as a Debug app under a throwaway bundle ID and ran its `imcp-server` as a local Claude Desktop server. Nine reads and a reminder create, complete and delete all worked; results posted on mattt/iMCP#419. Cards weren't observed (the chat lacked the local server, and Code sessions show text). Test build, worktree, branch and config entry removed.
- **Learned**: an xcodebuild Debug `imcp-server` comes out ad-hoc as `imcp-server-<hash>`, which the app rejects (-67050) until it's signed with identifier `imcp-server`; an AppleScript `quit app "iMCP"` also quits a test copy with the same name.

## 2026-12-08 - Every tool has a result card (closes #48)

- 00ee2ea: the last cards. Reminders groups, smart lists, templates, sections, sharing, tags, icons and status; Notes structure, tags, paragraph links, Markdown and attachments; the Messages export, a resolved place and file info; titled changes for list and note writes. Multi-action tools use `collection:<Title>`: a list action draws its items, and a change says whether anything changed.
- **Verified**: every tool name in the sources maps to a kind except binary results and Photos; rendered with live payloads; ResultCardsTests 8/8; signed Release installed on both Macs; tools answer.
- **Open**: live claude.ai checks on #13.

# Worklog

Open work is in GitHub issues: `oliverames/iMCP` for the app, `oliverames/imcp-engines` for the engines.

## Open

- A public download with free remote access and guided setup (#51).
- Remote Access: join codes and other server addresses, with accounts and passkeys (#47, #43).
- Tool calls can raise a modal alert that blocks a headless Mac (#44).
- Merge upstream #414 (Mail account selection) (#38).
- Siri sometimes ends the first turn after an install (#34).
- On-device and live checks (#13).
- Result cards: engine tools that fall back to Completed or a field list (oliverames/imcp-engines#8).
- Notes cards stay on "Waiting for tool output" in Claude Duet (oliverames/imcp-engines#5).
