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
