## 2026-12-07 - Messages card: a search across conversations shows each conversation apart

- The Messages card (`renderMessagesThread` in `App/Widgets/imcp-view.html`) took the conversation name from the first message and drew every result as one thread. A `messages_fetch` with `query` (no `chatId`) returns several conversations, so messages to one person appeared under another's "To:" (Oliver's screenshot: three chats under one name). Messages are now grouped by `isPartOf["@id"]`; with more than one group the card says how many conversations, and each gets its own heading, sender labels, time stamps and read status, in the order of its first message. A single conversation draws as before.
- **Verified**: rendered with `window.iMCPView("messages-thread", …)` in a browser for one conversation, three conversations (one a group) and two; headings, grouping and read status checked.
- **Built and installed**: signed Release (EMBED_HOME_HELPER=YES, engines dist at 7db9b43) passes `codesign --verify --deep --strict`; installed on the MacBook Pro (old app `iMCP-backups/iMCP-before-messages-grouping-2026-12-07.app`), helper restarted first, all three engines running from /Applications. Live `messages_fetch` with `query` answers, returning 10 messages from 2 conversations.
- **Not verified**: `imcp-serverTests` (no test reads the view; the change is HTML only), the card as Claude draws it, and Home Server, which still runs the earlier build.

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
## 2026-12-06 - iOS 27.3 Siri + shared services (branches `feat/shared-services`, `feat/siri-ios`)

