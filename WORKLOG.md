## 2026-12-08 - Security review fixes

- **Hub**: each Mac signs its grant snapshot and setting changes with its own Keychain key; a Mac takes them only from a Mac whose key it pinned (once, automatically, for the two bootstrap Macs; otherwise Trust in Settings, Remote Access, which shows each fingerprint). Snapshots carry a signed stamp against replay. The hub key was rotated; a build whose bootstrap has a new key replaces the stored one.
- **OAuth approval**: the owner types the browser's six-digit code on the Mac or iPhone (five tries); no seal or renaming for a known redirect host; read-only by default; anonymous prompt and registration budgets; refresh tokens end after 90 idle days.
- **Tools**: capture tools, `shortcuts_run`, Home writes and `notes_show*` are changes, and the first three ask each time. A Terminal run is read-only only as a current catalog form whose paths are inside Files' shared folders and outside credential folders; network forms, `git status`/`diff`, `xcodebuild -list`, `brew` and `gh` ask. Tools that take any arguments need Terminal's "Allow tools that make changes".
- **Build**: Release has no `get-task-allow` and engines get the hardened runtime; `Scripts/verify-install.sh` checks an app before install; iMCP Helper checks its own seal before running engines; every release step checks for a public app; the bootstrap no longer turns on Approve automatically; only the bundled cloudflared runs.
- **iPhone**: a pairing link or code asks first and a failed attempt keeps the current Mac; file protection for the activity history and call log; http endpoints only on local addresses.
- **Verified**: imcp-serverTests 1823 of 1830 (five expect "iMCP Helper" where main now says "iMCP Pro Helper", two NotesWrite timing tests ran over under load); hub tests 21/21; hub deployed; signed Release installed on both Macs after `verify-install.sh`; each Mac pinned the other's key and took the new hub key; Home, Notes, Reminders and Mail tools answer; imcp.dev `/` 200, `/mcp` 401.
- **Not verified**: the code field and Trust rows on screen; the capture, Shortcuts and Home confirmation windows in a live client; the iPhone pairing alert on a device.
- **Open**: `/macs` order and pause are unsigned at the hub; the bundled cloudflared is unpinned; engine config outside the bundle isn't sealed. Details are in the private audit issue.

## 2026-12-08 - Notes action cards; cards say MCP Pro

