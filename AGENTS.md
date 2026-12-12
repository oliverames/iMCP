# Fork notes

This repository is Oliver Ames's fork of [mattt/iMCP](https://github.com/mattt/iMCP).
`origin` is `oliverames/iMCP-plus` (formerly `oliverames/imcp_plus`, then `oliverames/iMCP`); `upstream` is `mattt/iMCP`.

## Where things live

| Folder (beside this checkout) | What it is | Public |
|---|---|---|
| `iMCP` (this repository) | The Mac and iPhone apps, `imcp-server`, and the result-card view | yes |
| `../imcp-hub` | The Cloudflare Worker behind imcp.dev | no |
| `../research` | Dated research notes and finished plans | no |
| `../iMCP-worktrees` | Worktrees for upstream PR branches | - |
| `../iMCP-backups` | The app as it was before each install | - |
| `../libtailscale` | The `oliverames/libtailscale` checkout behind the Funnel pin | yes |
| `../iMCP-assets`, `../iMCP-screenshots` | Icon sources and screenshots | - |

Session notes go in this repository's `WORKLOG.md`, newest first.
Open work is tracked in GitHub issues on `oliverames/iMCP-plus`.

## Private APIs stay on the fork

Apple's private frameworks and private API use belong to this fork only:

- **NotesShared** ("NotesKit"): `notes_structure`, `notes_native_tags`, `notes_pin`,
  `notes_checklist`, `notes_table`, `notes_link`, `notes_append_rich`,
  `notes_edit`, `notes_create_markdown`, `notes_recover`, `notes_status`,
  `notes_stored_transcript`, `notes_list_drawings`, `notes_sync_nudge`,
  `notes_sync_push`, `notes_create_smart_folder`, `notes_delete_smart_folder`,
  `notes_paragraph_link`, `notes_paragraph_links`, `notes_paragraph_link_status`,
  and the home-relative-path entitlement that goes with them.
- **ReminderKit**: `reminders_tags`, `reminders_add_link`, `reminders_flag`,
  `reminders_get_private`, `reminders_sections`, `reminders_subtasks`,
  `reminders_list_appearance`, `reminders_groups`, `reminders_smart_lists`,
  `reminders_templates`, `reminders_restore`, `reminders_list_sharing`, `reminders_list_pin`,
  `reminders_sharees`, `reminders_recently_deleted`,
  `reminders_flagged`, `reminders_urgent`, `reminders_assign`, `reminders_early_reminder`,
  `reminders_messaging_contact`, `reminders_attachments`, `reminders_attachment_add`, `reminders_move`,
  `reminders_smart_list_items`, `reminders_smart_filter_preview`, `reminders_export`, `reminders_import`,
  `reminders_stats`.

Pull requests to `mattt/iMCP` carry public frameworks (EventKit, Notes scripting,
AppleScript, and the rest). When a branch has a private commit, that commit stays on an
`oliverames` branch and the public commits go upstream alone.

## One privileged helper

One privileged iMCP helper holds the permissions iMCP needs outside the sandbox,
bundled inside `iMCP.app`. New protected work goes into that helper. A build signed
with a team that has the HomeKit capability carries Home in it; the public download's
helper has no HomeKit entitlement, and its Home tools explain that and change nothing.

Notes and Mail control is native in the app. The engines that used to be assembled
outside the repository in `../engines` are retired: every tool they offered is covered by
a native tool, and a call to an old name is refused with its replacements. No build
bundles engines now. Reminders has no engine since M8: the app does that work itself,
in the sandbox.

## Invariants

- Follow upstream except for the tweaks listed under "What stays on the fork".
  When merging, take upstream's side unless the difference is on that list.
