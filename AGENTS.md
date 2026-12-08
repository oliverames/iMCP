# Standing rules for this fork

This repository is Oliver Ames's fork of [mattt/iMCP](https://github.com/mattt/iMCP).
`origin` is `oliverames/imcp-pro` (formerly `oliverames/iMCP`); `upstream` is `mattt/iMCP`.

## Where things live

| Folder (beside this checkout) | What it is | Public |
|---|---|---|
| `iMCP` (this repository) | The Mac and iPhone apps, `imcp-server`, and the result-card view | yes |
| `../engines` | Assembles the Notes, Mail and Reminders engines that iMCP Helper runs; builds read `../engines/dist` | no |
| `../imcp-hub` | The Cloudflare Worker behind imcp.dev | no |
| `../research` | Dated research notes and finished plans | no |
| `../iMCP-worktrees`, `../engines-worktrees` | Worktrees for branches | - |
| `../iMCP-backups` | The app as it was before each install | - |
| `../installers` | The engine inputs that `../engines/pins` names | no |
| `../libtailscale` | The `oliverames/libtailscale` checkout behind the Funnel pin | yes |
| `../iMCP-assets`, `../iMCP-screenshots` | Icon sources and screenshots | - |

Session notes go in this repository's `WORKLOG.md` (newest first; older entries are in git history).
Open work is in GitHub issues: `oliverames/iMCP` for the app, `oliverames/imcp-engines` for the engines.

## Private APIs stay on the fork

Apple's private frameworks and private API use belong to this fork only:

- **NotesShared** ("NotesKit"): `notes_structure`, `notes_native_tags`, `notes_pin`,
  `notes_checklist`, `notes_table`, `notes_link`, `notes_append_rich`,
  `notes_edit`, `notes_create_markdown`, and the home-relative-path entitlement that goes with them.
- **ReminderKit**: `reminders_tags`, `reminders_add_link`, `reminders_flag`,
  `reminders_get_private`, `reminders_sections`, `reminders_subtasks`,
  `reminders_list_appearance`, `reminders_groups`, `reminders_smart_lists`,
  `reminders_templates`, `reminders_restore`, `reminders_list_sharing`, `reminders_recently_deleted`.

Never send private API work upstream. Pull requests to `mattt/iMCP` carry only
public frameworks (EventKit, Notes scripting, AppleScript, and the rest).
When a PR has a private commit, keep that commit on an `oliverames` branch and
send the public commits alone.

## One privileged helper

Oliver wants one privileged iMCP helper that holds every permission iMCP needs,
Home included, bundled inside `iMCP.app` (2026-11-30). New protected work goes
into that helper, not into another helper app.

Full Notes, Reminders, and Mail control comes from engines that the helper runs
as child processes. They are assembled outside the repository, in `../engines`.
**The Notes and Mail engines' sources aren't public.** Never commit their code,
binaries, documentation, or tool descriptions here, in issues, or in pull requests.

## Other invariants

- Follow upstream except for the tweaks listed under "What stays on the fork".
  When merging, take upstream's side unless the difference is on that list.