- 506eeac (#48): a file sent alone shows its name in the sent bubble; Notes folder create, rename and delete, show, export and save-attachment get titled cards.
- 94de7da: card notes and two Reminders engine messages say MCP Pro instead of iMCP (identifiers unchanged).
- **Verified**: ResultCardsTests 8/8; Release built from a clean copy of d361b95 (the checkout had an uncommitted icon edit) and installed on both Macs.

## 2026-12-08 - Cards for transcripts, Messages attachments and Notes overviews

- 0b7293e (closes #50): Reminders batch cards read Completed, Deleted, Moved, and "Marked as not completed".
- 267e86a (#48): cards for Voice Memos and Voicemail transcripts, Messages attachments, `phone_call` ("Call Requested"), and Notes stats, accounts, smart folders (rules in words), folder tree, default location, `notes_read` (the note card), `notes_fetch` (the notes list, with each note's preview) and `notes_attachments`.
- **Verified**: rendered with live payloads; ResultCardsTests 8/8; signed Release installed on both Macs (home-server's copy needed three tries); tools answer.

## 2026-12-08 - Cards for Home, Health, Mail, Terminal; changes say what they did

- 0bb6218, 49ce9d0 (#48): cards for zones, automations (trigger in words: "At sunset, 30 min before", "When everyone leaves"), Health statistics (bars per day with the average), workouts, Health samples (or why none came back), Safari bookmark folders, Mail stats and mailboxes, shared Files folders, Messages tapbacks, and Terminal output. Changes that drew a bare "Completed" now get a titled card through a `done:<Title>` kind: event deleted, file saved, moved, copied, trashed, playlist changes, Safari open and close, shortcut ran (with its output), and others.
- **Verified**: each card rendered with live payloads; ResultCardsTests 8/8 (two tests moved off `files_write`, which now has a card); signed Release installed on both Macs; tools answer.
- **Open**: Messages export and attachments, phone_call, voice memo and voicemail transcripts, and Notes scripting reads still use the generic view (#48).

## 2026-12-08 - Lighter card outlines; notes listed once, for real

- engines 0d44937, 0ff6f71: Notes and Reminders cards draw their outline in iMCP's light grey instead of the host's darker border color.
- `notes_list_recent` skipped no smart folder: Notes can't read `id of container of note 1 of scope` in one step, and the `try` hid the error. Read in two steps, it skips Recents and No Quick Notes and keeps the 30 real folders.
- **Verified**: computed `--line` in both widgets; `notes_list_recent` lists each note once; installed on both Macs.

## 2026-12-08 - Cards for the minute forecast, Home lists, Shortcuts folders and Mail accounts

- a0df4b5 (#48): `weather_minute`, `homes_list`, `rooms_list`, `scenes_list`, `shortcuts_folders` and `mail_accounts` get cards. The upstream offer is #49.
- **Verified**: rendered with live payloads; ResultCardsTests 8/8; signed Release installed on both Macs; tools answer after the restart.

## 2026-12-08 - No host frame on any card; cards hidden in old chats

- 922c0fe (#48): Reminders, contacts, events, places, notes lists and folders, files, Home accessories and Mail changes get cards. Both engine widgets now ask for no host frame (the extra square), as iMCP's view already did; iMCP's resource relay keeps that `_meta.ui` setting. A widget that gets a result marked for no card (changes-only on, in a chat with an older tool list) draws nothing. `notes_list_recent` no longer lists a note twice through smart folders.
- **Verified**: engine resource read returns `prefersBorder: false`; signed Release installed on both Macs.

## 2026-12-08 - More result cards

- Engines 4e05dd2 (imcp-engines#8): Notes tools that showed only Completed now draw cards: folders as a sidebar tree with counts, tags, attachments by kind and size, links, accounts, features and setup as checklists (only what iMCP uses), batch trash and move with a row per note, open and reveal confirmations, and the note card for a new note with an attachment. The change view has titles for moved, completed, partial, skipped and scheduled, and per-tool words (a folder created no longer reads Note created). The notes list no longer claims attachment, tag and folder rows.
- 245140b (#48): Reminders, reminder lists and calendars get their own cards; the generic list no longer shows a reminder as "Yes · No" (all-day and completed flags), and skips booleans in any subtitle.
- **Verified**: engines tests, ResultCardsTests; each card rendered with live payloads in the widget; signed Release installed on both Macs; tools answer after the restart.

## 2026-12-08 - notes_table row edits, table cards, trash cards, hub arrangement

- #46 (closed): `notes_table` `append_rows`, `insert_rows` (`at`) and `set_cell` on an existing table, run as `notes_edit` object edits (new op `insert_rows`: CRTable `insertRowAtIndex:` on a copy of the table document opened for iMCP's replica, merged as set_cell merges). They need `expectedContentHash`, back up the cells and read every cell back. Fixed on the way: `notes_table` had no attachment guard; cell text read from the table was a live mergeable string, so an edit's `before` and in-memory check changed under it (446f32b).
- Engines 033d3de, dde93ea: note cards draw native tables (reads, `notes_decode_tables`, changes); `notes_decode_tables` draws the note card instead of Completed.
- c8507cf: trash and move that iMCP answers for notes with attachments carry the engine's card hints, so they draw the note card, not Completed. Audit of every remaining generic card: #48 (app tools) and oliverames/imcp-engines#8 (engines).
- 7d8aa1b: Approve on iPhone, its full-access choice and the iPhone's activity history sync between the Macs. Show cards only for changes already synced (checked: home-server took the change within 10 s).
- #47 (part): Settings, Remote Access lists each Mac in serving order with Rename (shared nickname), Pause or Resume Serving, Move Up or Down, and Forget. The hub (local `../imcp-hub`, f8f8739) keeps the arrangement, routes by it and skips paused Macs; Durable Object code updates are set to immediate because the hub never hibernates (the default deferral kept the old class after the first deploy, and routing lost heartbeats until the read was made optional).
- **Verified**: imcp-serverTests for Notes, NotesEdit, attachment trash and hub (all pass); engines tests 104/104; hub tests 14/14; live on the MacBook Pro: append, insert at row 1 and two cell edits on a scratch note, each verified and backed up; the widget rendered the table card at narrow and card widths; hub deploy checked (`/` 200, `/mcp` 401, both Macs heartbeating, arrangement round trip). Signed Release installed on both Macs (backups `iMCP-before-table-rows-2026-12-08.app`).
- **Not verified**: the Remote Access rows on screen (computer use can't capture the menu-bar app); the table card in dark mode; the trash card in Claude.
- Open: #47 join codes and other server addresses (with #43 accounts and passkeys); #48 and imcp-engines#8 card work.

## 2026-12-07 - Notes card: Apply button and dark frame

- Engines `ffa2b21`: Apply (and any result action) is a Notes-yellow button on the right of the folder row, with its pending, done and failed states. The widget page declares light and dark: left on light inside a dark host, the browser painted an opaque white backdrop behind the frame.
- **Verified**: engines tests 101/101; a dark and light host harness showed the white frame with the installed widget and none with the new one; signed Release on both Macs (backups `iMCP-before-apply-button-2026-12-07.app`); a live preview card drawn in this session; imcp.dev `/` 200, `/mcp` 401.

## 2026-12-07 - Preview cards show the edit (imcp-engines#7)

- Engines `2fa00ba`: a reviewed preview's note card marks each edit where it lands, removed text struck through and new text highlighted. An edit the card can't place exactly (a non-text selector, text found more than once without an occurrence, a blocks replacement) is listed under the note instead of guessed. A body selector skips the title line.
- `88b5c06`: titles with Markdown escapes no longer repeat; long notes are measured again when the card's width changes (both cards).
- **Verified**: engines tests 101/101; signed Release installed on both Macs (backups `iMCP-before-preview-edits-2026-12-07.app`); live `notes_preview_edit` on "My Measurements" planned 1 match and wrote nothing; imcp.dev `/` 200, `/mcp` 401.
- **Not verified**: the marked preview card in Claude itself (refresh iMCP on its connector page first). Duet cards still need a run there (imcp-engines#5).

## 2026-12-07 - Docs cleanup; note card audit fixes

- Docs: AGENTS.md maps the workspace (what each folder beside this checkout is, and what is public) and gains short build, install and upstream-PR steps. This file is the only session log, trimmed to recent entries. The README's engine section is condensed and points to `EngineManifest` for the `engine.json` fields. Stale lists of upstream PRs fixed. Outside the repo, the old worklog, finished plans and parity notes moved to `../research/archive`; the engines repo dropped its applied patch, the rename table (`lib/tool_names.py json` prints it) and plans kept in research.
- Audit fixes: reviewed previews keep their card and Apply button with "Show cards only for changes" on; changes made through Notes' own code (checklist, edit, table, tags, pin, link, rich append) read the note back from the database, which keeps checklist state, instead of through scripting; a `## Title` heading names a Markdown note; card Markdown is capped at 40,000 characters.
- With cards for changes only, read actions of notes_checklist, notes_table, notes_tags and notes_link come back as text (#45).
- Installed on both Macs (backups `iMCP-before-docs-cleanup-2026-12-07.app`); imcp.dev `/` 200, `/mcp` 401.
- Open: oliverames/imcp-engines#7 (preview card shows the note before the edit).

## 2026-12-07 - Messages card: a search across conversations shows each conversation apart

- The Messages card (`renderMessagesThread` in `App/Widgets/imcp-view.html`) took the conversation name from the first message and drew every result as one thread. A `messages_fetch` with `query` (no `chatId`) returns several conversations, so messages to one person appeared under another's "To:" (Oliver's screenshot: three chats under one name). Messages are now grouped by `isPartOf["@id"]`; with more than one group the card says how many conversations, and each gets its own heading, sender labels, time stamps and read status, in the order of its first message. A single conversation draws as before.
- **Verified**: rendered with `window.iMCPView("messages-thread", …)` in a browser for one conversation, three conversations (one a group) and two; headings, grouping and read status checked.
- **Built and installed**: signed Release (EMBED_HOME_HELPER=YES, engines dist at 7db9b43) passes `codesign --verify --deep --strict`; installed on the MacBook Pro (old app `iMCP-backups/iMCP-before-messages-grouping-2026-12-07.app`), helper restarted first, all three engines running from /Applications. Live `messages_fetch` with `query` answers, returning 10 messages from 2 conversations.
- Home Server: the same signed app installed (old app in its `~/iMCP-backups/iMCP-before-messages-grouping-2026-12-07.app`), helper restarted first, all engine processes running from /Applications.
- **Verified in Claude**: Oliver ran a search across conversations and the card shows each conversation separately.
- **Not run**: `imcp-serverTests` (no test reads the view; the change is HTML only).

## 2026-12-07 - Connections follow the hub; TestFlight 36; both Macs on 43509c6

- f9c6ea9: a Mac in the hub (`HubIdentity.joined`: the hub's domain is stored) offers the phone two routes, the home network and then `wss://<domain>/mobile`, in automatic mode, and ignores the old route order, disabled routes and mode. The iPhone always connects automatically; its connection screen shows status and "Connected over" (Home network or Internet). The Setup Assistant skips its remote access screens with the hub. Commented out, not removed (Oliver): the Mac's route list, Connect via picker, phone connection overrides and Tailscale section, and the iPhone's routes, picker and address fields.
- Verified: Mac and iOS builds; OnboardingNavigatorTests, RemoteChoiceTests, MobileConfigurationDeliveryTests (one new test for the hub's route offer) and HubControllerTests pass.
- Signed Release of 43509c6 on both Macs; helper, engines and tunnel running on each, both checking in with the hub. TestFlight 1.7.1 (36) `VALID`, `IN_BETA_TESTING` in "Oliver", notes set; archive in `iMCP-backups/iMCP-ios-36.xcarchive`.
- The phone last synced at 16:35, after the hub cutover, on build 34 or 35. Which route it used isn't recorded; #13 still has the on-device check.

## 2026-12-07 - Note cards for new, read and changed notes; cards for changes only hides field lists

- `2e5ee8d`: `notes_get`, `notes_create`, `notes_create_markdown` and iMCP's own single-note changes (`notes_checklist`, `notes_edit`, `notes_update`, `notes_append`, `notes_append_rich`, `notes_table`, `notes_tags`, `notes_pin`, `notes_link`, `notes_add_attachment`) draw the yellow note card. Changes read the note back through the Notes app (`NoteCard.readingBack`) and pass it in `imcp/viewData.note`, so the model's result is unchanged. Before, these drew the generic field list, and `notes_get` showed raw HTML.
- The note card drops a first line that repeats the title at any heading level or as plain text (the title showed twice).
- Claude cuts off a card taller than about 270 pt with its own gray Show more. Collapsed note cards now stay under that (clip 136 px, 257 pt measured in a host harness), so the Notes-gold Show more is the one that shows.
- Show cards only for changes: a change gets a card only when the card draws it (a kind of its own or an engine widget). `files_write` and other `auto` field lists come back as text. A client holding an older tool list gets `imcp/view: none`, which draws nothing and reports height 0.
- Engines `7db9b43`: reviewed previews (`notes_preview_edit` and the other single-note previews) draw the note card with the Preview tag and Apply button; same title and height fixes; Show more in Notes gold.
- **Verified**: imcp-serverTests 1788/1788; engines tests 98/98; signed Release (EMBED_HOME_HELPER=YES, engines dist at 7db9b43) passes `codesign --verify --deep --strict`; installed on the MacBook Pro (old app `iMCP-backups/iMCP-before-note-cards-2026-12-07.app`), helper restarted, all three engines running from /Applications; live `notes_get` answers without HTML in the model's copy.
- **Not verified**: the cards in Claude itself. claude.ai ignores `tools/list_changed`, so refresh iMCP on its connector page first. Installed on home-server too (old app in its `~/iMCP-backups/iMCP-before-note-cards-2026-12-07.app`).

## 2026-12-07 - TestFlight 1.7.1 (35)

Built from main at 60008f0 (the hub work plus the build bump) with Xcode 27.3 (27C5035i) through a one-time archive and upload script (Oliver approved). Processed `VALID`, encryption exempt, `IN_BETA_TESTING` in the internal group "Oliver" (all builds). What to Test asks for the hub route: connect and sync, then reconnect to Home Server with the MacBook Pro's iMCP quit. Archive in `iMCP-backups/iMCP-ios-35.xcarchive`. Not installed or opened on a device yet (#13).

## 2026-12-07 - imcp.dev hub: the Macs share one address through a Worker

**What changed**:
- A Cloudflare Worker (`imcp-hub`, route `imcp.dev/*`) answers at the shared address and forwards each request to a Mac with `resolveOverride` to `<node>.imcp.dev`, so `Host` stays `imcp.dev` and OAuth resources don't change. Order: a Mac that failed in the last 15 s goes last, configured Macs before others, a fresh heartbeat (30 s) first, primary before fallback. On 502/521/522/523/530 or a network error it retries the next Mac. WebSockets pass through. Responses carry `X-iMCP-Node`. A Durable Object keeps heartbeats, shared settings and each Mac's OAuth snapshot. The Worker is Oliver's personal configuration, so it lives in `../imcp-hub` (local git, not in this fork); its README has the deploy steps.
- `imcp.dev` is a proxied `AAAA 100::` placeholder; `macbook-pro.imcp.dev` and `home-server.imcp.dev` stay CNAMEs to each Mac's tunnel. The probe Worker and routes used to test `resolveOverride` were deleted.
- Each Mac's `HubController` (`MacHub.swift`) makes one sync call every 10 s (Bearer key, the bootstrap's `failover_secret`, same Keychain item as before): heartbeat, changed settings, its grant snapshot when it changed. It takes back newer shared settings and the other Macs' grants. Settings merge per key, latest change wins; on a Mac's first sync its existing values get an old stamp (primary 1, fallback 0) so the shared ones win. Shared: services on/off, tool switches, each service's Allow tools that make changes (not Terminal's), Approve automatically, Show cards only for changes, connection notifications and muted apps, calendar and reminder list choices (by account and title, since identifiers differ between Macs). Per Mac: hub identity, tunnel, Files folders, Terminal.
- Grant snapshots now carry live access-token hashes, so a client keeps working on the other Mac without refreshing. The hub's own `https://<domain>/mcp` always counts as a public resource, so a Mac whose tunnel hasn't started still takes grants.
- Removed: the peer endpoint, HMAC signing and nonces, the failover policy, DNS takeover (`DNSClaim.takeOverTunnel`, `assertSharedHostname`), the Set Up Failover sheet and the recovery key. With a hub the tunnel serves the shared hostname but leaves its DNS alone.
- Settings → Remote Access shows only the hub (address, serving Mac, this Mac, other Macs). Tailscale, Funnel and the custom Cloudflare address are commented out for now (#43).
- A setting taken from the hub is switched on but never activated: on Home Server, Voicemail's activation alert held the main thread after the first sync and stopped the hub and the tunnel. Tool calls can still raise such alerts (#44).
- Approval window: a checkbox, "Allow it to make changes", replaces the Read and write / Read only segmented control.

**Verified**:
- Worker: 11 `node --test` tests (route order, settings merge). Swift: hub, settings, calendar and OAuth merge tests, 102 + 14 passing, including two-Mac sync through a fake hub and access tokens across Macs. `swift format lint --strict` clean.
- Live: signed Release of `1d0d93f` on both Macs (old apps in `iMCP-backups/iMCP-before-hub-2026-12-07.app` on each). Quitting iMCP on the MacBook Pro: `imcp.dev` answered from home-server on the first request, 1.2 s later; the claude.ai connector then called two tools on home-server with no refresh. The MacBook Pro served again 4 s after relaunch. A setting changed on home-server reached the MacBook Pro in 16 s, and the revert also synced. `wss://imcp.dev/mobile` opens through the Worker.
- The first failover attempt invalidated the claude.ai connector (home-server hadn't merged the grant; fixed in f2b4f15). Oliver reconnected it.

**Not verified**: the iPhone app through the Worker and its reconnect to home-server (#13). Whether Cloudflare passes the client's address as `CF-Connecting-IP` through the Worker's subrequest; if not, the Mac's per-sender limits count every Cloudflare sender as one.

## 2026-12-07 - Siri Phase 5: reliability, evaluations, Messages sent card, TestFlight 34

**What changed**:
- "isn't paired" refusals (#39, closed). They had five causes:
  - Settings captures ran a second `cloudflared` on the same tunnel. Captures now never start the server, the tunnel, or the phone listener (`isCapturingSettings`, plus `CloudflareTunnel.canRun`).
  - Same-bundle Debug copies replaced the real app's instance.
  - A Keychain read error swapped in the bootstrap device.
  - `PhoneCredentials.save()` and `MacEndpoint.save()` deleted the item before adding it. They now update in place, and `load()` keeps the pairing it holds.
  - A second iPhone iMCP (`local.imcp.ios.84m4zf255g`) was installed. It was uninstalled with Oliver's OK.
- The Mac logs which pairing check refused a phone.
- Run Mac Tool answers a tool-list request made by name, such as `list_my_mac_s_tools`.
- The Siri evaluations check answers without regard to case.
- Messages:
  - `messages_send` results show as a sent bubble addressed to the contact's name (`messages-sent` view kind, recipient `name` from Contacts).
  - The generic view shows chat IDs as phone numbers.
  - `messages_send` says calling it is what sends, so a client shouldn't show its own draft card.
- App Store processing refused TestFlight build 33 with ITMS-90626: App Intent descriptions can't contain "mac", "apple", "iphone" or "siri". Build 34 says "computer" in descriptions, parameter descriptions and search keywords. Titles are unchanged.

**Decisions made**:
- List My Mac's Tools stays the required action in `listsMacTools`. A pass reached through Run Mac Tool doesn't count (#34 open).
- `Scripts/assemble-ios-skills.sh` was dropped.

**Verified**:
- `imcp-serverTests`: 1811 passed before the Messages change; `MessagesTests` passed afterward.
- iOS and Mac builds pass; `sirimetadataanalyzer` reports 0 findings.
- Siri evaluations on Chickadee, results on #34:
  - pass: by area, one area, run a named tool, read a note by title, typed actions, unrelated request;
  - list-by-name reaches the list through Run Mac Tool.
- TestFlight 1.7.1 (34) is READY_FOR_BETA_TESTING in the automatic internal group "Oliver"; encryption is exempt.
- The Mac runs a Release build of main at 08b9ce9.

**Left off at**: testing issue #13:
- Siri evaluations on build 34's reworded descriptions;
- each network route on its own;
- the Messages sent card in claude.ai.

Upstream pull request for the result cards: https://github.com/mattt/iMCP/pull/419. It's ready for review: one commit on upstream main b1975eb, from `oliverames:feat/result-cards`, with upstream tests 558 passed and 5 new. It hasn't been tried in a live MCP Apps host.
- Porting it found two fork view bugs, fixed in 6911c05 (#42):
  - a single geocoded place drew "No Results";
  - playlist folders were hidden.
- The Mac runs a Release build of 6911c05.

---
## 2026-12-07 - Home Server helper loaded by hand (67da0eb)

- Home Server boots with SIP and AMFI off (`amfi_get_out_of_my_way=1`, for BlueBubbles), so macOS denies `SMAppService.register()` for iMCP Helper (EPERM; background task management has no record for the agent) and tccd shows no consent prompts. That's why Settings' Allow buttons do nothing there.
- `67da0eb`: when registering fails, `HomeService` tries the helper's Mach service (`com.amesconsulting.imcp.mac.home-xpc`) for 5 s before giving up, and Settings shows a helper that answered that way as on.
- `~/imcp-helper-setup.sh` on Home Server (Oliver runs it from a Terminal with Full Disk Access): loads `~/Library/LaunchAgents/com.amesconsulting.imcp.mac.home-helper.plist` with launchctl, backs up TCC.db, then writes the helper's (`com.amesconsulting.imcp.mac.helper`) grants for Reminders, Speech Recognition, Home (`kTCCServiceWillow`), and Automation of Notes, Reminders and Mail, as `~/grant_tcc_permissions.sh` does. Run it again after an install that changes the helper's signature.
- **Verified**: `HomeServiceRegistrationTests` and `HomeHelperLocatorTests` pass (10). Signed Release of `67da0eb` installed on both Macs (old apps in `iMCP-backups/iMCP-before-helper-fallback-2026-12-07.app` on each); helper and engines running on the MacBook Pro; imcp.dev `/` 200, `/mcp` 401 on all three hosts; no failover errors after install.
- **Verified on Home Server** after Oliver ran the script: the launchd job is running from the hand-loaded plist, the helper (pid 72943) started its engine processes, `--check` lists all six grants, and the iMCP process started after the script logged no registration or engine-listing errors.

## 2026-12-07 - Result cards setting; Messages card filters; both Macs on 39548f1

- `7478b47`, `327e7ce`, `39548f1`: Settings → General → Result Cards → "Show cards only for changes". When on, a tool whose `readOnlyHint` is true is listed without the widget `_meta` (`ui`, `ui/resourceUri`, `openai/outputTemplate`), so only changes such as a note edit or a sent message get a card. Off by default (Oliver tried it off first). Flipping it sends `tools/list_changed`. `AppWidget.listing(of:)` builds each listing; `AppWidgets.swift` is now in the test target.
- The Messages card reads `ui/notifications/tool-input` and shows the fetch's filters under "To:" (for example "Unread only · Since Nov 30"), so two cards of one chat read differently. A date-only start or end is read as local midnight.
- **Verified**: `ResultCardsTests` and `ServiceWritesTests` pass; the card's filter line checked in a browser with both message orders. Signed Release built once with xcodebuild (Oliver approved); both profiles list both Macs. Installed on the MacBook Pro (old app `iMCP-backups/iMCP-before-cards-2026-12-07.app`), helper and all three engines running. Installed on home-server (old app in its `~/iMCP-backups`). Home-server stays the fallback for macbook-pro; it took and released imcp.dev several times overnight while the MacBook Pro slept, and the peer checks pass on the new builds. imcp.dev `/` 200, `/mcp` 401 on all three hosts. The iPhone is pre-paired on both Macs by the bootstrap key and uses imcp.dev.
- **Not verified**: the toggle in the running Settings window; the iPhone's connection while home-server holds imcp.dev. iMCP Helper on home-server still has no launchd job (Login Items approval, #13).

## 2026-12-07 - Mac panes checked, second iPhone copy removed, testing issues merged

**What changed**:
- Mac: iMCP Helper's permission rows have icons in their service colors; the Cloudflare account's actions share one menu and the last setup step is a Turn On button (0ce08d4); failover's Check Now shows only once failover is set up, and the version row says "Version" once (930bf71).
- `Scripts/install-ios.sh` now updates `com.amesconsulting.imcp` in place for the project's team (c6f37a8). Its old default, `local.imcp.ios.84m4zf255g`, had put a second, unpaired "iMCP" on Chickadee that Siri sent requests to; Oliver approved removing it, and it was uninstalled.
- #40 and #41 were testing-only; their items moved to #13 and both closed.

**Decisions made**: Mac Settings captures run from a copy with another bundle ID, signed ad hoc without the sandbox, so they can't replace the installed app's instance or open its tunnel (recorded in the apple-dev skill, personal-plugins a9bc9a66).

**Verified**: Mac app builds; Mac panes rendered offline at 930bf71's parent (Helper, Remote Access, AI Apps, General, iPhone & iPad) with the installed app's PID unchanged and no tunnel process; Chickadee at c6f37a8 showed the Mac tab, Activity with the Mac's tool titles, the Siri page and the connection page with live data.

**Left off at**: the on-device checks in #13 ("iOS redesign": an approval end to end, turning a service on, iPad). Chickadee still runs the c6f37a8 Debug build, which lacks the pairing-save fix in the Siri session's TestFlight build 33.

---
## 2026-12-07 - Layout and button pass on Mac and iPhone

**What changed**:
- Mac: General shows "Version" without the Check Now button this build can't use; AI Apps puts "Cloud apps need a public address" first, drops its repeated header, and hides Copy Address until there is an address; Helper's Refresh shows only while the helper is on; "Siri can make changes" has an icon and a one-line subtitle; tool rows show the first sentence of a description without the notes in parentheses meant for AI apps (`ToolDescription.summary`), and untitled tools get readable names; shorter Private Notes and Reminders footers.
- iPhone: Activity rows show a pencil, hand, or warning beside the time, as the Mac's menu does, instead of a second line of badges; the Mac tab shows the last three tool calls with "Show All Activity"; the setup guide's Back is in the navigation bar and its button is extra large.
- Debug Settings captures no longer start the server, tunnels, or phone listener (`ServerController.isCapturingSettings`), and fall back to `cacheDisplay` when a view has no layer.
- `HelperOverviewTests` and `MobileActivityAndTransportTests` pass (19); Mac and iOS apps build; lint clean.

**Verified**: Mac panes rendered offline before the final edits; iPhone Mac tab, setup guide, and Activity in the simulator and previews.

**Not verified**: the final Mac panes (a macOS prompt for the ad hoc copy blocked the second render) and the iPhone (Chickadee busy with Siri evaluations).

---
## 2026-12-07 - Plainer words and tool names on Mac and iPhone

**What changed**:
- Activity events carry the tool's title (`toolTitle`, optional, so older Macs and phones still work). The Mac's Recent Activity menu and the iPhone's Activity show "Create Note" in place of `notes_create`; events without a title get one from the identifier ("Notes Apply Edit"). The iPhone's detail page shows the identifier only in a footer.
- Mac: Clients tab → AI Apps; "Enable MCP Server" → "Let AI Apps Connect"; "Clients can…" → "AI apps can…"; Helper "Register/Unregister" → "Turn On/Off", statuses On/Off, engine rows describe what they add; token "Re-roll" → "Replace"; "Refresh Configuration" → "Send Settings Again".
- iPhone: no "Settings revision" row, no repeated "Paired" row on the Siri page, shorter footers, "Ask Siri in iMCP" in place of "Through Run Mac Tool".
- New test: an event without a title decodes and gets a readable name. `HelperOverviewTests` and `MobileActivityAndTransportTests` pass (18); Mac and iOS apps build; lint clean.

**Not verified**: on the iPhone (Chickadee was busy with Siri evaluations); the Mac Settings panes were not rendered.

---
## 2026-12-07 - iOS app redesigned to match the Mac app (branch `feat/ios-redesign`)

**What changed**:
- One long status list became three tabs (`RootView`): **Mac** (requests waiting for an answer, the paired Mac with a status badge, Services, Siri), **iPhone/iPad** (Health and Alarms), and **Activity**. The tab bar adapts to a sidebar on iPad, and a new request brings the Mac tab forward with a badge.
- The Mac app's design pieces now exist on iOS (`SettingsComponents`): `ServiceIcon` (colored circles, gray when off), `StatusBadge`, and `ServiceHeader`, the card that opens every Mac service pane. Health and Alarms pages (`DeviceServicesView`) use that card with the switch in it, as on the Mac.
- Mac Services (`MacToolsView`, `MacService`) lists the Mac's services with the Mac's names, symbols, colors and descriptions, and each opens a page with the Siri and Shortcuts actions that reach it.
- The connection page (`ConnectionView`) uses the Mac's route names and symbols ("Your network", "Tailscale public address"), a "Connect via" menu, status badges per route, and Unpair at the bottom. Changing the mode applies at once; addresses entered on the phone have their own Save.
- Activity is grouped by day, uses the service's circle icon, filters from a toolbar menu, and opens a detail page per call. Approval cards use glass buttons; Alarms and Timers uses a standard empty state and swipe or context menu to cancel.
- No logic changed: approvals, pairing, sync, and Siri code are untouched. `MacConnectionSection` sits unchanged on the new Siri page (one copy edit).

**Verified**: iOS app builds with no warnings; `swift format lint --strict` clean on the changed files; checked in the iPhone 17 simulator (light and dark) and in previews with sample activity, a pending request, and AX3 text.

**Not verified**: on a device, iPad layout, and live data (the simulator couldn't reach the Mac).

---
## 2026-12-07 - Siri finds Mac notes and contacts itself (Phase 4, branch `feat/siri-entities`)

**What changed**:
- `MacNoteEntity` and `MacContactEntity` (`IndexedEntity`, iOS 27.3): the phone copies the Mac's note titles, folders and dates (`notes_fetch`, up to 1,000 recent, no locked or deleted notes) and contacts' names, companies, phones and emails (`contacts_list`) into Spotlight. It refreshes when the app comes to the front (at most every 15 minutes) and after Create Mac Note, and clears on unpair. Switch: Mac Connection > Find Mac Notes and Contacts (on by default). Note text stays on the Mac.
- New tools that take them: Read Mac Note, Append to Mac Note (confirmed and signed), Message Mac Contact (confirmed and signed). Search Notes and Search Contacts stay as Shortcuts actions but aren't Siri tools.
- `sirimetadataanalyzer`: 22 intents (20 tools), 2 entities, no findings. `imcp-serverTests` 1809/1809.

**Verified on Chickadee**: a note made on the Mac shows up in the phone's Spotlight as a Mac Note, and "In iMCP, read my Mac note iMCP Siri entity test" calls Read Mac Note with it. Before the app had launched once after install, Siri answered the same request from the iPhone's own Notes (the note syncs through iCloud), so the value is mostly for notes that don't sync and for contacts on the Mac.

**Not verified**: Message Mac Contact and Append to Mac Note on the device (the evaluation stops at confirmations).

---
## 2026-12-07 - Siri changes with signed confirmation (branch `feat/siri-writes`, from `feat/siri-ios`)

**What changed**:
- After Siri's confirmation, the phone signs `{tool, SHA-256 of the arguments, nonce, time}` with its pairing key (`SiriWriteConfirmation`) and sends it in `_meta["imcp.siriConfirmation"]`. Confirmed changes always go over the pairing.
- The Mac runs a change from a paired phone only with "Siri can make changes" on for that device (new switch under each device in iPhone & iPad settings, off by default, cleared on unpair), a valid proof for exactly that tool and those arguments, within 2 minutes, nonce unused. Then it skips its own window for that call. Terminal changes, capture and Photos stay off for Siri.
- The token-only `allowsSiriConfirmation` bypass and its `imcp.siriConfirmed` flag are gone.
- Fixed on the way: the Mac app didn't build on `feat/siri-ios` (`contacts_me` closure type from d7339a4), and `MobileLinkTests` used a removed API.
- `imcp-serverTests` 1798/1798; Mac and iOS apps build; lint clean on changed files.

**Verified on Chickadee** (Mac Release of e8b203f, which includes main through 476c333; helper restarted): `IMCPMacChangeTests.createsANoteOnTheMac()` runs Create Mac Note, the phone signs it, the Mac serves it over Cloudflare Tunnel and creates the note without its window (test notes trashed). The Siri evaluation `confirmsMacNote()` passes: Siri routes to Create Mac Note and asks to confirm. SiriEvaluations stops at an app's confirmation, so the spoken "Yes" step isn't automated.

Also merged main (widget views): `AppWidgets.swift` moved to `Shared/Services` (the shared services use it), and the calendar color code uses CoreGraphics so the iPhone builds. Right after the Mac app relaunches, client-role connections were refused as "isn't paired" for a minute or more (oliverames/iMCP#39).

---
## 2026-12-07 - Siri Phase 2: iOS fixes (branch `feat/siri-ios`, issue #36)

**What changed**:
- Merged `feat/shared-services` (e18ee61, 32f6800, 78e38f4) into `feat/siri-ios`.
- Search Mac Mail runs `mail_messages_search` once by sender and once by subject on one connection (`MacMCPClient.callTools`) and merges them, each message once, newest first. The Mac ANDs its filters, so the old single call found almost nothing.
- Search Contacts sends a query with `@` as `email`, one made of digits and phone punctuation as `phone`, and anything else as `name`.
- Run Mac Tool reads the tool's annotations from `tools/list` (cached 5 minutes) and calls `requestConfirmation` with the tool and its arguments for any tool without `readOnlyHint == true`. An unknown tool name fails with a spoken error.
- Terminal skill no longer says Run Mac Tool keeps running for slow commands.
- Trimmed the List and Run Mac Tool descriptions under the analyzer's 60-word limit (SMA204). Analyzer: 19 tools, 0 findings, exit 0.

**Verified**: `iMCP iOS` Debug builds for Chickadee (warnings as errors); `swift format lint --strict` clean on changed files. Not verified yet: on-device evaluations (waiting on the Phase 1 Mac build).
## 2026-12-07 - Siri pairing hardening (branch `feat/shared-services`, oliverames/iMCP#35)

**What changed**:
- A paired phone's Siri tools follow `SiriToolPolicy`: read tools only, never `capture_*` or `photos_*`.
- Local only, on the phone or the Mac, never falls back to the baked internet routes. Automatic falls back only when the Mac offers no remote route, and never to a route the owner turned off (`MobileConfiguration.disabledRoutes`, new optional field).
- Client-role connections are tracked per device, capped at 4, closed after 120 s, and closed when the device is unpaired.
- A paired hello's proof covers its role (`connect:client`), so a phone and Mac must both have this change.
- The tools/list note for Siri follows `ToolCallClient.isPairedPhone`, not a "Siri on " name.
- `imcp-serverTests` 1792/1792; `swift format lint --strict` clean on changed files.

**Not verified**: on-device Siri runs with this Mac build (Phase 2 session reinstalls and re-runs).

---
## 2026-12-07 - Upstream sync and offers

- Merged upstream main (#415), #416, #411 and `mattt/pairing-xwing` into main; kept the fork's Settings, Messages and XPC Home helper (see AGENTS.md). Held #414: it pins Envelope to a third-party fork until Envelope releases the change (oliverames/iMCP issue below).
- Files tests use a temporary Trash (`FilesOperations.SystemTrash`), never the person's Trash.
- Terminal discovery no longer runs `--version` on programs outside the catalog; Homebrew's `jconsole` opened a Java window and Dock icon at every scan.
- Pushed upstream-ready branches: `pr/notes-recognized-text`, `pr/notes-matched-in`, `pr/app-launcher`, `pr/files-large-files`, `pr/files-safe-replace`, `pr/files-copy-folders`. Offered them and the fork-only features on mattt/iMCP#364; opened mattt/iMCP#418 about Siri.
- **Verified**: imcp-serverTests 1792/1792 after the merge; Terminal tests 35/35 after the discovery fix; lint clean on changed files.
- **Installed**: signed Release from main installed at /Applications (backup iMCP-backups/iMCP-before-jconsole-fix-2026-12-07.app); no `--version` probe processes ran in the 45 s after relaunch. The jconsole seen earlier was left over from the previous build.

## 2026-12-07 - App-style result views for every tool; Notes card delivery in Duet

- `0a053de`: the shared view (`App/Widgets/imcp-view.html`, `Shared/Services/AppWidgets.swift`) draws Maps places and directions, location, Music now playing, search and playlists, Phone recents, Voicemail, Voice Memos, Shortcuts, and Safari tabs, Reading List and History like their apps, beside the earlier Notes, Reminders, Calendar, Contacts, Weather, Mail and Messages views.
- **Verified**: every new view live in claude.ai; Notes preview and apply cards draw in claude.ai.
- **Open**: in Duet the Notes preview and apply cards stay on "Waiting for tool output" though the calls succeed (oliverames/imcp-engines#5). Live checks for album art, now playing and travel time are on #13.

## 2026-12-06 - iOS 27.3 Siri + shared services (branches `feat/shared-services`, `feat/siri-ios`)

**What changed**:
- Extracted portable services (Calendar, Contacts, Location, Maps, Weather, Home, EventKit Reminders, Utilities + shared models/extensions) from `App/` into `Shared/Services/` (renamed `X+Extensions.swift` to `XExtensions.swift`; Xcode's plist parser rejects `+`). `feat/shared-services` Mac build green, `imcp-serverTests` 1785/0.
- Mac Siri-confirmed marker: `AccessToken.allowsSiriConfirmation` + `ToolCallContext.siriConfirmed` + `MacOutboundConfirmer` bypass + `CallTool` `_meta` `imcp.siriConfirmed`.
- iOS Siri layer: `MacMCPClient` (HTTP primary, LAN fallback), `MacLANClient` (client-role over Bonjour/Tailscale/Cloudflare/Funnel with X25519 exchange), 19 `@AppIntent(.tool)` wrappers, `Skills.skillsbundle` (10 domains), endpoint UI, `MacToolsView`, fast unpair, Cloudflare fallback for stale/localOnly config. iOS builds green, `sirimetadataanalyzer` 19 intents 0 findings, `Skills.skillsc` compiled.
- Connection fixed: Mac log `iPhone connected via Cloudflare Tunnel` (no firewall change).

**Left off at**: on-device SiriEvaluations (doc section 5) runs on "Chickadee" but both scenarios fail on Siri's planner (lists tools from metadata instead of calling `ListMacToolsIntent`; one turn ends early) — tracked in oliverames/iMCP#33. Not verified: physical-device SiriEvaluations pass.

---
## 2026-12-06 - Siri: both SiriEvaluations scenarios pass (`feat/siri-ios` 8132e91)

- The phone's Siri tool call reaches the Mac over Cloudflare Tunnel as a client-role MCP connection, served by `ServerNetworkManager.siriToolServer`. Before, only the local listener honored that role and the tunnel answered `Unknown method: initialize`.
- iOS: "List Tools on My Mac" (`ListMacToolsIntent`) returns the Mac's live catalog; "Run Mac Tool" (`CallMacToolIntent`) calls one tool. Each call has one deadline and tries the route that last worked first.
- **Verified** on Chickadee: "Siri calls a Mac tool by name" passes every run; "Siri lists the Mac's tools" passed three runs in a row after a rebuild. imcp-serverTests 1789/1789.
- **Open**: Siri sometimes ends the first turn after an install (#34).

Older entries are in git history: `git log -p -- WORKLOG.md`.