**What changed**:
- Extracted portable services (Calendar, Contacts, Location, Maps, Weather, Home, EventKit Reminders, Utilities + shared models/extensions) from `App/` into `Shared/Services/` (renamed `X+Extensions.swift` to `XExtensions.swift`; Xcode's plist parser rejects `+`). `feat/shared-services` Mac build green, `imcp-serverTests` 1785/0.
- Mac Siri-confirmed marker: `AccessToken.allowsSiriConfirmation` + `ToolCallContext.siriConfirmed` + `MacOutboundConfirmer` bypass + `CallTool` `_meta` `imcp.siriConfirmed`.
- iOS Siri layer: `MacMCPClient` (HTTP primary, LAN fallback), `MacLANClient` (client-role over Bonjour/Tailscale/Cloudflare/Funnel with X25519 exchange), 19 `@AppIntent(.tool)` wrappers, `Skills.skillsbundle` (10 domains), endpoint UI, `MacToolsView`, fast unpair, Cloudflare fallback for stale/localOnly config. iOS builds green, `sirimetadataanalyzer` 19 intents 0 findings, `Skills.skillsc` compiled.
- Connection fixed: Mac log `iPhone connected via Cloudflare Tunnel` (no firewall change).

**Left off at**: on-device SiriEvaluations (doc section 5) runs on "Chickadee" but both scenarios fail on Siri's planner (lists tools from metadata instead of calling `ListMacToolsIntent`; one turn ends early) — tracked in oliverames/iMCP#33. Not verified: physical-device SiriEvaluations pass.

---
## 2026-12-02 - iMCP Helper gets its own Settings pane (branch `feat/helper-pane`, cut from `df0ac6e`; not pushed, not built for Release)

**Asked**: Oliver found the helper confusing: Notes said "56 tools listed" through the helper though not all of Notes' tools go through it, and several services use the helper without saying so. He wanted a Helper item beside General, Clients and iPhone & iPad, with all the helper's controls in it.

**What changed**:
- Settings has an iMCP Helper pane (`SettingsPane.helper`, after iPhone & iPad, symbol `checkmark.shield`; `HelperSettingsView.swift`). It shows whether the helper is registered and answering (asking a registered helper starts it, as Home access already did), with Restart; each service that uses it and what for (the Notes, Reminders and Mail engines with their tool counts and Refresh; Home; Terminal; Messages file staging; Voice Memos renames; Shortcuts signing), each with a button to that service's pane; every permission once, saying which services need it, plus Home access; and Register or Unregister under Advanced, with a line that iMCP registers a stuck helper again by itself.
- Service panes keep one line and a Show button. Notes, Reminders and Mail say how many of the tools in the pane run in the helper, counted from the engine's own tool list (`EngineCatalog.toolNames`), so iMCP's companion tools no longer count. Their Refresh, Restart and permission rows moved to the pane; a missing permission or an unregistered helper is still named in the service's footer. Home keeps its Home access row; its Register and Unregister moved. Terminal gets the same line.
- `HelperAccessModel` covers several engines (`init(engines:)`, `refresh(_:)`, per-engine `refreshTools`), and `HelperOverview.swift` holds the pane's wording and counts. `HelperAccessSection` and `HomeHelperSection` are gone.

**Verification**: Xcode MCP: app scheme `iMCP` (Debug) builds with no warnings in the changed files and no per-file issues; HelperOverviewTests (new, 5), HelperAccessModelTests (2 new), HomeAccessModelTests and SettingsCatalogTests 26/26; full `imcp-serverTests` 1784/1784. `swift format lint --strict` clean on every changed Swift file.

**Not verified**: The pane hasn't been seen on screen; the Debug app wasn't run, since it would register the helper to the DerivedData copy. Xcode's headless service rewrote `project.pbxproj` (dropping duplicate keys) while it had the project open; the commit carries only the four added entries.

## 2026-12-07 Upstream sync and offers

- Merged upstream main (#415), #416, #411 and `mattt/pairing-xwing` into main; kept the fork's Settings, Messages and XPC Home helper (see AGENTS.md). Held #414: it pins Envelope to a third-party fork until Envelope releases the change (oliverames/iMCP issue below).
- Files tests use a temporary Trash (`FilesOperations.SystemTrash`), never the person's Trash.
- Terminal discovery no longer runs `--version` on programs outside the catalog; Homebrew's `jconsole` opened a Java window and Dock icon at every scan.
- Pushed upstream-ready branches: `pr/notes-recognized-text`, `pr/notes-matched-in`, `pr/app-launcher`, `pr/files-large-files`, `pr/files-safe-replace`, `pr/files-copy-folders`. Offered them and the fork-only features on mattt/iMCP#364; opened mattt/iMCP#418 about Siri.
- **Verified**: imcp-serverTests 1792/1792 after the merge; Terminal tests 35/35 after the discovery fix; lint clean on changed files.
- **Installed**: signed Release from main installed at /Applications (backup iMCP-backups/iMCP-before-jconsole-fix-2026-12-07.app); no `--version` probe processes ran in the 45 s after relaunch. The jconsole seen earlier was left over from the previous build.

## 2026-12-02 - Tool rename integrated, built and installed

**What changed**: Merged `feat/tool-rename` (a8224b2) onto main after the OAuth access change; engines main b69dbfb. Engines reassembled with `IMCP_REPO` pointing at this checkout (`dist` current at b69dbfb), then a signed Release built from the main clone and installed (previous app in iMCP-backups/iMCP-before-tool-rename-2026-12-02.app).

**Verification**: full `imcp-serverTests` 1774/1774; engines tests pass; `codesign --verify --deep --strict` passes; the installed manifest carries `formerNames` for all three engines (mail 41, notes 55, reminders 29). Live: Settings > Notes lists "Check Notes Setup" and "Get Notes Capabilities"; imcp.dev answers. The public diff adds no NotesCTL or MailCTL names.

**Install lesson**: restart iMCP Helper (`launchctl kickstart -k gui/$UID/com.amesconsulting.imcp.mac.home-helper`) before opening the new iMCP. Quitting iMCP leaves the old helper running, and an iMCP opened first lists tools from it, so Settings showed the old names until Refresh tools.

**Left off at**: Reminders engine text still says RemCTL and `reminders_read` has no title (oliverames/imcp-engines#4). Claude clients need a tool-list refresh to see the new names.

## 2026-12-02 - Cloud app access: the approval dialog asks, and Settings can change it

**Asked**: Claude Duet said it could only read notes over imcp.dev. Oliver hadn't seen a read-only option and meant to allow read and write.

**Cause**: claude.ai asks for the plain `mcp` scope, and the approval dialog started every request without `mcp:write` on a small "Read only" checkbox that was ticked. An iPhone approval is also read-only unless Settings > iPhone allows full access. Settings showed no access level and could only revoke.

**What changed**:
- The dialog offers Read and write or Read only (segmented), and starts on Read and write for a request that asks for `mcp:write` or comes from a well-known product by its redirect (claude.ai, ChatGPT). Other apps start on Read only; a `mcp:read`-only request still gets only that.
- Settings > Clients > Connected cloud apps shows each grant's access and changes it (`OAuthAuthority.setReadOnly`). Tokens already issued follow the change at once and sessions get `tools/list_changed`. A grant the owner narrowed keeps refreshing at read-only instead of failing the refresh, so the app isn't signed out.
- `OAuthGrant.accessChangedAt`: the newer access choice wins when two Macs merge grants, whichever copy is further along the refresh chain.

**Verification**: OAuthTests, OAuthPeerMergeTests and RemoteApprovalTests 111/111, with new tests for the default, the live change plus refresh, and the merge. Signed Release built with the installed engines and installed to /Applications (previous app in iMCP-backups/iMCP-before-oauth-access-2026-12-02.app); helper restarted. Live: Oliver set Claude to Read and write in Settings; claude.ai showed the write tools only after he refreshed the connector on its plugin page (it ignores `tools/list_changed`), then listed 326 tools.

**Left off at**: the engine tool rename (`notesctl_` and friends to service names) is in progress on `feat/tool-rename`.
## 2026-12-02 - Engine tools are named like iMCP's own tools (branch `feat/tool-rename`, cut from `0ae591c`; not pushed, not built)

**What changed**: The engine tools now carry the service prefix, `notes_`, `reminders_` and `mail_`, instead of the engines' own prefixes. The Notes and Mail names come from the private engines repository (same branch name). Here:
- `EngineSpec` gains `names` (a name for an engine tool whose prefixed name would repeat one of iMCP's own) and `formerNames` (old offered name to new). `EngineHost` and the guards resolve names through `spec.publicName`, and the note added to an engine's prompts and skills lists the exceptions.
- `Scripts/reminders-engine.json`: prefix `reminders_`; the reads that collide with native tools take `_numbered` (their results carry the engine's numeric ids), `resolve_location` is `reminders_geocode_address`, `export_remctl_file` is `reminders_export_file`; every reference and `formerNames` updated.
- `EngineToolRenames` (in `EngineCatalog.swift`) moves switched-off tools to their new names at launch, after `RemindersMigration`, whose steps keep the names of their time. It never switches anything on and changes nothing once no old name is left. An access token or grant with custom tools still allows a tool named by its old name, and the token editor shows the new names. A cached engine tool list under old names is dropped until iMCP Helper lists the tools again, so a switched-off tool can't come back under its old name.
- References in `NotesAttachmentTrash`, `NotesOrganizeTools`, `NotesIDMapper`, `RemindersPrivate`, the README and the tests use the new names.

**Verification**: Xcode MCP, scheme imcp-serverTests: EngineTests, EngineGuardTests (5 new tests), EngineNeedsAppTests, NotesAttachmentTrashTests, NotesOrganizeTests, RemindersPrivateTests, RemindersMigrationTests, AccessTokenTests: 228 of 228 pass. `swift format lint --strict` is clean on every changed Swift file. The app target wasn't built; the changed app-only files (`ServerController`, `AdvancedSettingsView`) show no issues in Xcode's per-file check.

**Left off at**: Needs the engines branch merged and assembled before a build, or the Notes and Mail tools keep their old names while the settings migration finds nothing to move. Not checked live with a client.

---

## 2026-12-02 - Integrated #26-#30 and checked them live; two fixes the live checks found

**What changed**: Merged `fix/notes-delete-folder`, `feat/files-folders-size`, `feat/reminders-sharing-deleted` and `feat/notes-edit-links-tables` onto main, plus Terminal's brew entry. Fixes from the live checks, each with tests:
- 9ebd31a, 9d90f66: notes_edit object edits keep the bridge from escaping the attachment check; an image added by Notes scripting stands on two U+FFFC characters, and the bridge now moves and deletes that run as one.
- 55cd4f1: `notes_delete_folder` waits for Notes to save the notes it moved to Recently Deleted. Notes writes a scripted trash move to its database later (about 10 s for a plain note, and for two attachment notes not until Notes quit), and the engine reads the database, so the emptied folder was refused. The dry run is asked again every 3 s for up to 90 s, then stops with a plain message. Quitting Notes to force the save is ruled out: it would delete attachments the trash watch is still unmarking.
- 214e617: `files_trash` and replaced files on the iCloud Desktop always said the Trash couldn't be confirmed. macOS sends iCloud Drive items to `~/Library/Mobile Documents/.Trash`, which wasn't counted. The check now reads the item's place from its pinned descriptor only (the sandbox can't see the Trash), and FileManager's Trash answer is dropped because in the sandbox it named a `.Trash` inside the shared folder.

**Verification**: full suite 1767/1767 at 214e617; Release built and installed. Live results are in #13's Done list (Notes object edits through a Notes relaunch, folder delete of three nested folders with `tombstoneVerified`, Reminders Recently Deleted and restore, Files folder copy and Trash).

**Decisions made**: ReminderKit keeps no source list for a deleted reminder, so restore needs `list` or `list_id`. Closed #26, #28, #29, #30.

**Left off at**: #27 needs a second Apple Account for its live test, listed in #13 with the claude.ai size measurement and the two file-panel checks. #21 waits for a recurrence.

---

## 2026-12-02 - notes_delete_folder deletes for real (branch `fix/notes-delete-folder`, cut from `5ebcd1a`; not pushed, not built)

**Found live (macOS 27.3)**: Notes' scripting `delete folder` returns without error for an iCloud folder and leaves it in place, in the database and after Notes relaunches. `notes_delete_folder` used it, so it reported `deleted` while nothing was deleted, and the trash watch it started stopped at once because the notes never left the folder. The #25 interceptor also refused every `notesctl_cli rmfolder`, which only deletes empty folders, so no route deleted a folder.

**What changed**
- The `rmfolder` refusal in `NotesAttachmentTrash` is gone (and `notesctl_cli` is no longer in its tool set); the engine's own empty-folder check applies.
- `notes_delete_folder` is rebuilt (`NotesOrganizeTools.deleteFolder`). The script `deleteFolder` became `folderToDelete`, which only checks (default folder, non-empty without `deleteContents`) and deletes nothing. Then: the folder and its subfolders are read from the database (`NotesIDTable.folderTree`: identifier, title, parent and account identifiers, type, smart, shared including a shared ancestor); smart, Recently Deleted, other Notes-managed, shared and already deleted folders are refused; the engine must answer `rmfolder --help`; with `deleteContents` every note in the tree is read and backed up before anything changes; each note goes to Recently Deleted through `notes_delete`'s code (`trashNote`, split out of `deleteReviewedNote`, with the text check, re-read and 90 s watch), and the first failure stops the run before any folder is deleted; folders are then deleted deepest first through the engine's `rmfolder`, dry run then apply with `--if-revision`, and a receipt without `tombstoneVerified: true` stops the run. Without iMCP Helper the call is refused before anything changes. The result lists `notesTrashed` (with backups) and `foldersDeleted`, and says Notes may show the folder until it relaunches.
- `EngineCatalog.callTool` sends a `.call` for a named engine tool without interceptors or the app hold, and `callUnavailableReason` says why it can't (no engine, no helper connection, tool not listed). `NotesFolderEngine` wraps it so tests inject a fake.
- `NotesAttachmentTrash`: a move's apply receipt now gives the destination folder's UUID as `folderIdentifier` (the note is read again for its folder), the starting folder as `previousFolderIdentifier`, and `folderScriptIdentifier`. The dry run is unchanged.
- README and the tool description say the above, without engine internals.

**Tests added or changed** (not run here): NotesOrganizeTests `testDeletingAFolderIsRefusedBeforeAnyChangeWithoutTheEngine`, `testDeletingAFolderTrashesItsNotesThenDeletesItsFoldersDeepestFirst`, `testAFolderDeleteStopsAtANoteThatCannotBeTrashed`, `testAFolderDeleteWithoutAVerifiedTombstoneFails`, `testAFolderDeleteRefusesSmartAndSharedFolders`, `testAnEngineReceiptIsReadFromItsEnvelopeOrItsText`, and the backup test rewritten for the engine; EngineTests `testCallToolGoesToTheEngineWithoutInterceptors`; NotesAttachmentTrashTests checks the move receipt's folders and that `rmfolder` reaches the engine. `swift format lint --strict` is clean on every changed Swift file.

**Not verified**: nothing was built, run or tried live. Inferred, not seen: the engine's receipt shape (the code reads `result`, then `stdout` JSON, then text blocks, and looks a few levels deep for `revisionBefore` and `tombstoneVerified`); that `rmfolder --help` answers without an error envelope (the probe also accepts help text that mentions rmfolder); the database columns `ZTITLE2`, `ZOWNER`, `ZFOLDERTYPE`, `ZSMARTFOLDERQUERYJSON` for folders. A wrong guess refuses the delete rather than deleting the wrong thing, since the engine checks every guard.
## 2026-12-02 - Files: files_copy copies folders; the 4 MB limit stays, with its sources (#29; branch `feat/files-folders-size`, cut from `b84a6f0`; not pushed, not built)

**What changed**
- `files_copy` copies a folder with everything in it (`FilesOperations.copyFolder`). It first reads the tree through descriptors without following links, counting items and bytes, and refuses a Photos library anywhere in it, more than `FilesLimits.maximumCopyEntries` (100,000) items, a copy into itself, a shared folder as the source, and an existing destination. A tree of only files and folders is cloned whole with `clonefileat(CLONE_NOFOLLOW)` from the pinned parent descriptors; the clone is then read again, and if it differs from the first look (a link, a Photos library, other counts or bytes) or the source is no longer the same folder (device and inode), the clone is removed and the copy refused with `changedWhileWorking`. Otherwise, or where the volume can't clone, it copies item by item: each folder opened with `O_NOFOLLOW` from its parent's descriptor, each file opened the same way and required to be a regular file, each new item created exclusively (folders 0700 while filling, then the source's mode, extended attributes and ACL; files with data, xattrs, ACL and mode). That full copy needs its bytes plus the existing margin free.
- Symbolic links inside a copied folder (my choice): copied as links only if, from their place in the copy, they point into a shared folder (`linkPointsIntoSharedFolder`: the existing part of the target is resolved by `realpath`, a missing part may not contain `..`, Photos libraries never count). Other links, and pipes, sockets and devices, are skipped and reported (`skipped`, first 50 by path and reason, plus `skippedCount`). So a relative link that pointed inside the share from its old depth but would point out from the new one is skipped.
- A folder copy that fails partway removes what it created, newest first, each reached again without following links and removed only if it is still the same device and inode; folders only if empty, so a file another process put in the copy is kept.
- The result of a folder copy: `type: "directory"`, `cloned`, `files`, `folders`, `links`, `bytes`, `skipped`, `skippedCount`, `modified` (no `size`).
- A shared folder as the source of `files_copy` now gets `invalidPath` with a clear message (it was `notAFile`).
- Per-call limit: `FilesLimits.maximumTransferBytes` is the one constant for reads and writes, with a note on where the number comes from. It stays 4 MB because no larger size works on every path: `imcp-server` takes 10 MiB per line (`MCPStdinFrames`), the app socket 16 MiB (`SocketTransport`), tailnet HTTP 8 MiB per request body (so base64 writes stop near 6 MB), and Cloudflare Tunnel and Funnel only 1 MiB (`HTTPRequestParser.Limits.publicInternet`). Claude Code fails HTTP replies over 16 MiB and saves text results over 50,000 characters to a file (code.claude.com/docs/en/mcp). Claude Desktop and claude.ai publish no byte limit; users report "Tool result is too large. Maximum size is 1MB". So writes from claude.ai over 1 MB already fail with HTTP 413 today. The write and append descriptions now tell clients to send pieces of 700 KB or less over a public connection.
- Tool description and README updated for both.

**Tests added** (`FilesTests`): a folder copy with hidden files, an empty folder and nested folders, by clone and by walk, with counts and bytes, never replacing an existing folder; permissions kept; links kept only when they point into a share from the new place (absolute, relative beside, out, and a `../../` link that escapes only from the new depth); `linkPointsIntoSharedFolder` cases; Photos library inside, copy into itself and the shared folder refused with nothing left; the item limit for clone and walk; the space margin on a full folder copy; a folder swapped for a link mid-copy stops it and removes only what it made; items added mid-copy over the limit leave nothing. The old assertion that a folder is refused is gone.

**Verified**: `swift format lint --strict` clean on the four changed Swift files. `FilesAccess.swift` and `FilesOperations.swift` type-check (`swiftc -typecheck` against a built MCP module), and the new test code type-checks with them (the file's other errors are symbols from files not passed in).

**Not verified**: no build, no test run (the integrator runs them). The directory clone path, the clone-check removal, and the item-by-item path on a non-APFS volume have not run. The client limits for Claude Desktop and claude.ai are from user reports, not measured; nothing was sent through the tunnel. The public 1 MiB request cap is unchanged: raising it is a separate decision, #30.

**Live test** (throwaway folder, once the build is installed; needs Files "Allow tools that make changes" on):
1. `mkdir -p ~/Desktop/imcp-copy-test/src/sub/deeper ~/Desktop/imcp-copy-test/src/empty && cd ~/Desktop/imcp-copy-test && echo a > src/a.txt && echo h > src/.hidden && echo c > src/sub/deeper/c.txt && ln -s a.txt src/beside && ln -s /etc/hosts src/out && mkfifo src/pipe`, then share `~/Desktop/imcp-copy-test` in Files settings (name `imcp-copy-test`).
2. `files_copy` from `imcp-copy-test/src` to `imcp-copy-test/dst`: expect `cloned: false`, `files: 3`, `folders: 3`, `links: 1`, `skippedCount: 2` (`out`, `pipe`). `diff -r src dst` shows only `out` and `pipe` missing.
3. `rm src/out src/pipe src/beside`, then copy to `dst2`: expect `cloned: true` on APFS, with the same counts less the link.
4. Copy `src` to `dst` again: refused, already exists. Copy `src` to `src/sub/x`: refused, into itself. Copy `imcp-copy-test` to `imcp-copy-test/all`: refused.
5. `files_read` a 5 MB file with `maxBytes` 4194304 from Claude Code, Claude Desktop and claude.ai, and `files_write` 1 MB of base64 from claude.ai, to record what each client accepts.
6. Remove the share in Settings and `rm -rf ~/Desktop/imcp-copy-test`.

## 2026-12-02 - Reminders: Recently Deleted listed natively, restore without a list, subtask depth (#28; branch `feat/reminders-sharing-deleted`; not pushed, not built)

**What ReminderKit offers** (ObjC runtime and Swift symbols in a scratch harness that creates no store; macOS 27.3)
- Recently Deleted is a Swift query, `REMRemindersListDataView_RecentlyDeletedInvocation`, run with `-[REMStore resultFromPerformingSwiftInvocation:parametersData:storages:error:]`. Its parameters are `accountID`, `deletedAfterDate`, `countCompleted` and `remindersPrefetch`; its answer (`REMStoreSwiftInvocationResult.resultData`, a property list) is `model.reminders`, each a `ReminderLite` with `objectID`, `isCompleted`, `subtaskCount` and `subtasks`. There is no deletion date on it or on `REMReminder`; `lastModifiedDate` is the closest. The parameter values (binary property list; the account's `uuid` and `entityName`; 30 days back; `remindersPrefetch` `{base: none}`; `countCompleted` true) were read from the RemCTL private helper's binary, since its source isn't here; `ReminderKitReminders.m` carries the RemCTL header for that.
- The deleted reminder's list: `REMReminder` and `REMReminderStorage` have only `listID` (and `list`), which today's live check found empty after an EventKit delete. Nothing else ReminderKit exposes names the list (`ReminderLite` has no list). The one other source is the parent: a subtask is in its parent's list.
- Subtask depth: Reminders has one level. `REMAccountCapabilities` has only a yes/no `supportsSubtasks`, RemCTL's helper refuses with "The parent must be a top-level reminder; Reminders allows one level of subtasks", and the bridge already refuses a deeper move. `ReminderLite.subtasks` is recursive in type only. So no change to the subtask tools beyond saying it plainly in `reminders_subtasks`' description.

**What changed**
- New read-only tool `reminders_recently_deleted` (`limit` 1 to 500, default 100; `offset`): rows with `id`, `title`, `completed`, `parentId`, `listId`, `listName`, `listDeleted`, `lastModified` (ISO 8601), plus `total`, `count`, `hasMore`, `nextOffset`, `leftOut`, `accountsRead`, `truncated` (the bridge stops at 2,000). Only accounts whose capabilities say `supportsRecentlyDeletedList` are read. A subtask without its own list takes its parent's row's list.
- Hidden lists: `ReminderListGate.filter` keeps a deleted reminder only when its list is known and shared; while any list is hidden, ones from hidden lists and ones with no list are left out, and `leftOut` and `leftOutNote` say how many. With every list shared nothing is left out. Paging happens after the filter, so totals count only what the client may see.
- `rkDeletedReminderListID`: the reminder's own list, else its parent's (fetched including deleted). Used by `reminder.list` (so the gate can place more deleted subtasks), by `restore` without a list, and by the listing. Restore without a list into a list that was deleted too now says so instead of "could not be fetched".
- `reminders_restore` description: points to `reminders_recently_deleted` and says when a list is needed.
- Probe: 7 more selectors (116 in all), none missing in the scratch harness.

**Tests added** (`RemindersPrivateTests`, fakes only): request validation (limit bounds, fractions, booleans, negative offset, unknown property; read-only, no switch); paging (middle page, last page, past the end); hidden and unknown lists left out with the count, nothing left out while every list is shared; refused when lists can't be checked. `RemindersListsTests`: the sharing samples and both new tools in the every-action test (this also completes Part 1's commit, where that test's tool list lacked `reminders_list_sharing`). `swift format lint --strict` clean; bridge files pass `clang -fsyntax-only -fobjc-arc -Wall -Wextra` with no new warnings.

**Not verified**: not built, not run, no live call. Unknowns: whether the sandboxed app may run this Swift invocation (RemCTL runs it from an unsandboxed helper); whether the property-list parameters decode as given; whether a reminder removed through EventKit lands in Recently Deleted at all (#28's own question); how often `lastModified` equals the deletion time. Restore without a list still fails for a top-level reminder deleted through EventKit; only a known list or a parent's list helps. `remctl_recently_deleted` is not marked covered: its numeric `restoreId` feeds the engine's own restore.

**Live test for the integrator** (throwaway list "iMCP test deleted", Oliver's approval)
1. `reminders_status`: `checked` 116, nothing missing.
2. Make reminders A and B in the list, and subtask A1 under A. Delete B in Reminders.app, and delete A (with A1) with `reminders_delete`.
3. `reminders_recently_deleted`: B with `listName` "iMCP test deleted"; A and A1 present (does an EventKit delete land here?), A1's `parentId` is A, and see whether A has a list. Compare `lastModified` with the time of each delete.
4. `reminders_restore` B with no list: back in its list. A with no list: either restored (list known) or `list_required`; then with `list`.
5. Hide the list in Settings: `reminders_recently_deleted` leaves its rows out and `leftOut` counts them. Turn it back on.
6. Paging: `limit: 1` then `offset` from `nextOffset` until `hasMore` is false.
7. Delete the throwaway list afterwards.
## 2026-12-02 - Reminders: invite and remove people on a shared list (#27; branch `feat/reminders-sharing-deleted`, cut from `b84a6f0`; not pushed, not built)

**What ReminderKit offers** (listed with the ObjC runtime in a scratch harness that creates no store; macOS 27.3, 26C5047e)
- iCloud lists are shared through a CloudKit share: `-[REMStore fetchShareForListWithID:error:]`, `createShareForListWithID:appIconData:error:`, `updateShare:accountID:queue:completion:` and `stopShare:accountID:queue:completion:`. The completion takes one `NSError` (the block descriptor in ReminderKit says `v16@?0"NSError"8`), and the XPC protocol behind it (`REMXPCStorePerformer`) takes the account id as an `NSString`.
- `REMListShareeContextChangeItem` has `addShareeWithDisplayName:firstName:lastName:address:status:accessLevel:` and `removeSharee:`, but `REMAccountCapabilities initWithAccountType:` says `supportsListShareesMutation` is NO for iCloud (types 2 and 6) and YES only for types 3 and 4 (CalDAV, Exchange). So iCloud sharing goes through the CKShare. CalDAV and Exchange lists are refused (`unsupported_account`).
- RemCTL doesn't invite or remove people (its private helper has `assign_sharee` only), so nothing here comes from it.

**What changed**
- New tool `reminders_list_sharing`: `invite` (list or list_id, address: email or phone) and `remove` (list or list_id, then sharee_id from `reminders_sharees` or address). Needs Private Reminders features and "Allow tools that make changes"; its switch is `reminders_lists_update` (`governingSwitch`); it goes through `ReminderListGate` like the other list tools; destructive.
- Order of a call: setting, arguments, switch, hidden-list gate, then the bridge's `sharing.preview` (read-only: finds the list, refuses a list that isn't iCloud, isn't the person's own or can't be shared, finds the sharee's address, refuses removing the owner), then the Mac confirmation, then `sharing`. The confirmation is the same `OutboundConfirming` window Messages and Terminal use ("Invite to List" or "Remove from List", with the list, its id, the person and the address). Declining, a timeout or a busy window changes nothing. Someone already in the share is reported (`alreadyDone`, `changed: false`) without asking. Approve automatically applies, as for a message.
- Bridge (`ReminderKitLists.m`): invite fetches or creates the list's share, adds a `CKShareParticipant` built from a `CKUserIdentityLookupInfo` (email or phone), read-write, private-user role, and saves it with `updateShare:` (account id is the list account's ReminderKit UUID), waiting up to 60 s. Remove matches the participant by address (email without case, phone by its last ten digits) and calls `removeParticipant:`. Both read the share back for `verified`, and return the participants and the share's `shareURL`. iMCP doesn't message the person; the description says to send them the link.
- `reminders_status` probe: 26 more selectors (CKShare, CKShareParticipant, CKUserIdentity, CKUserIdentityLookupInfo, the REMStore share calls, `REMList account` and `canBeShared`, `REMAccountCapabilities`). In the scratch harness with all bridge files: `checked` 109, nothing missing. `REMList accountID` is a dynamic property with no method, so the bridge uses `[list account]`.
- `RemindersPrivate.run` takes `confirmer` (default `MacOutboundConfirmer()`), placed before `performer` so existing trailing-closure calls still compile.
- #18 sharee ids, from the code: the engine's `assign` builds the ReminderKit id as `x-apple-reminderkit://REMCDSharee/<ZCKIDENTIFIER>` from the sharee's `objectUUID`, so `reminders_sharees`' `id` (the `REMSharee` object id's UUID) should equal the engine's `objectUUID`, possibly in a different case. The engine's numeric `id` is a database row with no native counterpart. `reminders_sharees`' description now says so. Live check 4 below confirms or refutes it.

**Tests added** (`RemindersPrivateTests`, fakes only): request validation (addresses, mailto, phone, both or neither of sharee_id and address); invite shows the list, list id, address and what happens, and calls preview then sharing; declined, timed out and busy stop after the preview; remove shows the person; someone already in the share isn't asked about; a hidden list is refused before the preview; the switch stops it before the bridge; both actions added to the switch table, so the existing switch tests cover them; the tool-name list. `swift format lint --strict` clean on the changed Swift files; every `ReminderKit*.m` passes `clang -fsyntax-only -fobjc-arc -Wall -Wextra` with no new warnings (the two in `ReminderKitProbe.m` were there before).

**Not verified**: nothing was built, run or called live. Unknowns the live test settles: whether a participant made from lookup info alone (not from `CKFetchShareParticipantsOperation`) is accepted by `addParticipant:` and by CloudKit; whether the account id remindd expects is the account's ReminderKit UUID (`UUIDString`, upper case); whether `appIconData:nil` is accepted when a list's first share is created; whether iCloud notifies the invited person at all (Reminders' own Share sends the link through Messages or Mail).

**Live test for the integrator** (Oliver's approval; a throwaway iCloud list "iMCP test share", and an address of Oliver's second Apple Account)
1. `reminders_status`: `checked` 109, nothing missing.
2. `reminders_list_sharing` invite with the second account's address. The Mac window shows the list, its id and the address; choose Cancel: error says declined, `reminders_sharees` is still empty.
3. Same call, Allow: `verified: true`, `shareURL` present, participants include the address. Open the link on the second account and accept. Reminders on the Mac shows the list as shared.
4. `reminders_sharees` and `remctl_get_list` for the list: compare native `id` with the engine's `objectUUID` (case-insensitive). If equal, #18's sharee question is settled.
5. Invite the same address again: `alreadyDone`, no window.
6. `remove` by `sharee_id`: the window names the person; Allow; `verified: true`; the second account loses the list.
7. Hide the list in Settings: invite is refused with "isn't shared with iMCP" and no window.
8. Delete the throwaway list afterwards.
## 2026-12-02 - notes_edit changes table cells and deletes, moves and inserts attachments (#26; branch `feat/notes-edit-links-tables`; not pushed, not built)

**Research** (NotesShared on macOS 27.3, 26C5047e; ObjC runtime method lists, and the selectors each method sends read from its arm64 code in a scratch harness that loads the frameworks and opens no store):
- Tables: a cell lives in the table attachment's CRDT document (`ICTableVersionedDocument`, decoded from `-[ICAttachment mergeableData]`, its `ICTable` a `CRTable`). Notes' table editor saves (`-[ICTableAttachmentViewController saveAttachmentChangesInBackground:]`) by merging its document's `archivedData` into the attachment (`-[ICAttachmentTableModel updateAttachmentByMergingWithTableData:]`, which merges, sets the model dirty and calls `attachmentDidChange`), then `regenerateTextContentInNote`, `regenerateTitle:snippet:` when `isInNoteTitleOrSnippet`, `markShareDirtyIfNeededWithReason:`, the note's `updateChangeCountWithReason:` and a save. `-[ICTable setAttributedString:columnIndex:rowIndex:]` sets a cell with the document's replica. `writeMergeableData` serializes the model's document on save.
- Delete: `-[ICAttachmentModel updateAttachmentMarkedForDeletionStateAttachmentIsInUse:NO]` (Notes' bookkeeping for an attachment no longer in the text) calls `+[ICAttachment deleteAttachment:]`, which calls `willMarkAttachmentForDeletion`, `deleteChildAttachments`, `+[ICMedia deleteMedia:]`, `deleteAttachmentPreviewImages`, then `markForDeletion`. It is a mark; Notes removes the row and file when it quits, and `undeleteAttachment:` reverses it until then.
- Insert: `-[ICNote addAttachmentWithFileURL:]` picks the type from the extension and calls `addAttachmentWithUTI:withURL:filename:...`, which makes the row and its media from the file.
- Move: no Notes call moves an attachment within a note; the editor moves the text character.
- All 36 selectors the new code sends answer on 27.3 (checked with `respondsToSelector`; `media`, `typeUTI`, `identifier`, `note` are Core Data attributes, read with KVC as the bridge already does).

**What changed**
- `notes_edit` takes four new ops, each alone in its call (`NotesEdit.ObjectEdit`, bridge action `edit_object`): `set_cell` {table (number among the note's tables, from 0) or attachment (id), row, column, text}; `delete_attachment` {attachment}; `move_attachment` {attachment, paragraph, place before/after}; `insert_attachment` {path inside the attachments folder, or base64 with filename; optional paragraph and place, else the end of the note}. Attachment ids are the identifier (UUID) or the x-coredata://…/ICAttachment/pN id. `notes_structure` objects now carry `identifier`. Inline objects (tags, mentions, note links) are refused.
- Bridge: `set_cell` opens a copy of the table's document for iMCP's replica, sets the cell (linkify applies), merges its archived data in as Notes' editor does, and runs the same follow-ups. `delete_attachment` copies the media file to the backup folder (refuses if the copy fails), removes the character (and its line feed when it was alone on its paragraph), then `+[ICAttachment deleteAttachment:]`. `move_attachment` inserts the same `ICTTAttachment` character at the new place first and then removes it from the old, so it is in the text throughout, and clears any mark on it before the save. `insert_attachment` calls `addAttachmentWithFileURL:` and inserts a marker paragraph, as `table.create` does. Each is checked in memory before the save (text and attachment order as planned, else rolled back) and read back through a fresh context (text, attachment order, the attachment's mark, the table's cells).
- Swift: the edit is refused while Private Notes features or Allow tools that make changes is off, dry run included. A dry run asks the bridge to check and describe the edit. A write backs up the note's attachment rows first (`NotesAttachmentGuard.snapshot`; a delete, move or cell edit is refused when no backup can be made), plus the table's cells (`tableBackup`) for `set_cell` and for deleting a table, and the deleted file (`fileBackup`). After the write, `NotesAttachmentGuard.confirm` reads the rows a few times: the deleted attachment may be marked; any other row that is gone or newly marked is an error naming the backup. After a move, cell edit or insert, a mark is cleared through `attachments.unmark` and read again; after a delete it is not, since that call unmarks every attachment of the note and would bring the deleted one back.
- Tool description, schema and README updated.

**Verified**: `swift format lint --strict` clean on the changed Swift files. `clang -fsyntax-only -fobjc-arc -Wall -Wextra` on the bridge: no errors, only the existing unused-parameter warnings. `swiftc -typecheck` of the test target's app sources plus the Notes test files against the modules in an existing DerivedData folder: no errors in any Notes or App/Services file (the only errors were in unrelated test files whose sources weren't in the ad hoc file list). Selector check above.
**Tests written (not run here)**: `NotesEditObjectTests`: each op's parsing and defaults; one op per call and every argument refusal; refusal while Private Notes features or changes are off, dry run included, before any bridge call; dry run asks the bridge and writes no backup; delete backs up first, passes the backup folder, and expects only its own attachment marked; a delete that marks another attachment is an error and never unmarks; a move's mark is cleared and counted; nothing is changed when no backup can be made; set_cell saves the table's cells beside the backup; base64 inserts are staged and removed; `confirm`'s allowance for the deleted row, unreadable warning, and loss error.
**Not verified**: nothing built, run or written live. Whether the merged table document syncs to iPhone as Notes' own edits do; whether removing an attachment character makes Notes mark it on its own before `deleteAttachment:` (harmless either way); whether Notes marks a moved attachment (the code clears it); whether Notes makes the preview for an inserted image when it shows the note (iMCP makes none); behavior with galleries and scans (refused when their attachment isn't in the text once). Left out: adding or removing table rows and columns (`CRTable insertRowAtIndex:` and the rest exist but weren't asked for), moving an attachment to another note, and inline objects.

**Live test** (throwaway notes in an "iMCP test" folder; Private Notes features and Notes changes on; Notes running):
1. Make a note "Objects" with a 2x2 table (`notes_table` create), an image (`notes_add_attachment`), and paragraphs "One", "Two". `notes_structure` it and note the image's and table's `identifier`.
2. `set_cell` {table: 0, row: 1, column: 1, text: "done"}: dry run first (shows tableBefore), then for real: `verified`, `tableBackup` file, `notes_table` get shows the cell; check on iPhone after sync.
3. `move_attachment` {attachment: image id, paragraph: {containing: "Two"}, place: "after"}: the image is last; `attachmentsVerified: true`.
4. `insert_attachment` with a small PNG as base64 and filename, {paragraph: {containing: "One"}, place: "before"}: a new image first; open the note so Notes makes its preview.
5. `delete_attachment` {attachment: first image id}: `fileBackup` holds the file, the image is gone, the other image and the table stay.
6. Quit Notes, reopen it, and check that the kept image, the inserted image and the table are all still there (the issue's purge check).
7. Delete the test folder.

## 2026-12-02 - notes_edit puts links on text; rich notes_update and notes_append keep Markdown's inline marks (branch `feat/notes-edit-links-tables`, cut from `b84a6f0`; not pushed, not built)

**What changed**
- `format_text` takes `link`: an address sets Notes' link attribute (`NSLinkAttributeName` with an `NSURL`, the same attribute linkify sets) on the paragraph's text or on the one `find` match; null removes every link there. Only http, https and mailto are accepted (`NotesEdit.linkTarget`): no spaces or control characters, a host for web links, an address for mailto, at most 2,000 characters. Others are refused with `invalid_link`. A link to another note is an inline attachment in Notes (`ICInlineAttachment`, read back as `note_link`), not a link on text, so notes:// and applenotes: are refused with a pointer to `notes_link`. The bridge checks the scheme again.
- Bridge: a link goes on the asked text only, never on the paragraph's line feed, and never on an attachment's run. The read-back (`formatProblem`) checks that every run in the range has the asked URL (or none). Dry run and write results show `link` in `formats`. The tool description and schema name it.
- Fixed while there: several `format_text` edits on one paragraph with different ranges each started from the paragraph as it was before the first, so the second put the first one's runs back (the read-back would have caught it as unverified). `applyFormat` now keeps its source up to date after each format.
- `NotesRichRewrite` keeps Markdown's inline marks: `[text](url)` becomes text with a real link, `**bold**`/`__bold__` bold, `*italic*`/`_italic_` italic, `***both***` both, `~~text~~` strikethrough; code spans lose their backticks, `\*` stays `*`. Each marked stretch is one `format_text` edit after the paragraph inserts, with `find` and the `occurrence` that `notes_edit` counts to reach exactly that spot (overlapping matches count, as `resolve` counts them); a stretch that is the whole paragraph has no `find`. `_` inside a word (snake_case) and a mark followed by a space stay text. A link whose address `format_text` would refuse (relative, notes://, javascript:) stays "text (url)". A paragraph whose marks can't all be named, or that would take the call past 200 edits, gets its text with links as "text (url)" and no other marks, so no address is lost. `notes_append` with Markdown now asks for the note's paragraph count to know where the new paragraphs start.

**Verified**: `swift format lint --strict` clean on the changed Swift files. `clang -fsyntax-only -fobjc-arc -Wall -Wextra` on the bridge: no errors, only the unused-parameter warnings the file already had (26, was 24; two new block parameters). The inline parser, `formatEdits`, `occurrence` and `linkTarget` were run in a scratch harness outside the project on every case the tests use; results matched.
**Tests written (not run here)**: NotesEditTests: link parse and null removal, scheme refusals (notes:// names notes_link), link in the bridge's formats and in a dry run, the description. NotesOrganizeTests: inline marks and offsets (with emoji), nesting and literals, refused link addresses, repeated text named by occurrence, produced edits resolving through `NotesEdit.resolve` to the marked spots, update and append arguments, the 200-edit fallback, and append asking for the paragraph count. The old "text (url)" expectation is updated.
**Not verified**: nothing built, run or written live. Whether Notes' `replaceCharactersInRange:withAttributedString:options:error:` and the text storage keep an `NSLinkAttributeName` set this way through save and sync (linkify relies on the first, so likely), and how the link shows on iPhone.

**Live test** (throwaway note in an "iMCP test" folder, Private Notes features and Notes changes on):
1. Make a note with a checklist item (so it is rich) and a line "Read the site and the site".
2. `notes_edit` with `{"op": "format_text", "paragraph": {"containing": "Read"}, "find": "site", "occurrence": 2, "link": "https://example.org"}`, dryRun first, then for real: expect `verified: true`, and in Notes only the second "site" is a link.
3. Same with `"link": null`: the link is gone. With `"link": "notes://x"`: refused with `invalid_link` naming notes_link.
4. `notes_append` with format markdown: `See [Apple](https://apple.com), **bold**, *italic* and ~~gone~~ go go **go**`. Expect one paragraph with a real link, bold, italic, strike, and only the third "go" bold.
5. `notes_update` on the same note with a Markdown body containing a link: the link is real, the checklist's attachments (if any) stay.
6. Delete the test folder.

## 2026-12-02 - Terminal follows iMCP's main controls (no per-tool read or write settings)

**Asked**: Oliver found the per-tool Edit options confusing (Only reads, Run without asking, Ask before each run, the command template) and wants Terminal to follow iMCP's main read and write controls. His choices: read-only commands always run, anything else needs "Allow tools that make changes" and approval per run (Approve automatically applies); permissions, folder and time limit stay under Advanced; Add Tool… picks a program instead of taking a template.

**What changed**
- A tool's read-only commands are its saved ones plus the catalog's for the same program (`allReadOnlyCommands`), not editable. While Terminal's "Allow tools that make changes" is off, a tool with read-only commands is listed as read-only and runs only those; one without any isn't listed. With it on, the tool is a write tool; any other arguments ask on the Mac. The run checks the setting again, so a tool listed earlier can't change things after the setting goes off. `confirmsEachRun` is gone (old saved data still loads).
- `terminal_add_tool` takes `catalog_name` or `program` (a name or a path), plus the advanced options; the name, description, command, read_only and ask_each_run arguments are gone. `TerminalService.definition(forProgramAt:)` gives the catalog's tool for a known program, otherwise `<path> {args...}` (`TerminalCommand.quoted` for paths with spaces or quotes).
- Settings: the "Allow tools that make changes" switch is in the Tools header (it used to sit at the bottom of the page, under the found list); rows show the program, the number of read-only commands, and "Other commands off" while the setting is off; the edit sheet shows the program, the read-only commands, Advanced and Delete; Add Tool… opens a file panel at /opt/homebrew/bin.
- README's Terminal section is rewritten for this.

**Verified**: Terminal tests 49 of 49; full `imcp-serverTests` 1711 of 1711. Signed Release built, `codesign --verify --deep --strict` passes, installed to /Applications with the helper restarted and engines running. Seen on screen: the switch in the Tools header, one row per program with its read-only command count, and the edit sheet (program, Always runs, Advanced, Delete).
**Not verified**: Add Tool…'s file panel and a run that asks, by a real client.

## 2026-12-02 - Integrated: Terminal one tool per program, and the #25 review fixes for Notes, Reminders and Files

Merged on `feat/terminal-one-tool-per-program`: the Terminal change and `fix/notes-review-gaps` (a50c76c), `fix/reminders-review-gaps` (823fd56), `fix/files-review-gaps` (52197ac), whose entries follow. Integration fixes: the live rich-rewrite editor moved to NotesWrite.swift (NotesTopoEditing is app-only, so the test target couldn't see it); a test had `await` inside `XCTUnwrap`; Files tests send replaced files to a temporary folder instead of the person's Trash (`FilesOperations.replacedFileTrash`), with one test checking the real Trash and removing only what it put there.

Oliver's decisions (2026-12-02): risky Files shares (home, `~/Library`, volume roots) warn before saving; remote Files writes stay as they are; after a trash, a 90 s background watch clears Notes' attachment marks; all of Reminders stays available (covered engine tools callable, Private Reminders features on by default, Reminders writes on in bootstrap builds); Private Notes features on by default; rich `notes_update` and `notes_append` go through `notes_edit`; Files stays Trash-only and a replaced file goes to the Trash. Next: #26-#29.

**Verified**: `imcp-serverTests` 1710 of 1710 pass. Signed Release (EMBED_HOME_HELPER=YES, engines from engines-worktrees/integ/dist at 1462399) builds and passes `codesign --verify --deep --strict`. Installed to /Applications (previous app in iMCP-backups/iMCP-before-review-gaps-2026-12-02.app), helper restarted, all three engines run from /Applications. Live: `terminal_discover` answers in the new shape, and Settings > Terminal shows `terminal_xcodebuild`, `terminal_ffmpeg`, `terminal_pandoc` and `terminal_yt-dlp` once each with "Read-only forms run without asking"; the narrow tools are gone.

**Not verified live**: the Notes trash watch, unreadable-database refusal, rich update and append routing and engine move interception on real notes; the Reminders hidden-list hold on prompts and resources and the restore gate; the Files swap, Trash check, replaced-file Trash and risky-folder alert. These need throwaway data and Oliver's go-ahead for the Notes and Reminders writes.

## 2026-12-02 - Terminal: one tool per program (branch `feat/terminal-one-tool-per-program`, cut from `9f592af`)

**Asked**: Oliver's Terminal settings listed `terminal_xcodebuild` and `terminal_ffmpeg` (any arguments) next to seven narrower tools for the same two programs. He wants each program listed once, with everything it can do.

**What changed**
- A catalog entry now becomes one tool named after the program (`TerminalCatalogEntry.definition(programPath:)`): `<program> {args...}`, the entry's ready-made commands as "Common uses" in its description, and the longest of their time limits. `terminal_discover` lists one item per program (`catalog_name`, `tool_name`, `command`, `common_uses`, `already_added`); `terminal_add_tool` takes the program's name, and an old command name (such as `xcodebuild_list`) still finds its program. Settings shows one Add button per program.
- `TerminalToolDefinition.readOnlyCommands`: command lines of the same program that only read. A run whose arguments one of them could have made runs without asking. `TerminalCommand.produces(_:home:)` looks for values that fit and then fills the read-only line in with them, so a match passes the same checks the old narrow tool made (a value that could be read as an option is still refused before `--`). Catalog programs start with their read-only commands; the editor has a "Run without asking" field.
- The store refuses a new tool for a program that already has one. Edits of existing tools are still allowed.
- `TerminalToolStore.consolidateOnce()` (runs once per Mac, from `TerminalService.init`): tools of one program fold into the one that takes any arguments, which keeps its name, switch and permissions, takes the longest time limit, and gets the read-only commands of folded read-only tools plus the catalog's for that program. A program with no any-arguments tool keeps its tools, since folding them would widen what may run. Stale per-tool switches of folded tools are left in `disabledTools` (harmless).
- Saved tools now decode with every field optional, so older saved data still loads.

**Verified**: `swift format lint --strict` on the changed files. Not built or tested yet; it goes into the combined pass with the #25 fixes.
**Not verified**: the merge on Oliver's real settings (expected: 9 tools become `terminal_xcodebuild` and `terminal_ffmpeg`), and Settings by eye.
## 2026-12-02 - Reminders privacy gaps and Reminders on by default (#25; branch `fix/reminders-review-gaps`, cut from `9f592af`; not pushed, not built)

**What changed**
- Engine hold covers more than tools. `EngineCatalog.withheldTools(listsHidden:)` (retired tools, plus the Reminders engine's while a list is hidden) and `access(offered:listsHidden:)` are now the one source for ListTools, the relay check's offered set, and `engineAccess`. So while a list is hidden the engine's prompts, resources (`remctl://reminder/{id}`, `remctl://list/{id}`), resource templates and completions are withheld too, and retired tools no longer unlock them. CallTool still refuses through `retirementRefusal` and `listHoldRefusal`, which read the same sets. No other path builds engine access or calls engine tools.
- `ReminderListGate`: a reminder id that EventKit can't find (a deleted one, among others) is checked by the list ReminderKit records for it, through the new read-only bridge action `reminder.list` (`fetchReminderIncludingMarkedForDeleteWithObjectID:`, the same read `reminders_restore` uses). A hidden list is refused; a list ReminderKit can't name is refused (`list_unknown`) while any list is hidden, even when the restore names a shared list to restore into. A `reminder` in a reply (the restore summary) is replaced by null unless its `listId` is shared.
- Smart lists and templates: a raw smart-list filter that names a hidden list, by identifier or title anywhere in the filter, is refused on create; pinning or deleting such a smart list is refused after a `smart_lists list` lookup; listings leave them out. Templates now report `sourceListId` (`REMTemplate.storage.configuration.sourceListID`, null when ReminderKit doesn't keep it); while a list is hidden, listings leave out templates from a hidden or unnamed list and `apply`/`delete` refuse them. `createdLists` from a template is filtered like `lists`. A tag that has a hidden list's name also refuses a filter (fails closed).
- `reminders_status` `switchedOffTools` includes the engine's `remctl_` switches (`RemindersStatus.switchedOff`).
- Private Reminders features defaults to on when unset (Oliver, 2026-12-02); a stored off stays off. Settings footer, tool doc comments and README updated. Covered engine tools stay callable (no change). Dev bootstrap seeds `writesEnabled.RemindersService` in both service-key lists.
- `reminders_lists_create` and `reminders_lists_update` with private options: when the ReminderKit step fails, the EventKit step is undone (the new list is deleted, or the old title and color are saved back) and the error says nothing was changed. If the undo fails, the old message says what was saved and the identifier.
- README: the engine hold (tools, prompts, resources, templates, completions) and the private tools' new checks replace "the engine doesn't follow this choice yet".

**Tests added or changed** (not run here; the integrating session runs the build and tests)
- EngineTests: `testEngineAccessLeavesOutHeldAndRetiredToolsLikeTheToolList`; two coverage tests now turn the private setting off explicitly.
- RemindersPrivateTests: restore of a deleted reminder from a hidden list, from an unknown list id, and when ReminderKit can't name the list; a shared restore; reply filtering of `reminder`; smart-list listing, create, pin and delete; template listing, apply and delete; `switchedOff` with `remctl_`; the setting default. Tests that relied on the old default now set it off.
- RemindersListsTests: rollback on failure, failed rollback, no rollback on success.
- `swift format lint --strict` clean on every changed Swift file.

**Not verified**
- Nothing was built, run or called live. `REMTemplate.storage.configuration.sourceListID` exists on macOS 27.3 (runtime metadata only); whether persisted templates keep it is unknown. If they don't, every template is left out while a list is hidden.
- The smart-list filter format's list references were not checked against real filters; matching is by identifier or title anywhere in the filter.
- `reminders_show` now refuses a link whose reminder EventKit can't find while a list is hidden, since it has no ReminderKit lookup.
## 2026-12-02 - Files review gaps (#25; branch `fix/files-review-gaps`, cut from `9f592af`; not pushed)

**What changed**
- `files_write` keeps the file it replaces (Oliver, 2026-12-02: Trash only, no delete tool). After the swap the old file is renamed "<name> (replaced <yyyy-MM-dd HH.mm.ss>)" next to the target and sent to the Trash through the same code as `files_trash` (`trashEntry`, with the pin, the device and inode check and the real-Trash check). The result gives `replacedItemInTrash` (with `~` for the home folder). If the Trash fails, the old file stays under that name and the result gives `replacedItemKeptAt` and `replacedItemNote`. It is never deleted. Without swap support the old file is moved aside and trashed before the new file is renamed into place. The tool description and README say so.
- `files_write` no longer renames the new file over the name. It swaps it in with `renameatx_np(RENAME_SWAP)` (`FilesOperations.replace`) and checks that what came out is the file it checked: same device and inode, and with `expectedModified` or `expectedSha256` also the same size and modification time. If not, it swaps back, removes the new file and refuses with `changedSinceRead`. A file removed after the check is refused too. Metadata copying and the on-disk spelling of the name are unchanged. A volume that can't swap (`ENOTSUP`, `EINVAL`) gets the same check just before a plain rename, which still leaves a small window there.
- `files_trash` no longer trusts a `.Trash` or `.Trashes` path component. The item at the URL that `trashItem` returns must be the pinned one (device and inode, else it is put back as before), and the pinned descriptor's path must be inside a real Trash: `~/.Trash` from the account's home (not the sandbox container), FileManager's trash directory for the volume, or the volume's `.Trashes/<uid>`. A missing URL or a path elsewhere gives `trashUnverified`.
- `files_copy`: a full copy (clone refused, or another volume) needs the source size plus a margin free on the destination volume, or it fails with the new `notEnoughSpace` error and nothing is created. The margin is 1 GB, or 5 percent of the volume's capacity if that is smaller. A clone is not checked. Free space is the volume's "important usage" capacity, with `fstatfs` on the folder descriptor as the fallback; if neither can be read, the copy goes ahead. Tool description and README say so.
- Shared folders (Oliver's decision, 2026-12-02): the home folder, `~/Library` or a folder in it, a folder that contains the home folder, and a volume top (anything at `/Volumes/<name>`, or a volume's root) can still be shared, but Settings first shows an alert saying what that exposes (LaunchAgents, `~/.ssh`, other people's files) with Cancel (the default) and Share Anyway. The classification is `FilesRootStore.risk(ofPath:home:volumeRoots:)` (pure) and `risk(of:)` (reads the real home and the folder's volume). `/` is still refused as before.
- Left as is: the hard-link count on reads; remote clients writing without a confirmation on the Mac; the bootstrap defaults (Oliver, 2026-12-02).

**Tests added** (`FilesTests`): a replaced file goes to the Trash with its old content; it is kept next to the file when the Trash fails; replaced names (extension, dotfile, attempt number, 255-byte limit); a file swapped in after the check is not replaced; one changed in place is not replaced; one removed is refused; a swap inside a folder named `.Trash` is caught and put back; only the real Trash counts; a full copy keeps the margin (refused one under, done at exactly enough, clone not checked); volume space reads the volume; risky folders are classified; the chosen folder is classified from the file system.

**Verified**: `swift format lint --strict` clean on every changed Swift file. `FilesAccess.swift` and `FilesOperations.swift` type-check with `swiftc -typecheck` against a built MCP module.

**Not verified**: no build and no test run in this branch (one combined pass runs elsewhere). The alert was not seen on screen. The swap fallback on a volume without `RENAME_SWAP` was not exercised. `FilesTests` now removes, in tearDown, any new " (replaced " item that the test put in `~/.Trash`.
## 2026-12-02 - Notes review gaps: unreadable database, trash watch, nudge scope, engine moves, rich updates (#25; branch `fix/notes-review-gaps`, cut from `9f592af`; not pushed)

**What changed**
- `NotesAttachmentGuard.snapshot` now takes Notes scripting's attachment count. It returns nil only when the note is known to have no attachments. When the database can't be read, a note that scripting says has attachments, or whose count is unknown, is refused with a message that names Full Disk Access and says nothing was changed. `verify` returns a warning when its last read failed, and `settle` returns `Settled(repairs:warning:)`; a failed final read is reported as unverified (`attachmentsVerified: false`, `warning`), never as passed. A change that was made is not turned into an error.
- Trash watch (Oliver's decision): after `notes_delete`, `notes_batch_delete`, the engine-trash route and `notes_delete_folder`, `NotesAttachmentGuard.startTrashWatch` reads the note's rows every 5 s for about 90 s in the background and clears any mark through the bridge's `attachments.unmark` (needs Private Notes features). It stops early when the note leaves Recently Deleted, is gone, or loses a row, and logs what it did (category `services.notes-attachments`, titles private). The reply carries `attachmentWatch`.
- Engine trash replies no longer claim `attachmentsPreserved`. They give `attachmentsCheck` (what was read and for how long), `attachmentsCheckedAt`, and point to `notes_recover`. The out-of-date "leaves them alone" comment is fixed.
- Upload nudge: the bridge's `sync.pending` takes `ids` and reports only those notes, never one in Recently Deleted (same `isDeletedOrInTrash` test as recover); with no ids it reports none. `NotesUploadNudge.noteWritten(ids:)` collects the ids each write names (NotesShared tool arguments and results; engine arguments and results) and a write that names none nudges nothing. The 200 cap stays.
- `notes_delete_folder` with `deleteContents` backs up the attachment rows of every note in the folder and its subfolders first (new `folderNoteTree` script), refuses the whole call if any backup fails, then checks and watches each note.
- Other engine routes: the engine's move (an `x-coredata` id uses scripting), batch move, a `move` through its run tool, a wrapped trash or move through its idempotent mutate tool, and folder deletion through its CLI tool could all bypass the trash interceptor. Moves of a note with attachments (or one that can't be checked) are now answered in the app with `notes_move`'s code (`guardedMove`: Recently Deleted goes through `notes_recover`'s code, others are backed up and verified), with `imcp-notes-move-v1:` preview tokens. The wrapped, run and CLI routes are refused with the tool to use instead.
- Private Notes features now default to on; a stored off stays off. README and the Settings footer say so.
- `notes_update` and `notes_append` on a note that scripting would damage (links, checklists, tables, tags, inline objects, attachments, shared) go through `notes_edit`'s native path while Private Notes features are on (`NotesRichRewrite`): append inserts paragraphs at the end; update inserts the title and body at the top and deletes the old paragraphs with `keep_attachments`. Hash and revision checks stay; Markdown headings, lists, checklists and code map to Notes' styles. With the setting off the refusal names it. Plain notes still use scripting.
- README: the database sentence no longer says iMCP "never writes"; it names the read-only connection, scripting and NotesShared's Core Data saves.

**Verified**
- `swift format lint --strict` clean on every changed Swift file. `clang -fsyntax-only -fobjc-arc -Wall -Wextra` on `NotesSharedBridge.m`: no errors, no warnings in the changed lines.

**Not verified** (no build and no tests run here, by instruction; the integrating session runs them)
- Compilation of the Swift changes and every new test: `NotesAttachmentTrashTests` (moves, refused routes, unreadable database, unverified checks, trash watch), `NotesOrganizeTests` (refusal without Full Disk Access, unverified move, folder backups, rich update and append, Markdown mapping), `NotesUploadNudgeTests` (only written notes, no ids, id collection), `NotesPrivateTests` (default on).
- Live: whether `attachments.unmark` on a note in Recently Deleted keeps Notes from marking it again, and whether Notes purges marks on notes that stay in Recently Deleted. The rich update route on real notes (title style at paragraph 0, `keep_attachments` placing attachments after the new text). The engine move interception against the real engine. The assembled engine in `../engines/dist` (2026-12-02 00:51 UTC) does not include the engine-side attachment guard, so it may not be running; the app-side routes above no longer rely on it.
- Known gaps: an id given as a `notes://` link is not matched by `sync.pending`; the rich route drops inline Markdown emphasis.

## 2026-12-02 - Live checks: Reminders M1 and the Notes attachment routes (integrated on `sync/upstream-2026-11-30`)

**Reminders M1, live on throwaway lists "iMCP test M1 A/B/C" and group "iMCP test M1 Group"** (all deleted afterwards):
- `reminders_status`: ReminderKit 83 checked, none missing. `tools/list` no longer has `remctl_lists`, `remctl_create_list` or `remctl_update_list`; `remctl_get_list` stays.
- Create with `symbol: education3`, `emoji`, and `groceries` + `grocery_locale`: all `verified: true` and read back by `reminders_lists_get` with `details: "full"`. `standard: true` turns Groceries off.
- Groups: create with two lists, `get`, `move_list` first, after, before and last, a list put in the group with `reminders_lists_update group`, then `ungroup`. Each read back in the asked order with `verified: true`. Not compared with the Reminders sidebar by eye.
- Pin, pin again (`changed: false`), unpin: verified. `reminders_sharees` on an unshared list: empty.
- Counts: one active reminder with a subtask and one completed reminder give `reminders_lists` active 2, completed 1 (subtasks counted) and `reminders_groups get` active 1, completed 1 (top level only), as documented.
- Bug found and fixed (c358b14): `reminders_lists` with `counts` left out `counts` for a list with no reminders; it now gives zeros.
- Not checked live: the setting-off fallback, a hidden list's refusal, the switch migration, and the `remctl_get_list` section and sharee id comparison (needs a list shared with a second account; Oliver's call).

**Notes attachment routes, live on throwaway note "iMCP recover test 2026-12-02"** (image + link card, in a throwaway folder; both deleted afterwards):
- `notesctl_preview_trash` answered `status: planned`, `route: notes_delete` instead of refusing; `notesctl_trash` moved it to Recently Deleted through Notes' own delete.
- About 45 s later both attachment rows had `ZMARKEDFORDELETION = 1`. So Notes' own delete can mark attachments too; the earlier note that it never does was wrong or read too early. A second `notes_delete` of the same note left them unmarked through a Notes quit and relaunch. The trash message no longer says Notes' delete "keeps" them; it points to `notes_recover`.
- `notes_recover` first failed twice, fixed here: the shared context still held the note from before the delete, so it was refused as not in Recently Deleted (b3cb8b0 reads the note, folder and attachments again first); then the attachment fetch named `ICBaseAttachment`, which is a class and not an entity (fixed to `ICAttachment`). A failed bridge action now rolls back the shared context's unsaved changes, so a half-done change can't be saved by a later action.
- After the fixes `notes_recover` cleared 2 marks, watched 30 s with none returning, and the note was back in its folder. 60 s later and again after quitting and relaunching Notes: both rows unmarked, `recover.png` still on disk.
- `notes_move` out of Recently Deleted (the second route) did the same: unmarked before and after a Notes quit and relaunch, file on disk.
- AppleScript text shows two U+FFFC for one image; `notes_structure` shows one image object, so it is not a duplicate.
- Not verified: whether Notes purges marked attachments of a note that stays in Recently Deleted when it quits.

## 2026-12-02 - Reminders M1: lists, groups, pins, sharees (#18; branch `feat/reminders-m1`, cut from `d4dadd1`; not pushed)

**What changed**
- Bridge split. `ReminderKitBridge.m` is now the entry point and action table; `ReminderKitBridgeInternal.h` holds the selector declarations and the helpers the files share (prefix `rk`); `ReminderKitCore.m`, `Reading`, `Reminders`, `Sections`, `Lists`, `Groups`, `SmartLists`, `Probe` and `Debug` hold one area each. No behavior change in that commit. All private calls stay in these files.
- New bridge actions: `lists.info` (badge, group, pin, Groceries, sharing), `list.configure` (badge, Groceries, group, one save, each read back), `list.pin` (lists and custom smart lists), `sharees`; `groups` gains `get`, `counts`, a `position` on each child, and `move_list`. Pinning and Groceries follow RemCTL's order of calls. Reordering does not: RemCTL detaches every list and reattaches them; this uses ReminderKit's `insertListChangeItem:beforeListChangeItem:` and `afterListChangeItem:` on the group's sublist context, so no list leaves its group. The probe now checks 83 selectors (was 50); in a scratch harness that includes all the bridge files, on macOS 27.3 (26C5047e), none is missing. No store was created.
- `reminders_lists` and `reminders_lists_get` add `symbol`, `emoji`, `group`, `isGroceries`, `grocery`, `pinned`, `sharing` and `listType` with Private Reminders features on; off, or if ReminderKit fails, a row says `details: "basic"` with the reason. `reminders_lists` takes `counts`. `reminders_lists_create` and `reminders_lists_update` take `symbol`, `emoji`, `group`, `group_id`, `groceries`, `grocery_locale` (update also `standard`, `ungroup`). Everything is checked before anything is saved (setting, arguments, switch); title and color go through EventKit, then the private part is one ReminderKit save; if that fails the error says what was already saved and the identifier.
- New tools: `reminders_list_icons` (static catalogue of 71 names, no ReminderKit, works with the setting off), `reminders_list_pin`, `reminders_sharees` (read-only). `reminders_groups` actions `get` and `move_list`; `get` and `list` are the reading actions while changes are off.
- Safety: every new private write is in `governingSwitch` (`reminders_lists_create`/`update` and pin and `move_list` map to `reminders_lists_create` or `reminders_lists_update`); a test enumerates every action of every private tool and fails if a write has no switch or no sample. `RemindersPrivate.preflight` does the setting, argument and switch checks, and `run` uses it. The list gate now also checks `sibling` and `sibling_id`, filters a `lists` array, and group totals are made after unshared lists are left out (`RemindersLists.addingGroupTotals`).
- Stage A: `Scripts/reminders-engine.json` gets `covered` for `remctl_lists` (by `reminders_lists`, `reminders_groups`), `remctl_create_list` (by `reminders_lists_create`, `reminders_list_appearance`) and `remctl_update_list` (by `reminders_lists_update`, `reminders_list_appearance`). Each is covered by a private tool as well, so the engine tool comes back while Private Reminders features is off. `remctl_get_list` is NOT covered. The engine has to be reassembled into `engines/dist` (`Scripts/assemble-reminders-engine.sh` copies the manifest) and the helper rebuilt and restarted before `tools/list` changes; `covered` is read from what the helper reports.
- Switch migration (`RemindersMigration`, runs once from `ServerController.init`): a disabled `remctl_get_list` starts `reminders_sharees` off, a disabled `remctl_read` starts `reminders_sharees` and `reminders_list_icons` off, a disabled `remctl_run` starts `reminders_list_pin` off. It never turns anything on and leaves existing native switches alone (so a disabled `remctl_create_list` or `remctl_update_list` changes nothing). Settings under Reminders lists what moved until dismissed. No tool-list change notice is sent, because the move runs before any client can be connected.
- Attribution: `App/THIRD-PARTY-NOTICES.md` (RemCTL license in full, commit `7361bbec`; bundled in the app, checked in the Release build's Resources), file headers on `RemindersLists.swift`, `RemindersPrivate.swift`, `ReminderKitBridge.m`, `ReminderKitLists.m`, `ReminderKitGroups.m` and `RemindersListsTests.swift`, the two "No remctl code is used" lines replaced, README Acknowledgments, the AGENTS.md fork list. Only icon names are ported from RemCTL's catalogue, not its artwork, preview text or exporter. No AppleScript, no Shortcuts.
- README: a section for the new tools, the stage A coverage, the migration.

**Verified** (`/usr/bin/xcodebuild`, scheme imcp-serverTests, own derived data, shared lock held)
- Full run: 1638 tests, 0 failures. Before it, the covering run: RemindersListsTests 26, RemindersMigrationTests 9, RemindersPrivateTests 51, RemindersQueryTests 44, EngineTests 9, EngineGuardTests 26, all passing (the new tests are in the first two, plus additions to RemindersPrivateTests and EngineTests).
- Release build of scheme iMCP with `IMCP_ENGINES_DIR=~/Developer/Projects/imcp/engines-worktrees/integ/dist DEVELOPMENT_TEAM=84M4ZF255G -allowProvisioningUpdates`: succeeded. Debug build (compiles the DEBUG self-test and `ReminderKitDebug.m`): succeeded.
- `swift format lint --strict` clean on every changed Swift file. The new `.m` files compile warning-free with `clang -Wall -Wextra`.
- Nothing requested Reminders access and nothing touched the account: the tests use injected performers and `UserDefaults` suites, and the probe harness looked up classes without a store.

**Not verified** (no live call was made)
- Every bridge action: `lists.info`, `list.configure`, `list.pin`, `sharees`, group `get` and `move_list`, and the counts. They compile and pass the probe, and the Swift side is covered by tests with a fake performer, but no ReminderKit call ran.
- `remctl_get_list` section and sharee ids against native ids. Left for live. Engine `get_list` returns sections as `{id: ZCKIDENTIFIER, name}` and sharees with a numeric `id` (the database row) and an `objectUUID` (`ZCKIDENTIFIER`); the engine's `assign` accepts either, or an address. Native `reminders_sections list` returns section `id` as a ReminderKit UUID and `reminders_sharees` returns each sharee's `remObjectID` UUID. Do not hide `remctl_get_list` until the live check below passes.
- That a list EventKit just created is visible to ReminderKit at once (the bridge looks again for up to 3 seconds).
- That the order of a group's lists from `fetchListsWithError:` is the order Reminders shows, and that insert-before and insert-after on the sublist context move a list. `verified` says whether the order read back as asked.
- Counts: `fetchRemindersWithError:` is assumed to return top-level reminders including completed ones, and `completed` is read by key.
- Groceries on macOS 26 (RemCTL uses different selectors there; only 27.3 evidence exists). The calls are guarded by `respondsToSelector:`, so a missing selector gives `reminderkit_changed`.
- The Settings note ("Switches that moved") was compiled, not looked at.

**Live checks** (throwaway lists named `iMCP test M1 ...`, Oliver's approval each time, Private Reminders features on; back up `disabledTools` first if testing the migration)
1. `reminders_status`: `checked` 83, nothing missing.
2. With the setting off: `reminders_list_icons` works (71); `reminders_lists_create` with `symbol` is refused with `private_disabled` and no list appears in Reminders; `reminders_lists` rows say `details: "basic"`.
3. Create a list with `symbol: "education3"`, `color: "blue"`; `options.verified` is true; `reminders_lists_get` shows `symbol: "education3"`. Update with `emoji` then back with `symbol`.
4. `groceries: true, grocery_locale: "en_US"` on an update: `grocery.enabled` true, `listType: "groceries"`; then `standard: true`.
5. `reminders_groups` create with the list; create a second and third list with `group` or `group_id`; `get` and `list` with `counts`; `move_list` to `first`, `last`, `before`, `after`; compare the order with the Reminders sidebar and check `verified`. Then `ungroup: true` on one.
6. `reminders_list_pin` on a list and unpin; the sidebar and `pinned` agree. Pinning a custom smart list, if one exists.
7. Add a reminder, a completed one and a subtask to the list: `reminders_lists` with `counts` (subtasks included) against `reminders_groups` `get` (top-level only) should differ by the subtask.
8. Share a throwaway list with a second account. `reminders_sharees` for it, `remctl_get_list` for the same list, and `reminders_sections list`. Compare: native sharee `id` against the engine's `objectUUID` and its numeric `id`; native section `id` against the engine's section `id`. If sharee `id` equals `objectUUID` and section ids match, `remctl_get_list` can move to `covered` (by `reminders_sharees`, `reminders_sections`); if not, native writes cannot take the engine's `section_id` or `assign` values and `remctl_get_list` stays visible.
9. Hide a list in Settings, then `reminders_groups` `get` for its group: the list is absent and the total leaves it out; `reminders_list_pin` and `reminders_sharees` for it are refused.
10. After the engines are reassembled and the helper restarted: `tools/list` has no `remctl_lists`, `remctl_create_list` or `remctl_update_list` and still has `remctl_get_list` with the setting on; with it off all four are listed; calling a hidden one still works.
11. Migration: with `remctl_run` off in `disabledTools` before the first launch of this build, `reminders_list_pin` starts off and Settings lists it.

## 2026-12-02 - Notes attachments: recover through Notes' own code, trash through Notes' own delete (branch `fix/notes-attachment-routes`, cut from `d4dadd1`; not pushed)

**Asked**: Oliver wants iMCP to recover and trash notes that have attachments instead of refusing ("We need to fix this").

**What NotesShared offers** (listed with the ObjC runtime in a read-only scratch harness, nothing opened in the Notes store): there is no single recover call. `+[ICNote recoverNote:intoLocalFolder:]` exists but copies a note into a local folder. What Notes' own code is made of is `-[ICNote setFolder:]` (the move), `-[ICNote unmarkForDeletion]` and `-[ICCloudSyncingObject unmarkForDeletion]`, `+[ICAttachment undeleteAttachment:]` (also on `ICBaseAttachment`), `-[ICAttachment unmarkForDeletion]`, `-[ICAttachment undeleteAttachmentPreviewImages]`, `+[ICMedia undeleteMedia:]`, and `-[ICAttachment updateMarkedForDeletionStateAttachmentIsInUse:]`. The Notes app's own Recover (`-[ICNoteContext(UndoSupport) undoablyUndeleteNote:moveAction:actionName:]`) lives in the Notes binary, which is stripped, so its body was not read. A copy of the database shows notes in Recently Deleted have `ZMARKEDFORDELETION = 0` on the note itself, so the note's own flag is not what Recover clears.

**Route chosen for recover**: `recover` and `attachments.unmark` actions in `NotesSharedBridge.m` (in-process, like the other private tools). `recover` finds the note, checks it is in Recently Deleted and unlocked, resolves the destination (path, folder id, or the account's default folder; same account only), calls `setFolder:`, clears every mark on the note's attachment rows and their media with the undelete selectors above, saves, and reads the note back through a fresh context. `NotesRecover.swift` wraps it: it needs Private Notes features and the writes switch, reads the attachment rows from the database (and refuses if it can't), saves them to the backup folder, then `NotesAttachmentGuard.settle` reads the rows after 0.5, 1, 2, 4, 8 and 12 s, calls `attachments.unmark` whenever a row is marked again, and throws if a row is missing or still marked at the end (the error names the backup and says not to quit Notes). Notes marked rows as late as 25 s in earlier experiments, hence the 27.5 s watch. New tool `notes_recover` (id, optional folder, account, expectedContentHash). `notes_move` and `notes_batch_move` use the same code for a note in Recently Deleted that has attachments instead of refusing; with Private Notes features off they say what to turn on and change nothing. A note without content attachments still moves through scripting.

**Route chosen for trash** (iMCP side, no engine change): the engine can't send Apple events in the app's name, and the app already holds each engine call (`EngineCatalog` tool closure), so a new `EngineCatalog.setInterceptor` lets `NotesAttachmentTrash` answer `notesctl_preview_trash`, `notesctl_trash`, `notesctl_preview_batch` and `notesctl_apply_batch` (trash) when a note in the call has attachments. It carries the trash out with `NotesOrganizeTools.deleteReviewedNote`, the code `notes_delete` uses (backup, Notes' own delete, re-read), and answers in the engine's envelope (`tool`, `exitCode`, `succeeded`, `result`, ...): a preview gives `status: planned`, `revisionBefore` and, for a batch, `items`; an apply gives `status: deleted` per note. The preview's `revisionBefore` is `imcp-notes-delete-v1:` plus the hash of the note's text, so the apply step is refused (`revision_conflict`) if the text changed in between. A batch with any attachment note is handled whole, so its items belong to one route. Calls with no attachment note go to the engine unchanged, and the engine's own refusal stays as a backstop. Chosen over an engine-side change because the engine would still have had to refuse or hand back to the app, and the client would still see an error.

**notes_attachments**: it now leaves out rows Notes has marked for deletion (read from the database) and reports `numberOfAttachmentsMarkedForDeletion` with a note, so it agrees with `notes_get`'s count. Rows whose files are only missing on this Mac are still listed (Notes keeps some only in iCloud).

**Verified**: `xcodebuild test` (scheme imcp-serverTests, own derived data): NotesRecoverTests, NotesAttachmentTrashTests, NotesOrganizeTests, NotesTests and EngineTests, 113 of 113 pass in those classes (new: 10 recover, 9 trash, 1 interceptor, 1 filter, and two move tests rewritten). Full imcp-serverTests: 1626 run, 3 fail, none in code this branch touches: ShortcutsCreateTests.testTheSigningToolAcceptsTheFileThatIsBuilt (x2 assertions, Apple signing server refuses: "Failed to modify some records") and RemindersPrivateTests.testPrivateToolsRefuseAReminderInAListThatIsNotShared (Reminders code). The first full run had one more failure, the tool count in NotesPrivateTests, fixed here. The iMCP app scheme builds (BUILD SUCCEEDED), which compiles the bridge actions. `swift format lint --strict` clean on the changed files.

**Not verified**: the bridge actions against live Notes. Whether `setFolder:` plus the undelete selectors keeps the attachments after Notes' own delayed marking is exactly what the live script in the handoff checks; the watch loop is there in case Notes marks them again. The trash interception's envelope is built from the engine's documented fields, not compared with a live engine reply.

---
## 2026-12-01 - Notes attachments: refuse a restore from Recently Deleted, check every move and trash (branch `fix/notes-attachment-guard`, cut from `sync/upstream-2026-11-30`; not pushed)

**Found** (throwaway notes, Notes left running, copies of NoteStore.sqlite opened with `sqlite3 -readonly`): moving a note out of Recently Deleted with the scripting `move` command that `notes_move` and `notes_batch_move` run makes Notes set `ZMARKEDFORDELETION = 1` on every attachment row of the note, link cards and images alike. It does so for a note that Notes itself deleted (checked on two notes: rows 0 before the move, 1 right after), and for one the private engine trashed (those rows were already marked about nine seconds after the engine's own trash, with no move at all). Notes removes marked rows when it quits. A note trashed by Notes' own delete (`notes_delete`) is not marked until it is moved out.

**Changed**: `NotesAttachmentGuard.swift`. `notes_move` and `notes_batch_move` refuse a note in Recently Deleted (or in a folder inside it) that has attachments, and say to use Recover in the Notes app; they also refuse when the note is in Recently Deleted and its attachments can't be read. Tags, mentions and note links don't count. Any other move, and `notes_delete` and `notes_batch_delete`, save the note's attachment rows (id, type, name, URL, summary, media file names) under `Application Support/iMCP/NotesAttachmentBackups/<timestamp>/` first (the change doesn't go ahead if that fails), read them again after 0.5, 1 and 2 seconds, and return an error naming the backup when one is missing or marked. A success carries `attachmentsChecked` and `attachmentBackup`. The rows come from the Notes database through the existing read-only grant.

**Verified**: `xcodebuild test` (scheme imcp-serverTests, derived data /tmp/claude-501/dd-attachment-guard) on NotesEditTests, NotesFolderResolverTests, NotesIDMapperTests, NotesInlineTests, NotesOrganizeTests, NotesPrivateTests, NotesTests, NotesUploadNudgeTests and NotesWriteTests: 308 of 308 pass, 10 of them new (refusal out of Recently Deleted by `notes_move` and `notes_batch_move`, the unreadable-database refusal, backup then re-read, a loss reported with the backup path for move and delete, an unwritable backup, cross-account matching, inline objects, and the database reader on a fixture store). `swift format lint --strict` clean on the changed files.

**Not verified**: the guard against the live Notes app: the installed build was not replaced. The private engine's matching change is in the engines repository, not here.

---
## 2026-12-01 - notes_edit anywhere: live findings, range delete, paragraph list (branch `feat/notes-edit-anywhere`; not pushed)
## 2026-12-01 - notes_edit: a paragraph inserted ahead of an inline-image line (branch `fix/inline-attachment-text`, cut from `ca281d7`; not pushed)

**Cause** (reproduced by live dry runs on the Henry's Grill note, which wrote nothing): inserting a title at paragraph 0 and removing the text after the inline image in the old line, in one call, was refused with "would delete, add or move an attachment". The edited list has one paragraph more than the note, and the diff paired paragraphs by position, so the new title was paired with the image's line (different keys) and the plan replaced that whole line, including its U+FFFC. A paragraph with attachments is now paired with the paragraph of the same key and attachment count first (`NotesEdit.plan`); the rest pair as before. Removing text beside an inline attachment alone, and restyling that paragraph, already worked in dry runs.

**Verified**: new planner test with a line that starts with U+FFFC (insert plus delete in either order; a line that really loses its attachment is still refused); 301 of 301 across the Notes classes and EngineTests; `swift format lint --strict` clean. **Not verified live**: needs an install; then re-dry-run the insert plus delete on the Henry's Grill note.

---

## 2026-12-01 - CI: two tests that depended on the runner (chore/ci-worklog)

- `testAddressesInPlainTextBecomeLinks`: the runner's address detector gives `http://www.example.com` for a typed `www.example.com`, and the code used whatever the detector returned. `NotesLinks` and `IMCPNotesRules linkRangesInText:` now open a scheme-less `www.` address over HTTPS. This is inferred from the failing assertion's text and a local run; the runner's `-quiet` log shows only the test names.
- `testTheSigningToolAcceptsTheFileThatIsBuilt`: `shortcuts sign --mode anyone` asks Apple's servers, so a runner with no Apple Account or network refuses. When `CI` is set and signing is refused, the test throws `XCTSkip` with the tool's message. On a Mac it still fails.

## 2026-12-01 - Home-server fallback install of 55ba369

The fallback Mac (home-server) runs 55ba369 (Remote Access tunnel address behind Change Address). iMCP Helper there is awaiting Login Items approval. Recorded from the handoff; the install isn't in git and wasn't checked here.

## 2026-12-01 - Messages Accessibility tools removed (2e350c3); open tools restored (d19526a)

2e350c3 removed `messages_tapback`, `messages_reply`, `messages_edit`, `messages_unsend`, `MessagesActions.swift` and `MessagesAccessibility`, because iMCP doesn't operate another app's interface (14 files, 2,477 lines out). d19526a then restored the tools that only open something for the person; details in "Open and show tools restored".

## 2026-12-01 - remove-remctl-run (5a6e9ec)

`remctl_run` is out of the Reminders engine's tool list (`Scripts/reminders-engine.json`, `EngineCatalog`) and calls to it are refused in `EngineHost`. Tests in `EngineTests` updated.

## 2026-12-01 - voice-memos-write (a5f99cf, 2194a4f, d63f28c)

- a5f99cf: rename a recording through Core Data in iMCP Helper (`Shared/VoiceMemos/VoiceMemoWriter.swift`), after a backup of the library.
- 2194a4f: open the library with the model as Voice Memos adjusts it; leave `customLabel` alone.
- d63f28c: set the typed-title flag that a rename in the app sets.
- Tests: `VoiceMemoWriterTests`.

## 2026-12-01 - terminal-discovery (8052c8c)

`TerminalCatalog` (curated tools with command templates) and `TerminalDiscovery`: iMCP Helper looks for each program, and Terminal settings list those found, each with an Add button that opens the add sheet prefilled. Nothing is added without the person choosing it.

## 2026-12-01 - shortcuts-create (2dca826, 747d8a3)

- 2dca826: `shortcuts_create` builds the workflow plist, signs it, and opens it in Shortcuts, which asks the person to confirm. Adds `shortcuts_folders`, a folder argument for `shortcuts_list`, and `shortcuts_view`.
- 747d8a3: signing moved into iMCP Helper (`Helper/Services/ShortcutSigning.swift`), because `shortcuts sign` gets an HTTP 400 inside the sandboxed app.

## 2026-12-01 - files-large (6e031c9, 09619b1)

- 6e031c9: very large files. Binary writes in base64 with an `expectedSize` check on append (a retried piece can't be written twice), 4 MB per call for reads and writes, `files_copy` (clones on APFS), SHA-256 of any size, content search that streams line by line.
- 09619b1: search fast path. Pieces without a match skip line work, so large files finish within the budget.

## 2026-12-01 - notes_edit anywhere: live findings, range delete, paragraph list (branch `feat/notes-edit-anywhere`; on origin/main)

**Live run 1** (installed 83a981f, throwaway note, 53 of 62 steps passed). Causes:
1. First edit after a table or image was added by another tool read back `verified: false`: Notes ends a note that ends in an attachment with a line feed when it saves, and gives the attachment's line a style record (indent 0) that it lacked. The paragraph key now treats a missing style as body, indent 0, and the read-back accepts that one added empty last paragraph. Not data loss.
2. Both `insert_paragraphs` steps with extra styles read back `verified: false`: the native planner's placeholder key for new paragraphs was compared with the saved key. The read-back now checks the new paragraph's style instead.
3. "table cells unchanged" failed in the script: `notes_table get` returns the table's `location`, which moves with text ahead of it. Script compares rows only. "Found the image paragraph" failed because structure blocks hide U+FFFC; the script now reads paragraphs with the marks from a no-op dry run.

**Added** (all non-destructive):
- B: a changed paragraph with no link or attachment is replaced whole from TopoText's document (`wholeParagraph`), so every character takes the attributes that document gave it; trimming the shared start and end had left a replaced ")" in the old bold run. `set_style` `clear_bold` and `format_text` `bold: false` now cover the paragraph's own line feed (bold left on it shows as `****` in Markdown), the read-back checks it, and the paragraph style is set on the line feed too.
- C: `delete_range` (`from`, `to`, anchors, inclusive; `delete_paragraph` already had `through`). It refuses a range that holds an attachment or table (`edit_would_delete_attachment`, naming `keep_attachments`); with `keep_attachments: true` it deletes the other paragraphs and keeps those. The per-call cap is 200 (a safety limit).
- D: `insert_paragraphs` accepts style `title` where the paragraph becomes paragraph 0 (position before paragraph 0); elsewhere `title_not_first`.
- E: `notes_structure` takes `paragraphs: true` and returns index, style, text (200 characters), hasAttachment, links and checked, numbered the way `notes_edit` counts.
- Nothing is saved unless the note as it stands in memory has the planned text and every attachment and inline object in order; otherwise the unsaved edit is rolled back (`verify_failed`).

**Verified**: imcp-serverTests Notes classes and EngineTests, 296 of 296 (new tests per object kind: image, scan/paper, drawing, gallery, hashtag, mention, note-link chip, URL card, PDF, video, audio, text file, table, checklist state). iMCP Release build with `CODE_SIGNING_ALLOWED=NO`; `swift format lint --strict` clean. **Not verified live**: all of the above in an installed build.

---
## 2026-12-01 - Link cards in notes_list_attachments and notes_markdown; bare entities (branch `fix/notes-linkcards`, cut from `0be62d3`; on origin/main)

**Found**: the database path already reads a card's address (`ZURLSTRING`), title and summary, and `notes_read` already renders a card with an address as `[title](url)`. The Threads cards from Nov 21-26 in the Links folder return nothing from any read path because their attachment rows are gone: `notesctl_attachments --note-id`, TopoText's `attachmentRows` and Notes' own scripting all find no attachment, while the note text still holds the marker (`public.url`, e.g. E8E6FD2D in note E87190FB). The same cards returned titles and URLs through `notes_attachments` earlier today (scratch `sw_att.json`) while the notes sat in the Notes folder, so the rows were lost after the notes moved to Links (cause not established; check Notes sync before blaming the readers). This change cannot recover an address the database no longer has.

**Changed**: `notes_attachments` adds `description` (the card's summary) for a link card. `notes_list_attachments` fills a missing url, name and description from the database's own row, matched by attachment id. `notes_markdown` appends a `[title](url)` line for each card whose address the converted text lacks. The HTML converter decodes a named entity that lacks its semicolon (`&amp Gear`, `&quot`), which notes_markdown showed for stored `&` and `"`; text that really holds "&amp" arrives as `&amp;amp;` and is unchanged. Tests: NotesTests and NotesOrganizeTests, 68 run, 0 failures.

**Not done**: engine items (link `text` mode in place, `below_title` fallback, blank line before an inserted chip, target revision after a section link) and notesctl_links including cards; nothing was changed in the engines repo.

## 2026-12-01 - Open and show tools restored (d19526a)

Oliver's rule is narrower than the no-UI-automation branch read it: iMCP must not click, type or otherwise operate another app's interface (so the Accessibility-driven Messages tapback, reply, edit and unsend tools stay removed). Tools whose whole job is to open something for the person stay: notes_show, notes_show_folder, notes_show_account, notes_show_attachment, the notes_paragraph_link open action, mail_compose, phone_call, reminders_show and shortcuts_view are back, and shortcuts_create activates Shortcuts again so the Add Shortcut sheet is seen. 620968b is reverted.

## 2026-12-01 - notes_edit works anywhere in a note (branch `feat/notes-edit-anywhere`, cut from `937f184`; on origin/main)

**Refusals found in the edit path and what became of each** (planner `NotesEditPlan.swift`, bridge `NotesSharedBridge.m`, TopoText 0.4.1's `NoteEditor`):

1. Text beside an inline image, link chip or tag (the "Henry's Grill" title): two causes. (a) The paragraph key held the offsets of links and attachments, so any edit ahead of one made the paragraph a different one, the diff replaced the whole paragraph, and the plan refused it as covering U+FFFC. The key (`key`) now holds link addresses and attachment identifiers and types in order, with no offsets; the offset version is kept as `fine` for the read-back. (b) TopoText refuses any added text in a paragraph with an attachment whose stored run has no type (`untypedAttachmentInParagraph`; the type is only in the database row). A new native planner (`NotesNativeEdit.swift`) works on the paragraph list from the live note, where every attachment's type is known, and takes over when TopoText gives that refusal, `attachmentInRange`, `attachmentCharacterInText` or `insideAttachment`. Lifted.
2. U+FFFC in replacement text: `replace_paragraph` and `replace_text` that cover attachments are allowed when the new text keeps one U+FFFC for each (the attachments stay where they are, in order); fewer is `edit_would_delete_attachment`, more is `invalid_arguments`, each with the fix in the message. Routed to the native planner.
3. `set_style` alone in its call: lifted. `set_style` and the new `format_text` apply after the text edits, to the note they leave; their paragraph indexes count that note.
4. `set_style` refused for a paragraph with U+FFFC: lifted. Such a paragraph is restyled by setting attributes on the note's text storage, never by replacing characters, so no attachment is removed and put back. A paragraph without one still goes through the replace call that was verified live.
5. `title` only on paragraph 0 (`title_not_first`): lifted; nothing in the code or in Notes' header names a reason beyond "not checked", and the read-back reports the style that Notes keeps. Needs the live check below.
6. Style and run formatting: `set_style` has `clear_bold`; new `format_text` sets or clears bold, italic, underline and strikethrough on a paragraph's text or on one `find` match (`occurrence` as for other matches).
7. `insert_paragraphs` styles body, bulleted, numbered, checklist only: heading, subheading, monospaced and dashed added (native planner; new paragraphs take only their paragraph style). `title` for a new paragraph stays refused (use `set_style` on paragraph 0).
8. Restyle of an empty paragraph: works (its line feed carries the style). The note's empty last paragraph (after a final line feed) has no character to carry a style: kept, with a message that says to add text first.
9. `edit_would_touch_attachment` when a plan would delete, add or move an attachment (deleting a paragraph that holds one, joining, moving one into another paragraph): kept, message now says what to do. `delete_paragraph` through an attachment paragraph: kept (native `edit_would_delete_attachment`).
10. A table's paragraph takes neither text nor a style (`edit_touches_table_or_attachment`, from TopoText's `tableInParagraph`/`tableInRange` and the native planner): kept.
11. `edit_joins_paragraphs` (a range across a line feed), `use_insert_paragraphs`, `ambiguous_*`, `*_not_found`, stale hash or revision, locked, deleted, read-only and not-downloaded notes: kept as they were.
12. Quick Notes: no refusal for them exists in the iMCP edit path (`requireEditable` checks locked, deleted, `isEditable`, downloaded); the cleanup log's note is about the other engine. Not tested live.

**How it works**: `edit_apply` has three modes. `topotext` (as before, TopoText's edited document), `native` (the planner's own text, plus per range the pieces `segments` that say which character a piece takes its attributes from, or the paragraph style of a new paragraph; links only inside a link or when replacing linked text, attachments never), and `none` (formats only). `formats` (paragraph, style, clearBold, start/length, bold, italic, underline, strikethrough, checked) are applied after the text on the same save. `edit_restyle` is gone. The read-back checks text, every attachment identifier, each unformatted paragraph's key (and its `fine` key where known), and each format's style, bold, italic, underline, strikethrough and checklist state. The native planner reproduces TopoText's anchor rules (index, containing, find with occurrence, range, positions, `through`, the empty last paragraph).

**Verified**: scheme imcp-serverTests, NotesEditTests (70, 15 more than before after replacing the set_style tests), NotesPrivateTests, NotesTests, NotesWriteTests, NotesInlineTests, NotesOrganizeTests, NotesIDMapperTests, NotesUploadNudgeTests, EngineTests: 289 of 289. iMCP Release build with `CODE_SIGNING_ALLOWED=NO` succeeds. `swift format lint --strict` clean on the changed Swift files. Selector names (`-[ICNote textStorage]`, `-[ICTTTextStorage setAttributes:range:]`, `ICTTAttributeNameUnderline` = "TTUnderline", `ICTTAttributeNameStrikethrough` = "TTStrikethrough") were read from the framework's runtime in a process that opened no note.

**Not verified live**: nothing ran against Notes. In order of risk: the text-storage route for a paragraph that holds an attachment (does the change reach the saved note and does the attachment survive; the read-back says); bold added to text with no font record (a new `ICTTFont` with no name and size 0); underline and strikethrough values (`@1`); `title` below paragraph 0; the native planner's attributes for replacement text; `insert_paragraphs` headings at the end of a note. A format that doesn't persist reads back `verified: false` with the reason in `verifyDetail`; no path removes a character of an attachment.

---

## 2026-12-01 - Uploads of changes written into the Notes database while Notes runs (branch `fix/notes-push`, cut from `f5a620c`; on origin/main)

**Cause**: Notes decides what to upload from the upload state it holds in memory. A change written into the database by another process (the private Notes tools and the Notes engine's deep writes) leaves that state stale, so Notes logs "Not pushing because we've already pushed the latest version" for the note and skips it until Notes relaunches. A change that Notes saves itself does upload, with the note as it then is.

**Experiment** (a throwaway note, then Recently Deleted): after a database edit the note stayed pending; `notes_move` to the note's own folder, and the same move through a script, each made Notes upload it within 6 to 30 seconds (Notes spaces uploads out), with the edit in it. The same move on a note already in Recently Deleted uploaded it and left it there. A temporary-note nudge uploaded only its own note.

**What changed**: `NotesUploadNudge` (new): after the last write of a burst, 8 seconds of quiet, it reads the notes that still wait to upload (new bridge action `sync.pending`, read only, at most 200, locked notes left out) and asks Notes to move each into its own folder. Notes is not brought forward and nothing else changes in the note. It rechecks after 45 seconds and asks about a note at most 3 times. It does nothing while Notes is not running (the next launch uploads everything) and never quits or relaunches Notes. On for every build; no setting. Hooks: `NotesPrivateTools` writes and the Notes engine's non-read tools (`EngineCatalog`).

**Verified**: imcp-serverTests NotesUploadNudgeTests (7), NotesPrivateTests, EngineTests: 71 of 71. **Not verified**: the live nudge in an installed build.

## 2026-12-01 - Notes defects from the cleanup session (branch `fix/notes-defects`, cut from `24552c5`; on origin/main)

**Causes and changes**:
1. `notes_edit` refused edits next to a trailing empty paragraph. That paragraph has no character to carry a style, so its key can equal the key of an empty paragraph in the middle of the note; the diff then paired the note's blank with the edited tail (or the reverse) and `pairHunks` refused the pair as a restyle of an empty last paragraph. The plan now marks an empty last paragraph so a tail only matches a tail, and the key sent for the read-back is the saved note's own (`settledTail`).
2. Lowercase legacy ids: TopoText compares `ZIDENTIFIER` exactly, and `NotesTopoEditing` uppercased the id, `notes_get`-style lookups used the id as given, and the folder filter compared ids exactly. `NotesIDMapping.storedUUIDs` returns the stored spelling (the database's `UPPER()` lookup, then back by row key); edit planning and `noteID(from:)` use it; the folder filter ignores case. x-coredata ids are untouched.
3. `verified: false`: the plan expected the edited document's key for the trailing empty paragraph while the saved note keeps its own; fixed with (1). The chip-only case in #21 is not reproduced and is still open.
4. `notes_structure` read the body, blocks and sync state through the shared context, and `readFresh` used a context that trusts the coordinator's row cache. Both go through a fresh context with `stalenessInterval = 0` now.
5. `notes_move` "The variable moved is not defined": already fixed on this branch by `56e6201` (the script no longer uses the move result); the installed build predates it. No change.

**Not changed**: the Notes engine resolves ids with an exact-case lookup after uppercasing them (so a lowercase-stored note is "Guarded note no longer exists"). That is in the engine, outside this repo; iMCP passes ids through.

**Verified**: imcp-serverTests NotesEditTests, NotesIDMapperTests, NotesOrganizeTests, NotesPrivateTests, NotesTests, NotesWriteTests, NotesInlineTests: 256 of 256. The new plan test fails with the tail marking off (same error as the cleanup session saw). iMCP Debug build succeeds (`CODE_SIGNING_ALLOWED=NO`). **Not verified live**: no real note was read back or edited; (4) and the trailing-paragraph trigger are inferred from the code.

## 2026-12-01 - Connection notification wording, buttons, mute list (branch `feat/notification-wording`, cut from `25bc209`; on origin/main)

**What changed**: the banner body is one plain line: what kind of app, then what it may do. Local signed: "An app from Anthropic on this Mac."; local unsigned: "A script on this Mac."; tailnet: "From “MacBook Pro” over Tailscale."; OAuth: "Over the internet, approved with sign-in."; access token on a public route: "Over the internet, with an access token." Remote sessions add "Read only.", "It can read and change your data." or "Limited to the tools you chose." from the token's or grant's `ToolPermissions` (`RemoteAccess.Caller.permissions`). A client on this Mac has no permission record, so its access is left out. The banner has a category with "Don't Notify for This App" and "Show in Settings"; a click on the banner also opens Settings > Clients. `AppDelegate` registers the category and is the `UNUserNotificationCenter` delegate (there was none). Muting stores the client identity and display name in `mutedConnectionNotificationApps` (`MutedConnectionApps`); `announceConnection` still records the connection in the coalescer but posts nothing for a muted app. Settings > General > Notifications lists each muted app under the picker with a Remove button.

**Verified**: scheme imcp-serverTests, ConnectionNotificationTests: 12 of 12. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` fails on base too in `NotesSharedBridge.m` (`-Werror`, unused `sendV0`, from fcac4e5); with `GCC_TREAT_WARNINGS_AS_ERRORS=NO OTHER_CFLAGS='$(inherited) -Wno-error'` it succeeds.

**Not verified live**: the banner buttons, the delegate callbacks, the Settings list.
## 2026-12-01 - OAuth approval window in the connection alert style (branch `feat/oauth-approval-style`, cut from `63b28f0`; on origin/main)

**What changed**: `OAuthApprovalView` now uses the same alert as `ConnectionApprovalView` (borderless alert window, centered 64 pt icon, headline, callout notes, capsule Don't Allow / Allow buttons, one-second Allow delay). Shared pieces: `AppIcon`, `alertButtons()` and the new `approvalAlertFrame()` live in ConnectionApprovalView.swift. Known products are recognized by redirect host (`KnownOAuthApp`, https and exact host only): claude.ai and claude.com (Claude, or Claude Duet when the client name says so; logos reused from Settings), chatgpt.com, chat.openai.com, openai.com, platform.openai.com (ChatGPT, symbol only). Known host: product name and logo, green seal with just the host, no "registered itself" warning. Unknown host: the app's own name, caution badge, full redirect URI, warning kept. The client ID, full redirect URI and the service list moved behind a "Details" disclosure ("It can use N services"). Read-only is a checkbox with a one-line explanation, locked for `mcp:read`. Gemini/Google is not listed: no callback host is known in code or docs. Settings rows for Trusted and Connected cloud apps already share `LabeledContent` + `RowLabel`; left unchanged.

**Verified**: imcp-serverTests OAuthTests, RemoteApprovalTests, SettingsCatalogTests: 95 of 95 (two new tests: host mapping, warning rules). Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded. `swift format lint --strict` clean on changed files. **Not verified**: RenderPreview timed out; no live look at the window.
## 2026-12-01 - Public icon for claude.ai's connector list (branch `feat/public-icon`, cut from `63b28f0`; on origin/main)

**How claude.ai picks a custom connector's icon** (not documented by Anthropic; from the open report anthropics/claude-ai-mcp#152 and our own probe): it asks Google's favicon service for the connector's registrable domain (`google.com/s2/favicons?domain=imcp.dev`), once, when the connector is added. `serverInfo.icons` (MCP 2025-11-25, SEP-973) is not read for custom connectors. Google already returns a 64 px iMCP icon for imcp.dev, so the placeholder in the connector list is most likely the icon cached from when the connector was added. Removing and re-adding the connector is the way to refresh it.

**What changed**: the four public assets in `App/PublicIcons/` are regenerated from `App/AppIcon.icon` (actool render, cropped to the tile, knot at 0.92). The initialize result now carries `title` "iMCP", `websiteUrl` and `icons` (`/icon-512.png`, `/icon-192.png`) on the public host the client reached (`IdentityTransport` in PublicSite.swift, since swift-sdk 0.12.0's `Server.init` can't set them; the fix is on swift-sdk main but unreleased). Local socket sessions use the Cloudflare hostname from the bootstrap, if any.

**Verified**: scheme imcp-serverTests, PublicSiteTests, ServerIdentityTests (new, 5), MCPInitializeCompatibilityTests, SocketTransportTests: 33 of 33. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded. `swift format lint --strict` clean on the changed files.

**Not verified live**: a fresh add or re-add of the connector in claude.ai (the app has to be rebuilt and running, so the new assets are served at imcp.dev; Google's cache for imcp.dev may lag).
## 2026-12-01 - Tappable links and link cards in Notes writes (branch `feat/notes-links`, cut from `63b28f0`; on origin/main)

**Cause**: Notes links an address only while a person types it. Every iMCP write path put addresses in as plain text: the scripting tools (`notes_create`, `notes_update`, `notes_append`) sent escaped text with no `<a href>`, and Markdown links became "label (address)" text. The private paths (`notes_append_rich`, `notes_create_markdown`, checklist add, table create, `notes_edit`) built attributed strings with no link attribute. The attribute Notes stores is `NSLinkAttributeName` with an `NSURL` (the bridge already read it in `editParagraphs`, TopoText decodes it from the run's link field 9, and the app's own paragraph-link code never wrote one).

**What changed**:
1. `NotesLinks` (NotesWriting.swift) finds addresses with `NSDataDetector`; the private bridge has the same rule in `IMCPNotesRules linkRangesInText:`. Kept: `http://`, `https://`, `mailto:`, `www.`, bare mail addresses. A bare domain is left as text because the detector takes file names such as `readme.md` for one.
2. Scripting paths: plain text and Markdown (paragraphs, quotes, headings, list items, table cells, Markdown link addresses) emit `<a href>`; code spans and fenced code stay text. `linkify: false` on `notes_create`, `notes_update`, `notes_append`.
3. Private paths: `linkify` (default true) on `notes_append_rich`, `notes_create_markdown`, `notes_checklist` add, `notes_table` create, `notes_edit`. The bridge adds the link attribute through `IMCPNotesRules linkedAttributedString:inRange:added:`, skipping existing links and attachments. For `notes_edit` only the hunks' added text is linked, and the read-back compares against the linked paragraphs. Results carry `linksAdded`.
4. Link cards: `notes_link` action `insert_url` (`url`, `card` default true, `label`). The app fetches the preview with `LPMetadataProvider` (10 s timeout plus 8 s for the pictures), archives the metadata, and the bridge creates the URL attachment (`addURLAttachmentWithURL:`), sets title and archived metadata, adds the preview image for iPhone, and puts the attachment glyph on its own line at the end. When the fetch fails or `card` is false it appends a link line instead and the result has `cardNote`.

**Limits**: a card goes at the end of the note only; its summary is not set (LPLinkMetadata has no public summary); `notes_edit` does not link addresses already in the note or ones cut by a hunk boundary; `readme.md` style names and bare domains are not linked.

**Verified**: scheme imcp-serverTests, classes NotesWriteTests, NotesPrivateTests, NotesEditTests: 148 of 148 (the old Markdown-link test now expects linked addresses). Release build of iMCP with `CODE_SIGNING_ALLOWED=NO`. `swift format lint --strict` clean on the changed Swift files.

**Not verified live**: whether Notes keeps `<a href>` from scripting as a link on this macOS, the attribute on a real note through each private path (the intermediate Markdown form in `notes_create_markdown` and the table-cell text in `notes_table` are the least certain), link cards (preview fetch, the attachment glyph, how iPhone draws the card after sync).

## 2026-12-01 - OAuth scopes, phone full access, accessories_list limit, Music playlist switch (branch `feat/oauth-scopes-decisions`, cut from `00f8be0`; on origin/main)

**What changed** (one commit per item):
1. OAuth scopes (fork issue #3). Metadata lists `mcp`, `mcp:read`, `mcp:write`. `/authorize` takes a space-separated `scope`: none or `mcp` or `mcp:write` is a full request, `mcp:read` alone is read-only, anything unknown is refused with `invalid_scope` before the owner is asked. `OAuthApprovalRequest` carries `requestedScope`; the dialog's read-only toggle starts on unless the app named `mcp:write`, and for `mcp:read` it is locked on (also enforced in `setDecision`). Token response `scope`: `mcp:read` for a read-only grant, `mcp mcp:write` for a full one (stored on the grant as `OAuthGrant.scope`). A grant saved before this has no scope and keeps answering `mcp`. Refresh keeps the scope; asking for less narrows the grant for good (read-only from then on); asking for more is `invalid_scope` and does not rotate the token.
2. Phone approvals (fork issue #8). Mac setting "Let iPhone approvals grant full access" (Settings > iPhone & iPad, key `iPhoneApprovalsGrantFullAccess`, default off). On, the phone's approve menu offers Read-only or Full access (`RemoteApprovalRequest.offersFullAccess`, `RemoteApprovalDecision.approveFull`); a request for `mcp:read` never offers it. The Mac checks the setting again when the answer arrives, and the broker ignores `approveFull` for a request that did not offer it. Off, nothing changes.
3. `accessories_list` loses the fork's `limit` argument (revert of 3821685). AGENTS.md and README never mentioned it.
4. Music playlist tools follow the service's "Allow tools that make changes" switch; the `musicPlaylistWritesEnabled` setting, its row and its gate are gone (a stored value is ignored). README and AGENTS.md updated.

**Verified**: scheme imcp-serverTests, OAuthTests (with the new scope tests), RemoteApprovalTests, the RemoteAccess test classes, MusicTests, MusicPlaylistWritesTests, ServiceWritesTests, HomeToolsTests, MobileLinkTests: 266 of 266. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded. `swift format lint --strict` clean on the changed files.

**Not verified live**: the approval dialog with each scope, the phone's approve menu, a real client sending `scope`.

## 2026-12-01 - Connection notifications (branch `feat/connection-notifications`, cut from `d053cdc`; on origin/main)

**What changed**: the "Client Connected" banner now says who connected and how, and Settings > General > Notifications has a "Connection notifications" picker (key `connectionNotificationMode` in UserDefaults): "Every connection" (the old behavior), "First connection from an app" (default), "Off". First connection: a client is announced the first time it connects after launch, then stays quiet while one of its connections is open and for 10 minutes after its last one closed (`ConnectionNotificationCoalescer`, a pure type). Content comes from `ConnectionNotificationContent`: title "Claude Code connected" (a signing identifier shows its last part), line 1 the route (this Mac with signer or unsigned, tailnet device name, internet), line 2 the trust (already trusted, iMCP credential, access token, OAuth). Remote sessions (tailnet, Funnel, Cloudflare) now notify too, through `RemoteAccess.setSessionStartedHandler`; before, only local auto-approved connections did. Thread identifier stays per client.

**Not done**: no banner after the approval dialog (the person just clicked it), none for the paired iPhone (it is not an MCP client), and no tool count (the offered list needs a per-client gate and is built later, on `tools/list`).

**Verified**: scheme imcp-serverTests, ConnectionNotificationTests (8) plus RemoteAccess test classes: 45 of 45. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded. `swift format lint --strict` clean on the changed files.

**Not verified live**: real banners, the picker in the running app, remote session banners, notification permission (requested only after an "always allow" approval, as before).

## 2026-12-01 - messages_send_attachment staging through the helper (branch `fix/messages-attachment-staging`, cut from `6043ec0`; on origin/main)

**Cause**: the sandboxed app wrote the file into `~/Library/Messages/Attachments/iMCP/` itself. The entitlement exception for `/Users/*/Library/Messages/` did not make that write work on the signed build (live error: "You don't have permission to save the file ... in the folder iMCP"), and Full Disk Access does not lift the App Sandbox. The folder is Messages' own Attachments folder, which is where Messages reads a file it is handed to send.

**What changed**: the unsandboxed helper stages the file. New XPC method `stageFile` (protocol version 7 to 8) with `StageFileRequest` (`stage` or `remove`) and `StageFileResponse`; the request never names a folder. `MessagesFileStaging` (in HomeHelperXPC.swift, shared by app and helper so it is testable) holds the decisions: fixed folder, plain file names only, a UUID folder per file, `remove` only for a file one level inside a UUID folder directly under the staging folder, and every `stage` first sweeps folders older than an hour (folders it didn't make are left alone). `MessageService.AttachmentStager` (default `.helper`, replaceable in tests) calls `HomeService.stageFile`; a failed send removes its staged copy through the helper. A sent file is not removed at once, since Messages may still read it; the sweep removes it on a later send. The confirmation dialog is unchanged. No entitlement change, so the app sandbox is not widened.

**Needs**: a signed build (the helper only accepts a client signed by its own team), and the helper running with Full Disk Access, since it writes under `~/Library/Messages`. The helper is rebuilt and embedded with the app, so protocol 8 matches.

**Verified**: scheme imcp-serverTests, MessagesTests, MessagesStoreTests, MessagesFileStagingTests, HomeXPCProtocolTests, HomeHelperIdentityTests: 101 of 101. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded.

**Not verified live**: the helper write under `~/Library/Messages` (needs the helper's Full Disk Access), Messages accepting the file from there, the sweep on a real folder.

## 2026-12-01 - Notes live-check bugs (branch `fix/notes-live-bugs`, one commit per bug)

**What changed**:
1. `notes_move` and `notes_batch_move`: the script set `moved` from the move command's result, which Notes doesn't return, so the move happened and the call failed. It now moves, reads the note's id afterwards (finding the note in the target folder by name and creation date when the old id is gone), and returns that.
2. The destination `folder` also takes a folder UUID or `x-coredata://` id (`NotesOrganizeInput.moveTarget`, mapped like note ids).
3. `notes_list_attachments`: a field with no value (a table's name) was a `missing value`, which the runner dropped, so the list was not a multiple of 5. The script reads each field in a `try`, and the runner keeps an empty string in the item's place.
4. `notes_save_attachment` and `notes_show_attachment` accept the UUID that `notes_attachments` reports as `@id`: new `NotesIDKind.attachment` (`ICAttachment`), same table lookup as notes.
5. `notes_folders` leaves out folders that sit under a Recently Deleted folder, unless `includeRecentlyDeleted` is true.
6. Notes coming forward: see the list below. Changes: the launch guard now starts right after the launch (not after the launch finishes), runs 10 seconds, gives the front back to the app that had it, and hides Notes; Notes engine calls that only read are now held through `AppLauncher` too.
7. `notes_table` create: not reproducible from code. The Swift side checks the content hash and reads the revision before the bridge call, and `table.create` checks the revision before `addTableAttachmentWithText:`; nothing is written before a check. A stale error with an extra table fits two table calls running at once: both pass the checks, the first writes, the second gets `stale`. No change made.

**Everything that can raise Notes**: the four `activate` lines in `showNote`, `showFolder`, `showAccount`, `showAttachment` (intended; a test now fails if any other handler says activate, reveal or show). `notes_paragraph_link` action `open` (`NSWorkspace.open` of a notes:// link; intended, it is an open tool). `AppLauncher` launch (`activates = false`, `hides = true`, tested). The Notes engine's own reads: the catalog held the app only for calls that change something, so an engine read could start Notes in view; now held. Not Notes: `NSApp.activate` in the debug snapshot, `NSWorkspace.open` for tel: and Mail drafts.

**Verified**: scheme imcp-serverTests, NotesOrganizeTests, NotesIDMapperTests, NotesTests, EngineTests, AppLauncherTests, NotesWriteTests, NotesEditTests, NotesPrivateTests, NotesInlineTests: 255 of 255. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded. `swift format lint --strict` clean on the changed files.

**Not verified live**: move result id for a move to another account; a table's list reply; the attachment UUID against a real database (ICAttachment is assumed to be the entity of the `@id`); which folders count as deleted on the real library; whether the guard stops Notes coming forward.

## 2026-12-01 - notes_edit set_style (branch `fix/notes-live-bugs`)

**What changed**: `notes_edit` takes `set_style` (paragraph index or `containing`, `style`, optional `clear_bold`): title, heading, subheading, body, monospaced, bulleted, dashed, numbered, checklist. It is a call of its own (mixing it with other edits is refused, `set_style_alone`), is refused for a paragraph that holds U+FFFC, and `title` only for the first paragraph (`title_not_first`; Notes names the note from it, and whether it keeps a Title further down was not checked). TopoText's NoteEditor can't restyle (0.4.1 has body, bulleted, numbered, checklist only), so the bridge does it: new action `edit_restyle` copies the paragraph's attributed substring, sets `ICTTParagraphStyle` style (setStyle:, todo cleared or a new unchecked todo for checklist), optionally rebuilds each bold `ICTTFont` run with hints & ~1, and applies it with `replaceCharactersInRange:withAttributedString:options:error:`. Guards as `edit_apply`: revision, saved-bytes SHA, text SHA, paragraph text, stable replica; fresh-context readback checks text, the paragraph's style, every other paragraph's key, attachments, and bold; `verifyDetail` on failure. Dry run is computed from the snapshot and writes nothing. Style numbers read from the framework on this Mac: title 0, heading 1, subheading 2, body 3 (default), monospaced 4, lists 100 to 103; font hints 1 bold, 2 italic.

**Verified**: scheme imcp-serverTests, NotesEditTests, NotesPrivateTests, AppLauncherTests: 105 of 105. Release build of iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded.

**Not verified live**: `edit_restyle` has never run against Notes. Check on a scratch note with an image: heading with and without clear_bold, title on line 1, a list item to heading, then reopen in Notes.

## 2026-12-01 - Notes coverage gaps (#9) (branch `fix/notes-coverage-gaps`, cut from `f7ba25e`)

**What changed**:
- `notes_fetch` takes `quickNote` (true or false) beside `locked`, `pinned` and `shared`. TopoText doesn't expose the flag, so `NotesIDTable.quickNoteUUIDs` reads `ZISSYSTEMPAPER = 1` from the note rows, the same way `sharedNoteUUIDs` does for `shared`. Quick Note drafts with no folder are not notes any tool lists, so they never match; a database without the column fails the filter with the usual "unexpected layout" error.
- `notes_stats` takes `sync: true` and then adds `syncStatus`: per account, `notes`, `uploadPending` (the note or an attachment waits to upload), `notePending`, `attachmentsPending` and `unknown`, plus `total` and `truncated`. New bridge action `sync.status` reads each note's existing `cloudSync` source (`needsToBePushedToCloud`) through a fresh context, never forces a sync, skips folderless notes, and stops after 20000 notes. It needs Private Notes features; without them `syncStatus` is `{available: false, reason}` and the statistics still return.
- Audio transcripts: not built. Notes does store them (on the audio attachment row, `ZMERGEABLEDATA1`, a CRDT protobuf), but TopoText 0.4.1 documents that it doesn't read them and has no public API for them; NotesIDTable only maps ids.

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, NotesTests, NotesIDMapperTests, NotesPrivateTests, NotesEditTests, NotesInlineTests : 152 of 152 passed. The iMCP scheme builds in Release with `CODE_SIGNING_ALLOWED=NO`. `swift format lint --strict` clean on the changed Swift files (NotesPrivateTests.swift was reformatted: it had 9 existing violations).

**Not verified live**: the `sync.status` bridge action (compiled, never run; it walks every note, so check its time on the real library); `quickNote` against a real store with Quick Notes.
## 2026-12-01 - Idle remote-session sweep test (#12, branch `fix/idle-sweep-test`, cut from `f7ba25e`)

**What changed**: `RemoteAccessBindingTests.testStartingASessionClosesSessionsThatWentIdle` starts a session, ends its initialize stream, waits past a 50 ms idle timeout, starts a second session, and checks the first now gets 404 and the second 200. Two small seams in `RemoteAccess.swift`: `RemoteAccessServer(idleSessionTimeout:)` (default is `sessionIdleTimeout`, so no behavior change; used by `closeIdleSessions`) and `streamEnded(sessionID:)` is no longer `private`, because `respond(to:from:)` returns the initialize SSE stream without the connection layer that normally reports its end, and a session with an open stream is never idle.

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, class RemoteAccessBindingTests: 6 of 6 passed. With the `closeIdleSessions()` call removed from `startSession`, the new test failed (200 is not equal to 404). `swift format lint --strict` clean on both files.

**Not verified**: the node loop's own call to `closeIdleSessions()` (not covered by this test); the real 60-minute timeout.
## 2026-12-01 - Reminder lists: hold the Reminders engine while a list is hidden (#11)

**What changed** (branch `fix/reminder-lists`, second commit; not pushed):
- `EngineCatalog.heldTools(listsHidden:)` and `listHoldRefusal(for:listsHidden:)`: while any reminder list is hidden (`CalendarSelection.hidesAnything` on the reminder-list store), every tool of the Reminders engine is left out of ListTools and a call to one is refused with "Some reminder lists are hidden from iMCP in Settings, under Reminders, and <tool> can't leave them out, so these tools are off until every list is shared again." The hold covers engine tools that a native tool also covers, because a covered tool can still be called. It applies after the retirement check and before the per-tool switch in `ServerController`. Nothing changes while every list is shared. This closes the engine gap in the entry below until remctl can honour a list allow-list itself.
- `reminders_show` now runs the same list check as the private tools (`ReminderListGate`) on the reminder id in the link before opening it. It is refused for a reminder in an unshared list, and for any link while a list is hidden and EventKit lacks full access.

**Verified**: tests for both states of the hold (all shared, one hidden), the store's `hidesAnything`, and `reminders_show` (opens while shared, refused while a list is hidden and Reminders access can't be checked); results in the final report.

**Known gaps that remain**: a smart list's raw `filter` (reminders_smart_lists list/create) is returned as stored and is not checked against the shared lists; `reminders_templates` apply creates a new list that follows "Show new lists automatically" (hidden when that is off), and a template made from a shared list keeps its reminders.

## 2026-12-01 - Reminder list selection (#11, "Reminder lists: apply CalendarSelection model")

**What changed** (branch `fix/reminder-lists`, cut from `f7ba25e`; not pushed):
- `CalendarSelection` now serves reminder lists too, since a list is an `EKCalendar`. `CalendarSelectable` gained `selectionKind` (default `.calendar`; `EKCalendar` reports `.reminderList` when it only allows reminders), and `CalendarSelectionError.notShared` carries it, so the message names "reminder list" and points to Settings, Reminders. `CalendarSelectionStore.reminderLists` keeps its own choice under `reminderListSelection`, separate from `calendarSelection`. Missing key shares everything (nothing changes for existing users); a corrupt value shares no list, as for calendars. New lists follow "Show new lists automatically", as new calendars do. `CalendarSelection.hidesAnything` is the fast path. The `EKCalendar` conformance moved from Calendar.swift to CalendarSelection.swift because Reminders.swift is compiled into the test target and Calendar.swift is not; `groupedBySource` is the former `calendarsBySource` body, shared.
- Public tools (Reminders.swift): `reminders_lists`, `reminders_fetch`, `reminders_search`, `reminders_today`, `reminders_upcoming` and `reminders_overdue` read only the shared lists (a `lists` name or `list`/`list_id` that matches only an unshared list is an error, not an empty result; with nothing shared EventKit is not asked). `reminders_get`, `reminders_update`, `reminders_delete`, `reminders_complete`, `reminders_delete_batch` refuse a reminder in an unshared list (the batch result also leaves out that reminder's title and list). `reminders_create` and `reminders_update` refuse an unshared target list, and `create` refuses when the default list for new reminders is unshared. `reminders_lists_get`, `_update`, `_rename`, `_delete` resolve through the same lookup, so an unshared list is refused by name or identifier; an unshared list no longer counts toward an ambiguous name. A list that `reminders_lists_create` makes is marked shared so the client can use it, even while new lists are hidden.
- Private tools (`ReminderListGate` in RemindersPrivate.swift, run before the bridge): a call whose `id`, `parent_id`, `list_id`, `list` or `add_lists` names an unshared reminder or list is refused; a list name shared with any unshared list is refused; `reminders_groups` delete is refused when the group holds an unshared list (delete moves its lists out); a group's `lists` in replies leaves out unshared ones. While any list is hidden and EventKit lacks full access, every private call is refused. While everything is shared, none of this runs.
- Settings: the Calendar selection pane is now one view used for Reminders as well ("Reminder Lists", "Show new lists automatically"). README section added.

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, RemindersQueryTests, CalendarSelectionTests, RemindersPrivateTests, EngineTests, EngineGuardTests: all passed (counts in the final report); Release build of scheme iMCP with `CODE_SIGNING_ALLOWED=NO` succeeded; `swift format lint --strict` clean on the changed files. New tests cover the error text and kind, separate storage, corrupt value, `hidesAnything`, and the private gate (refusals, shared pass-through, group list filtering, group delete, unchecked access).

**Not verified**: the Reminders.swift tool paths themselves (they need a real EventKit store; only the selection and gate logic is unit tested); the Settings pane (compiled, not looked at); EventKit behaviour of `reminder.calendar` for a reminder fetched through a second `EKEventStore` (batch delete uses one).

**Known gaps** (need Oliver or the engine):
- The bundled engine's tools (`remctl_*`, including `remctl_read` and `remctl_workspace_mutate`) read and write Reminders through their own process and know nothing of the choice. None is covered or retired yet, so while a list is hidden they can still reach it. Fixing it needs either remctl support (a list allow-list passed through the engine environment, e.g. from `Scripts/reminders-engine.json`, honoured by `remctl` and `remctl-bridge`) or an iMCP-side hold that withholds the uncovered engine tools while any list is hidden. The hold is a decision for Oliver; not done here.
- `reminders_show` opens a reminder's deep link in the Reminders app without a list check (it reads nothing back).
- A smart list's raw `filter` and tag counts are not filtered; `reminders_templates` apply makes a new list that follows the new-list setting.

**Live checks needed** (with a throwaway Reminders account or a test list, not real data): hide one list in Settings, then confirm `reminders_lists`, `reminders_fetch`, `reminders_search` and the three views omit it; `reminders_create` into it, `reminders_update` moving a reminder into or out of it, and `reminders_delete`/`_complete` on its reminders all return the "isn't shared with iMCP" error; turn "Show new lists automatically" off, add a list in Reminders, and confirm it stays hidden until turned on; with Private Reminders features on, confirm `reminders_tags`, `reminders_groups list` and `reminders_groups delete` honour the choice; confirm default users (no choice made) see no change.
## 2026-12-01 - Engine calls open their app only when the tool needs it (#11, branch `fix/engine-needs-app`, cut from `f7ba25e`)

**What changed**: An engine description may now carry `needsApp`, a map from a tool's offered name to a boolean. `EngineSpec.holdsApp(for:readOnly:)` decides whether `EngineCatalog` holds the engine's app open through `AppLauncher` for a call: a tool that only reads never does, a tool marked `false` doesn't, and any other tool does, as before. A description without the field behaves exactly as it did. The Reminders description lists its tools: reads and exports are marked `false`, and every change `true`.

**Decisions made**: The field can only turn the hold off for a tool that changes things; it never opens the app for a read. A tool without an entry needs the app, so a stale or partial map is safe. The key is the name that iMCP offers, like `relays` and `covered`.

**Verification**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests: EngineTests, EngineGuardTests, AppLauncherTests and the new EngineNeedsAppTests, 43 tests, 0 failures. The new tests cover decoding (absent, true, false), the decision, and a catalog call that opens the app only for the tool that needs it, against a stand-in workspace.

**Not verified live**: a real engine call with its app closed. Nothing was installed or launched.

## 2026-12-01 - Security review fixes (#4) (branch `fix/security-review`, cut from `f7ba25e`; on origin/main)

**What changed** (one commit per finding, each with tests):
1. Approval flood over Funnel: with no sender address, `startPending` keys supersede, the denial cooldown and the per-sender pending cap by `client_id` (key `"<client_id>|"`). One app holds one waiting request and one dialog (the superseded one is closed through the cancel handler). Keyed by sender and app where the address is known, unchanged. The earlier rule (an unknown sender can't silence or replace another request) is gone on purpose: a stranger who knows a client_id can now silence that app for the cooldown. A registered client_id is a random secret; a metadata-document client_id is a public URL, so that case is open.
3. Metadata client IDs: `OAuthEndpoints.handle(allowsMetadataClients:)`. `RemoteAccessServer` passes `false` for the Cloudflare hosts. `/authorize` answers 400 with a page that names `POST /register` and never calls the fetcher; the authorization server metadata on those hosts says `client_id_metadata_document_supported: false`. Funnel and the tailnet are unchanged.
4. Open redirect: `/authorize` errors after the client and redirect checks (`fail`, including the cooldown `access_denied`) redirect only if `OAuthAuthority.hasApprovedGrant(clientID:)`. Otherwise they show the error page. A client whose only grant was revoked counts as never approved. The redirect after the owner denies or lets a pending request expire (`continuePending`) follows the same rule (added afterwards; `PendingOutcome.denied` carries the client ID).
5. Peer merge: `mergePeerSnapshot(_:publicResources:)` (required argument; `FailoverController` passes the tunnel's active hostname and aliases as `https://<host>/mcp`). Peer grants for any other resource are dropped, `clientName` goes through `ClientName.sanitized`, and only the first `maximumPeerGrants` (500) are read. `FailoverPeerClient` refuses an answer over 4 MiB (`maximumResponseBytes`, error `tooLarge`); the default transport streams and stops at the limit. Tombstones are not capped.
7. Peer replay: signed material now includes a random nonce (`X-iMCP-Peer-Nonce`, 16 random bytes in hex) and the version string is `imcp-peer-v2`. `FailoverPeerService` keeps a `PeerNonceCache` (4096 entries, each kept until its request could no longer pass the 120 s window; refuses new requests when full, only after the signature checks out). A request without a well-formed nonce, such as one from a Mac on the old build, gets the usual 404 and a log line. Both Macs must run this build.
2 (partial). Consent phishing: `OAuthApprovalRequest.isNewSelfRegisteredApp` (client_id from `/register` and no grant for it) shows "New app that registered itself. Approve only if you just started connecting it." in the Mac window and the iPhone prompt details. The code-matching flow is untouched.

**Not changed (as asked)**: refresh grace window, bootstrap secrets, reserved-slot logic.

**Not verified live**: the approval window's new line (compiled, not looked at); a real Funnel or Cloudflare request; two Macs syncing with the nonce.
## 2026-12-01 - OAuth items from #3 (branch `fix/oauth-items`, cut from `b435209`)

**What changed** (one commit per item, each with its own test):
1. Loopback redirects: `OAuthAuthority.redirectURI(_:matches:)` ignores only the port for `http` URIs on `127.0.0.1`, `[::1]` or `localhost`, per RFC 8252 section 7.3. Scheme, host (not interchangeable), path and query must match exactly, and a port outside 1 to 65535 is refused. `/authorize` uses it; the code stays tied to the presented URI, so `/token` still compares exactly.
2. Custom schemes: `isAllowedRedirectURI` accepts a reverse-DNS scheme (at least one dot, lowercase letters, digits and hyphens, no empty or hyphen-edged part), so `claude://` and `vscode://` stay refused. The approval request gets `redirectsToCustomScheme` and a display host of `scheme:` where there is no host. The Mac window and the iPhone prompt keep the full redirect URI and add a warning.
3. CORS: discovery (3 paths), `/register` and `/token` only. A preflight (OPTIONS with `Origin` and `Access-Control-Request-Method` equal to the path's method) gets 200 with `Access-Control-Allow-Origin: *`, the one method plus OPTIONS, `Content-Type, MCP-Protocol-Version`, and `Max-Age: 600`. No `Allow-Credentials`, no `Authorization` header. Responses to requests that send `Origin` carry `Allow-Origin: *`. `servePublic` skips the Origin check for those paths only (the Host check stays); `/authorize` and `/mcp` keep the full check. This changes the earlier test that expected a cross-site `/token` to get 403.
4. Refresh tokens: `OAuthAuthority(refreshLifetime:)` (default none, so no behavior change) ends a grant whose refresh token sat unused that long, counted from the last rotation. The previous token is accepted once within 60 seconds of rotation (`refreshGraceWindow`): that rotation retires the new token too and sets `OAuthGrant.graceRotatedAt` (optional, so old saved grants decode), so presenting either earlier token afterwards ends the grant. Rotation is unchanged.
5. Clients: dynamically registered clients are saved in a third Keychain item beside the grants and tombstones (`OAuthClientRecord`, `loadClients`/`saveClients` with no-op defaults). A failed save or read never blocks registration, and an unreadable store is never overwritten. The peer snapshot gains an optional `clients` array: an older Mac ignores it, and an older Mac's snapshot has none. A peer's records are validated like a registration and added only if there is room (never evicting).
6. Reserved slots: of `FunnelPolicy.maximumConnections` (16), the last `reservedConnections` (4) serve only requests with a bearer token, plus `POST /token`, so a client renewing its sign-in is never turned away (decided 2026-12-01). A connection that takes one waits 3 seconds for its first request, gets 503 with `Retry-After` for a request with no token, and can't upgrade to the mobile WebSocket. A wrong token still gets the normal 401.
7. `lastUsedAt`: `authenticate` schedules one save 60 seconds after the first use (`lastUsedSaveDelay`), shared by every use until then, and notifies the change handler. A failure is logged only; nothing is written over grants that couldn't be read.

**Decisions made**: `*` for the allowed origin (these paths use no cookie or bearer token, a wildcard can't carry credentials, and registration is already open to every sender). Custom schemes stay reverse-DNS only, as in the triage. The reserve is for requests with a token, so a client's refresh or discovery request is also refused while 12 anonymous connections are held; it retries after the 5 seconds in `Retry-After`.

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests: all seven items' tests passed (137 of 137 in the OAuth and remote-access classes) before the rebase; rerun after the rebase onto the Reminders merge.

**Not verified live**: a claude.ai connector over Cloudflare or Funnel; a real browser MCP client doing the preflight and token call (only the HTTP responses are unit-tested); the approval window's new warning line (compiled, not looked at); the Keychain item for clients (tests use the in-memory store).
## 2026-12-01 - Reminders switches (#17) and the code part of M0 (#18)

**What changed** (branch `fix/reminders-switches`, cut from `origin/main` at `b435209`; not pushed):
- #17 item 1: `RemindersPrivate.coveringTools` drops the private tools from the offered set while "Private Reminders features" is off, and the ListTools handler passes the result to `EngineCatalog.coveredTools`. Item 2: documented as intended (a switched-off native tool isn't offered, so the engine tool comes back) in `coveredTools` and the README, and pinned by a test. Item 3: `EngineCompanions.registerReminderTools` registers `reminders_show` with or without the engine. Item 4: README text and a test that no engine tool name has a native gate; behaviour unchanged.
- M0 plumbing: manifest field `retired` (tool to replacement names) in `EngineSpec` and `EngineSurface` (a saved surface without it still loads). Retired tools are never listed, a call is refused naming the replacement, and a relayed change that names one is refused. No tool is covered or retired yet.
- M0 `reminders_status`: read-only, reads no reminder. Reports access, changes allowed, Private Reminders features, switched-off Reminders tools, engine coverage and retirement, and the ReminderKit check.
- M0 probe: bridge action `probe` looks up 21 classes and the selectors the bridge calls, with no `REMStore`. It runs from `reminders_status` only while Private Reminders features is on. Run in a scratch harness that includes the bridge file, on macOS 27.3 (26C5047e): 50 checked, none missing.
- M0 safety fixes: personal place labels `my place`, `gym`, `my gym`; blocked link schemes now include `ftps`, `telnet`, `vbscript`, `ws`, `wss`, plus refusal of credentials in a URL, spaces and control characters, `localhost.`, and a DNS check (a host that resolves to nothing or to a local, private or reserved address is refused before the bridge); `reminders_sections` action `unassign` (an obsolete membership); an update that moves a timed due date moves absolute alarms that sat on the old due time (all of them must match), removes them for a date-only or cleared due date, and leaves any other mix alone; `location_alarm` on `reminders_update` replaces only location alarms.

**Decisions left for Oliver** (each stopped at a seam): engine writes and "Private Reminders features"; `url` meaning; unknown list name on create; token and grant migration; remote `reminders_show`; widget and resources; subscriptions; live-test venue; database-read exception. The two seams in code: no `covered` or `retired` entry in `Scripts/reminders-engine.json`, and `reminders_show` is not local-only.

**Not done in M0**: deep link in and out on native records; the switch migration and token migration; a per-tool counter for retired tools; the live probes (data views, image attach, database open).

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, EngineTests, EngineGuardTests, RemindersQueryTests and RemindersPrivateTests: 113 of 113 passed. The iMCP scheme builds in Release with `CODE_SIGNING_ALLOWED=NO`. `swift format lint --strict` clean on the changed Swift files.

**Not verified**: nothing ran against Reminders. `apply` in `Reminders.swift` (alarm carry, `location_alarm`) and the status tool's closure are compiled but not unit tested, because they need an `EKEventStore`. The `unassign` bridge code is untested against a real store: the obsolete-membership approach is from the signature of `REMMembership` and needs the live check below. The probe table was checked only in the scratch harness, not inside the app.

**Live checks needed** (throwaway list "iMCP test", Oliver's approval each time): `reminders_status` from a client with Private Reminders features on and off; `unassign` on a reminder in a section, then read it back with `reminders_get_private`; a timed reminder with an absolute alarm at its due time, moved by `reminders_update`, then a date-only move; `location_alarm` on a reminder that has a time alarm; `reminders_add_link` with a name that resolves publicly, and one that doesn't resolve.
## 2026-12-01 - notes_edit: one stable sync identity (#22)

**What changed** (branch `fix/stable-replica`, cut from `b14b963`): `edit_apply` now attributes every edit to one replica UUID that iMCP keeps per install (`NotesReplicaIdentity`, key `notesEditReplicaID` in the app's defaults) and passes as `replicaID`. The bridge's `useEditReplica` sets it with `-[ICNote setCurrentReplicaID:]` before the note's document loads, and with `-[ICTTMergeableString setReplicaUUID:]` plus `resetLocalReplicaClocksToTimestampValues` when an earlier read already loaded the document. `NotesEditTests.swift` was also reformatted so `swift-format lint --strict` passes (it failed on the base).

**Why**: disassembly of NotesShared shows `-[ICNote document]` builds the mergeable string with `initWithData:replicaID:[self currentReplicaID]`. `currentReplicaID` returns its ivar if set; otherwise it asks the account (`-[ICAccount replicaIDForBundleIdentifier:]`, which answers only for a main-queue context) for the replica stored for `[[NSBundle mainBundle] bundleIdentifier]`. That table holds only com.apple.Notes and its two extensions (`+[ICCloudSyncingObject bundleIdentifiersWithReplicaID]`, run in a probe), so iMCP gets nil and Notes uses `[NSUUID UUID]`, cached per note object. Each helper launch, and each note object, adds a replica to the note's vector timestamp.

**Not verified**: nothing ran against Notes; the store was not opened. That the shared context is main-queue, and that the replica holds across a helper restart, are for the live check: `replicasBefore` and `replicasAfter` should stop growing once a note carries the stable replica.
## 2026-12-01 - Four small follow-ups (#11, #13)

**What changed** (branch `fix/small-items`, cut from `b435209`, one commit each):
- `Scripts/embed-engines.sh`: when a `check.sh` sits beside the engines folder, the script runs it first, so a stale folder fails the build step. No check script, no change in behavior.
- `AppLauncher.quitAppsIMCPOpened()`, called from the app's willTerminate path in `ServerController`: asks the apps iMCP opened to quit, as the grace-period quit does. An app in use or busy stays open; calls still holding an app don't keep it open. The main thread waits by running the run loop for up to 3 s, because the workspace calls need it.
- Messages: the attachment listing's `contentSize` is the file's size on disk when the file is readable (through the Attachments grant, inside `~/Library/Messages`), and chat.db's `total_bytes` otherwise. It now matches what `messages_attachment_read` returns for an unconverted file.
- The Notes coverage doc (`../iMCP-COVERAGE.md`, outside the repo) is now a tool-by-tool parity table against apple-notes-mcp, with each gap marked open or accepted (propose).

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, AppLauncherTests, MessagesStoreTests, MessagesTests and EngineTests: 99 of 99 passed (new: quit-on-exit test, on-disk size test). Release build of the iMCP scheme with `CODE_SIGNING_ALLOWED=NO`. `swift format lint --strict` clean. The embed check ran against a scratch copy of the assembled engines: current passed (exit 0), one altered file failed (exit 1), no check script behaved as before.

**Not verified**: quitting real apps on a real quit of iMCP, and the on-disk size against real Messages attachments (the sandboxed Attachments grant path). Both need a live run.
## 2026-12-01 - iPhone first-run guide (#7, iPhone part)

**What changed** (branch `feat/ios-onboarding`): New `iOS/Onboarding.swift`: a five-step SwiftUI guide (what iMCP for iPhone does, pairing with the Mac using the existing `PairingView`, Health and Alarms, approvals on iPhone, done). Health and Alarms each show the service's own disclosure first and call `PhoneBackend.setEnabled` only when the person taps, the same path as the toggle in the status screen. The approvals step has an "Allow Notifications" button. `iOS/App.swift`: `StatusView` opens the guide once (flag `hasSeenOnboarding` in `UserDefaults.standard`), never for a phone that is already paired or has a service on, and a "Setup Guide" row at the bottom of the status screen opens it again. The notification prompt that `StatusView` made at every launch now waits until the guide has been seen, so it no longer covers the guide. No new permissions or Info.plist keys. Strings are plain `Text` literals, as in the rest of the iOS app (it has no String Catalog).

**Verified**: `/usr/bin/xcodebuild -scheme "iMCP iOS"` for generic iOS Simulator with CODE_SIGNING_ALLOWED=NO: BUILD SUCCEEDED. `swift format lint --strict` clean on both files. Six `#Preview`s rendered with the Xcode MCP RenderPreview on an iOS 27.3 simulator.

**Not verified**: nothing ran on a device. To check on a device: the first-launch sheet appears and Skip/Done set the flag; Turn On Health and Turn On Alarms show the system prompts; notification prompt appears only from the guide; pairing sheet scans a code from the guide; VoiceOver order and labels; Dynamic Type at accessibility sizes on a small iPhone.

---

## 2026-12-01 - notes_edit sync checks, live

**Fixed during the live check**: the replica count read `allUUIDs`, but a note's timestamp is an ICTTVectorMultiTimestamp, which answers only `sortedUUIDs`. A note read in a fresh context also hasn't loaded its document. `replicaCountOf` now decodes the saved note data, with no replica of its own, and counts `sortedUUIDs` (checked offline on TopoText's sample documents first: 1 identity, then 2 after an edit).

**Verified live** (throwaway notes in "iMCP test notes_edit 2"):
- Upload: a note whose only change was a notes_edit later read `notePending: false`, `everPushed: true` in `cloudSync`, so the edit reached iCloud without a Notes relaunch. A note edited five minutes earlier was still pending, so Notes uploads on its own schedule.
- Replicas: 2, then 3 after the first edit of a new helper process, then 3 and 3. iMCP adds one sync identity per helper launch, not per edit.
- #21: two attempts to reproduce (a lone chip as the last paragraph, and a lone chip followed by a table) both verified. `verifyDetail` now reports the parts of a differing paragraph if it happens again.

---

## 2026-12-01 - notes_edit: verify detail, upload state, replica count (#21)

**What changed** (branch `feat/notes-edit-sync`, cut from `a87872e`):
- `verifyDetail` (diagnostic for #21, key unchanged): when `edit_apply`'s read-back differs, `verifyDetail` is now an object `{message, differingTotal, paragraphs}` (it was a string). `paragraphs` has at most 5 entries `{paragraph, textDiffers, expectedKey, savedKey, expected, saved}`; `expected` is the plan's decode, `saved` the fresh-context read. Each side has `style` (number), `indent`, `blockQuote`, `done`, `links` (`offset`, `length`, `url` = the link value's description) and `attachments` (`offset`, `id`, `uti`). Built in the same loop as the key (`editParagraphs(body, withComponents)`), so they can't drift.
- `cloudSync` on `notes_edit` writes (read after the save in the fresh context) and on `notes_structure` (bridge-backed; `notes_get` runs through scripting, so it is not there): `notePending` (`-[ICCloudSyncingObject needsToBePushedToCloud]`), `attachmentsPending` (count of `-[ICNote visibleAttachments]` plus `visibleInlineAttachments` whose `needsToBePushedToCloud` is true), `everPushed` (`-[ICCloudSyncingObject serverRecord]` non-nil), `inICloudAccount` (`isInICloudAccount`), and `uploadPending` (Swift-derived: true if the note or any attachment is pending, false only when both are known settled, else "unknown"). Anything unreadable is the string "unknown". No call forces a sync.
- `replicasBefore` (snapshot, so also dry runs) and `replicasAfter` (read-back): `-[ICNote mergeableString]`, `-[ICTTMergeableString timestamp]`, `-[ICTTVectorTimestamp allUUIDs]` count; "unknown" if a step is missing. An edit that changes nothing reports only `replicasBefore`.
- Tool descriptions of `notes_edit` and `notes_structure` explain the fields and polling.

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, NotesEditTests, NotesPrivateTests, NotesTests: 109 of 109 passed (new: verifyDetail shaping, replicas before and after, dry run before only, unknown cases, cloudSync on notes_structure). iMCP scheme Release build with CODE_SIGNING_ALLOWED=NO succeeded (compiles the bridge). `swift format lint --strict` clean on the changed Swift files.

**Not verified**: nothing ran against Notes. Whether `visibleAttachments`/`visibleInlineAttachments` return what is expected, whether `serverRecord` is nil for a never-pushed note, and whether `mergeableString.timestamp` is an `ICTTVectorTimestamp` in a fresh context are inferred from selector lists (`selectors.txt`, `listsel`), not observed. The live reproduction of #21 is still to do.

---

## 2026-12-01 - notes_edit live test

**Verified live** (installed build of feat/notes-edit, throwaway notes in "iMCP test notes_edit", iCloud): a fixture with a web link, a note-link chip, a table, an image, a 3-item checklist and a native tag.
- Dry run of all seven ops: correct previews, contentHash unchanged. Paragraph indexes match notes_structure.
- Real edits all `verified: true`, keeping 5 attachments and 1 link: replace_paragraph; replace_text before and after the web link, in one call and in two (the link stays on its own text); set_checked on and off; check then rename a checklist item; insert_paragraphs in four styles after a paragraph and at the end; delete_paragraph with through.
- Refused with clear messages: deleting the table, the chip and the tag; text that would remove the chip; a stale hash after a text change; a note in Recently Deleted.
- Edit while Notes shows the note: kept 70 seconds later.

**Open**: the first insert_text into a paragraph that held only a note-link chip wrote the right text but returned `verified: false`; a repeat verified. Upload to iCloud is unconfirmed: Notes' pending count stayed at 7 to 8 with Notes open, as for every out-of-process write today. A Notes relaunch moved them earlier. Follow-up the same day: relaunching Notes cut the pending count from 11 to 5, where it stayed even after typing in Notes, so the fixture most likely uploaded; that is inferred, since no tool reports one note's upload state. Test 15 passed: text typed in the Notes window, an iMCP edit, then more typing in Notes were all present a minute later, with the link, chip, table, image, tag and checklist states intact, and Notes showed iMCP's edit live. Replica growth (test 14) was not measured. The test notes and folder are in Recently Deleted.

---

## 2026-12-01 - notes_edit: change part of a note in place (#15)

**What changed** (branch `feat/notes-edit`): New private-API tool `notes_edit` (`NotesPrivateTools.edit`, pure half in `App/Services/NotesEditPlan.swift`, bridge actions `edit_snapshot`, `edit_decode`, `edit_apply` in `NotesSharedBridge.m`). It takes `id`, a required `expectedContentHash`, `dryRun`, and 1 to 20 flat `edits` (`op`: replace_text, delete_text, insert_text, replace_paragraph, delete_paragraph, insert_paragraphs, set_checked). TopoText 0.4.1's `NoteEditor` plans and validates against the note's saved ZDATA bytes (read by the bridge from a fresh Core Data context, with their SHA-256). Its bytes are never stored. Notes' own `ICTTMergeableStringVersionedDocument` decodes them in memory; the difference from the note's text becomes range hunks (aligned by paragraph, common start and end trimmed at scalar boundaries, split at attachments, refused if a hunk would cover U+FFFC, simulated against the edited text before use); and `-[ICNote replaceCharactersInRange:withAttributedString:options:error:]` applies them from the end of the note to the start inside the existing revision-guarded writing pattern, plus a check that the saved bytes still match the planned ones and that the live text matches the planned text. Then one save, and a read-back in a fresh context (`verified`, with the differing paragraph indexes when not). `dryRun` is a read: it works with "Allow tools that make changes" off (`NotesPrivate.isWrite` special case; the read-only definition says so). `notes_update`'s refusal text now points at `notes_edit`.

**Probe 0** (offline, no store, no note): Apple's decoder reads TopoText's gzip bytes, with a new or nil replica, and its text equals TopoText's for a plain and for TopoText's `RichNote` fixture, before and after an edit; paragraph styles and checklist state read correctly from it. It does not read gunzipped bytes (inflate error, empty text). So the dry run renders its preview from Notes' own decode, not from hunks applied in Swift.

**Decisions made**: Replacement text carries the attributes of TopoText's decoded string with the `TTTimestamp` attribute removed, so Notes sets merge timestamps itself. `position` of `insert_paragraphs` is an object (`{"end": true}`, `{"before": anchor}`, `{"after": anchor}`) to keep the schema free of `oneOf`. Paragraph identity for the plan is text plus a digest of paragraph style, indent, checklist state, links, and attachments, computed the same way on both sides.

**Not verified**: anything against a real note (not allowed in this task). Open until the live tests (issue15 design section 7): whether replacement keeps links and inline attachments, whether the edit syncs and Notes.app shows it without reverting it, whether the key digest treats unchanged paragraphs as equal in the live note (a false difference would refuse the edit, not damage the note), and paragraph numbering against `notes_structure`.

---

## 2026-12-01 - TopoText 0.4.1, handwriting text, and the store's time limit

**What changed** (branch `feat/topotext-041`): TopoText moves from 0.3.0 to 0.4.1 (`minimumVersion` in the project, `Package.resolved` at revision 2d0172d). The Notes tools now return handwriting text: `notes_attachments` entries and `notes_read`'s `imageText` entries gain `handwritingText` (the store's ZHANDWRITINGSUMMARY, text Notes recognized in drawings), trimmed, cut at 4,000 characters with `handwritingTextTruncated`, and first readings only (`firstReadings`, harmless if the text has no tab-indented lines; TopoText's docs don't say). `notes_fetch`'s `matchedIn` gains `handwriting`, matched over all readings, as TopoText's own search includes handwriting text (`SearchText.swift`). Tool descriptions updated.

**Decisions made**: The store's time limit is set explicitly to TopoText's default, 10 seconds per operation (a whole snapshot counts as one), in `notesStoreConfiguration`. It is short enough that a read transaction doesn't hold up Notes' WAL checkpoints, and iMCP's own scan budget (2,000 notes scanned, 500 bodies read) should fit inside it; that is reasoned, not measured. `timedOut` already reached the client through `StoreError`; it now has its own retryable message. No TopoText edit engine use.

**Noticed, not changed**: `project.pbxproj` has two `minimumVersion` lines in the Sparkle package reference (0.3.0 and 2.6.0), present on main before this work.

**Verified**: see the report for the build and test runs. **Not verified**: against real Notes data (not allowed in this task); the 10-second limit against a large real store.

---

## 2026-12-01 - Notes: matchedIn on notes_fetch results

**What changed** (branch `feat/notes-matched-in`): With a `query`, each note in the returned page has `matchedIn`, an array drawn from `title`, `text` (the body, including tags, table cells, link cards, and attachment titles and file names) and `imageText` (any attachment's recognized text, every reading). It mirrors TopoText 0.3.0's matching (`Database.match(_:in:)` in `Store/Database+Notes.swift`, and `Note.Content.searchableText` in `Store/SearchText.swift`, both internal to TopoText, so replicated): the query trimmed, found as a substring ignoring case and diacritics (`range(of:options:)` with `.caseInsensitive` and `.diacriticInsensitive`). The code is `noteMatchFields` and `NoteSearchTexts` in `NotesQuery.swift`; TopoText is untouched.

**Decisions made**: `matchedIn: []` when no one field contains the query (a preview-only match, handwriting text, or text spanning two fields); the field is omitted for a note whose contents can't be read (a locked note, a damaged one) unless its title matched, and the result's description says how many were left unchecked. Cost: only the notes on the returned page are examined, never the scanned ones. Contents a filter already read are kept on the page and reused; otherwise each returned note's contents are read once (at most `limit`, default and maximum as for the page).

**Verified**: `NotesTests`, see the command in the report. **Not verified**: against real Notes data (not allowed in this task).

---

## 2026-12-01 - Notes: return the text recognized in images (#20)

**What changed** (branch `feat/notes-image-text`): `notes_attachments` adds `recognizedText` to each image or scan entry that has text Notes recognized in it, and `notes_read` adds `imageText` (per attachment: `@id`, `kind`, `recognizedText`). The text comes from TopoText 0.3.0's `Attachment.recognizedText` (the store's ZOCRSUMMARY), so no new store reads and no TopoText fork. It is trimmed, omitted when empty, cut at 4,000 characters per attachment with `recognizedTextTruncated: true`. Descriptions say it is recognized text, not note text.

**Not done**: `matchedIn` on `notes_fetch` (matching happens inside TopoText's query; reporting the field would mean re-reading every matched note). `notes_get`, `notes_markdown` and `notes_list_attachments` are scripting-based and don't share this path. Handwriting text in drawings (`handwritingText`) is not included.

**Verified**: `NotesTests` (17 tests, 4 new) pass. **Not verified**: against real Notes data (not allowed in this task).

---

## 2026-12-01 - Live Notes checks on the installed build

**What changed**: Nothing in code. Main `1273168` (the #19 work above) was built in Release with the private engines, installed to /Applications, and checked against real Notes through `imcp-server`, using throwaway notes in a folder made for the test. The test notes are in Recently Deleted and the folder is removed.

**Verified**: `notes_append_rich` refused a missing, wrong and stale `contentHash`, then appended with the correct one, and the note's hash changed. `notes_delete` refused a missing, wrong and stale hash. Through the Notes engine, a paragraph edited in place on a note with a table, drawing, file, link card and four links kept every attachment and link on read-back (the #15 ask, met by the engine; iMCP's own `notes_update` still refuses rich notes). Turning off one Notes tool in Settings made iMCP refuse it while other Notes writes kept working.

**Not verified**: the `shared` filter, `notes_show_account` and `notes_show_attachment`; a guarded write refused after an edit made in the Notes window; sync to a second device. Engine defects found in this run are tracked in the private engines repo.

---

## 2026-11-30 - Notes: stale-note checks for the remaining writes, shared filter, show account and attachment (#19)

**What changed** (branch `feat/notes-reviewed-writes`):
- `notes_delete`, `notes_batch_delete`, and `notes_append_rich` require the `contentHash` that `notes_get` returns (`expectedContentHash`; `expectedContentHashes` keyed by id for a batch). A password-locked note has no hash and is deleted without one. `notes_checklist` add and set, `notes_table` create, `notes_native_tags` add, remove, and replace, and `notes_link` insert accept it.
- Deletes compare in Swift, then the script compares the plain text again in the run that deletes, as `notes_update` does.
- The NotesShared writes can't compute a hash of scripting's plain text. The bridge gives a revision of the saved note (`IMCPNotesRules revisionOfText:modified:blocks:`), the hash is checked through scripting, and the write is refused unless the note still has that revision, compared in the writing Core Data context just before the edit. That context is reloaded first if it is behind the saved note.
- `notes_fetch` has a `shared` filter, read from `ZSERVERSHAREDATA` on the note or any parent folder (`NotesIDTable.sharedNoteUUIDs`), because TopoText doesn't read sharing. The column is the one TopoText's store notes name.
- New `notes_show_account` and `notes_show_attachment` use Notes' scripting `show` command, which its dictionary lists for accounts and attachments.

**Decisions made**: Required where apple-notes-mcp required a hash (deletes, rich appends); optional elsewhere, as for `notes_append` and `notes_pin`. Breaking: callers of the three required tools must now read the note first.

**Verified**: `/usr/bin/xcodebuild test`, scheme imcp-serverTests, the six Notes test classes: 158 of 158 passed. A Debug build of the iMCP scheme, unsigned and without the Home helper, succeeded. `swift format lint --strict` clean on the changed Swift files.

**Not verified**: nothing ran against real Notes data, and the app wasn't launched. Live checks needed: a guarded rich write succeeds on an unchanged note and refuses after an edit in Notes; the revision is the same from a new context and the shared one; a delete with a hash; the `shared` filter against `notes_get`'s `shared`; both show tools.


## 2026-11-30 - Set Up Failover sheet

**What changed** (branch `feat/failover-setup`, cut from `origin/main` at `45760a5`): Settings → Remote Access → Failover has a "Set Up Failover…" row that opens a five-step sheet: this Mac's role, the two Macs' names and the domain (this Mac's name and the Cloudflare zone filled in), the shared key, a check that the other Mac answers, and the address. On a primary, the last step points the shared address at this Mac and reports Cloudflare's answer. On a fallback, it shows the standby rule. Picking Primary or Fallback in the role menu on a Mac without a key, other Mac or domain opens the sheet with that role. The section loses its shared-key field and Details row. The last shared-grant time moved into the other Mac's row. The controller gains `applySetup` (one tunnel reconfigure for all choices; the key is saved first), `check()`, `claimSharedHostname()` and `currentRecoveryKey`. The model is `FailoverRecoveryKey` and `FailoverSetupDraft` in `MacFailover.swift`. Screenshot: `Assets/imcp-screenshot-failover-setup.png` (Xcode preview with a throwaway key).

**Decisions made**: Oliver chose a typed key over a code sent through imcp.dev, Bonjour pairing, or iCloud Keychain sync. A new key is 16 bytes plus one check byte, shown as 28 Crockford base32 characters in seven groups of four. Reading ignores case and dashes and takes I/L as 1 and O as 0. A 32-byte key from the developer bootstrap file can't be shown in that form, so the sheet offers to keep it or make a new one. Fork-only (noted in AGENTS.md).

**Verified**: 31 failover tests pass with `/usr/bin/xcodebuild` (12 new: key round trip, typo check, forgiving input, draft defaults, domain choice, name problems, key problems, role changes, `applySetup` on a test tunnel). The iMCP scheme built in Xcode. Both sheet previews rendered on macOS 27.3. `swift format lint --strict` is clean on the changed files.

**Not verified**: The sheet in the installed app, a key typed on Home Server, the live peer check and the Point Here claim. Later preview renders failed because Xcode couldn't launch the preview host while /Applications/iMCP.app was running.

---

# Worklog

## 2026-11-30 - Messages, round two: attachments, export, apps, groups, service choice

**What changed** (branch `feat/messages-more`, cut from `origin/main` at `45760a5`, rebased onto `232d26a`):
- New read tools in `App/Services/MessagesMore.swift`: `messages_attachments` (attachments across conversations by kind, person, date; each with its message), `messages_export` (one conversation as Markdown or JSON, oldest first, returned as text), `messages_tapback_types` (Apple's documented tapback support per service, counts per service from this Mac's history, and what iMCP can't send).
- `messages_fetch`: `attachmentType` filter, `includeEvents` (renames, people added, removed or leaving, photo and background changes, location sharing), and new fields: `app` (Polls with options and voters, Check In status, Apple Pay, Find My, Digital Touch, Handwriting, Fitness, other apps' titles and captions), `account` (`destination_caller_id`), `sentAsText` (`was_downgraded`), `playedAt`, `scheduled` (raw `schedule_type`/`schedule_state`, plus `sendsAt` for my future-dated messages).
- Attachments carry `kind`, and stickers carry `stickerType` (Genmoji, Memoji, user or app sticker), Genmoji `description`, and the crediting app.
- `messages_chats`: unnamed conversations are named after their people (contact names when readable), plus `lastReadAt` and `isFiltered`.
- `messages_send` and `messages_send_attachment` take `service: auto`, which picks iMessage, RCS, or SMS from history (newest one-to-one message's service, else the handle's known services) and shows why in the confirmation and the result. Sends never retry on their own; the description tells clients to resend with SMS or RCS after a failure, which the user confirms again.

**Decisions made**: No write tool for tapbacks, threaded replies, edits, unsends, mark as read, group rename, members, leaving, or Send Later. Evidence: Messages' scripting dictionary on macOS 27.3 (`sdef /System/Applications/Messages.app`) has one `send` command (text or file, to a participant or chat) and read-only chat name and participants. Messages' own App Intents are a Focus filter, and the Siri tools in the private SiriMessagesFlowTools framework (send with scheduledDate, edit or unsend the last message) offer no reaction or reply and aren't an app-facing API. Apple's Intents messaging classes and `MSConversation` serve third-party messaging apps and iMessage app extensions. BlueBubbles (Apache-2.0) does these through a helper injected into Messages, which needs SIP disabled, and renames groups and changes members by UI-scripting the Messages window; iMCP does neither. App payloads and stickers are read as plain property lists, so no archived class is instantiated.

**References** (facts only, no code copied): imessage-exporter (GPL-3.0) for balloon bundle ids, poll payloads, Check In URL keys, sticker `pid` values, group-event codes; BlueBubbles server (Apache-2.0) for its private-API action list and AppleScript fallbacks; mac_messages_mcp (MIT) for its history-based iMessage availability check. Apple support pages 104972 and iph018d3c336 for tapback support per service.

**Verified**: Xcode MCP build with tests succeeded; `MessagesStoreTests` + `MessagesTests` 81 of 81 passed (8 new); `swift format lint --strict` clean on the changed Messages files. After rebasing onto `origin/main` `232d26a` (only WORKLOG conflicted; no duplicate project IDs), the app and tests build again. `ServerController.swift:1991` fails strict lint (spacing) from an earlier commit on main, not this one.

**Not verified**: nothing ran against the real chat.db. The `schedule_type`/`schedule_state` values are unconfirmed (no reference project decodes them), so they are reported raw. Poll, Check In, and app payload shapes come from imessage-exporter's descriptions, not real blobs. Whether RCS conversations record tapbacks on macOS is unknown; `messages_tapback_types` shows what the history holds. No message was sent. Nothing pushed or installed.

**Left off at**: Committed on `feat/messages-more`; handed to the orchestration session.

---
## 2026-11-30: Stop the helper's window from crashing it

**What changed**: The concealed window no longer has a forced one-point size or content-size resizability. The installed build with those limits crashed at launch (`EXC_BREAKPOINT`/`SIGABRT`, an AppKit exception from repeated Update Constraints passes), so launchd stopped starting the helper.

**Not verified**: Not built or tested when written. Whether HomeKit accepts the window is still unconfirmed.

## 2026-11-30 - Pairing follow-ups: quieter code, per-script credentials

**What changed** (branch `feat/pairing-followups`, cut from `a5927a6`; fork-only):
- `imcp-server` prints the pairing code only when iMCP may be showing the approval window: a `DelayedNotice` in `StdioProxy` is armed when the client's first message goes to iMCP, cancelled when iMCP first answers, and prints after 0.75 s. The window keeps Allow off for 1 s, so the code is always out before it can be approved; an auto-approved client (answered in about 0 ms in the live run) prints nothing. It errs toward printing on a slow Mac, never toward staying quiet. The code printed is the offer actually sent, after `encodedWithinLimit`.
- `PairingClientKey` names the stored credential. Team-signed clients keep their signing identifier, so Claude Code and Claude Desktop files don't change. Unsigned and ad hoc clients get the identifier without a `-<40 hex>` code hash suffix (or the command's name without its version), plus a 16-hex SHA-256 of the first non-option argument. Two scripts on one interpreter no longer share a credential, and an interpreter update keeps the pairing. If the command line can't be read (`ProcessCommandLine`, `KERN_PROCARGS2`), no credential is kept and the client can be allowed only once. Arguments are hashed, never logged or written in clear. Clients with no evidence no longer fall back to a shared `default` file.

**Live check before this branch** (installed `a5927a6`, client "pairing-livecheck"): the first run showed the window. Allow with Always allow paired the client, which connected with 294 tools. The second run connected at once: iMCP logged "presented a trusted credential, auto-approving". The test credential file is deleted; the "pairing-livecheck" record is still in Settings for Oliver to remove.

**Verified**: `/usr/bin/xcodebuild` Debug build of the iMCP scheme (includes imcp-server) succeeded. ClientCredentialsTests, LocalSocketTests, ClientSignatureTests and OAuthTests: 185 of 185 passed, including new tests for the key rules, reading this process's command line, and the notice firing once, after cancel, and with cancel before arm. `swift format lint --strict` clean on the changed Swift files.

**Not verified**: not run live (no install, by request). Not checked: a slow-start client printing the code, and the code appearing in Claude Desktop's or Claude Code's MCP log. Relative script paths are hashed as given, so the same script started from another working directory pairs again.

## 2026-11-30 - iMCP Helper gets one concealed window back

**What changed** (branch `fix/home-concealed-window`, cut from `main` at `45760a5`):
- The helper is a UIKit app again with one window that is transparent, ignores clicks, and stays out of Mission Control and window cycling (`HelperWindow`, `WindowConcealment`, `HomeWindowPresence`, ported from `110893c`). `LSUIElement` stays. The window has no content or settings.
- Kept from the later work: the XPC listener, engines, and Terminal tools start before UIKit does; Home access only on Allow (`HomeAccessGate`) and its carry-over; XPC protocol 7.
- New: `HomeKitStore` creates `HMHomeManager` only once a window scene exists. Concurrent window restores share one attempt. The window classes are concealed again at launch, in case one wasn't loaded yet.
- The refusal text and README now say what is known. `Scripts/check-home.py` reads one live value from an accessory that is only a sensor or thermostat.

**Why**: A live probe of the installed windowless build (`45760a5`), run by the build session, found that `homes_list` and `accessories_list` work, a thermostat value read fails with `HMErrorDomain` 80 on every item, and `accessories_identify` returns "Request not handled". That the missing window is the cause is inferred.

**Options left out** (try only if the concealed window is still refused): floating window level, joining all Spaces, opting out of App Nap.

**Verified**: `swift format lint --strict --recursive .` and `plutil -lint` on the project file and the helper's Info.plist.

**Not verified**: Nothing is built, tested, installed, or pushed, and neither HomeKit nor `check-home.py` was run. Live checks: the helper stays invisible (Dock, Mission Control, window cycling, focus) as it starts; the value read, a light write, identify, and a throwaway scene work, also after 30 idle minutes, with another app full screen, with the display asleep, and with the screen locked; the Allow prompt appears on a Mac with no grant.

**Left off at**: Committed on `fix/home-concealed-window`, waiting for a build and the live checks. `AGENTS.md` still says the Home helper runs without a window.

## 2026-11-30 - Pairing code replaces the credential to copy; alert-style approval window

**What changed** (branch `feat/pairing-code`, cut from `origin/main` at `45760a5`; fork-only, listed in AGENTS.md):
- New `CLI/ClientPairing.swift`, compiled into imcp-server, the app, SignatureService and the tests. `ConfirmationCode` gives unbiased six random digits. `PairingOffer` carries a nonce, the time in ms and a code made by HMAC-SHA256 over the nonce and time, keyed with the credential and truncated like HOTP to six digits. Offers live 150 s with 5 s skew. `PairingLedger` makes each nonce single-use. `PairingCredentialFile` keeps one credential per client signing identifier in `~/Library/Application Support/imcp-server/clients/` (dir 0700, file 0600, `O_NOFOLLOW`, owner and mode checked, created with `link` so concurrent starts agree, a bad file replaced).
- `LocalSocketHello` gains an optional `pairing` field. It's dropped before the evidence if the hello would pass 1024 bytes, and it decodes leniently. When the client's settings set no `IMCP_CLIENT_CREDENTIAL`, `MCPService.makeHello` loads or creates the file credential, attaches a fresh offer, and writes "iMCP pairing code: 123 456 ..." to stderr. The credential is never logged.
- `ClientCredentialStore.evaluate` takes the offer. Verified clients and known credential records keep their paths; otherwise a valid offer becomes `Request.pairing` and keys the dialog and cooldown by credential. `alwaysTrust` trusts the offered credential and re-checks expiry. With no valid offer it throws, and the window hides "Always allow" with a note: a missing, mismatched, replayed or expired offer fails closed to allow-once, and the reason is logged. Upstream's `showNewCredential` window (Copy Value) is removed.
- The approval window is restyled like a macOS 26/27 alert: no window buttons (Escape or Don't Allow denies), centred text, the code in large monospaced digits, full-width capsule buttons (`.glass` on 26+, `.bordered` before). The icon is that of the nearest running app above imcp-server, found by iMCP from its own parent-process walk, never from the hello, or else iMCP's. The caution badge stays for unverified clients.
- OAuth verification codes are now the same six digits, shown grouped ("123 456") on the web page, in the Mac window and on the iPhone.

**Decisions made**: Oliver chose "the client keeps its own key" over a socket return channel (a new protocol version) and over OAuth-only codes. Most clients don't show imcp-server's stderr, so locally the code mostly tells concurrent requests apart. It is no defence against another process on the Mac, which can run imcp-server itself. Signed clients rely on the signature check.

**Verified**: `/usr/bin/xcodebuild` Debug build of the iMCP scheme (CODE_SIGNING_ALLOWED=NO) succeeded. ClientCredentialsTests, OAuthTests, LocalSocketTests, ClientSignatureTests and ConnectionApprovalsTests: 192 of 192 passed, including new tests for code format and bias limit, mismatch, malformed input, expiry and skew, single use, expiry while the dialog is open, verified clients ignoring offers, the hello round trip, and the credential file's 0600 handling. `swift format lint --strict` is clean on every changed Swift file. The window was rendered with the real view code in a scratch harness; screenshots are in the side-session notes folder under `pairing-screenshots/`. The off-screen renders don't draw Liquid Glass.

**Not verified**: no live run with the installed app; the Xcode preview couldn't launch the app target. Not checked: Claude Desktop or Claude Code connecting, seeing the code in their MCP log, and the next launch connecting with no dialog; the icon walk under the sandbox (`proc_pidinfo` parent lookup and `NSRunningApplication`) for Claude Desktop and a terminal-hosted Claude Code; the glass buttons on macOS 27 on screen; the OAuth page's digits on claude.ai. Full test suite not run. Nothing pushed or installed.

**Left off at**: committed on `feat/pairing-code`; handed to the orchestration session to build, install and push.

## 2026-11-30 - Apps open only for a tool call, hidden, and close afterwards

**What changed** (branch `feat/lazy-app-launch`, cut from `origin/main` at `45760a5`):
- New `App/Services/AppLauncher.swift`: one actor that every service uses to hold an app open for the length of a call. It counts holds per bundle ID, opens an app that isn't running with `NSWorkspace.OpenConfiguration` (`activates = false`, `hides = true`, `addsToRecentItems = false`), and remembers that iMCP opened it. After the last hold ends it waits 45 seconds, then asks the app to quit with `terminate()` (never force). It never quits an app that was already running, an app the person brought forward or unhid since, or an app whose busy check says it is still working. A call during the grace period cancels the quit. `NSAppleScript.execute(_:calling:in:)` wraps a script in a hold, so a `tell application` block never opens an app on its own.
- `Tests/imcp-serverTests/AppLauncherTests.swift` (9 tests, fake workspace and a manual sleep): opened-by-iMCP versus already running, the idle quit, concurrent holds opening once, a call during the grace period, the person taking the app over, a busy app, an app the person quit, and holds ending on errors.

**Where each app opens now**:
| App | Before | Now |
|---|---|---|
| Music | Any `tell application "Music"` script opened it visibly and left it open | Held for each script in `MusicService.executeAppleScript` (now playing, controls, playlists, playlist writes). Opened hidden, closed 45 s after the last call, but kept open while it plays (`MusicService.isPlaying`, which never opens Music). MusicKit catalog search doesn't need the app |
| Notes (scripting tools) | `AppleNotesScriptRunner` opened it visibly | Held per script. `notes_show` and `notes_show_folder` still bring Notes forward, which counts as the person using it, so it stays open |
| Messages | The send script opened it | Held around `messages_send` and `messages_send_attachment` (two call-site changes in `Messages.swift`, adding `in: messagesBundleIdentifier`). Reads use chat.db and never open it |
| Notes, Reminders, Mail engines (in iMCP Helper) | Notes and Reminders engines open their app through `osascript`/scripting when they need it; the Mail engine refuses when Mail isn't running | `EngineCatalog` holds the engine's app around every engine call that isn't read-only (`EngineCatalog.app(for:)`). Read-only engine calls open nothing. Mail engine changes now work with Mail closed |
| Settings, Automation "Allow" button (`SystemPermissions`) | Opened the app hidden and left it open | Same hidden open, through the launcher, so it closes 45 s after the prompt. Opening Settings only reads state and never opens an app |
| Safari | Refuses when Safari isn't running | Unchanged: opening Safari hidden and quitting it would close the tabs a call just opened |
| Mail compose, Phone, Reminders `reminders_show`, paragraph links | Open a URL in view of the person | Unchanged: the person asked to see it |
| Shortcuts | `/usr/bin/shortcuts` | Unchanged: never opens the Shortcuts app |
| Home | HomeKit in iMCP Helper | Unchanged: no app |

Nothing opens an app at iMCP startup or when a Settings pane opens; that was already true and stays true.

**Verified**: Xcode MCP build of the `iMCP` scheme succeeded with no warnings in the changed files; `imcp-serverTests` built for testing, and AppLauncherTests, EngineTests, MusicTests, MusicPlaylistWritesTests, NotesWriteTests, NotesOrganizeTests, MessagesTests and HelperAccessModelTests passed, 164 of 164. `swift format lint --strict` clean on the changed Swift files. `osacompile` compiles Music's busy-check script.

**Not verified**: nothing ran against the real apps (no Debug app was run, per the helper-registration rule). Live checks: with Music quit, a now-playing call opens Music hidden (Dock shows it running, no window, no focus change) and it quits about a minute later; a `play` call keeps it open while it plays; with Music already open it stays open. Same for a Notes scripting call, a Messages send, and a Mail engine change with Mail closed. Some apps may ignore `hides`; the launcher then treats a visible app as in use and leaves it open. Full suite not run. Not pushed or installed.

## 2026-11-30 - Messages: conversations, reactions, replies, edits, attachments

**What changed** (branch `feat/messages-full`, cut from `sync/upstream-2026-11-30` at `cf2a8c0`):
- New `App/Services/MessagesStore.swift`: a read-only chat.db layer (`mode=ro`, or `immutable=1` when the grant needs it) that runs each call's queries in one deferred read transaction, so results are one consistent snapshot and Messages' writes are never blocked. Columns an older macOS lacks are probed with `PRAGMA table_info` and read as NULL.
- `MessagesDecoding` decodes `attributedBody` with Madrid's `TypedStreamDecoder` (body text = first NSString; attribute runs give mentions, links, attachment guids, audio transcripts, part count), tapbacks (2000–2007, 1000, removals 3000–3007, emoji in `associated_message_emoji`), `p:N/` and `bp:` targets, `thread_originator_*`, `message_summary_info` edit history (`ec`) and unsent parts (`rp`), send effects, link previews from `payload_data` (read as a plain property list, so no archived class is instantiated), RCS (`RCS`/`rcs`, or a `RCS;` chat guid), and HEIC/HEIF/TIFF to JPEG through ImageIO.
- Tools: new `messages_chats` (conversations with participants, contact names when Contacts is already authorized, service, unread count, last message); `messages_fetch` rewritten on the store (adds `isFromMe` filter and field, service, reactions with who reacted, replyTo/replyCount, dateModified/editHistory, unsent, effect, mention, url/linkPreview, transcript, attachmentCount; search now runs in SQL over the whole history, including text kept only in attributedBody; contact names work as participants; no-match participants now return nothing instead of every message); `messages_attachment_read` gains `convert` (default on) and `output=content` (MCP image/audio content); new write tool `messages_send_attachment` (bytes only, never a path; same destination rules and confirmation as `messages_send`; stages the file in `~/Library/Messages/Attachments/iMCP/<uuid>/`). `messages_send`'s description now says Messages offers no supported route for tapbacks or threaded replies, so iMCP sends neither.
- `NSAppleScript.Subroutine.Parameter.file(URL)`; the Messages settings caption and README describe the new reach.

**Decisions made**: chat.db stays in the sandboxed app, not the helper: its `~/Library/Messages/` exception and folder grants are upstream's, so all of this is upstreamable (no private API). The old Madrid-based fetch query is replaced, since Madrid's `stringValue` heuristic drops any text containing "NS" (for example "DNS") and appends mention handles and URLs to the text; worth reporting to mattt/Madrid. Staged files are kept, as BlueBubbles found Messages keeps referring to them on Monterey and later.

**References** (design facts only; no code copied): ReagentX/imessage-exporter (GPL-3.0) for column meanings, tapback codes, `message_summary_info` keys, effect names; BlueBubblesApp/bluebubbles-server (Apache-2.0) for staging outgoing files under `~/Library/Messages/Attachments/<app>/<uuid>/` and for confirming tapbacks and replies need its private-API helper; carterlasalle/mac_messages_mcp (MIT) and anipottsbuilds/imessage-mcp (MIT) for AppleScript file sends and unread counts.

**Verified**: Xcode MCP build of the app and test bundle (`buildForTesting`) succeeded. `MessagesStoreTests` (24 new: typedstream bodies archived with NSArchiver, tapback/reply mapping, RCS detection, a SQLite fixture with missing newer columns, edit history, keyed-archive link preview, HEIC to JPEG, attachment request parsing, staging, write refusal with the switch off, declined confirmation) and `MessagesTests` (49): 73 of 73 passed. `swift format lint --strict` clean on the changed Swift files. That build and test run were on `cf2a8c0`; the commit was then rebased onto `c4aa5e1` (the Safari merge and combined pass; only WORKLOG conflicted), where Xcode's per-file diagnostics for `Messages.swift` and `ServerController.swift` are clean but no full build ran.

**Not verified**: nothing ran against the real chat.db (this shell has no Full Disk Access): column names on the current macOS, real attributedBody/edit/link-preview blobs, emoji and sticker tapbacks, RCS casing, query speed on a large history. `messages_send_attachment` was never run for real: whether the sandboxed app can write into `~/Library/Messages/Attachments/iMCP` (needs Full Disk Access) and whether Messages sends a file passed as a file URL from there. Full suite not run. Nothing pushed or installed.

**Left off at**: Committed on `feat/messages-full`; handed to the orchestration session for the combined build. Live checks for Oliver are in the hand-off message.
## 2026-11-30 - Combined pass: everything from today's sessions on main, installed

**What changed**: One merge of today's work, on main. It brings in upstream iMCP 1.9.0 and Terminal tools. Notes, Reminders and Mail run as engines in the one privileged helper, which has its own section in iMCP's Settings and fixes for the private Notes and Reminders tools. The helper now runs with no window and asks for Home access only on Allow. This merge also adds the Safari expansion, the simpler Failover settings, and "Approve automatically" as the visible name of the Unattended switch. An engine tool now needs a `remoteTools` rule before a client on another device can send it a list of objects with a path key, judged from both the schema and the actual arguments. That replaces the Mail-only check. Unpushed history was rewritten to keep a private engine's field name out of the public fork, without touching upstream's signed commits. The private Notes command name in the tests is now `purge`.

**Verified**: 1173 of 1173 imcp-serverTests pass. A signed Release (EMBED_HOME_HELPER=YES) was built with Apple's xcodebuild, with provisioning updated through the App Store Connect key. The app's and the helper's profiles both list the MacBook Pro and Home Server. `codesign --verify --deep --strict` passes, and SignatureService.xpc is signed. The helper bundles the notes, mail and reminders engines, each with `remoteTools`. The app is installed at /Applications/iMCP.app; the old one is in `iMCP-backups/iMCP-before-combined-2026-11-30.app`. The helper was restarted under launchd. After relaunching iMCP, the helper started all three engines with no mismatch errors. imcp.dev answers 200 on `/` and `/favicon.ico`, and 401 on `/mcp`.

**Not verified (needs Oliver)**: everything in oliverames/iMCP#13 and #16. Home: one read and one write with no helper window, and the Allow prompt. Safari: the Automation prompt and iCloud Tabs under Full Disk Access. Mail: the write switch and the Automation prompt. The four Terminal checks. The Home Server install and the failover test. Screenshots of the Failover section and the Approve automatically row.

**Still coming**: feat/messages-full (session "iMCP Messages: full iMessage and RCS support"). feat/links-and-safe-edits (Notes session). Both get replayed onto this history, never merged from the pre-rewrite tip.

## 2026-11-30 - Paragraph links and retry-safe changes

**What changed**: On `feat/links-and-safe-edits`, iMCP makes `imcp-notes://` links to single paragraphs of notes, finds the paragraph again after edits, repairs its hidden identifier through NotesShared (two new bridge actions), and opens clicked links (`NotesParagraphLinks.swift`). New Notes tools `notes_paragraph_links` and `notes_paragraph_link`. Engine descriptions gain `relays`: a tool that carries out other tools' changes passes only mapped changes that the client may make with those tools. The Reminders description offers `remctl_workspace_mutate` that way.

**Decisions made**: The app does the links, so they need no engine and no other app, and they use iMCP's own scheme (made in session, open to change). A clicked link needs Notes and Private Notes features, not "Allow tools that make changes", though it can give the paragraph a new identifier (open to change). The records stay on this Mac. The Reminders `manage_*` and reviewed-import changes stay unmapped, so they don't pass.

**Verified**: `swift format lint --strict` on changed files. The `ICTTParagraphStyle` `uuid` and `setUuid:` selectors exist on this Mac (macOS 27.3, runtime check only). No app on this Mac claims `imcp-notes`.

**Not verified**: Nothing is built or tested. No paragraph was read or written, no link was clicked, and neither engine's change tool has run.

**Left off at**: Waiting on the combined build and test pass. Live checks: make a link, edit and move its paragraph, click it, confirm Notes shows the right paragraph right after a repair, and retry one Reminders change with the same operation identifier. The Notes engine's change tool needs its local assembly script updated.

## 2026-11-30 - Safari tabs, iCloud Tabs, live bookmarks, Reading List, History

**What changed**: The Safari service (fork-only; upstream has none) grows from three tools to ten. Read-only: `safari_tabs_list` (every window and tab on this Mac, with window id, tab index, and current tab), `safari_cloud_tabs` (each other device's name and tabs from `CloudTabs.db`), `safari_reading_list`, `safari_history_search` (`History.db`), and the two bookmark tools, which now read `~/Library/Safari/Bookmarks.plist` first and fall back to the exported file. Writes, behind Allow writes: `safari_open_url`, `safari_close_tab` (refuses unless the tab still shows the named address), `safari_cloud_tabs_open`, and the existing `safari_reading_list_add`. New files `SafariLibrary.swift` (file readers) and `SafariTabs.swift` (scripting-only tab model); the settings caption, README row, and Apple Events usage string say what the service now does.

**Decisions made**: The sandboxed app reads Safari's files itself, not the helper, following Oliver's rule that the app does what it can without the helper. `application.sb` has no deny for other apps' containers, and Messages (`~/Library/Messages`) and NotesPrivate (Notes' group container) already read protected files this way. iMCP gets read-only `home-relative-path` exceptions for `/Library/Safari/` and `/Library/Containers/com.apple.Safari/Data/Library/Safari/`; Full Disk Access is the gate. Databases are copied with their `-wal` into a temporary folder and opened there, so Safari's files are never opened as databases. Safari's scripting dictionary has no Private Browsing property (checked with `sdef`), so `safari_tabs_list` says private state is unknown. Tab reading and the write tools use only the public scripting dictionary and stay separable from the file readers.

**Verified**: `swift format lint --strict` clean on the changed Swift files; `plutil -lint` on both entitlements files; one Xcode MCP build of the iMCP scheme with test targets succeeded with no warnings in the Safari files. New tests in `SafariTests`: Bookmarks.plist parsing, CloudTabs and History read from a copy of an open WAL database, tab list parsing, close and open argument checks, cloud-tab opening, and every write tool refused while Allow writes is off.

**Checked against Oliver's real files** (copied through the Terminal panel, which has Full Disk Access; copies deleted afterwards): a standalone `swiftc` harness ran `SafariLibrary.swift` on `CloudTabs.db`, `Bookmarks.plist`, and `History.db`. The CloudTabs schema matches; `position` turned out to be zlib-compressed JSON, so the reader now inflates it (tab order then reads 37360, 51360, ...). The database lists this Mac's own entry ("MacBook Pro", 97 tabs) beside Chickadee (0 tabs now), with no marker for the local device, so `safari_cloud_tabs` hides the entry whose name matches this Mac's computer name and whose type is a Mac, unless `includeThisMac` is true. Bookmarks: 56 bookmarks, none with an added date; Reading List: 1 item. History: 14,649 pages, a search took 0.14 s.

**Not verified**: The tests were compiled but not run (the orchestration session runs the one test pass). The follow-up commit (inflate, this-Mac filter, device type) was linted but not built in Xcode: a second build was refused, so the combined pass is its first compile of `Safari.swift` and `SafariTests.swift`. Whether the sandboxed app (rather than the Terminal) can read these files with the read-only exceptions is still the main live check; if it is refused, move the three readers into the helper. The AppleScript handlers compile only in `testTheScriptCompilesWhereSafariIsInstalled`, which hasn't run.

**Left off at**: `feat/safari-tabs` committed locally on `4cefd1a`, not pushed or installed.

---

## 2026-11-30 - Integrated the day's branches onto the upstream merge

**What changed**: `sync/upstream-2026-11-30` now holds the upstream 1.9.0 merge and review fixes, `feat/terminal-tools` (`1b3ad14`), `feat/helper-access-settings` (`110893c`), `fix/notes-private-defects` (`e240917`, `2927625`), engine parity (`cd57816`, `feat/engine-parity-handoff` `1db4126`), `feat/mail-engine` (`cc2066f`), the failover worklog (`e1d6768`), `feat/failover-settings-simple` (`c5a00c7`), and `fix/combined-pass`. Mail now shows in the helper access settings, and the unused helper permission request is gone.

**Decisions made**: One session builds, tests, pushes and installs (the orchestration session). Never merge or push `feat/engine-parity`; take only its handoff branch. `MailService.remoteRefusal` stays until the Mail engine declares `remoteTools`.

**Verified**: `swift format lint --strict --recursive .` clean. The orchestration session's pass built `51533ad` with tests, 1155 of 1156 passing; its fix for the failure is merged.

**Not verified**: commits after that pass (engine parity follow-up, permission cleanup) are unbuilt. Nothing is pushed or installed.

**Left off at**: Handed to the orchestration session. Waiting there: `fix/home-access-windowless`, `feat/safari-tabs`, confirmation that `cd57816` carries nothing from the unpublished Notes engine before any push, and the checks in oliverames/iMCP#13.

---

## 2026-11-30 (evening) - Failover handoff to the combined pass; Development signing stays

**Decisions made**: Oliver keeps Development signing on his two registered Macs (MacBook Pro and Home Server); no Developer ID or Mac App Store build ("it is honestly just for me"). Checked first: Apple strips HomeKit from Developer ID profiles. Developer ID profiles requested for `com.amesconsulting.imcp.mac.helper` (App ID has HomeKit) came back without `com.apple.developer.homekit`; both probe profiles were deleted.

**State**: Home Server is registered in the developer account and Xcode on the MacBook Pro is signed in. The cached Xcode-managed profiles (`Mac Team Provisioning Profile: com.amesconsulting.imcp.mac` and `Mac Catalyst Team Provisioning Profile: com.amesconsulting.imcp.mac.helper` in `~/Library/Developer/Xcode/UserData/Provisioning Profiles`) still list only the MacBook Pro; Xcode keeps using them until they are moved aside, after which the signed-in account should fetch profiles that include Home Server (not yet verified).

**Left for the combined build pass**: (1) build Release with the Home helper, after moving those two cached profiles aside, and confirm both embedded profiles list `00008103-001568611A62001E`; (2) install on Home Server (first install; Oliver approves its macOS permission prompts over Screen Sharing); (3) live failover test: stop the MacBook Pro's tunnel or quit iMCP, check that Home Server points imcp.dev at its own tunnel within about 45 s, that a claude.ai connector keeps working (grants shared), and that imcp.dev returns to the MacBook Pro after it comes back; (4) move the claude.ai connector to `https://imcp.dev/mcp`, then Stop Serving imcp.amesvt.com.

---

## 2026-11-30 - Mail engine

**What changed**: A third engine, `mail`, adds its tools, prompts, and resources to the Mail service beside the four built-in Mail tools. Like the Notes engine it is assembled from local files in `../engines` (`assemble-mail.sh`), outside this repository. iMCP lists it through the engine layer, Mail's "Allow writes" starts off in a build that carries it, a remote client's mail attachments pass only as bytes (a list of `name` and `payload`; anything else is refused), and `com.apple.mail` joins the Apple Events exception. Commits `8fff3ea` and `93b2182` on `feat/mail-engine`, on top of `cd57816`.

**Decisions made**: The engine's code is run rather than rewritten, as with Notes and Reminders. Writes start off because the engine's write tools are new, which also turns `mail_compose` off by default in such a build. A saved choice is kept.

**Verified**: The assembled engine, driven directly over MCP outside the app, listed 40 tools, its prompts, resources, and skill, and exited with its parent. The engine's own tests passed on its unchanged source; on the adapted copy the failures were assertions on reworded messages.

**Verification of the app changes**: code review and `swift format lint --strict` only. A review finding about the attachment check was not exploitable, because the engine validates the same shape, and the check now refuses any other shape anyway.

**Not verified (pending the combined build pass)**: Nothing in the app is built or tested yet. The engine's latest rules and skill wording are not assembled into `../engines/dist`. No real mail has been read or changed, and Automation for Mail has not been requested.

**Left off at**: Waiting on the combined merge, which also adds Mail to the helper access settings text. Live checks are in oliverames/iMCP#13. The Notes work is making a shared engine-description rule for remote file paths; it can replace `MailService.remoteRefusal` once merged.

---

## 2026-11-30 - Private Notes and Reminders tool fixes

**What changed**: Checklist items carry their checklist number as `index` (paragraph index as `paragraph`), mixed private tools are offered read-only while writes are off, and private Notes writes are refused for a note that isn't downloaded (`fix/notes-private-defects`, `e240917`; #16 items 1 to 3, item 4 pending a two-device check).

---

## 2026-11-30 - Helper access in iMCP's Settings, invisible helper

**What changed**: iMCP's Settings show and grant the helper's access; the app asks for permissions itself; the helper has no visible UI (`feat/helper-access-settings`, `110893c`). Live checks are in oliverames/iMCP#13.

---

## 2026-11-30 - Merged upstream 1.9.0 (through #406)

**What changed**: Merged `upstream/main` (`7afac26`, 12 commits) on `sync/upstream-2026-11-30`: the Photos service and photo picker (#340, #353), calendar selection (#373) and Files (#385) as merged upstream, trust by code signature through the new SignatureService XPC service (#399, #400), the "Allow tools that make changes" rename and settings regrouping (#401), and 1.9.0 (build 30).

**Decisions made**: Client trust is now Mattt's, as AGENTS.md planned: `ResponsibleApp`, `TrustedAppTests` and the unused automatic CLI credential are gone, and Claude Code setup writes no credential (an existing one is kept). iPhone approvals, the access-token path, activity history, Unattended, engines, and the fork's Settings window sit on top. SignatureService is `com.amesconsulting.imcp.mac.SignatureService`, team 84M4ZF255G.

**Verified**: app and test targets build in Xcode; 1104 of 1105 tests passed, and `testPairingKeepsListeningForTheDevice` failed once with "Address already in use" and passed on rerun; `swift format lint --strict --recursive .` clean.

**Not verified**: not installed, so the signature dialog, the XPC service in a signed Release, and the new Settings layout haven't been seen live. Photos was not turned on or run.

**Review fixes**: old fork app-trust Keychain items are no longer listed as trusted clients ("Remove All" still deletes them), remote clients are refused Photos file references, and the setup caption names the new dialog's checkbox. These were made after the build above and are unbuilt until the combined pass.

**Expect after install**: clients trusted by signature in the old fork format ask once more.

---

## 2026-11-30 - Terminal: the person's own command-line tools as MCP tools

**What changed**: New Terminal service (off by default) with Settings > Terminal, where a command line with placeholders becomes a `terminal_<name>` tool with a typed schema (`App/Services/TerminalCommand.swift`, `Terminal.swift`, `App/Views/TerminalSettingsView.swift`). Programs run in iMCP Helper without a shell (`Shared/Terminal/`) through a new XPC method, `terminal` (protocol 6). Modeled on MacRemote's custom tools, simplified: no CLI discovery, library, or MCP server import. Fork only.

**Decisions made**: Per-tool "Use iMCP's permissions", off by default, which disclaims TCC responsibility with the private `responsibility_spawnattrs_setdisclaim` (Oliver chose this). "Allow writes" starts off; tools that change things ask before each run through `OutboundConfirmation`, so Unattended approves them.

**Verified**: Nothing has been built or run. `swift format lint --strict` was clean on the new files. An independent read-only review type-checked parts of the first version with `swiftc` and found three compile errors, an option-injection hole and smaller defects; all were fixed afterwards, and the fixes aren't compiled. An automated security review led to running only the program path saved with each tool. Its other finding, an incomplete list of refused programs, is left on purpose: the owner picks each program, interpreters are legitimate tools, and the README says what that allows.

**Not verified**: Build, tests and live behavior, held for one combined pass over all branches (Oliver, 2026-11-30). Live checks are in oliverames/iMCP#13.

**Left off at**: `d451941` is merged into `sync/upstream-2026-11-30` (`d491faa`). The integrator renames "Allow writes" in the Terminal files, runs the combined build and tests, pushes main and arranges the install. Not pushed or installed from this session.

---

## 2026-11-30 - imcp.dev and a primary/fallback Mac (failover)

**What changed**: `d09b9a9`, `ebaa73b`, `2625382` on main. imcp.dev is the shared public address (`https://imcp.dev/mcp`, `wss://imcp.dev/mobile`); each Mac also gets `<node>.imcp.dev`. Each Mac runs its own Cloudflare tunnel and both accept imcp.dev. The primary (`macbook-pro`) points imcp.dev's CNAME at its tunnel; the fallback (`home-server`) checks `https://macbook-pro.imcp.dev/.well-known/imcp-peer/status` every 15 s with HMAC-signed requests, takes imcp.dev after 3 misses and lets go after the primary answers twice while serving. The Macs share OAuth grants (refresh token hashes, tombstones; a refresh token rotated on both Macs ends the grant; retired list raised to 64). The public endpoint serves the iOS app icon (`/favicon.ico`, `/apple-touch-icon.png`, `/icon-192.png`, `/icon-512.png`) and a page at `/` without a token. Settings → Remote Access → Cloudflare has a Failover section and an "Old address" row. Code: `MacFailover.swift`, `PublicSite.swift`, `CloudflareTunnel` (node host, DNS claim modes, ingress-only old hostnames), `RemoteAccess` (alias hosts), `OAuthAuthority` (peer snapshot and merge), `DevBootstrap` (migration and failover seed).

**Accounts**: new Cloudflare token "iMCP Tunnel API Token for imcp.dev" (imcp.dev DNS Write and Zone Read, account Tunnel Write and Settings Read) stored as the 1Password Development document "Cloudflare Tunnel cert.pem (cfut_ API token — DNS+Tunnel edit) — imcp.dev". "iMCP Dev Bootstrap" now has cloudflare_hostname imcp.dev and new fields cloudflare_node_domain, failover_primary, failover_fallback, failover_secret, legacy_cloudflare_hostname and legacy_cloudflare_cert_item_id (the old amesvt.com values). home-server registered as a Mac device ("Home Server") in the Ames Consulting developer account (Oliver approved both).

**Verified**: 947 imcp-serverTests passed on d09b9a9; 101 OAuth/failover/remote-access tests on 2625382. Installed 2625382 on this MacBook Pro at 17:29 (old app in `iMCP-backups/iMCP-before-failover-2026-11-30.app`): `https://imcp.dev/` 200, `/favicon.ico` 200, `/mcp` 401, `macbook-pro.imcp.dev/mcp` 401, `imcp.amesvt.com/mcp` 401 (old address kept), unsigned peer request 404. DNS: imcp.dev and macbook-pro.imcp.dev CNAME to tunnel c8c20685.

**Not verified**: home-server isn't installed yet (its Development profile needs Xcode signed in to the account to regenerate with the new Mac). No live failover or grant sync between two Macs yet. claude.ai's connector icon not checked. The connector still points at imcp.amesvt.com; move it to `https://imcp.dev/mcp`, then Stop Serving the old address.

**Build notes**: the Xcode MCP build needs the scheme's Run action temporarily set to Release and the iMCP target's Release `EMBED_HOME_HELPER = YES` (don't commit either). Worktree builds find the engines through the symlink `iMCP-worktrees/engines -> ../engines`.

---

## 2026-11-30 - Mac app uses the iOS Liquid Glass icon

**What changed**: Replaced the `AppIcon` and `AppIconDev` PNG sets in `App/Assets.xcassets` with Icon Composer files (`App/AppIcon.icon`, `App/AppIconDev.icon`) built from `iOS/AppIcon.icon`. `AppIconDev` adds the DEV badge as its own layer.

**Decisions made**: The Mac and iOS targets each keep their own copy of the icon; change both together.

**Verified**: Both compile with `actool` for macOS (`Assets.car` and `.icns`), and `ictool` renders were checked by eye.

**Not verified**: The installed app and Dock appearance, which wait on the next install.

**Upstream**: Offered as mattt/iMCP#407 (`pr/mac-liquid-glass-icon`, `AppIcon.icon` only). Its upstream-based branch built in Xcode 27.3 with signing off.

## 2026-11-30 - Engine parity: prompts, resources, read-only commands, remote limits

**What changed**: On `feat/engine-parity` (`cd57816`, `dafc735`), iMCP forwards the engines' prompts, resources, templates, completions, skills, and widget metadata under the same switches and token permissions as their tools. Engine descriptions gain command rules, a read-only command line, server variants for chosen plugin tools, offer rules, coverage, and limits for remote clients (`remoteTools`, `localOnly`). The app adds `notes_attach_clipboard` and `reminders_show`. Run tools refuse options outside the rules, so file output, preference changes, and service installs that they used to accept are refused.

**Decisions made**: Commands and options are allow-lists. The app checks remote calls from the bundled manifest, with no XPC change. A rule that takes JSON naming files is for clients on this Mac only. The clipboard tool is for clients on this Mac only (made in session, open to change). Resilient paragraph links are not integrated: they need a URL scheme registration and a published or installed resolver, which is the owner's call.

**Verified**: `swift format lint --strict` on changed files, and static reading of the engine sources. The Reminders and local Notes manifests were generated and checked with `jq`.

**Not verified**: Nothing is built or tested. No engine, prompt, resource, widget, or remote refusal has run.

**Left off at**: Waiting on the combined merge, build, and test pass. The local `../engines` Notes assembly script needs its update before a build offers these Notes features or limits remote attachments, and the Reminders engine needs reassembling.

## 2026-11-30 - One privileged helper with Notes and Reminders engines

**What changed**: iMCP Helper is no longer sandboxed, keeps HomeKit, and runs engines as child processes: each is an MCP server whose tools iMCP lists under Notes or Reminders, behind the same service, "Allow writes", and per-tool switches (`Shared/Engines/`, `EngineCatalog`, XPC protocol 5). The Reminders engine is RemCTL 2.7.1; the Notes engine and the shared Python runtime are assembled from local files in `../engines`, outside this repository. The helper's window lists Full Disk Access, Reminders, Automation, and Speech Recognition. `Scripts/build-helper.sh` embeds and signs the engines.

**Decisions made**: One privileged helper, Home included (Oliver). The engines are run rather than rewritten, so parity doesn't drift (made in session, open to change). Built-in Notes and Reminders tools are kept beside the engine tools. A Mac Catalyst process loads NotesShared, ReminderKit, HomeKit and AppleScript (probed on macOS 27.3), but the engines run as native child processes.

**Verified**: 899 tests passed. A signed Release build of `8a7831e` is installed in `/Applications/iMCP.app` (previous app: `imcp/iMCP-backups/iMCP-before-engines-2026-11-30.app`). launchd starts the unsandboxed helper, both engine processes run under it, and iMCP updated its tool list once per engine with no listing error. macOS attributes the helper's Calendar and Reminders requests to `com.amesconsulting.imcp.mac`, already allowed. `a83dd26` and later (helper permission polling and wording) are not in that install.

**Not verified**: No engine tool was called, and the new tools weren't read back from a client. Full Disk Access, Notes Automation, Speech Recognition, and HomeKit calls from the unsandboxed helper are untested. Native and engine Reminders writes both default to on; `remctl_run` and `remctl_*` write tools follow their own per-tool switches, not the native tools' switches or "Private Reminders features".

**Left off at**: Live checks are in oliverames/iMCP#13.

---

## 2026-11-25 - Cloud sessions load iMCP's tools again (#14); #384 merged

**What changed**: `alarms_create` had a bare `anyOf` as its input schema. MCP requires `"type": "object"` at the root, so the MCP TypeScript SDK rejected the whole `tools/list` result. It's an object schema now, and `MobileTools.checkAlarmSchedule` enforces the two forms on the Mac and the phone (`c133d9d`). Idle remote sessions are also swept when a session starts, because the node's loop doesn't run when Cloudflare Tunnel is the only route (`6685129`). Upstream's #384 is merged (`8ab0067`); the Notes create tools follow upstream's write gate, test and layout (`ef731b1`), and `NotesIDMapper` stays. The merge dropped `Package.resolved` by mistake; `05c63c9` restores it.

**Verified**: 888 tests passed. A Release build from `ef731b1` is installed (the old app is in `imcp/iMCP-backups`). A cloud session failed before the fix and, after it, had the tool list and called `mobile_status`.

**Not verified**: The idle sweep has no test and wasn't watched live. No alarm was created on a phone with the new schema.

**Decisions made**: Follow upstream except for the kept tweaks in `AGENTS.md` (Oliver).

**Upstream (approved by Oliver)**: #373 (`7affa97`) and #385 (`d734590`, without #377's commits) are rebased on `8967760`, pushed and answered; 324 and 359 tests ran, 1 skipped each. The alarm fix is mattt/iMCP#398 against `mattt/ios-app` (241 tests, 1 skipped).

**Later the same day**: Upstream's #395 (date-only reminders as all-day), #396 and #397 are merged (`b3cdb53`), no conflicts. What still differs from upstream in the files it touched is fork work. 893 tests passed, the app builds, `Tests/release-checksum.sh` passes. Both CI jobs pass on #373 (`7affa97`) and #385 (`d734590`).

**Left off at**: Waiting on Mattt for #373, #385, #391, #392 and #398. The installed app is `ef731b1`, so it doesn't have #395 to #397 yet. Remaining steps are in oliverames/iMCP#12, live checks in #13.

**Open questions**: NEW: the fork's `limit` on `accessories_list` isn't in `AGENTS.md`'s kept list; keep or drop it (#12).

---

## 2026-11-24 - Fork fixes from the upstream comparison; #377 merged

**What changed**: `SmartFolderQuery` and `smartFolderValue` come from upstream's `NotesInline.swift` with `NotesInlineTests.swift`; the fork's `NotesSmartFolders.swift` and its tests are gone. #391's outbox quarantine (`ee78f0d`) and its two tests are ported. The `messages_send` description and a comment say Unattended skips the confirmation. 887 tests passed, the iMCP app builds, changed files lint clean.

**Upstream**: Mattt merged #377 (2026-11-24 13:50 UTC) and will merge #384 once it is rebased without #377's commits and CI passes. The rebase is pushed and answered with Oliver's approval (`f588ff5`, tree identical to `a606d91`). #373, #385, #387 and #388 now conflict with upstream main; #389 does not. Fork main has #377 merged; its side won all six conflicts because it already had everything, and the tree did not change. #384 CI passes.

**Left off at**: Waiting on Mattt to merge #384; then merge it here and update #373 and #385 once. Before the parked PRs are offered again, rebuild them from fork main: they predate the fork's later fixes.

**Open questions**: Remaining steps and acceptance checks are in oliverames/iMCP#12. No watch on #384 is running after this session. The outbox quarantine has not been tested on a phone.

---

## 2026-11-23 - Upstream main merged into fork main

**What changed**: Merged upstream through `82a5284` (#393, #390, #378). `Reminders.swift` and `RemindersQuery.swift` take upstream's version (local Gregorian calendar for new dates, floating date-only values) plus the fork's ReminderKit tools. `RemindersQueryTests` keeps `TestDefaults`. Upstream compiles `Reminders.swift` into `imcp-serverTests`, so `RemindersPrivateTools.swift` is in that target too. 872 tests passed, the iMCP app builds, and the changed Swift files pass `swift format lint --strict`.

Merged upstream main into the parked #387 (`4ef746d`), #389 (`a76dc56`) and, through #387, #388 (`39b27c5`); only `project.pbxproj` conflicted. Tests: 570, 373 and 575 passed, 1 skipped each; lint clean. Their app builds could not be checked locally (no provisioning profile for `co.dododo.iMCP.Helper`), so CI decides. The PR bodies carry the new test counts (571, 576 and 374 run).

**Decisions made**: No new Notes PRs recommended for now: on #364 (2026-11-20) Mattt declined private frameworks, asked for nothing beyond his list, and has not decided how TopoText edits reach the database.

**Left off at**: TopoText is still pinned to 0.3.0.

---

## 2026-11-23 - #390 and #378 merged; #384 rebased with a one-pass Markdown scan

**What changed**: Mattt merged #390 and #378 on 2026-11-22. #384 is rebased on upstream main with main's `Foundation+Extensions.swift` as is. `a606d91` matches brackets, parentheses and emphasis runs in one pass, because `[`s with as many `]`, repeated `[a](` and repeated `***a` were all quadratic. Old and new output matched on 600,000 random lines; 308 tests, 1 skipped, 0 failures. The reply is posted and the PR body updated with Oliver's approval. Ported to fork main (`b8d686b`, 865 tests passed).

**Left off at**: Waiting on Mattt for #373, #377, #384, #385, #391 and #392. #384 still contains #377's three commits. TopoText 0.4.0 (2026-11-21) adds an edit engine, which works on bytes and writes nothing to the database; fork main has not moved off its 0.3.0 pin. Fork main has not merged upstream's #378, #390 and #393.

---

## 2026-11-21 - Mattt's morning reviews of #378 and #384, #390 rebased

**What changed**: Mattt merged #393 and asked for changes on #378 and #384. #390 is rebased on main, with the empty CI re-run commit dropped; macOS 26 CI is green (`14070a2`). #378 reads new dates in a Gregorian `.current` calendar instead of the reminder's stored zone, and date-only `due` and `start` leave `timeZone` nil so they float (`82ac301`). #384 caps link and emphasis nesting at 8 levels, stops scanning a line for links once no `]` follows, and the search fake no longer returns unreadable notes as matches (`30ee512`). The new tests fail with the fixes reverted (a crash, then 257 s). Replies naming each commit are posted. The Notes fix is ported to fork main.

**Decisions made**: The #384 rebase onto main, keeping #390's `NSAppleScript` helper, waits for #390 to merge, as Mattt asked.

**Left off at**: Once #390 merges, rebase `pr/notes` on upstream main, keep #390's helper, re-run the Notes tests and push. Waiting on Mattt for #373, #377, #378, #385, #390, #391 and #392.

---

## 2026-11-20 - Second review of the upstream PRs, fork ports, and outreach to Mattt

**What changed**: Re-reviewed every open upstream PR and fixed what turned up, then updated each PR body and posted a comment tagging Mattt: #393 versions the CI cache key (Xcode 26.0 and 26.0.1 share build 17A400, so the bad archives kept restoring); #377 reports a cancelled confirmation as cancelled; #378 clamps stored alarms without trapping and resets the batch-delete store after a failed delete; #384 caps `scanLimit` by the budget, dedups unreadable IDs, returns a database `identifier` from create (`scriptIdentifier` for the scripting id), balances link parentheses; #385 refuses a long-s Photos library spelling and keeps tags, mode and name on replace with a new modification date; #391 re-checks pairing in `accept` and quarantines an unreadable old outbox; #392 sets `ASSETCATALOG_COMPILER_APPICON_NAME`. #384 and #385 are rebased onto the current #377. CI passes on #377, #378, #384, #385 and #393. Posted a review of Mattt's #308 (pre-auth connection and buffer exhaustion, global session cap, Host only checked when present, uncached whois failures), a #364 update with split offers for #378 and #384 and a TopoText testing offer, and a #305 note on how #390's helper fits his branch. Ported the Reminders, Files, Notes and confirmation fixes to fork main (`0bc19ea`, `3629176`, `f69e757`, `56cea32`). Tests no longer leave plists in `~/Library/Preferences` (`dfb55c2`, `0aa4ce3`; 6,231 old ones moved to the Trash). Fork CI green on `0aa4ce3`.

**Decisions made**: The #308 review, #364 update and #305 note were posted with Oliver's approval. Mattt took only #382's alert wording; the custom menu panel waits for his #316 wizard. The menu's accessibility changes (real buttons, system background, semantic fonts, standard About panel) can be offered separately; not yet offered.

**Left off at**: Waiting on Mattt. The small menu accessibility PR was offered on #364; the panel gets reworked around #316 once it merges. Done since: every Notes tool accepts the database id or the `x-coredata://` id and returns both, through `NotesIDMapper` (an exact read-only database lookup, with the NotesShared bridge as fallback); `notes_create`'s title and timestamp matching is gone (`5dc4506`, 862 tests passed). Live checks are in `oliverames/iMCP#13`. 2026-11-21: every Mattt review point on #373, #377, #378, #384, #385, #390 and #391 is fixed and answered (the #390 reply naming `ce80938` was missing and is now posted); merged agent worktrees and branches removed. Still waiting on Mattt; #390's macOS 26 job stays red until #393 merges.

---

## 2026-11-20 - Review of upstream PRs, fork-only features and fork bugs

**What changed**: Reviewed every upstream PR, Mattt's comments, CI, the worklogs and the fork-only code, asked Oliver about each fork-only feature (plan recorded in `AGENTS.md`, `1b70789`), and fixed what the review found. All on `main`, CI green (run 44849951879), `imcp-serverTests` 826 passed, iMCP app builds.
- CI: generates the empty bootstrap secrets file; fork CI had never passed (`47a656c`).
- Notes Markdown export kept text after `<head>` (`c2527bf`); Unattended defaults to off for new installs (`87f1d89`).
- Trust by signature only when imcp-server's direct parent is the app or a same-team bundled helper (`051d5f3`), Mattt's #374 point.
- #391's outbox migration and liveness fixes ported, pairing checked when a link is installed, 8 KiB pre-auth WebSocket frames (`81ed856`, `4bf9b81`).
- Cloudflare ingress: a failed read aborts, `path`/`originRequest`/unknown fields survive (`11d770b`), Mattt's #376 point.
- Private Reminders tools honour the per-tool switches, on the normalized action, failing closed (`e4ecc2e`, `e6965ab`); NotesShared rolls back failed writes and tag batches validate first; group delete only after its lists move (`b09f035`).
- `notes_update`/`notes_append` refuse notes with checklists, tags, links, tables, U+FFFC or sharing, read from the database through NoteTraits; attachments confined to one folder (`403ffd1`, `771f5f7`).
- Public endpoint: per-sender OAuth limits, denial cooldown, one prompt per app and sender, DNS under the deadline, missing Authorization not counted, unauthenticated connections close (`a11e7b0`); `CF-Connecting-IP` ignored while Funnel is on, and no cooldown or replacement for unknown senders (`2c39ad7`).

**Decisions made**: The dev bootstrap stays in all builds (Oliver). The Notes rewrite guard maps the scripting id to the TopoText id through the NotesShared bridge, so with Private Notes features off, `notes_update`/`notes_append` refuse (fail closed). Funnel traffic has no sender address, so its OAuth limits stay shared.

**Not verified**: Only unit tests and builds. Live checks are listed in `oliverames/iMCP#13`.

**Left off at**: Mattt's re-review of #373/#377/#378/#384/#385/#390/#391/#393 is unchanged; #392 parked.

---

## 2026-11-20 - Wrapped up the upstream/fork session

**What changed**: Rewrote the session's pull request replies in Oliver's voice and tagged `@mattt` on every comment of his across `mattt/iMCP` (#364, #373, #377, #378, #380, #384, #385, #387, #390, #391, #392), #317 and `mattt/TopoText#4`, including seven older comments that had drifted in without the tag. The Home paragraph in the README now describes the bundled XPC helper and no longer suggests showing the helper's window (`76eb6f8`). `AGENTS.md` gained a "What stays on the fork" inventory: the private APIs, Notes editing, Safari, Music playlist writes, Cloudflare Tunnel, Funnel, OAuth, Tailscale remote access, the iOS app and mobile approvals, the custom menu bar panel, the bundled XPC Home helper, trust by code signature, the Unattended switch, and the dev bootstrap and local config.

**Decisions made**: The fork's `main` is the buildable trunk and is in step with the upstream fixes; the upstream PRs stay split by concern. `oliverames/iMCP#13` is now the repository's single testing issue: #10 is closed and its remaining item moved there, and #12's live-checks list moved there too. #12 records the resolved sync and review fixes, the remaining upstream re-reviews, and the parked PRs.

**Left off at**: Waiting on Mattt's re-review and merges of #373, #377, #378, #384, #385, #390, #391, #393 and `mattt/TopoText#5`, and on a maintainer approving TopoText#5's CI run. Once #393 merges, rebase #377/#378/#384/#385/#390 onto `main` so their macOS 26 jobs go green. #387/#388/#389 and #392 stay parked.

**Open questions**: Whether to offer Mattt help with the TopoText notes-edit database-write side once his encoder holds up, and whether to retake the pr-assets screenshots now or after #387/#388 settle.

---

## 2026-11-20 - Ported the #378, #384 and #390 review fixes to fork main

**What changed**: The fork's integration build still had the pre-review Reminders, Notes and AppleScript helper code, so the fixes Mattt is reviewing upstream were not in it. Ported all three:

- **Reminders**: clamp stored relative alarms instead of trapping; all-day and timed dues carry the reminder's calendar and time zone and keep seconds; views read the stored time zone; the house number is part of the street match and a bare locality is rejected; `reminders_complete` is gated by `reminders_update` and rename by `reminders_lists_rename`; a complete with no readback is uncertain and stops the batch; `reminders_update` accepts `completion_date`; `notes_tags` reads the database tag records (the fork's scan-based `tagsResult` and duplicate tool were removed).
- **Notes**: the scan budget counts `scannedNoteCount` and caps the page request; unreadable notes are kept whether or not they matched; tag filters read the database tag records; `keywords` is no longer overwritten from note text; short table rows are not padded; `TagTally` is gone.
- **AppleScript**: `beforeSending` is `@Sendable`, the `nonisolated(unsafe)` binding is gone, and cancellation is checked after the hook returns.

**Verification**: `imcp-serverTests` 781 tests, 0 failures; `swift format lint --strict` clean; the `iMCP` scheme builds (signed with the fork's team).

**Left off at**: All of Mattt's findings are addressed upstream and replied to; the fork is in step. Remaining: his re-review and merges, the TopoText #5 CI approval (first-time contributor), and rebasing the PRs whose macOS 26 job is red once #393 lands.

---

## 2026-11-20 - Ran the TopoText validation and the signed sandboxed Files pass

**What changed**:

- **TopoText #4 validation** against my real Notes database, read-only, from Terminal with Full Disk Access: 433 notes across 30 folders, 430 decoded (3 locked), 189 in Recently Deleted. Every decoded note encodes back to exactly the bytes Notes stored (`lossless: encoding equals the stored bytes: 430`), every invariant the editor relies on holds (`invariants: notes with every invariant: 430`), and the trial edits are sound where they apply: append a checklist item 430, insert text in the first paragraph 430, change a checklist item's state 9, delete a character of the last paragraph 268 sound with 122 refused for an attachment range and 1 refused for splitting a character. The tool printed aggregate counts only. Posted to `mattt/TopoText#4`.
- **#385 signed sandboxed pass** on a Debug build signed with the fork's team: added `~/Documents/imcp-files-pass` in Settings → Files → Add Folder; quit and relaunched the app (both shared folders stayed available, so the bookmarks persist); `files_list`, `files_read` (content matched byte for byte), `files_write` (created a file), and `files_trash` (the file went to the Trash and was still there, not deleted). Originals untouched. Test files and the test folder were removed afterwards, and the installed app was relaunched.

**Decisions made**: The pass ran against fork main with the #385 fix cherry-picked (`8b76101`), signed with the fork's team, because the upstream-based PR branch cannot sign the Helper on this Mac. The code under test is the same as the PR head.

**Left off at**: All seven PRs and TopoText #5 are waiting on Mattt. The two deferred passes are done.

---

## 2026-11-20 - Finished the #385 and #391 code fixes

**What changed**:

- **#385** (`pr/files-v2`, force-pushed to `pr/files-service`): rebased onto the trimmed #377 and fixed Mattt's three findings. `files_stat` no longer unwraps `canonicalComponents.last!` for a link that resolves to the shared root (an empty canonical path is the root), with a test. `files_trash` reports `trashUnverified` when `F_GETPATH` fails instead of success, and reports `trashRestoreFailed` when putting a swapped item back fails instead of dropping the error. `write` closes its output descriptor when `writeAll` throws, on both the replace and create paths. 243 tests, 1 skipped, 0 failures.
- **#391** (`pr/ios-outbox-liveness`): the outbox migration now copies each file and removes the old ones only when every copy matches its source; a failed checkpoint or copy leaves the old outbox in place, and `shared()` opens the old outbox until the migration is complete, so a partial migration can't strand records or anchors. `answers(within:)` no longer waits for the status call after the timer wins — the first of the call or the timer returns, and a silent socket can't hold the result open. `attach` remembers whether the device was paired before the liveness check and refuses a link for a device unpaired during the wait. 252 tests, 1 skipped, 0 failures.

**Decisions made**: The unpair guard only refuses when the device was paired before the check, so the existing tests that attach unpaired fake links keep working and the production transition is what is caught. The signed sandboxed Files pass and the TopoText validation run are deferred to the end, per Oliver.

**Left off at**: All code fixes Mattt asked for are in: #373, #377, #378, #384, #385, #390, #391. Waiting on his re-review. Deferred to the end: the #385 signed sandboxed files pass and the TopoText #4 validation run. #387/#388/#389 stay parked, #392 parked.

---

## 2026-11-20 - Helped on Mattt's TopoText edit engine and the iMCP CI cache

**What changed**:

- **mattt/TopoText#5** (`oliverames:fix/notes-edit-tests-typecheck` → `mattt/notes-edit-engine`): the Test step on Mattt's Notes edit engine PR (#4) fails on Swift 6.1 and 6.2 with "the compiler is unable to type-check this expression in reasonable time" at `NoteEditorTests.swift:606`. The line builds the expected field list as one long array concatenation. The PR builds it in a few statements instead. Verified locally on Swift 6.4: `swift test` 234 tests in 24 suites, 0 failures; `swift format lint --strict` clean. No CI checks have appeared on the PR yet (first-time contributor, so the workflow may need Mattt's approval).
- **mattt/iMCP#393** (`oliverames:ci-drop-all-module-caches` → `main`): the macOS 26 CI job is red on the recent PRs, and it is not a test failure. It fails in different steps on different runs (Test once, Build on the latest run) with a stale module cache: the runner image now has Xcode 26.0.1 while the cached `.pcm` was built by 26.0. The cache key already includes the Xcode build number, but the cleanup step only removed `DerivedData/ModuleCache.noindex`; the `iMCP Helper` target keeps a second module cache under `DerivedData/.../HelperDerivedData/ModuleCache.noindex`, which stayed in the saved archive. The PR removes every `ModuleCache.noindex` under `DerivedData` before saving.
- Corrected the #390 PR body: the macOS 26 failure is this cache issue, not a test, and the final cleaned run failed on Build while the earlier diagnostic run had passed on both jobs.

**Decisions made**: The CI cache fix is a separate PR rather than a change to #390, so the AppleScript PR stays scoped. TopoText help goes through Oliver's fork and a PR to `mattt/notes-edit-engine`, per the fork rules.

**Left off at**: Waiting on Mattt for TopoText#5 and iMCP#393, and on his re-review of #373/#377/#378/#384/#390. Still open: #385 and #391 findings, and the #385 signed sandboxed files pass.

---

## 2026-11-20 - Finished #390 and #373, and ran the real-calendar pass

**What changed**:

- **#390** (`pr/apple-events-helper`): `beforeSending` is `@Sendable` and the `nonisolated(unsafe)` binding is gone; the task's cancellation is checked again after the hook returns, with a test that cancels while the hook is blocked and checks the script never runs. The earlier macOS 26 failure did not reproduce: a run with the test step un-quieted passed both the macOS 26 and macOS 27 jobs, so the failing test could not be named; the diagnostic was removed before the final push. The PR body says this.
- **#373** (`pr/calendar-selection`): `CalendarSelectionStore` now fails closed when the stored value is not `Data` or decodes with none of the known keys (`{"calendars":42}`); only a missing key gets the first-run default. Update and delete now require the calendar of the occurrence that is actually changed, not only the first resolved event. Tests cover unknown-key, wrong-type, missing-key and corrupt-value cases.
- **Real-calendar pass** on the #373 branch, on this Mac with real data: deselected **Oliver** in Settings → Calendar, then `calendars_list` (Oliver absent), `events_fetch` (no Oliver events in a day that had two), `events_create` / `events_update` / `events_delete` against Oliver (all refused with `notShared("Oliver")`), and `events_create` in a still-selected calendar (succeeded; the throwaway event was deleted and confirmed gone). The installed app was quit for the pass and relaunched after.

**Decisions made**: The pass ran against a Debug build of the fork main with the #373 fixes cherry-picked (`f33ca6b`), signed with the fork's team, because the upstream-based PR branch cannot sign the Helper on this Mac.

**Left off at**: #377, #378, #384, #390 and #373 are waiting on Mattt. #385 and #391 still have his findings, and the #385 signed sandboxed files pass is still to schedule.

---

## 2026-11-20 - Sent #378 and #384 review fixes upstream

**What changed**: Finished Mattt's pre-merge findings on #378 and #384, and rebased #384 onto the trimmed #377.

- **#378** (`pr/reminders`): The branch was already EventKit-only, so no private commit needed dropping; the body now says so. Fixed all seven findings: stored relative alarms clamp instead of trapping; all-day and timed dues carry the reminder's calendar and time zone and timed dues keep seconds; views read a due date in its stored zone; a location alarm's house number is part of the street match and a bare locality is rejected; `reminders_complete` is gated by `reminders_update` and a list rename by `reminders_lists_rename`, both before EventKit is touched; a complete with no reminder on readback is uncertain and stops the batch; `reminders_update` accepts `completion_date`; the batch-delete test drives the tool itself. The test target now compiles `Reminders.swift` plus the two extension files it needs, so the tool-level tests exercise the real handlers. 215 tests, 1 skipped, 0 failures.
- **#384** (`pr/notes-v2`, force-pushed to `pr/notes`): Rebased onto the trimmed #377 and fixed the four findings. The scan budget counts `scannedNoteCount` and the page request is capped by the remaining budget; unreadable notes are reported whether or not they matched; tag filters read the same database tag records as `keywords`, inside `notes_fetch`'s snapshot; `keywords` is no longer overwritten by tags parsed from note text; the Markdown table converter no longer pads short rows; `TagTally` and its test are gone. The PR is read filters plus create only; the private NotesShared and edit tools stay on the fork. 251 tests, 1 skipped, 0 failures.
- **Standing rule**: `AGENTS.md` now records that NotesShared and ReminderKit private APIs are for the fork only and never go upstream.

**Decisions made**: The app scheme cannot be built from these upstream-based branches on this Mac because the `iMCP Helper` target uses Mattt's team for signing and there is no profile for it. The test target compiles the changed service files, so the code is type-checked, and the app build is left to CI; both PR bodies say so under "Not verified".

**Left off at**: #377, #378 and #384 are mergeable and waiting on Mattt's re-review. #373, #385, #390 and #391 still have his findings; the two manual passes (#373 real calendars, #385 signed sandboxed files) still need Oliver's Mac.

---

## 2026-11-20 - Synced fork main with upstream and reworked #377 for Mattt's review

**What changed**: Merged `upstream/main` into fork main (`612e935`): #351 Notes smart folders/tags/links, #358 search limits, #382 alert wording. Resolved the structural conflicts by keeping upstream's snapshot-based Notes base with the fork's filters layered on, keeping the fork's `NotesSmartFolders.swift` and dropping upstream's duplicate `NotesInlineTests.swift`, and keeping both sides of the project file. Then cut #377 down to the two commits Mattt asked for (`pr/allow-writes-and-approvals`, force-pushed): Allow writes with its tests, README and test-target entries in the first commit, and the shared confirmation window in the second. Added `Task.checkCancellation()` before `perform` in `approve` with a test that cancels the caller while the confirmation is still being decided (`65f1a62`, also on fork main). #377 is `MERGEABLE` again.

**Decisions made**: Upstream's `NotesInlineTests.swift` was dropped from the fork because it tested the smart-folder behaviour the fork replaced; the fork's `NotesSmartFolderTests.swift` covers the current code. Fork main keeps the cancellation fix so the fork and the PR stay in step. Standing rule added in `AGENTS.md`: NotesShared and ReminderKit private APIs are for the fork only and never go upstream.

**Left off at**: #377 is rebased, trimmed and mergeable, waiting on Mattt's re-review. #378 and #384 are next: drop the private ReminderKit commit from #378 and fix the seven EventKit findings, and fix the four #384 findings on top of #351's snapshot code.

---

## 2026-11-20 - Finished the Antigravity session's iMCP upstream/fork work; reworked approvals to the accepted design

**What changed**: Reviewed Antigravity session `7e0f9e8b` (died on Gemini quota mid-Phase-3) and finished its work. Finished and pushed fork main: upstream fixes cherry-picked/applied (`21a52b6`..`857877b`), TopoText repinned to `mattt/TopoText` 0.3.0 (`c459ed1`), and the approval system reworked to the design Oliver accepted in Antigravity's pop-up (`85a41fd`): four global modes deleted, per-service Allow writes is the only permission model, and a single Unattended switch (default on, legacy-mode migration) auto-approves iMCP's own confirmation windows. Removed the promise sentences from the #373/#385 comments at Oliver's instruction. Deleted 11 merged/closed-PR branches (local + origin). Updated `oliverames/iMCP#12` with the resolved libtailscale/ReminderKit/NotesShared decisions, Mattt's 2026-11-20 per-PR findings, and the new fork↔upstream sync task.

**Decisions made**: Approvals follow Mattt's upstream design plus the Unattended switch (NOT the four kept modes an earlier commit `c626376` assumed) — Oliver corrected this from the pop-up record. TopoText follows Mattt's upstream release. Mattt's four #351 Notes fixes do not apply to the fork's divergent Notes service; fork keeps its implementation plus NotesPrivate/NotesShared/editing. Home helper stays on the fork in full (Oliver's choice in this session, overriding the Antigravity pop-up's "drop" answer). Manual passes for #373/#385 are Mattt's merge conditions but are not promised in comments (Oliver: "don't promise this").

**Left off at**: Mattt merged #351/#358/#382 into upstream main (17:56–18:55 UTC) and left per-PR findings on #373/#377/#378/#384/#385/#390/#391, all "before I merge." #390 also has a real macOS 26 CI test failure he asked Oliver to identify. Fork↔upstream sync is planned but not started (structural conflicts: fork's Notes service vs upstream's #351 version).

**Open questions**: Which PR to work first (proposed: #390 → #377/#385 → #384 → #373/#378/#391); when to run the two manual passes (#373 real calendars, #385 signed sandboxed files pass) — both need Oliver's Mac and real data; timing of the fork↔upstream sync.

---


## 2026-12-01 - Messages: tapback, reply, edit, unsend (removed by 2e350c3)

**Removed**: 2e350c3 deleted these four tools and their Accessibility runner; see "Messages Accessibility tools removed" above. The notes below record what was built.

**What changed** (branch `feat/messages-actions`, cut from `sync/upstream-2026-11-30` at `c0e866f`):
- Route: Accessibility automation of Messages.app from iMCP Helper (unsandboxed; the sandboxed app can't hold the permission). Checked and ruled out: Messages' sdef has only `send`, `login`, `logout`; Xcode's documentation shows App Intents and SiriKit messaging only for apps that adopt them, with nothing that drives Messages; the IMCore route needs SIP off or injection into Messages/imagent, which the brief forbids.
- XPC protocol 8 -> 9: new `messagesAction` method. The Catalyst SDK has no Accessibility headers, so `Helper/Services/MessagesAccessibility.swift` looks the AX functions up with `dlsym`, finds Messages in the process table (no `NSWorkspace`), and opens the conversation with `/usr/bin/open imessage://<handle>`.
- `Shared/Messages/MessagesActions.swift`: request/response types, eligibility rules (edit 15 min and 5 edits, unsend 2 min, iMessage only, one-to-one only, own messages for edit/unsend, 5 s margin), matching helpers, and `MessagesActionRunner`, which drives any tree behind `MessagesUINode` so it is tested with a made-up window.
- `App/Services/MessagesActionTools.swift`: tools `messages_tapback`, `messages_reply`, `messages_edit`, `messages_unsend` (inputs `messageId`, plus `tapback`/`remove` or `text`, and `dryRun`). Each checks chat.db, asks for confirmation, re-checks the window after the answer, runs the helper, then polls chat.db up to 8 s and reports `verified`.
- `messages_fetch` gains `messageId` and `repliesTo`; `messages_tapback_types` reports the new `canSend`.

**Not verified**: nothing touched Messages. The element roles, action names, menu titles, and tapback button labels the runner looks for are inferred, not read from a live window; `dryRun` reports what it saw (diagnostics) so they can be corrected on the first live run.

## 2026-12-01 - Notes: folder names and full-size images

**What changed** (branch `fix/notes-folders`, cut from `sync/upstream-2026-11-30`, merged with `0be62d3`):
- `App/Services/NotesFolderResolver.swift`: one rule for naming a folder. A name with no "/" that is a top-level folder (ignoring case) wins, so names that worked before keep working; then the exact name or path (at any depth, paths from the top of the account); then the same ignoring case, diacritics, and leading emoji, symbols, and spaces; then a path that matches the end of a folder's path. Several matches in one rule are refused with their paths. Used by `notes_list_recent`, `notes_show_folder`, `notes_export`, `notes_move`, `notes_batch_move`, `notes_rename_folder`, `notes_delete_folder`, `notes_create` (with `createMissingFolders`, the part that exists is resolved and the rest created) and `notes_create_folder` (parent). A folder that is not found is left to the script, so its own error and creation of missing folders are unchanged.
- `notes_fetch` (`folder`): every folder with the exact name or id still counts (the same name in two accounts is two folders); when none does, the resolver's path and leading-emoji rules apply and several matches are refused. `notes_folders` gives every folder a `path` (it only gave nested ones one) and its description says so. It already listed nested folders in this source; the build installed earlier today did not show the gap the live session saw, so that part needs a look on the installed build.
- `NotesSharedBridge.m` `findFolder` (used by the native tags and Markdown-create tools) follows the same rules in Objective-C.
- `App/Services/ImageDownscale.swift` (ImageIO, in memory): `messages_attachment_read` scales an image to `maxDimension` (default 2048) as JPEG/PNG and reports original and returned sizes; `original: true` keeps the bytes. HEIC/TIFF still follow `convert`.
- `notes_save_attachment` and the UUID lookup for attachments now say what to do when Notes' scripting cannot list or save an attachment (scans, notes in Recently Deleted, files not downloaded).
- `notes_show_attachment` only shows a window and returns no bytes; `notes_save_attachment` writes a file and has no size limit. Neither needed the option.

**Engines** (private repo, branch `fix/fetch-image-size`, commits 38803f0 and 8ff89b4): `notesctl_fetch_image` reads originals up to 25 MiB (was refused above 8 MiB) and returns an image scaled to `max_dimension` (default 2048) with original and returned sizes; `original: true` keeps the old route (8 MiB); a scanned PDF returns page `page` as an image, or its PDF as a resource with `original: true`; a missing file is explained and the preview Notes keeps is returned when there is one.

**Tests**: NotesFolderResolverTests, NotesOrganizeTests (nested, emoji, ambiguous), ImageDownscaleTests (12 MP JPEG and HEIC, 5K PNG, generated in the test).
**Not verified**: nothing was installed, and no live note was read through the new builds. The engine changes for scans and for notes in Recently Deleted were checked only against the assembled engine's code and unit tests, not against the real Notes store. Whether the capability host returns a 25 MiB base64 result was not tested.
---

## 2026-12-01 - Terminal: automatic tool discovery reachable through MCP

**What changed** (branch `feat/terminal-discover-tools`, cut from `sync/upstream-2026-11-30` at `ec91025`):
- `terminal_discover` (read tool): runs the existing `TerminalDiscovery` scan through iMCP Helper's `resolve` operation plus the version probe, and returns each found program with path, version line, `is_new`, and its catalog commands (`catalog_name`, `command`, `description`, `read_only`, `already_added`), plus `not_found`. `refresh: true` scans again, otherwise the last scan is returned (`from_last_scan`). If iMCP Helper can't be reached it throws instead of returning an empty list.
- `terminal_add_tool` (write tool, so listed only with "Allow tools that make changes"): adds one catalog command by `catalog_name`, or a custom `name`, `description`, `command`, with `read_only`, `ask_each_run`, `use_imcp_permissions`, `working_folder`, `timeout_seconds`. Same validation and store (`TerminalToolStore`, `terminalTools`) as the Settings sheet, the program path is resolved by the Helper, the person approves in the confirmation window (auto-approved when Approve automatically is on), and existing names are refused before anyone is asked. A catalog command that isn't read-only can't be marked read-only. `discover` and `add_tool` are reserved names.
- Automatic scan: `ServerController.init` scans once in the background when Terminal is on, and `setService` scans when Terminal is turned on. The result is cached in `TerminalDiscoveryCache` and shared by Settings and `terminal_discover`; programs not seen by any earlier scan are marked New in Settings ("seen" set kept under `terminalSeenPrograms`). Nothing is added automatically.
- Helper search folders (`TerminalRunner.searchPath`) already include `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin` and `~/.local/bin`; a test now pins that.
- Settings: "Look Again" re-scans, a failed scan shows its reason, and the tool list refreshes when a client adds a tool.

**Verified**: Terminal test classes and `ServiceWritesTests` (see commit message for the run). A test runs discovery against the real `TerminalRunner` on the build Mac.
**Not verified**: the installed app, the Settings window (nobody can see it from automation), and the confirmation window for `terminal_add_tool`.

**Follow-up (same day): other command-line tools.** Discovery no longer stops at the 16 catalog programs. A new Helper operation `list` (`TerminalRunner.listPrograms`) lists the executables in /opt/homebrew/bin, /usr/local/bin, ~/.local/bin and Homebrew's `opt/*/bin` (not /usr/bin or /bin). It keeps only compiled Mach-O programs and `#!` scripts, each name once, skips hidden files, shells and a second link to the same file, and caps the list at 2,000. The app reports the ones the catalog doesn't cover as `other_tools` in `terminal_discover` (after the catalog `found`), each with a generic command `<full path> {args...}` (asks before each run, not read-only), `suggested_name`, `is_new` and `already_added`. A version line from `--version` is read only for compiled programs that are not on a denylist of interactive or long-running names (and name endings such as -server, -agent, d), 3 second limit, no shell, at most 6 at a time; scripts are never run. Settings shows them in a collapsed "Other command-line tools" group under the catalog suggestions. Nothing is added automatically. Tests: listing rules, probe policy, concurrency cap, generic template, `terminal_discover` output and adding a suggestion.