- Notes ids: `NotesIDMapper`'s exact lookup stays; upstream matches by title.
- Every tool's input schema needs `"type": "object"` at its root. One without it
  makes strict clients drop the whole tool list (#14).
- Upstream's Photos service is off by default, and the dev bootstrap leaves it off.
- Upstream work goes through PRs from `oliverames` branches to `mattt/iMCP`.
- Coordination: `mattt/iMCP#364` (upstream review order and findings) and
  `oliverames/iMCP-plus#12` (fork tracking).
- `TopoText` is pinned to Mattt's 0.4.1 upstream release.
- Approvals are Mattt's per-service **Allow tools that make changes** plus the single
  **Approve automatically** switch (`Unattended`). There are no global approval modes.
- `libtailscale` stays pinned to `oliverames/libtailscale` (Funnel).
- Bridge replies (`NotesPrivate.perform`, `RemindersPrivate.perform`): the Swift `perform:` wrapper autoreleases the alloc-init NSString into the queue's pool. Borrow it and copy the bytes (`String(cString:)` on its `utf8String`) inside the queue block, before the pool drains; a bridged Swift string can share the NSString buffer, so using it after the drain is a use-after-free, and `takeRetainedValue` double-releases at drain. Caught live 2026-12-10.
- AppleScript list returns across the subroutine boundary: append dereferenced values (`(field as text)`), never repeat-loop variables. A loop variable marshals as an `obj` object-specifier descriptor, `stringValue` reads nil, and the Swift side sees empty strings (broke every Mail write resolution; caught live 2026-12-10).

## Result cards

A card is for something the person can act on or check. Everything else comes back as data alone.

- **Card**: a change that was made (a note edited, a message sent, a file written), a change that failed,
  and a choice the person has to make.
- **No card**: reads, lists and searches; previews and dry runs; status checks; and routine actions that
  leave nothing to check, such as opening or showing something on the Mac, controlling a device or
  playback, or starting a sync.
- **One call, one card at most.** A batch tool reports the whole batch on one summary card, titled by how
  it went ("Notes Moved", "Some notes not moved", "Notes not moved"). Bulk work goes through the batch
  tools in one guarded call, not a preview and an apply, and not one call per item.
- A card's title says what happened. A dry run that reaches the view is "Preview" with no check mark; a
  failed change is "<Tool title> Failed" with the reason.

`AppWidget.showsCard(for:)` decides which tools ever get a card (a tool that changes something, with a kind
of its own in `kind(forTool:)`), and `ServerController` drops the card for a call that changed nothing
(a read action of a tool that also writes, or a dry run). A new tool takes a side in
`ListedToolsShapeTests.testReadsGetNoCardAndChangesGetOneUnlessRoutine`.

## What stays on the fork

The fork carries work that is not going upstream:

- **Private APIs**: NotesShared (`NotesPrivate`, `NotesPrivateTools`,
  `NotesSharedBridge.m`, the home-relative-path read-write entitlement) and
  ReminderKit (`RemindersPrivate`, `RemindersPrivateTools`, `RemindersLists`,
  `RemindersMigration`, `RemindersRecord`, `RemindersDeepLink`, `RemindersShow`, and the bridge in `ReminderKitBridge.m`,
  `ReminderKitBridgeInternal.h`, `ReminderKitCore.m`, `ReminderKitReading.m`,
  `ReminderKitReminders.m`, `ReminderKitRecords.m`, `ReminderKitWrites.m`, `ReminderKitSections.m`, `ReminderKitLists.m`,
  `ReminderKitGroups.m`, `ReminderKitSmartLists.m`, `ReminderKitProbe.m`, and
  `ReminderKitDebug.m`). The list options on `reminders_lists_create` and
  `reminders_lists_update` in `Reminders.swift` stay on the fork too; EventKit-only
  fixes to that file can go upstream as separate pull requests.
- **RemCTL material**: files with code, tables, or tests ported from
  `viticci/remctl` (MIT) say so in a header, and `App/THIRD-PARTY-NOTICES.md`
  (bundled in the app) carries its license. Add a header to any new file that
  ports from it, and keep the notice in the bundle.
- **Notes editing through scripting**: `NotesWriting`, `NotesWriteTools`,
  `NotesOrganize`, `NotesOrganizeTools`, `NotesExport`, `NotesWrite`. Mattt
  declined the edit layer and is building a TopoText edit engine instead.
- **Safari**: `Safari`, `SafariBookmarksFile`, `SafariLibrary`, `SafariScripting`,
  `SafariTabs`. Mattt has his own Safari service in progress.
- **Music playlist writes**: `MusicPlaylistWrites`. Mattt gave another
  contributor the first shot at the write side. The tools follow the Music
  service's "Allow tools that make changes" switch, with no setting of their own.
- **Connectivity**: Cloudflare Tunnel (`CloudflareTunnel`,
  `CloudflareTokenCheck`), Tailscale Funnel (`FunnelAccess`, with the
  `oliverames/libtailscale` pin), OAuth 2.1 (`OAuthAuthority`, `OAuthEndpoints`,
  `OAuthGrant`, `ClientMetadataFetcher`, `AccessToken`), and Tailscale remote
  access (`TailscalePolicyAccess`, the HTTP transport, `RemoteAccessChecklist`).
- **iOS**: the whole app (`iOS/`, `iOSWidgets/`), mobile sync (Health, Alarms, and
  Device) and Approve on iPhone (`Mobile`, `MobileCache`, `MobileApprovals`,
  `RemoteApprovals`, `MobileActivity`), and the dev bootstrap (`DevBootstrap`,
  `GeneratedBootstrapSecrets`).
- **Menu bar**: the custom status item and panel (`MenuStructure`,
  `MenuBarController`, whose `MenuPanel` is the panel). Mattt declined it in
  #382 because it collides with #316.
- **DEV app icon**: `App/AppIconDev.icon`, the blueprint version. The release icon,
  `App/AppIcon.icon`, is offered upstream in #407 and replaces upstream's
  `AppIcon.appiconset`.
- **Home helper**: the bundled XPC helper (`HomeHelperXPC`), with one concealed
  window (HomeKit refuses reads and writes from a helper without one), and
  `HomeAccessGate` (`Shared/Home/HomeAccess.swift`), which asks for Home access only on Allow. The helper app itself, `HomeBackend` and
  `HomeHelperLocator` are upstream.
- **Privileged helper and engines**: the unsandboxed helper entitlements,
  `Shared/Engines/`, `EngineCatalog`, `HelperAccessModel`, `SystemPermissions`,
  the retired Notes and Mail engine maps, and `Scripts/embed-engines.sh`.
- **Terminal tools**: `Shared/Terminal/`, `Terminal`, `TerminalCommand` and
  `TerminalSettingsView`. They run in the unsandboxed helper and use a private
  call to keep iMCP's permissions away from a program.
- **Approvals**: the **Approve automatically** switch (`Unattended`) is the one approval
  pattern that is fork-only. Allow tools that make changes and the shared confirmation window
  are Mattt's design and are upstream (#377).
- **Client pairing**: replaces upstream 1.9.0's "Always allow this
  client" credential flow, where iMCP showed an `IMCP_CLIENT_CREDENTIAL` value to copy into
  the client's settings. `imcp-server` now keeps its own credential per client in
  `~/Library/Application Support/imcp-server/clients/` (0600) and sends it with a
  single-use six-digit pairing code (`CLI/ClientPairing.swift`: `ConfirmationCode`,
  `PairingOffer`, `PairingLedger`, `PairingCredentialFile`). `PairingClientKey` names the
  credential: a team-signed client by its signing identifier; an unsigned or ad hoc client
  (often a shared interpreter) by its identifier without the `-<cdhash>` suffix plus a hash
  of its script argument, and not at all if its command line can't be read. The approval
  window shows the code, `imcp-server` writes it to the client's MCP log only when iMCP
  hasn't answered within 0.75 s (`DelayedNotice` in `StdioProxy`; the window keeps Allow
  off for 1 s), and "Always allow" trusts that credential. A missing, mismatched, replayed or expired offer fails closed (allow once
  only). Signed clients keep upstream's signature path, and credentials already in a
  client's settings keep working. The OAuth consent page shows a six-digit code that the owner
  types in the Mac window or on the iPhone; neither of those shows it. The approval window is restyled as a macOS 26+ alert panel. When merging upstream
  changes to `ClientCredentials.swift`, `ConnectionApprovalView.swift` or the hello, keep
  these and drop upstream's `showNewCredential` window.