- Notes ids: `NotesIDMapper`'s exact lookup stays; upstream matches by title.
- Every tool's input schema needs `"type": "object"` at its root. One without it
  makes strict clients drop the whole tool list (#14).
- Upstream's Photos service stays off by default, and the dev bootstrap doesn't
  turn it on. Agents never turn it on, call its tools, or test it against a real
  Photos library.
- Push only to `origin`. Never push to `upstream`; upstream work goes through PRs
  from `oliverames` branches to `mattt/iMCP`.
- Coordination: `mattt/iMCP#364` (upstream review order and findings) and
  `oliverames/iMCP#12` (fork tracking). Read both before starting.
- `TopoText` is pinned to Mattt's 0.4.1 upstream release.
- Approvals are Mattt's per-service **Allow tools that make changes** plus the single
  **Approve automatically** switch (`Unattended`). There are no global approval modes.
- `libtailscale` stays pinned to `oliverames/libtailscale` (Funnel).

## What stays on the fork

The fork carries work that is not going upstream. Do not move these into a PR
to `mattt/iMCP`:

- **Private APIs**: NotesShared (`NotesPrivate`, `NotesPrivateTools`,
  `NotesSharedBridge.m`, the home-relative-path read-write entitlement) and
  ReminderKit (`RemindersPrivate`, `RemindersPrivateTools`, `RemindersLists`,
  `RemindersMigration`, and the bridge in `ReminderKitBridge.m`,
  `ReminderKitBridgeInternal.h`, `ReminderKitCore.m`, `ReminderKitReading.m`,
  `ReminderKitReminders.m`, `ReminderKitSections.m`, `ReminderKitLists.m`,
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
- **Safari**: `Safari`, `SafariBookmarksFile`, `SafariScripting`. Mattt has his
  own Safari service in progress.
- **Music playlist writes**: `MusicPlaylistWrites`. Mattt gave another
  contributor the first shot at the write side. The tools follow the Music
  service's "Allow tools that make changes" switch, with no setting of their own.
- **Connectivity**: Cloudflare Tunnel (`CloudflareTunnel`,
  `CloudflareTokenCheck`), Tailscale Funnel (`FunnelAccess`, with the
  `oliverames/libtailscale` pin), OAuth 2.1 (`OAuthAuthority`, `OAuthEndpoints`,
  `OAuthGrant`, `ClientMetadataFetcher`, `AccessToken`), and Tailscale remote
  access (`TailscalePolicyAccess`, the HTTP transport, `RemoteAccessChecklist`).
- **iOS**: the whole app (`iOS/`, `iOSWidgets/`), mobile sync and Approve on
  iPhone (`Mobile`, `MobileCache`, `MobileApprovals`, `RemoteApprovals`,
  `MobileActivity`), and the dev bootstrap (`DevBootstrap`,
  `GeneratedBootstrapSecrets`).
- **Menu bar**: the custom status item and panel (`MenuStructure`,
  `MenuBarPanel`, `MenuBarView`, `MenuBarController`). Mattt declined it in
  #382 because it collides with #316.
- **DEV app icon**: `App/AppIconDev.icon`, the blueprint version. The release icon,
  `App/AppIcon.icon`, is offered upstream in #407; don't bring back upstream's
  `AppIcon.appiconset` while it's open.
- **Home helper**: the bundled XPC helper (`HomeHelperXPC`), with one concealed
  window (HomeKit refuses reads and writes from a helper without one), and
  `HomeAccessGate`, which asks for Home access only on Allow. The helper app itself, `HomeBackend` and
  `HomeHelperLocator` are upstream.
- **Privileged helper and engines**: the unsandboxed helper entitlements,
  `Shared/Engines/`, `EngineCatalog`, `HelperAccessModel`, `SystemPermissions`,
  the engine tools
  appended to Notes, Reminders, and Mail, `Scripts/assemble-reminders-engine.sh` and
  `Scripts/embed-engines.sh`.
- **Terminal tools**: `Shared/Terminal/`, `Terminal`, `TerminalCommand` and
  `TerminalSettingsView`. They run in the unsandboxed helper and use a private
  call to keep iMCP's permissions away from a program.
- **Approvals**: the **Approve automatically** switch (`Unattended`) is the one approval
  pattern that is fork-only. Allow tools that make changes and the shared confirmation window
  are Mattt's design and are upstream (#377).
- **Client pairing** (Oliver, 2026-11-30): replaces upstream 1.9.0's "Always allow this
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
- **Upstream pieces left out on merge** (2026-12-07): upstream's `--screenshots` mode
  (`App/Screenshots`, `Scripts/screenshots.sh`, #415) drives upstream's Settings views and
  `SettingsModel`, which the fork's Settings window doesn't use; the fork's Debug captures are
  in `App/Debug`. `mattt/pairing-xwing` seals a network pairing key the fork's XPC helper
  doesn't have. The fork's `messages_fetch` follows #411: `threadRootId` with `chatId`, upstream's rules, on the fork's store.
- **The iMCP Pro name and icon** (Oliver, 2026-12-08): the fork is called iMCP Pro in everything people
  read (display names, Settings, alerts, permission prompts, About, README) and its icons use its own glyph, an upright M drawn
  as one continuous line in glass (`m.svg` in each `.icon`, the menu bar icons, `App/PublicIcons`, and the hub's
  `public/` favicons). The Dev icon has a blueprint background with no badge. Its source is
  `../iMCP-assets/iMCP Pro M thick.icon`. Identifiers stay `iMCP`: bundle IDs, `iMCP.app` and
  `iMCP Helper.app`, the `iMCP` key in client settings, the MCP server name, and the `iMCP on <Mac>` Bonjour name
  the iPhone looks for. On merge, keep iMCP Pro in UI text over upstream's iMCP.
- **Plain wording in the Mac app** (Oliver, 2026-12-07): "AI Apps" for the Clients tab, "Let AI Apps Connect"
  for the server switch, "Turn On/Off" for iMCP Helper, and "Replace" for re-rolling a token. On merge,
  keep these words over upstream's.
- **Local config and dev tooling**: `Config/*.local.xcconfig`, the local plists,
  and the fork's `Scripts/` helpers (`generate-bootstrap-secrets.sh`,
  `install-ios.sh`, `check-home.py`).

Work in flight upstream is not on this list: #391, #392 and #407 are open, and #387, #388 and #389
are parked (see below).

## Long-term plan for each fork-only feature (Oliver, 2026-11-20)

Permanent on the fork:
- NotesShared and ReminderKit private API tools.
- The custom menu bar status item and panel. Resolve conflicts with #316 here, and once #316 merges, rework the panel around Mattt's wizard and offer it again. The menu accessibility change (real buttons, system background, semantic fonts, standard About panel) was offered separately on #364 on 2026-11-20.
- The iOS app's own design. Keep sending small fixes against `mattt/ios-app`
  (like #391) and rebase when #281 ships.
- The dev bootstrap stays in every build configuration (these builds only reach
  Oliver's own devices).

Waiting for upstream, then switch to Mattt's version:
- Setup Assistant, Settings redesign and Activity row (#387, #388, #389).
- Bundled XPC Home helper: until upstream bundles the helper (#317).
- Safari: until Mattt's Safari service ships.
- Music playlist writes: until #327 merges.
- Tailnet HTTP: adopt #308 once it merges. Funnel, Cloudflare Tunnel and OAuth
  stay fork-only until Mattt decides how OAuth is hosted.
- Notes edits through scripting: `notes_append` and `notes_update` refuse
  notes with checklists, tags or tables; switch to TopoText's edit engine
  once it writes.

The Approve automatically switch (`Unattended`) stays fork-only and defaults to off for new installs.

The Mac hub stays fork-only, like Cloudflare Tunnel (Oliver, 2026-12-07). A Cloudflare Worker at the shared
address routes each request to whichever Mac answers, and the Macs share heartbeats, settings and OAuth grants
through it (`MacHub.swift`, `PublicSite.swift`). The Worker and its deploy setup are Oliver's personal
configuration: they live in `../imcp-hub` (a local git repository, never pushed to this public fork), and
the hub's domain and key reach a Mac only through the dev bootstrap. The hub is always on, with no setup
in Settings; an account flow for other people may come later (oliverames/iMCP#43). Settings → Remote Access shows the hub
on a Mac that joined one. Everywhere else (Oliver, 2026-12-08) Tailscale is the default: a sign-in sheet turns on
Tailscale and Funnel, and "Use your own Cloudflare domain" is under Advanced.

## Build, install, and upstream pull requests

- The gitignored `Shared/Mobile/GeneratedBootstrapSecrets.swift` must exist (`Scripts/generate-bootstrap-secrets.sh`
  makes it). Never commit it.
- Tests: scheme `imcp-serverTests`. A stale `../engines/dist` fails the build; run `../engines/assemble.sh`.
  A Release build stops if it would embed engines without that check; Debug only warns.
- Signed app: `xcodebuild -scheme iMCP -configuration Release -destination platform=macOS EMBED_HOME_HELPER=YES
  -derivedDataPath <scratch> build`, then `Scripts/verify-install.sh <app>`, which runs `codesign --verify --deep
  --strict` and fails on `get-task-allow` in any Mach-O or a main executable without the hardened runtime. Copy the app
  only after both pass. Release builds carry no `get-task-allow` (`CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO` on the Mac
  targets; `Scripts/embed-engines.sh` strips it from the Catalyst helper), so no process can attach a debugger and use
  iMCP Helper's permissions. iMCP Helper refuses to run engines unless its own signature, engines included, validates.
- Install on the MacBook Pro first, then on home-server: copy the current app to `../iMCP-backups/iMCP-before-<change>-<date>.app`
  (`~/iMCP-backups` on home-server), quit iMCP, replace `/Applications/iMCP.app`, restart iMCP Helper, open iMCP.
- iMCP Pro releases (Sparkle through GitHub): `VERSION=<x.y.z> Scripts/release.sh local` builds without the dev
  bootstrap and with only the Reminders engine (public RemCTL), and refuses an app that carries the bootstrap or the
  Notes or Mail engine: every archive sets the developer's secrets file aside, builds with the empty one, and puts it
  back, even after a failure. It notarizes (keychain profile, or the Ames Consulting
  App Store Connect key in 1Password), pushes the version commit and tag, signs the appcast with "iMCP Pro Sparkle EdDSA"
  from 1Password, and leaves a draft release on `oliverames/imcp-pro`. Publish it with `VERSION=<x.y.z>
  Scripts/release.sh publish` only after Oliver says so. Apps check
  `https://github.com/oliverames/imcp-pro/releases/latest/download/appcast.xml`; Debug builds and builds with the dev
  bootstrap (Oliver's Macs, which keep the Notes and Mail engines) never check.
- An upstream pull request starts from `upstream/main` (`git switch -c pr/<name> upstream/main`), never from fork main.
  Before pushing, this prints nothing:
  `git diff upstream/main --name-only | xargs grep -n -E 'amesconsulting|84M4ZF255G|DevBootstrap|GeneratedBootstrapSecrets|oliverames|cloudflared|AppIconDev|iMCP Pro|Assets/m\.svg|blueprint-grid'`

## Working rules

- Verify before claiming done: build the app, run `imcp-serverTests`, and run
  `swift format lint --strict` on the changed files. Distinguish what was
  implemented, built, installed, and verified.
- Record session work in `WORKLOG.md`, newest entry first, in a few lines: what changed, what was
  verified, what is open (with its issue). Trim entries older than a week; git keeps them.
- Don't promise follow-ups in pull request comments under Oliver's name.
- Keep each PR's "Testing" and "Not verified" sections honest.