- **Setup/onboarding**: `OnboardingFlow` and `RemoteAccessChecklist` stay here only
  until Mattt merges his own Setup Assistant (he is building on #387); then the
  fork takes his.
- **Upstream pieces left out on merge**: upstream's `--screenshots` mode
  (`App/Screenshots`, `Scripts/screenshots.sh`, #415) drives upstream's Settings views and
  `SettingsModel`, which the fork's Settings window doesn't use; the fork's Debug captures are
  in `App/Debug`. `mattt/pairing-xwing` seals a network pairing key the fork's XPC helper
  doesn't have. The fork's `messages_fetch` follows #411: `threadRootId` with `chatId`, upstream's rules, on the fork's store.
- **The iMCP+ name and icon**: the fork is called iMCP+ in everything people
  read (display names, Settings, alerts, permission prompts, About, README) and its icons use its own glyph, an upright M drawn
  as one continuous line in glass (`m.svg` in each `.icon`, the menu bar icons, `App/PublicIcons`, and the hub's
  `public/` favicons). The Dev icon has a blueprint background with no badge. Its source is
  `../iMCP-assets/iMCP+ M.icon`. Bundle IDs are `com.amesconsulting.imcp.*` (the Mac app is
  `com.amesconsulting.imcp.mac`, the helper `com.amesconsulting.imcp.mac.helper`, iOS
  `com.amesconsulting.imcp`). File names stay `iMCP`: `iMCP.app` and `iMCP Helper.app`, the
  `iMCP` key in client settings, the MCP server name, and the `iMCP on <Mac>` Bonjour name
  the iPhone looks for. On merge, keep iMCP+ in UI text over upstream's iMCP.
- **Plain wording in the Mac app**: "AI Apps" for the Clients tab, "Let AI Apps Connect"
  for the server switch, "Turn On/Off" for iMCP Helper, and "Replace" for re-rolling a token. On merge,
  keep these words over upstream's.
- **Local dev tooling**: the fork's `Scripts/` helpers (`generate-bootstrap-secrets.sh`,
  `install-ios.sh`, `check-home.py`, `check-ios.py`).

## Long-term plan for each fork-only feature

Permanent on the fork:
- NotesShared and ReminderKit private API tools.
- The custom menu bar status item and panel. Resolve conflicts with #316 here, and once #316 merges, rework the panel around Mattt's wizard and offer it again.
- The iOS app's own design. Keep sending small fixes against `mattt/ios-app`
  (like #391) and rebase when #281 ships.
- The dev bootstrap stays in every build configuration (these builds only reach
  Oliver's own devices).

Replaced by Mattt's version when upstream ships it:
- Setup Assistant, Settings redesign and Activity row (#387, #388, #389).
- Bundled XPC Home helper: until upstream bundles the helper (#317).
- Safari: until Mattt's Safari service ships.
- Music playlist writes: until #327 merges.
- Tailnet HTTP: adopt #308 once it merges. Funnel, Cloudflare Tunnel and OAuth
  stay fork-only until Mattt decides how OAuth is hosted.
- Notes edits through scripting: with Private Notes features off, `notes_append` and
  `notes_update` refuse notes with links, checklists, tags, tables or attachments; with
  it on, they go through `notes_edit`'s native path (TopoText's `NoteEditor` plans the
  edit and Notes' own editor applies it). Switch to TopoText's edit engine itself if it
  ever writes.

The Approve automatically switch (`Unattended`) stays fork-only and defaults to off for new installs.

The Mac hub stays fork-only, like Cloudflare Tunnel. A Cloudflare Worker at the shared
address routes each request to whichever Mac answers, and the Macs share heartbeats, settings and OAuth grants
through it (`MacHub.swift`, `PublicSite.swift`). The Worker and its deploy setup are Oliver's personal
configuration: they live in `../imcp-hub` (a local git repository), and
the hub's domain and key reach a Mac through the dev bootstrap or a join code copied from a
joined Mac. The hub is always on; a bootstrap Mac needs no setup in Settings, and a second
Mac can join with that join code in Settings > Remote Access. An account flow for other
people may come later (oliverames/iMCP-plus#43). Settings > Remote Access shows the hub
on a Mac that joined one. Everywhere else Tailscale is the default: a sign-in sheet turns on
Tailscale and Funnel, and "Use your own Cloudflare domain" is under Advanced.

## Build, install, and upstream pull requests

- The gitignored `Shared/Mobile/GeneratedBootstrapSecrets.swift` must exist (`Scripts/generate-bootstrap-secrets.sh`
  makes it).
- Tests: scheme `imcp-serverTests`.
- Signed app: `xcodebuild -scheme iMCP -configuration Release -destination platform=macOS EMBED_HOME_HELPER=YES
  -derivedDataPath <scratch> build`, then `Scripts/verify-install.sh <app>`, which runs `codesign --verify --deep
  --strict` and fails on `get-task-allow` in any Mach-O or a main executable without the hardened runtime. Copy the app
  only after both pass. Release builds carry no `get-task-allow` (`CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO` on the Mac
  targets; `Scripts/build-helper.sh` strips it from the Catalyst helper), so no process can attach a debugger and use
  iMCP Helper's permissions.
- Install on the MacBook Pro first, then on home-server: copy the current app to `../iMCP-backups/iMCP-before-<change>-<date>.app`
  (`~/iMCP-backups` on home-server), quit iMCP, replace `/Applications/iMCP.app`, restart iMCP Helper, open iMCP.
- iMCP+ releases (Sparkle through GitHub): `VERSION=<x.y.z> Scripts/release.sh local` builds without the dev
  bootstrap and with no engines (Reminders is native since M8; the Helper ships in public builds), and
  refuses an app that carries the bootstrap or any engine: every archive sets the developer's secrets file aside, builds with the empty one, and puts it
  back, even after a failure. It notarizes (keychain profile, or the Ames Consulting
  App Store Connect key in 1Password), pushes the version commit and tag, signs the appcast with "imcp_plus Sparkle EdDSA"
  from 1Password, and leaves a draft release on `oliverames/iMCP-plus`. Publish it with `VERSION=<x.y.z>
  Scripts/release.sh publish` only after Oliver says so. Apps check
  `https://github.com/oliverames/iMCP-plus/releases/latest/download/appcast.xml`; Debug builds and builds with the dev
  bootstrap (Oliver's Macs) never check.
- iOS TestFlight: archive the `iMCP iOS` scheme Release for generic iOS with the dev bootstrap in place (never `Scripts/release.sh`, which strips it), export with an `app-store-connect` ExportOptions plist (automatic signing, team `84M4ZF255G`), and upload the IPA with `xcrun altool --upload-app --type ios --apiKey ... --apiIssuer ...` using the App Store Connect key and issuer from 1Password (vault Development). `altool` only finds the key as `~/.private_keys/AuthKey_<KEY_ID>.p8` (mode 600); delete it after uploading. App Intent descriptions and parameter descriptions must not contain "iphone", "ipad", "mac", "apple" or "siri" (ITMS-90626, rejected in processing under build 41); say "this device" and "the user's computer". Poll `buildUploads` for processing errors (a failed upload never appears in `/v1/builds`), then confirm the build is `VALID` with `usesNonExemptEncryption=false` and check `internalBuildState` instead of assigning it to the internal group (which auto-distributes all builds). In the Development vault's "Ames Consulting App Store Connect API Key" item, the `credential` field holds the Key ID (the `username` field holds the key name) and the "Issuer ID" field holds the issuer. An ExportOptions plist with `destination=upload` makes `-exportArchive` upload directly (build 43 did this and landed VALID); to confirm via the API, list `/v1/builds` sorted by `-uploadedDate` (the build number is the `version` attribute there) and read distribution from the internal group's builds, as the `betaBuilds` endpoints 404 for this key. Build numbers can diverge per platform after a rejected iOS upload (2026-12-10: Mac and its embedded targets 41, iOS 43); `Scripts/release.sh bump` takes the maximum and normalizes. iMCP Helper is embedded in the Mac app and keeps the Mac build number even though its Catalyst `SDKROOT = iphoneos` makes it look like an iOS target: a manual iOS-only bump touches `iMCP iOS`, `iMCP iOS Widgets` and `iMCP iOS UITests` only, never Helper or SignatureService.
- An upstream pull request starts from `upstream/main` (`git switch -c pr/<name> upstream/main`), never from fork main.
  Before pushing, this prints nothing:
  `git diff upstream/main --name-only | xargs grep -n -E 'amesconsulting|84M4ZF255G|DevBootstrap|GeneratedBootstrapSecrets|oliverames|cloudflared|AppIconDev|iMCP\+|Assets/m\.svg|blueprint-grid'`
- Verify a change by building the app, running `imcp-serverTests`, and running `swift format lint --strict` on the
  changed files.
