<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/hero-plus-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="Assets/hero-plus-light.png">
    <img src="Assets/hero-plus-light.png" width="506" alt="iMCP+: an arc of the Mac app icons it connects, with the iMCP+ logo in its center, above the iMCP+ name">
  </picture>
</p>

<p align="center">
  <strong>Connect Claude and other AI apps to the apps on your Mac: Notes, Reminders, Mail, Messages, Calendar and 18 more.</strong>
</p>

<p align="center">
  <code>23 services</code> &bull;
  <code>macOS 15.1+</code> &bull;
  <code>iPhone and iPad app</code> &bull;
  <code>Tailscale or Cloudflare for remote access</code>
</p>

<p align="center">
  <a href="LICENSE.md">
    <img src="https://img.shields.io/badge/license-MIT-f5a542?style=flat-square" alt="License">
  </a>
  <a href="https://github.com/mattt/iMCP">
    <img src="https://img.shields.io/badge/fork_of-iMCP-f5a542?style=flat-square" alt="Fork of iMCP">
  </a>
  <a href="https://www.buymeacoffee.com/oliverames">
    <img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support-f5a542?style=flat-square&logo=buy-me-a-coffee&logoColor=white" alt="Buy Me a Coffee">
  </a>
</p>

---

iMCP+ is a Mac app for connecting your Mac with AI apps,
so they can check your calendar, find a note, read a message thread or add a reminder.
It works with [Claude Desktop][claude-app],
the [ChatGPT desktop app][chatgpt-app],
local models served by [llama.cpp][llama-cpp],
and a [growing list of clients][mcp-clients] that support the
[Model Context Protocol (MCP)][mcp].

[Ames Consulting](https://ames.consulting) makes iMCP+.
It's built on [iMCP](https://github.com/mattt/iMCP), which Mattt created, and it adds the things iMCP leaves out on purpose: deeper control of Notes and Reminders through Apple's private frameworks, Safari, Terminal tools, an iPhone app, and a way to reach your Mac from anywhere.

## Why this exists

iMCP is careful about what it ships, and that's right for an app meant for everyone. Some of what I wanted from it can't meet that bar. Editing a note's checklist or a reminder's subtasks takes private Apple frameworks, and reaching your Mac from Claude on the web takes a public address. Those trade-offs make sense for people who want the extra reach, and they'd be the wrong ones for iMCP.

So iMCP+ carries them. It follows iMCP closely, keeps every iMCP feature, and offers changes that belong in iMCP back to Mattt as pull requests. If you want only what Mattt ships and supports, use [iMCP](https://github.com/mattt/iMCP).

## iMCP+ and iMCP

| | iMCP | iMCP+ |
| --- | --- | --- |
| **Calendar, Contacts, Location, Maps, Messages, Phone, Photos, Shortcuts, Weather, Files** | Yes | Yes, following iMCP |
| **Notes** | Read, search and create notes | Also edit, move, delete and export notes, and work with tags, checklists, tables, pins and links through Apple's private NotesShared framework |
| **Reminders** | Lists and reminders through EventKit | Also tags, sections, subtasks, smart lists, list groups and icons through the private ReminderKit framework, with tools ported from [RemCTL](https://github.com/viticci/remctl) |
| **Mail** | Search and read messages, and open a new message in your email app | Also read message bodies and attachment bytes, organize messages, and save drafts |
| **Safari** | Not yet | Tabs on this Mac and in iCloud Tabs, bookmarks, History and the Reading List |
| **Music** | Playback, the catalog and your playlists | Also create playlists and add or remove their tracks |
| **Terminal** | No | Offer your own command-line tools to AI apps, each with typed arguments and no shell |
| **Helper** | A Home helper | One helper outside the sandbox that runs Terminal tools; the public download's copy has no HomeKit entitlement, so its Home tools explain that and change nothing |
| **Reaching your Mac** | AI apps on this Mac | Also from anywhere: sign in with Tailscale and Funnel gives your Mac a public address for cloud apps like Claude on the web, or use your own Cloudflare domain |
| **iPhone and iPad** | In progress | An app that shares Health, Alarms and Device data, and when you turn them on there, Contacts, Location, Calendar, Reminders and Home as a serving source alongside your Macs; it shows every tool call and answers approvals from your phone |
| **Approvals** | Allow tools that make changes, per service, and trust by code signature | Also single-use six-digit pairing codes for clients that can't be verified by their signature, and an Approve automatically switch for unattended use |
| **Result cards** | Offered in [mattt/iMCP#419](https://github.com/mattt/iMCP/pull/419) | Results drawn like the Apple apps they came from, in clients that support MCP Apps |
| **Updates** | From imcp.app | From this repository's GitHub Releases |

## Quick start

Download `iMCP.zip` from [GitHub Releases](https://github.com/oliverames/iMCP-plus/releases/latest), unzip it, and move `iMCP.app` to Applications. The app is signed with Developer ID and notarized, and updates itself through Sparkle.

To build it yourself instead, clone the repository and build it with your own Apple Developer team:

```bash
git clone https://github.com/oliverames/iMCP-plus.git
cd iMCP-plus
IMCP_SKIP_1PASSWORD=1 Scripts/generate-bootstrap-secrets.sh
open iMCP.xcodeproj
```

Choose your team under Signing & Capabilities, then run the **iMCP** scheme. On first launch, a setup assistant walks you through turning on services, connecting an AI app, remote access, and pairing an iPhone or iPad. iMCP+ lives in your menu bar. Turn on the services you want, then [connect an AI app](#getting-started).

## Capabilities

<table>
  <tr>
    <th width="48">
      <img src="Assets/alarms.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Alarms</strong></td>
    <td>Set one-time and weekly alarms and countdown timers on your iPhone or iPad, list them, and cancel them. They sound even in silent mode and Focus. Needs iMCP+ for iOS, which you <a href="#imcp-for-iphone-and-ipad">build with your own Apple Developer account</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/calendar.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Calendar</strong></td>
    <td>View and manage calendar events, including creating new events with customizable settings like recurrence, alarms, and availability status.</td>
  </tr>
  <tr>
    <th width="48"></th>
    <td><strong>Capture</strong></td>
    <td>Take a picture with the camera, record audio with the microphone, and take a screenshot of the screen, a window, or an application. iMCP+ asks you to confirm each capture. Needs Camera, Microphone, or Screen Recording permission, depending on the tool.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/contacts.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Contacts</strong></td>
    <td>Access contact information about yourself and search your contacts by name, phone number, or email address.</td>
  </tr>
  <tr>
    <th width="48"></th>
    <td><strong>Device</strong></td>
    <td>Read battery, Focus, motion activity, and location from your iPhone or iPad. Needs iMCP+ for iOS, which you <a href="#imcp-for-iphone-and-ipad">build with your own Apple Developer account</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/files.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Files</strong></td>
    <td>List, read, and search the folders that you share, and, with the setting turned on, write, move, and trash files in them. Needs <a href="#shared-folders">folders that you add</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/health.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Health</strong></td>
    <td>Read Health data from your iPhone or iPad: samples, daily statistics, workouts, and health records. Needs iMCP+ for iOS, which you <a href="#imcp-for-iphone-and-ipad">build with your own Apple Developer account</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/home.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Home</strong></td>
    <td>Find homes, rooms, accessories, scenes, and automations, read and control accessories, and organize rooms and zones. The public download includes <a href="#imcp-helper">iMCP+ Helper</a> without the HomeKit entitlement Apple doesn't allow there, so its Home tools explain that and change nothing; Home works in a build signed with a team that has the HomeKit capability.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/location.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Location</strong></td>
    <td>Access current location data and convert between addresses and geographic coordinates.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/mail.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Mail</strong></td>
    <td>List mailboxes and accounts, search messages by sender, subject, mailbox, date, or read status (or with a Boolean query, bodies included on request), and read messages stored on your Mac in full: body, headers, links, and attachments with their bytes. With "Allow tools that make changes" on, organize messages, create mailboxes, and save drafts, replies, and forwards that are never sent. Reading mail needs <a href="#mail-access-and-search">access to your Mail folder</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/maps.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Maps</strong></td>
    <td>Provides location services including place search, directions, points of interest lookup, travel time estimation, and static map image generation.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/messages.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Messages</strong></td>
    <td>List and export conversations, and read and search messages with their reactions, threaded replies,
    edits, unsent messages, effects, link previews, polls, Check Ins, stickers, group events, and attachments.
    Send messages and files to people or group chats, confirming each send in iMCP+.
    Sending requires Automation permission for Messages.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/music.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Music</strong></td>
    <td>See what's playing in the Music app, control playback, list your playlists and their tracks, and search the Apple Music catalog. With "Allow tools that make changes" on in the service's settings, create playlists and add or remove their tracks. There is no tool to delete a playlist, and Music may undo a change a few seconds later when iCloud Music Library is on. Playback and playlist tools need Automation permission for Music; catalog search needs Apple Music access.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/notes.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Notes</strong></td>
    <td>Search notes by text, tag, folder, date, pinned state, or what they contain (checklists, tables, links, attachments), and read them as Markdown. List accounts, folders, tags, attachments, and counts. With the setting turned on, create, edit, move, rename, and delete notes and folders, and export notes.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/phone.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Phone</strong></td>
    <td>View call history synced from your iPhone, filter calls by participant, date, or call type, and start calls with system confirmation.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/photos.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Photos</strong></td>
    <td>Give photos and their details to the connected client: list albums, find photos and videos by album, date, type, favorite status, or place, view a photo or a contact sheet of several photos as images, and open the system photo picker with a search so that you choose which photos to share. Hidden photos are left out.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/reminders.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Reminders</strong></td>
    <td>View, create, edit, and delete reminders with customizable due dates, recurrence, priorities, and alerts across different reminder lists, and manage the lists themselves. With Private Reminders features on, also tags, sections, subtasks, smart lists, list groups, icons, and sharing.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/safari.png" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Safari</strong></td>
    <td>List the tabs open in Safari on this Mac, and the tabs on your other devices from iCloud Tabs. Search Safari's bookmarks, Reading List, and History. Bookmarks, the Reading List, History, and iCloud Tabs are read from Safari's own files, which needs Full Disk Access for iMCP+; without it, the bookmark tools read a file that you export with File &gt; Export &gt; Bookmarks. Bookmarks can't be changed or removed. With "Allow tools that make changes" on, open pages, close a tab, open another device's tabs on this Mac, and add pages to the Reading List. Tabs and the Reading List need Automation permission for Safari.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/shortcuts.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Shortcuts</strong></td>
    <td>List, run, and view shortcuts on your Mac, and start creating one that you confirm in Shortcuts.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/terminal.png" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Terminal</strong></td>
    <td>This fork only. Offer <a href="#terminal-tools-this-fork">your own command-line tools</a> to AI apps, each with typed arguments, without a shell.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/voice-memos.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Voice Memos</strong></td>
    <td>Fetch recordings from Voice Memos, with transcripts and audio, filtering by title, folder, or date, or reading Recently Deleted, and rename a recording (a tool that makes changes, which needs iMCP+ Helper and backs up the library first). Needs <a href="#voice-memos-library-access">access to your Voice Memos folder</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/voicemail.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Voicemail</strong></td>
    <td>Fetch voicemails synced from your iPhone, with transcripts and audio, filtering by sender, date, message type, or mailbox (inbox, blocked, or deleted).</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/weather.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Weather</strong></td>
    <td>Access current weather conditions including temperature, wind speed, and weather conditions for any location.</td>
  </tr>
</table>

## Getting Started

To use iMCP+, you need two apps:
iMCP+, which gives access to the services you turn on,
and an AI app that can connect to MCP servers.
Install iMCP+ and turn on services first.
Then follow the instructions for your AI app:

- [Claude Desktop](#connect-to-claude-desktop)
- [ChatGPT desktop app](#connect-to-the-chatgpt-desktop-app)
- [Claude Code, llama.cpp, and other clients](#connect-to-other-clients)

### Download and open the app

Download `iMCP.zip` from [GitHub Releases](https://github.com/oliverames/iMCP-plus/releases/latest), unzip it, and move `iMCP.app` to Applications.
The app file is still named `iMCP.app`, so the paths in the client settings below don't change.
The public download includes iMCP+ Helper in the app, without the HomeKit entitlement (see [iMCP+ Helper](#imcp-helper)). The Notes and Mail tools are native in every build; the engines they replaced are retired.
On first launch, a setup assistant walks you through turning on services, connecting an AI app, remote access, and pairing an iPhone or iPad.
You can also [build it from source](#quick-start) with your own Apple Developer team.

<img align="right" width="344" src="/Assets/imcp-screenshot-first-launch.png" alt="Screenshot of the iMCP+ menu, with the Enable MCP Server switch at the top and a list of services below it" />

When you open the app,
you'll see a
<img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
icon in your menu bar.

Click this icon to open the iMCP+ menu.
The blue "Enable MCP Server" switch at the top indicates that
the MCP server is running and ready to connect with AI apps.
iMCP+ must be open for AI apps to use it.

Below the switch, the menu lists the available services.
Maps is on when you first open iMCP+;
the other services are off and appear in gray.
iMCP+ also includes a tool that plays a system sound.
That tool is always available, even with every service off,
so you can test a connection without granting any permissions.

<br clear="all">

<img align="right" width="372" src="/Assets/imcp-screenshot-grant-permission.png" alt="Screenshot of macOS permission dialog" />

### Turn on services

To turn on a service, click its icon.
macOS asks you for permission.
For example, when you turn on Calendar,
a dialog asks "'iMCP+' Would Like Full Access to Your Calendar".
Click "Allow Full Access" to continue.

> [!IMPORTANT]
> iMCP+ **does not** collect your data.
> The only data it stores is a copy of what a paired iPhone or iPad sends
> for the Health, Alarms, Device, Contacts, Location, Calendar, Reminders, and Home services, and its last location fix,
> as described in [iMCP+ for iPhone and iPad](#imcp-for-iphone-and-ipad).
> AI apps like Claude and ChatGPT _do_ send
> your data off device as part of tool calls.
> Turn on only the services you want your AI app to use.
> To keep your data on your Mac,
> [use a local model with llama.cpp](#llamacpp).

<br clear="all">

<img align="right" width="344" src="/Assets/imcp-screenshot-all-services-active.png" alt="Screenshot of the iMCP+ menu with all services turned on" />

When a service is on,
its icon changes from gray to the service's color:
red for Calendar, green for Messages, blue for Location, and so on.

Repeat these steps for each service that you want to use.
macOS asks for each permission separately,
so iMCP+ can access only the data that you allow.
To turn off a service, click its icon again.
To turn off individual tools in a service,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", and then click the service in the sidebar.

<br clear="all">

### Allow tools that make changes

Each service that has tools that make changes
has an **Allow tools that make changes** switch on its Settings page.
While it is off, clients don't see that service's tools that make changes
and a call to one is refused, so nothing changes.
Tools that only read are never affected.
Deleting counts as a change,
so the same switch covers it.
The switch is in the header of the section that lists these tools,
after the section of tools that only read.
While the switch is off, their rows are dimmed and show no switch.
While it is on, a tool's own switch still turns that one tool off.

| Service                                                   | **Allow tools that make changes** starts |
| --------------------------------------------------------- | ----------------------- |
| Calendar, Capture, Contacts, Home, Mail, Music, Phone, Reminders, Shortcuts | On                      |
| Notes (creating notes and folders), Messages (sending), Files, Safari, Voice Memos    | Off                     |
| Terminal (your tools that can change things)              | Off                     |

The services in the first row already had write tools
before this switch existed,
so they start on and an update changes nothing for them.
Write tools that are new, such as creating notes,
start off until you turn them on.
The services that gain write tools later
(Files, Safari, and Voice Memos)
start off too.

Sending something to another person needs one more step.
Even with **Allow tools that make changes** on,
a tool that sends a message
(`messages_send` and `messages_send_attachment` today)
shows a window with the client's name, the recipient's exact handles, the service, and the full text,
and sends only after you click its button.
When a verified code signature admitted the connection,
through a trusted signature or the approval dialog for a verified client,
the window names the signing identifier that the approval dialog showed.
When a trusted credential admitted it, even for a signed client,
or when iMCP+ couldn't verify the client's signature,
the window gives the name that the client reports.
The window waits 50 seconds and then cancels,
shows one request at a time,
and has no "always allow",
so each send needs its own click.
Starting a call is the same:
the Phone app asks you to confirm before dialing.
Taking a picture, recording audio, and taking a screenshot with Capture ask you to confirm each capture the same way.

### Approve connections

<img align="right" width="372" src="/Assets/imcp-screenshot-approve-connection.png" alt="Screenshot of the iMCP+ dialog that asks whether to allow an app to connect, with Don't Allow and Allow buttons" />

The first time an AI app connects,
iMCP+ asks whether to allow it to connect
and names the services that the app can use.
Click "Allow" to connect, or "Don't Allow" to refuse.
"Allow" turns on a second after the dialog opens,
and pressing Return doesn't click it,
so that a click or a key press meant for another window
doesn't approve a client as the dialog opens.
If you don't answer within two minutes, iMCP+ denies the connection.
After you deny a client that presents a credential
or that iMCP+ identifies by its code signature,
iMCP+ denies connections from that client
without asking for 30 seconds.
iMCP+ shows up to three dialogs at once,
and refuses connections while "Enable MCP Server" is off.

Any app can report any name,
so iMCP+ doesn't trust a client by its name.
Instead, iMCP+ trusts a client by the code signature of the app that started it,
such as Claude Code, Claude, or Codex,
and trusts other clients by a credential that iMCP+ created for them.

For a client that passes the signature checks,
the dialog names the signing identifier
and the publisher that iMCP+ verified,
or the team when the certificate names no organization;
the team is in the publisher's tooltip.
To skip the dialog next time, select "Always allow this app".
iMCP+ stores the client's signing identifier and team in your Keychain,
and trusts later versions of the same app.
You don't need to add anything to the client's settings.
`imcp-server` finds the app that started it
and the app that holds the other ends of its standard input and output,
and iMCP+ accepts only an app whose running code matches a valid signature
from a certificate that Apple issued to a team,
with the hardened runtime and without entitlements for debugging
or for loading libraries named in its environment.
iMCP+ refuses parts of macOS, interpreters and shells by their signing identifiers,
and Electron apps whose fuses let them run as Node.js
or load code from outside their checked `app.asar`.
iMCP+ checks the signature each time the client connects.
A client that updated on disk but hasn't restarted
gets the credential flow until it restarts.
If iMCP+ can't verify a client's signature,
the dialog asks about an unverified app and offers a credential instead.
The reason is in iMCP+'s log,
with the signing identifier, team, and publisher that iMCP+ compared,
but no paths, arguments, or credentials.
To read it, run this command in Terminal:

```console
log show --last 1h --style compact --predicate 'subsystem == "com.amesconsulting.imcp.mac" AND category == "server" AND (eventMessage CONTAINS "signature check" OR eventMessage CONTAINS "identify its client")'
```

The dialog gives the name that the app reports,
or, if the app presents a credential that you haven't approved yet,
the name of the client that iMCP+ created the credential for;
for a credential that iMCP+ didn't create or has removed, it says so.

> [!IMPORTANT]
> A command-line client such as Claude Code or Codex
> runs the MCP servers in its settings for whatever program starts it,
> so any app on your Mac that can start that client can use iMCP+ through it
> after you trust the client.
> For an app such as Claude,
> other software that runs as you outside App Sandbox
> can use iMCP+ through the app's signature.
> The approval dialog says so for each client that iMCP+ verifies.
> A credential has the same limit,
> because such an app can also read the client's settings.
> Trust by signature saves you from copying a secret
> and shows you which team made the client.
> It doesn't protect iMCP+ from other software that runs as you
> outside App Sandbox.

Clients that don't pass, such as an MCP server started from a terminal
or by a script, pair with a six-digit code.
`imcp-server` keeps its own credential for each client in
`~/Library/Application Support/imcp-server/clients/` (a file only you can read,
which you never see or copy),
and sends it to iMCP+ with a one-time pairing offer after it checks that iMCP+ is genuine.
The approval window shows the six-digit code from that offer.
If iMCP+ hasn't answered within 0.75 seconds,
`imcp-server` also writes the code to the client's MCP log,
so you can compare the two codes before you allow the client.
To skip the dialog next time, select "Always allow this client",
which trusts that credential.
A missing, mismatched, replayed, or expired offer fails closed:
iMCP+ allows that connection once only.
A credential already in the client's settings still works:
if the settings set `IMCP_CLIENT_CREDENTIAL`,
for example because an earlier version of iMCP+
[set up Claude Desktop](#connect-to-claude-desktop),
`imcp-server` sends that value instead of making a pairing offer of its own.
iMCP+ stores only a hash of each credential, in your Keychain,
and shows a notification each time a trusted client connects.
You can remove trusted clients in
<img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings" > "Clients",
which revokes their credentials or signatures and closes their connections.

> [!NOTE]
> Earlier versions of iMCP+ trusted clients by name.
> Those clients need your approval again;
> select "Always allow this app" to trust each one by its code signature,
> or "Always allow this client" to trust it by a credential
> if iMCP+ can't verify its signature.

<br clear="all">

### Choose which calendars clients can see

By default, iMCP+ shares all of your calendars.
To share only some,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", click Calendar in the sidebar,
and then turn off the calendars to keep private.
Click an account to show its calendars;
each account says how many of its calendars are on.

Clients can't list, search, or create events in a calendar that you turn off,
and they can't change or delete its events.
A request that names such a calendar returns an error that says so.
"Show new calendars automatically", below the list of calendars,
controls what happens to calendars you add later:
when it's off, iMCP+ keeps new calendars private until you turn them on.

### Choose which reminder lists clients can see

By default, iMCP+ shares all of your reminder lists.
To share only some,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", click Reminders in the sidebar,
and then turn off the lists to keep private.
It works like the calendar choice above.

Clients can't list, fetch, or search the reminders in a list that you turn off,
and they can't create, change, move, complete, or delete reminders in it
or rename, change, or delete the list.
A request that names such a list or one of its reminders returns an error that says so.
"Show new lists automatically", below the lists,
controls what happens to lists you add later:
when it's off, iMCP+ keeps new lists private until you turn them on,
except a list that a client creates itself.
The private Reminders tools follow the same choice:
they refuse a reminder or list that you turned off, including a deleted reminder
whose list ReminderKit can't name, a smart list whose filter names such a list,
and a template saved from one, and they leave all of these out of their replies.
The native Reminders prompts and resources follow the same choice:
they are offered only while the client may call the tools they need,
and reading one for a hidden list refuses.

### Reminder lists, groups, pins, and icons (this fork)

These use Apple's unsupported ReminderKit framework, so they work only while
"Private Reminders features" is on in Settings under Reminders
(on by default; turning it off keeps it off). Everything is saved through Reminders, never by editing its database,
and each write is read back and reported as `verified`.

- `reminders_lists` and `reminders_lists_get` add each list's icon (`symbol`) or `emoji`,
  its `group`, `isGroceries` and `grocery` settings, `pinned`, and `sharing` (shared or not,
  shared to me, owned by me, the number of people).
  With the setting off, or if ReminderKit can't answer, each list says `details: "basic"`
  and returns what EventKit knows. `reminders_lists` takes `counts: true` for the number of
  active, completed, and overdue reminders in each list (subtasks included).
- `reminders_lists_create` and `reminders_lists_update` take `symbol`, `emoji`, `group` or `group_id`,
  `groceries`, and `grocery_locale`; update also takes `standard` and `ungroup`.
  They are checked before anything is saved. The title and color are saved through EventKit,
  then the rest in one ReminderKit save. If that second step fails, the error says what was already saved
  and the list's identifier.
- `reminders_list_icons` lists the icon names that Reminders' own picker offers.
  Other names, SF Symbol names included, are refused. It reads nothing and works with the setting off.
- `reminders_list_pin` pins or unpins a list, or a custom smart list (`pinned` is true by default).
- `reminders_sharees` reads who a list is shared with and who owns it.
- `reminders_list_sharing` invites a person to an iCloud list by email address or phone number,
  or removes one (by `sharee_id` from `reminders_sharees`, or by address). It changes the list's
  iCloud share, as Reminders' own Share does. Every invite and removal waits for you to approve it on the Mac,
  in the same window that sending a message uses (Approve automatically applies), and shows the list and the person.
  iMCP+ doesn't message the person: the result has the list's `shareURL` to send them.
  Only the list's owner can do this, the owner can't be removed, and it follows `reminders_lists_update`'s switch.
- `reminders_recently_deleted` lists what is in Recently Deleted (the last 30 days, in pages): each reminder's id,
  title, parent, the list it came from when ReminderKit still knows it, and when it was last changed.
  A reminder deleted through EventKit (such as `reminders_delete`) often has no list. While a list is turned off,
  reminders from it and ones with no list are left out, and `leftOut` says how many.
  `reminders_restore` takes the id and, when the list is known, needs no `list`.
- `reminders_groups` adds `get` (one group, always with counts), `counts: true` on `list`
  (the number of active and completed top-level reminders per list and per group), a `position`
  on each child, and `move_list` (`position` first, last, before, or after, with `sibling` or `sibling_id`).
  The order is the order ReminderKit returns; it hasn't been compared with the order Reminders shows.
- Lists that you turned off in Settings stay out of all of it:
  a request that names one is refused, and group totals count only the lists that are shared.
- Pinning and reordering follow `reminders_lists_update`'s switch, and the new list options follow the
  switch of the tool they are passed to, so switching a tool off stops its options too.

### Mail access and search

Mail store access uses [Envelope](https://github.com/mattt/Envelope),
which reads the local index and message files
and selects readable content with its internal MIME reader.
iMCP+ manages folder access, tool arguments, JSON output, and composition.

Mail reading requires access to `~/Library/Mail`.
If folder access is unavailable, `mail_compose` can still open a compose window
in the default email app.
It does not save or send a message.

Mail reads use a read-only SQLite connection and require WAL journal mode.
iMCP+ does not change the index's journal mode or run checkpoints.
It permits one Mail database connection at a time;
concurrent reads wait their turn,
and a read returns an error if SQLite reports a lock conflict.
Each SQL statement has a 100 ms execution budget,
all statements of one read share a 1 s budget,
and statements check task cancellation.
The deadline is cooperative; it cannot interrupt a filesystem operation
while SQLite is waiting for that operation to finish.
Slow searches can fail instead of returning results.
Service status checks do not open SQLite connections,
and message reads close the database before scanning mailbox files.
These limits reduce interference, but active reads can still delay WAL checkpoints.

Use the `@id` string from `mail_mailboxes_list` as the `mailbox` filter
in `mail_messages_search`, for example `{"mailbox": "V10:12"}`.
The identifier includes the Mail store,
so an identifier from before a Mail store upgrade returns an error.
The `url` field describes storage and is not a search identifier.
Each mailbox includes an account identifier when available.
The account's `email` field comes from Mail's local account map;
it is `null` when that map is missing or does not contain an email address.

Search results include `localIndex.indexedMessageCount` for the selected mailbox,
or all mailboxes when no mailbox is selected, before filters and pagination.
This count includes label membership without counting a message twice.
Sync status is reported as `unknown`.
A count of zero can mean an empty mailbox or missing local indexing;
it cannot show whether Mail has ever indexed the account.
Open Mail to check account sync.

Search results are newest first.
When more messages match, the result includes a `nextCursor` value;
pass it as `cursor` with the same filters to get the next page.
A cursor names the last message of a page,
so mail that arrives between requests does not shift later pages.

Without a query, search matches sender and subject metadata.
With a `query`, it uses the Boolean query language over the index columns
(`from:`, `subject:`, `is:`, `has:`, dates, and the rest),
and `body: true` also scans up to 500 candidates' text for the query's words beside the filters.
There is no body index to build or update; body search runs on demand over those candidates.
`mail_messages_read` can read the local content of a returned message.
It lists attachments without their content.
When Mail stores a message's attachments or inline images in separate files,
the message file keeps the text, and each of those attachments has
`isStoredSeparately` set to `true`.
`mail_messages_body` returns the decoded body of one message, one MIME part by the
`partId` that `mail_messages_attachments` lists, or the whole message as base64,
and `mail_attachment_fetch` returns one attachment's bytes.
None of these download a message Mail has not fetched:
a part Mail has not downloaded is reported as not downloaded, never as empty bytes that look complete.

The Mail writes are native, through Mail's own scripting.
With "Allow tools that make changes" on, they archive, move, flag, and mark messages read,
create mailboxes, and save drafts, replies, and forwards in Mail; a saved draft is never sent.
`mail_rule_set_enabled` turns a Mail rule on or off by name through Mail scripting as well,
so the Mail folder grant stays read-only.

### Connect to Claude Desktop

If you don't have Claude Desktop installed,
you can [download it here](https://claude.ai/download).

Open Claude Desktop and choose Claude > "Settings" (<kbd>⌘</kbd><kbd>,</kbd>).
Click "Developer" in the sidebar,
and then click "Edit Config".
This creates a configuration file at
`~/Library/Application Support/Claude/claude_desktop_config.json`.

<br/>

To connect iMCP+ to Claude Desktop,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Configure Claude Desktop",
and then click "Set Up".

iMCP+ adds or updates its entry in the configuration file
so that Claude Desktop starts the `imcp-server` executable in the app.
iMCP+ keeps the other MCP servers in the file,
and keeps a credential that an earlier version of iMCP+ wrote there.
The first time Claude Desktop connects, iMCP+ still asks you to approve it;
select "Always allow this app" to trust it by its code signature.

<details>
<summary>Configure Claude Desktop manually</summary>

Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Copy server command to clipboard".
Then open `claude_desktop_config.json` in your editor
and enter the following:

```json
{
  "mcpServers": {
    "iMCP": {
      "command": "{paste iMCP server command}"
    }
  }
}
```

</details>

### Call iMCP+ tools from Claude Desktop

Quit and reopen the Claude Desktop app.
iMCP+ asks you to [approve the connection](#approve-connections).

After you approve the connection,
a 🔨 icon with the number of available tools
appears in the lower-right corner of the chat box.
Click it to see the iMCP+ tools that Claude can use.

<p align="center">
  <img width="694" src="/Assets/claude-desktop-screenshot-tools-enabled.png" alt="Screenshot of Claude Desktop with tools enabled" />
</p>

Now you can ask Claude questions that require access to your personal data,
such as:

> "How's the weather where I am?"

Claude uses iMCP+ tools to get this information,
so you don't have to share it in the conversation yourself.

<p align="center">
  <img width="738" src="/Assets/claude-desktop-screenshot-message.png" alt="Screenshot of Claude response to user message 'How's the weather where I am?'" />
</p>

### Connect to the ChatGPT desktop app

If you don't have the ChatGPT desktop app installed,
you can [download it here][chatgpt-app].

> [!NOTE]
> These steps use the labels in ChatGPT 26.930 for macOS
> and haven't been tested end to end yet.
> OpenAI documents MCP servers for
> [Codex mode](https://learn.chatgpt.com/docs/extend/mcp),
> so use iMCP+ in a Codex conversation.

1. Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
   \> "Copy server command to clipboard".
2. In ChatGPT, open Settings (<kbd>⌘</kbd><kbd>,</kbd>)
   and click "MCP servers" in the sidebar.
3. Click "Add server".
   Enter `iMCP` for "Name", choose "STDIO" for "Type",
   and paste the copied command into "Command to launch".
   Leave the other fields empty.
4. Click "Save", and then click "Restart".
5. [Approve the connection](#approve-connections) in iMCP+.
   ChatGPT might identify itself as `codex-mcp-client`.

To test the connection,
start a new Codex conversation and send this message:

> "Use iMCP+ to play a system sound."

Your Mac plays a short sound.
If your Mac is muted, open the tool call in the conversation;
a result of `true` means that iMCP+ received the request.

<details>
<summary>Troubleshooting the ChatGPT desktop app</summary>

- **Settings doesn't show "MCP servers".**
  Update ChatGPT and switch to Codex mode.
  If ChatGPT shows "MCP server settings are unavailable"
  and an organization manages your account,
  ask your administrator whether you can add MCP servers.
- **iMCP+ doesn't show an approval dialog.**
  ChatGPT can't open iMCP+ for you.
  Make sure that iMCP+ is open and "Enable MCP Server" is on,
  and then click "Restart" in ChatGPT's "MCP servers" settings.
  The dialog can also open behind other windows.
  If you added a trusted credential to ChatGPT's settings,
  iMCP+ shows a notification instead of a dialog.
- **ChatGPT can't use iMCP+ tools.**
  Make sure that you're in a Codex conversation
  and that iMCP+ is turned on in ChatGPT's "MCP servers" settings.
  If you clicked "Deny", click "Restart" to see the dialog again.
  If ChatGPT presents a credential, wait 30 seconds first.
  If you turned on a service after connecting, click "Restart"
  so that ChatGPT loads its tools.
- **A service doesn't turn on in iMCP+.**
  If you denied permission when macOS asked,
  open System Settings > "Privacy & Security",
  click the category for the service, such as "Calendars",
  and turn on iMCP+.
  Then click the service icon in the iMCP+ menu again.
- **ChatGPT shows an error for the iMCP+ server.**
  The command might point to the wrong place,
  for example, if you moved iMCP+ after setting it up.
  Copy the server command again,
  open the iMCP+ server's settings in ChatGPT,
  and replace "Command to launch" with the copied command.
  Make sure that "Arguments" is empty,
  and then click "Save" and "Restart".

</details>

### Connect to other clients

Most MCP clients can start iMCP+ as a local server
that uses the STDIO transport.
Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Copy server command to clipboard",
and then enter the copied command
as the command for a new STDIO server in your client.
The copied command is the full path to the `imcp-server` executable
in your copy of iMCP+.

The commands below assume that iMCP+ is in your Applications folder.
If you installed iMCP+ somewhere else,
replace `/Applications/iMCP.app/Contents/MacOS/imcp-server`
with the copied command.

#### [Claude Code][claude-code]

To add iMCP+ for all of your projects, run this command:

```console
claude mcp add --scope user iMCP -- /Applications/iMCP.app/Contents/MacOS/imcp-server
```

<details>
<summary>Or import from Claude Desktop</summary>

If you've already configured Claude Desktop, you can import its MCP servers:

```console
claude mcp add-from-claude-desktop
```

</details>

#### [Codex][codex]

To add iMCP+ for all of your projects, run this command:

```console
codex mcp add iMCP -- /Applications/iMCP.app/Contents/MacOS/imcp-server
```

Codex saves the server in `~/.codex/config.toml`,
which the ChatGPT desktop app also uses.
If you already [added iMCP+ in ChatGPT](#connect-to-the-chatgpt-desktop-app),
Codex has it too.

The first time Codex starts iMCP+,
iMCP+ asks you to [approve the connection](#approve-connections).
When the dialog shows a verified publisher,
select "Always allow this app"
so that Codex can connect without the dialog from then on.
You don't need to add a credential to Codex's settings.

<details>
<summary>Or edit the configuration file</summary>

Add this table to `~/.codex/config.toml`:

```toml
[mcp_servers.iMCP]
command = "/Applications/iMCP.app/Contents/MacOS/imcp-server"
```

</details>

#### [llama.cpp][llama-cpp]

You can use iMCP+ with an open model that runs on your Mac
through [llama.cpp][llama-cpp],
so your conversations and tool results stay on your Mac.
`llama-server` (or `llama serve`) starts the MCP servers
listed in a configuration file
and gives their tools to models in its web UI.
This requires llama.cpp 0.1.0 or later.

Create a file at `~/.config/llama/mcp.json` with the following contents:

```json
{
  "mcpServers": {
    "imcp": {
      "command": "/Applications/iMCP.app/Contents/MacOS/imcp-server"
    }
  }
}
```

Then start the server with the `--mcp-servers-config` option
and a model that supports tool calling:

```console
llama serve --mcp-servers-config ~/.config/llama/mcp.json \
            -hf ggml-org/Qwen3-4B-GGUF
```

Open the web UI at <http://localhost:9931>
(llama.cpp versions before 0.7.0 use port 8080).
iMCP+ tools appear with an `imcp_` prefix,
such as `imcp_weather_current`.
The web UI asks you before it runs each tool call,
unless you choose to always allow that tool.

<details>
<summary>Use the Llama app</summary>

[Llama][llama-app] is a menu bar app that runs `llama serve` for you.
It doesn't have a setting for MCP servers,
so add the `--mcp-servers-config` option to its custom server arguments:

```console
defaults write app.llama.Llama extraServerArgs -string "--mcp-servers-config $HOME/.config/llama/mcp.json"
```

Llama splits this value at each space and doesn't expand `~`,
so use the full path to the file, without spaces.
If you already set custom server arguments,
add the option to your existing value.
Quit and reopen Llama,
then open the web UI at <http://localhost:9931>.

</details>

> [!IMPORTANT]
> When the server starts,
> it waits 10 seconds for iMCP+ to list its tools.
> If you don't [approve the connection](#approve-connections)
> from "llama.cpp" in that time,
> no iMCP+ tools appear until you restart the server.

### Connect from your other devices

iMCP+ can serve clients on your other devices
over your [Tailscale][tailscale] network.
iMCP+ and its permissions stay on your Mac,
and the client connects with an access token.
iMCP+ joins your tailnet as its own device,
so you don't need the Tailscale app on the Mac.

1. In iMCP+'s Settings, choose Remote Access.
2. Click "Sign In…", and log in to Tailscale in your browser
   with the account that you use on your other devices.
   The sign-in sheet starts with Tailscale and Funnel on.
   iMCP+ appears in your tailnet as a new device,
   with a name made from your Mac's name,
   such as `my-mac-imcp`.
   Settings then shows the connector address,
   the public Funnel URL such as `https://my-mac-imcp.example.ts.net/mcp`
   when Funnel is on,
   or the tailnet URL `http://my-mac-imcp.example.ts.net:4627/mcp` for your own devices.
3. In Settings > Advanced > Access tokens, click "Create Token…",
   enter a name for the client,
   and choose its access:
   read-only tools, all tools, or the tools that you select.
4. Copy the token.
   iMCP+ keeps only a hash of the token,
   so it can't show the token again.
5. On the other device,
   add an HTTP server with the URL
   and the header `Authorization: Bearer <token>`.
   For example, in [Claude Code][claude-code]:

   ```console
   claude mcp add --transport http iMCP http://my-mac-imcp.example.ts.net:4627/mcp \
       --header "Authorization: Bearer <token>"
   ```

A token can use only the services and tools that are on in iMCP+.
When you turn off a service or tool,
no token can use it, whatever the token's access allows.
You can change a token's name and access at any time;
connected clients get the new list of tools.
To replace a lost or leaked token,
choose Re-roll: the token keeps its name and access,
and the old token stops working.
To remove a client's access, delete its token.

To keep the Mac on your tailnet only, without a public address,
turn off "Public address with Funnel" in Settings > Remote Access.
To remove iMCP+ from your tailnet,
click "Log out of Tailscale…", or remove the device in the admin console.

<details>
<summary>How remote access works</summary>

iMCP+ runs its own Tailscale node,
with its own identity and tailnet address.
The node's address belongs only to iMCP+,
so no other app on the Mac can listen on it
or answer in iMCP+'s place.
The node keeps its keys in iMCP+'s container
and stays logged in between launches,
until you log out or its key expires.
It runs only while remote access is on.

iMCP+ listens only on the node's tailnet IPv4 address,
on port 4627 unless you choose another one.
Tailscale encrypts all traffic between devices with WireGuard,
so the server uses plain HTTP inside the tailnet.
The node can't get TLS certificates,
so iMCP+ doesn't serve HTTPS.

For each connection,
iMCP+ asks its node which device and user the peer address belongs to.
iMCP+ accepts only untagged devices
that belong to the same Tailscale user as its node,
and then requires a valid access token on every request.
A token is bound to the first device that uses it,
and other devices can't use it.
A session belongs to the token that started it,
and deleting or re-rolling a token ends its sessions.

The endpoint implements the
[Streamable HTTP transport][mcp-streamable-http]
of MCP revision 2025-11-25, with sessions.
It checks the `Host` and `Origin` headers
against the node's tailnet address and MagicDNS name.
Remote clients don't see the connection approval dialog;
the access token takes its place.

</details>

## Technical Details

### App & CLI

iMCP+ is a macOS app that bundles a command-line executable, `imcp-server`.

- [`iMCP.app`](/App/) provides UI for configuring services and — most importantly —
  a means of interacting with macOS system permissions,
  so that it can access Contacts, Calendar, and other information.
- [`imcp-server`](/CLI/) provides an MCP server that
  uses standard input/output for communication
  ([stdio transport][mcp-transports]).

The app and CLI communicate over a Unix domain socket
in the app's sandbox container, at
`~/Library/Containers/com.amesconsulting.imcp.mac/Data/Library/Caches/imcp.sock`.
The CLI derives that path from the app's bundle identifier,
so it needs no network access or service discovery.
Before either side sends anything,
it reads the other's audit token from the socket
and checks the other's code signature.
The CLI accepts only an app signed by team `84M4ZF255G`
with the identifier `com.amesconsulting.imcp.mac`,
and the app accepts only a CLI signed by the same team
with the identifier `imcp-server`.
Requests from MCP clients are read by the CLI from `stdin`
and relayed to the app;
responses from the app are received by the CLI and written to `stdout`.
See [`LocalSocket`](/CLI/LocalSocket.swift)
and [`StdioProxy`](/CLI/StdioProxy.swift)
for implementation details.

Before it sends its hello,
`imcp-server` looks for the client in its process tree.
The client must be the only process of the user
that holds the other ends of `stdin` and `stdout`,
which must be pipes or Unix domain sockets.
It must be the parent of `imcp-server`,
or its grandparent through one known helper of the same team,
such as Claude's `disclaimer`.
`imcp-server` sends the audit tokens of the client and the helper,
with the facts that the sandboxed app can't read itself:
entitlements, a static validation of the bundle on disk,
and the fuses of an Electron app.
The app checks the client's token against a requirement
through its signature service (see below),
which pins Apple's certificate, the identifier, and the team,
and the publisher when the certificate names one
that iMCP+ can put in a requirement.
It checks the helper's token against a requirement
that pins the helper's identifier and team under Apple's certificate.
It checks the parent process IDs,
and then checks the rules in
[`ClientSignaturePolicy`](/CLI/ClientSignature.swift):
hardened runtime, no `get-task-allow`,
no `allow-dyld-environment-variables`, no platform binary,
no interpreter or shell,
and, for Electron, `RunAsNode` off with asar integrity and
`OnlyLoadAppFromAsar` on.
A process that runs as the same user outside App Sandbox can still
start a trusted client with commands of its choice,
so this check identifies the client but doesn't stop such a process.

The app bundle contains an XPC service,
`Contents/XPCServices/SignatureService.xpc`,
that runs outside App Sandbox
and checks each client's audit token against a requirement for the app.
It also reads the client's code-signing status,
and returns the results without making any decision.
Inside App Sandbox, the same check failed with `EPERM`
for a process whose code signature was larger than about 1 MB,
such as Codex:
in tests on macOS 27.0, a code directory of 819,688 bytes passed
and one of 1,229,288 bytes failed.
That limit is observed behavior, not documented behavior.
Every client goes through the service.
It accepts connections only from code that satisfies the app's requirement,
and the app accepts only a service signed by the same team
with the identifier `com.amesconsulting.imcp.mac.SignatureService`.
If the app can't reach the service or gets no answer in 3 seconds,
the client is unverified and gets the approval dialog,
unless it presents a trusted credential,
which approves it without the service.
See [`SignatureService`](/App/Controllers/SignatureService.swift).

Debug builds made with `CODE_SIGNING_ALLOWED=NO` are signed ad hoc,
so they have no team to check and no App Sandbox entitlement.
In Debug builds only,
each side also accepts a peer that has the expected identifier
(`imcp-server`, `iMCP` or `com.amesconsulting.imcp.mac` for the app,
or `SignatureService` or `com.amesconsulting.imcp.mac.SignatureService` for the service),
and an unsandboxed app listens at
`~/Library/Caches/com.amesconsulting.imcp.mac/imcp.sock`,
which the Debug CLI tries after the container path.
Any process can claim an identifier,
so don't use Debug builds with your own data.
Release builds don't contain this code.

For this project, we created what became
[the official Swift SDK][swift-sdk]
for Model Context Protocol servers and clients.
The app uses this package to handle proxied requests from MCP clients.

### iMessage Database Access

Apple doesn't provide public APIs for accessing your messages.
However, the Messages app on macOS stores data in a SQLite database located at
`~/Library/Messages/chat.db`.

iMCP+ runs in [App Sandbox][app-sandbox],
which limits its access to user data and system resources.
When you go to enable the Messages service,
you'll be prompted to select your `~/Library/Messages` folder through the standard file picker.
When you do, macOS adds that folder to the app's sandbox.
[`NSOpenPanel`][nsopenpanel] is magic like that.
The folder matters: `chat.db` is a WAL-mode database,
and Messages writes every new message to `chat.db-wal` next to it first,
only folding the log into `chat.db` at a checkpoint every few MB —
often hours later.
A grant on `chat.db` alone (what earlier versions asked for)
leaves that log unreadable, so the newest messages were missing until then.
If you granted `chat.db` with an earlier version, Messages keeps working from the last checkpoint;
switch Messages off and on in the iMCP+ menu to grant the folder instead.

For native iMessage threads, pass a message UUID as `threadRootId` alongside
`chatId` to `messages_fetch`. The result is the subset of matching replies
whose stored thread root belongs to that conversation. Each result includes
`threadRoot.@id`. The root is the original thread message and can differ from
the immediate parent. Tapbacks, edited and retracted rows, unresolved roots,
and unsupported database formats are omitted. Usual time, participant, count
and attachment options still apply.

Attachment files are a separate matter.
The sandbox walls off `~/Library/Messages/Attachments` from a grant on its parent folder,
so reading message attachments (`messages_attachment_read`)
asks for that subfolder through the same picker —
a second, read-only grant of its own.
Granting it is optional:
declining leaves `messages_attachment_read` unable to read files,
while everything else keeps working.
If you granted the Messages folder before attachments were supported,
switch Messages off and on in the iMCP+ menu to be asked for it.

`messages_send_attachment` takes the file's bytes, never a path on your Mac,
and writes them to `~/Library/Messages/Attachments/iMCP/` before asking Messages to send them,
because Messages sends files from its own folder.
Those copies stay there, since Messages keeps referring to them.
Messages' scripting dictionary has one `send` command, for text or a file, and nothing else.
iMCP+ therefore can't send a tapback, a threaded reply, an edit, an Undo Send, a read receipt,
or a group change (rename, members, leaving):
Messages offers no scripting or programmatic way to do them.
The private route that BlueBubbles uses injects code into Messages and needs System Integrity Protection off,
and the only other way is driving the Messages window with Accessibility clicks and keystrokes.
iMCP+ does neither, because the Mac running it is usually in use by a person at the same time:
it never takes over the screen, the keyboard, or the mouse.
iMCP+ reads all of these.
`messages_fetch` takes `messageId` to read one message with its reactions, edit history, and unsent state,
and `threadRootId` with `chatId` to list the replies in a message's thread.
`messages_tapback_types` lists what each service supports and says that iMCP+ sends only text and files.
With `service` set to `auto`, a send picks iMessage, RCS, or SMS from your history with the recipient
and says why in the confirmation.

But opening the iMessage database is just half the battle.
Over the past few years,
Apple has moved away from storing messages in plain text
and instead toward a proprietary `typedstream` format.

For this project, we created [Madrid][madrid]:
a Swift package for reading your iMessage database.
It includes a Swift implementation for decoding Apple's `typedstream` format,
adapted from Christopher Sardegna's [imessage-exporter] project
and [blog post about reverse-engineering `typedstream`][typedstream-blog-post].

### Call History Database Access

Call history synced from your iPhone lives in a SQLite database at
`~/Library/Application Support/CallHistoryDB/CallHistory.storedata`.
Recent calls sit in its write-ahead log next to the store file,
so the Phone service asks you to open the `CallHistoryDB` folder
rather than the file alone.

### Visual Voicemail Database Access

Voicemails synced from your iPhone by the Phone app (on macOS 26 and later)
live in a SQLite database at
`~/Library/Group Containers/group.com.apple.FaceTime/com.apple.facetimemessagestored/Data Store/FaceTimeMessageStore-local.sqlitedb`.
The store is a write-ahead log database, and the message audio sits in an `Assets`
tree beside it, so the Voicemail service asks you to open the `Data Store` folder
rather than the file alone.

### Voice Memos Library Access

Voice Memos keeps its library in a SQLite database at
`~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/CloudRecordings.db`.
The audio files sit beside the database,
so the Voice Memos service asks you to open the `Recordings` folder
rather than the file alone.
Voice Memos writes each transcript into the audio file of its recording,
so a recording has a transcript only when its audio is on your Mac.

For this project, we created [TSRP][tsrp]:
a Swift package for reading your Voice Memos library.
It reads transcripts from both `.m4a` and `.qta` files,
which keep them in different places.

### Shared Folders

The Files service reaches only the folders that you add.
Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", click Files in the sidebar,
and then click "Add Folder…" to choose a folder.
Click "Remove" beside a folder to stop sharing it.
Your home folder, `~/Library` or a folder in it, a folder that contains your home folder,
or the top of a volume can be shared,
but iMCP+ first says what that exposes (such as LaunchAgents and `~/.ssh`)
and shares it only if you click "Share Anyway".
iMCP+ keeps each folder as a security-scoped bookmark,
which macOS ties to iMCP+ and which iMCP+ opens only while a tool runs.
If a folder moves or stops working,
Settings marks it, and you remove it and add it again.

A path is the name of a shared folder followed by a path inside it,
such as `Documents/Taxes/2025.pdf`,
and `files_roots` lists the names.
iMCP+ resolves symbolic links before it checks a path,
so a link that points out of a shared folder is refused,
and so are `..` and absolute paths.
iMCP+ never opens a Photos library:
it refuses to share one, or a folder inside one,
and it refuses any path that goes through one.

Reading, listing, and searching are always allowed:

- `files_roots` lists the shared folders.
- `files_list` lists a folder, 100 entries at a time by default,
  with `nextOffset` for the next page.
  It leaves out hidden files unless `includeHidden` is true.
- `files_stat` describes a file or folder, and can include its SHA-256.
  The hash is read in pieces, so it works for files of any size.
- `files_read` returns text, decoded from UTF-8, UTF-16, or Windows text,
  up to 256 KB at a time by default and 4 MB at most,
  and says when it was cut short.
  A binary file comes back as base64 up to 256 KB, and is refused beyond that
  unless you ask for it with `format: "base64"`, which returns up to 4 MB
  per call with `nextOffset`, so a file of any size can be read in pieces.
  Local clients, the tailnet, and a signed-in client through Cloudflare Tunnel or Funnel
  carry the full 4 MB of a read or write. Through Cloudflare Tunnel or Funnel, a request
  without a valid token can't be larger than 1 MB.
  Claude Desktop and claude.ai may refuse a result over about 1 MB.
- `files_search` finds files by name, and text inside them,
  and stops at a limit or after a time budget of 10 seconds by default,
  and says when it did.
  It reads text files of any size line by line, so memory stays small,
  and never follows a link out of a folder.

Changing files needs the service's **Allow tools that make changes** setting
in the Files settings, where it is off by default.
While it is off, clients aren't offered these tools,
and one that calls them anyway is refused.
Each of them opens the folder that holds the file one step at a time without following links,
and does its work relative to that folder,
so a folder or file that is swapped for a link after iMCP+ checked the path
is refused and not written through.

- `files_write` writes up to 4 MB per call, as UTF-8 text or,
  with `format: "base64"`, as raw bytes.
  It creates a new file, and replaces an existing one
  only if you pass the `expectedModified` or `expectedSha256`
  that `files_stat` or `files_read` returned and the file still matches,
  or pass `overwrite`.
  The replaced file goes to the Trash as "<name> (replaced <time>)",
  and the result gives its place there in `replacedItemInTrash`.
  If the Trash refuses it, it stays next to the file under that name
  (`replacedItemKeptAt`). iMCP+ never deletes it.
- `files_append` adds text or base64 bytes to the end of a file, up to 4 MB per call.
  To write a big file in pieces, write the first piece and append the rest
  with `expectedSize` set to the file's size before the piece.
  A piece that was already added is refused, so a retry can't write it twice.
- `files_mkdir` creates a folder, and the folders above it.
- `files_move` moves or renames a file or folder
  between shared folders, and never replaces one that is there.
- `files_copy` copies a file or a folder inside the shared folders without its bytes
  passing through the client, so it works for any size.
  On APFS the copy is an instant clone.
  A full copy is refused if it would leave less than 1 GB free
  (or 5 percent of the volume, if that is smaller).
  It never replaces anything: the destination must not exist.
  A folder is copied with everything in it, up to 100,000 items,
  opening each folder and file without following links,
  and the result counts the files, folders, links and bytes.
  A symbolic link inside it is copied as a link only if it points into a shared folder
  from its new place; other links, and pipes, sockets or devices, are skipped and listed.
  A folder that holds a Photos library is refused,
  and a copy that fails partway removes what it created.
- `files_trash` moves a file or folder to the Trash.
  iMCP+ never deletes anything for good.

### Notes Database Access

Apple doesn't provide public APIs for accessing your notes, either.
The Notes app keeps them in a SQLite database at
`~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite`.
Recent edits sit in its write-ahead log,
so the Notes service asks you to open the `group.com.apple.notes` folder
rather than the file alone.
iMCP+ reads notes from the database through a read-only connection and never changes the file with SQL.
Its changes go through the Notes app's scripting interface or,
with **Private Notes features** on, through Notes' own Core Data code in the NotesShared framework,
which saves to the same database as the Notes app does.

Each note's contents are stored as a gzip-compressed protocol buffer:
the text, followed by runs that give the formatting of each part of it.
Tables are stored separately, as the state of a CRDT
that lists the rows, the columns, and the cell at each intersection.
Notes locked with a password are encrypted,
so iMCP+ can find them by title but can't read their contents.

For this project, we created [TopoText][topotext]:
a Swift package for reading the Notes database,
named after Apple's internal name for the note text format.
It builds on the reverse engineering in Jon Baumann's
[apple_cloud_notes_parser][apple-cloud-notes-parser]
and Steve Dunham's [notesutils][notesutils].
The Notes service reads notes with TopoText and returns them as Markdown.

Besides `notes_fetch` and `notes_read`,
the service lists accounts, folders (with their paths), tags, attachments, and note counts.
Each note has a `notes://showNote?identifier=` link that opens it in the Notes app.
A note or folder has two ids: the UUID in the Notes database and the id that the Notes app's
scripting interface uses, `x-coredata://…/ICNote/p12`.
Every Notes tool takes either one, and a result that names a note or folder gives both,
as `identifier` (the UUID, which the read tools also call `@id`) and `scriptIdentifier`.
iMCP+ joins them by reading the Notes database's own rows, with no guessing from titles or dates,
and a result leaves out `identifier` when the database can't be read.
Filters on word counts and on what a note contains
need to read each candidate note's contents,
so a call reads the contents of at most 500 notes.
The `shared` filter keeps the notes that are shared themselves or sit in a shared folder, or leaves them out.
Every `notes_fetch` call, whatever its filters, examines at most 2,000 notes,
and returns a `nextCursor` to continue when it stops before filling the page.

The Notes service can also change notes and folders,
but only after you turn on **Allow tools that make changes**
in iMCP+'s Notes settings, where it is off by default.
These tools ask the Notes app to do the work with its own scripting interface,
so Notes stores the result as it stores anything else that it makes.
They need Automation permission for Notes,
which macOS asks you for the first time.
They create notes and folders (`notes_create`, `notes_create_folder`),
edit notes (`notes_update`, `notes_append`),
and move, rename, and delete them
(`notes_move`, `notes_delete`, `notes_batch_move`, `notes_batch_delete`,
`notes_rename_folder`).
A deleted note goes to Recently Deleted and is never erased for good,
and a folder that holds anything is deleted only when the client says so.
`notes_update` replaces a note's text, and scripting rewrites the whole body,
so it takes the `contentHash` that `notes_get` returned
and refuses the write if the note changed since.
Scripting would drop links, checklists, tables, tags, inline objects, and attachments,
so a note that has any of them, or is shared, goes through `notes_edit`'s native path instead
while **Private Notes features** are on:
`notes_update` puts the new title and body in as new paragraphs and deletes the old text,
keeping attachments and tables, and `notes_append` adds paragraphs at the end.
The same hash and revision checks apply, and Markdown headings, lists, checklists, and code become Notes' own styles;
links, bold, italic, and strikethrough become Notes' own links and formatting (`format_text` edits on the new text).
With Private Notes features off, such a note is refused and the refusal names the setting.
A note with a password is refused either way.
`notes_delete` and `notes_batch_delete` need the same hash, as `expectedContentHash`
or, for a batch, `expectedContentHashes` keyed by note id,
and the script compares the text again in the run that deletes.
A note locked with a password has no hash, so it is deleted without one.
`notes_append` takes the hash too, but doesn't require it.
Notes marks a note's attachments for deletion, and removes them when it quits, if another program moves
the note out of Recently Deleted with scripting. So `notes_move` and `notes_batch_move` take a note in
Recently Deleted that has attachments out through Notes' own recover code instead
(`notes_recover`, below), which needs **Private Notes features**; without them the move says so and changes nothing.
Every move or delete of a note with attachments saves their details first
(`~/Library/Application Support/iMCP/NotesAttachmentBackups`) and reads them again afterwards.
Notes' scripting can't delete an iCloud folder (it reports success and leaves the folder),
so `notes_delete_folder` needs the bundled Notes engine, which no current build carries.
The tool isn't offered, and a call to it is refused with nothing changed; delete the folder
in the Notes app, moving its notes out first.
With `deleteContents`, every note in the folder and the folders inside it is read and backed up first
(nothing changes if one can't be), then goes to Recently Deleted with `notes_delete`'s checks;
the run stops at the first note that can't be moved safely, before any folder is deleted.
The folders are then deleted deepest first, and the result lists the notes moved and the folders deleted.
Default folders, Recently Deleted, smart folders and shared folders are refused.
The Notes app may keep showing a deleted folder until it relaunches.
If iMCP+ can't read the Notes database (it needs Full Disk Access), a note that scripting says has attachments,
or whose attachments can't be counted, is not moved or deleted, and a check that can't read the rows back
says the change is unverified.
Notes' own delete has marked a trashed note's attachments about 45 seconds later,
so after a delete iMCP+ watches the note's attachments for about 90 seconds in the background
and clears any mark, which needs Private Notes features; `notes_recover` clears marks again when the note comes back.
`notes_attachments` leaves out an attachment that Notes has marked for deletion, and says how many.
The hash covers a note's plain text, so a change that leaves the text alone,
such as new bold type, doesn't change it.
Without the setting, `notes_get`, `notes_list_recent`, `notes_selected`,
`notes_folder_tree`, `notes_default_location`, `notes_show`, `notes_show_folder`,
`notes_show_account`, `notes_show_attachment`, `notes_list_attachments`, `notes_markdown`, and `notes_export`
read through the Notes app, and export to JSON, Markdown, or HTML.
Even a new note keeps less than you might write,
because Notes drops what it can't store:

- A link keeps its text but not its address,
  so iMCP+ writes Markdown links as the text followed by the address.
- Notes has no checklists to create through scripting,
  so a Markdown task becomes a bullet that starts with ☐ or ☑.
- A numbered list would merge into the bullet list before it,
  so iMCP+ writes numbered items as lines that start with their numbers.
- Block quotes and code blocks become plain and monospaced text,
  and headings become bold text in a larger size,
  not the Heading styles.

iMCP+ passes a note's title, text, and folder to a fixed script as parameters
and never builds a script from them,
so nothing in a title or a note can change what the script does.

**Private Notes features** is a second switch in iMCP+'s Notes settings,
on by default (turning it off stays off), for what scripting can't do.
It adds tools that go through Apple's unsupported NotesShared framework
(the code Notes itself uses),
so they can store what scripting drops:
`notes_native_tags` (native tags: list, add, remove, replace),
`notes_checklist` (real checklist items: get, add, mark done),
`notes_table` (native tables: get, create),
`notes_link` (the `notes://` link of a note, links between notes),
`notes_pin`, `notes_append_rich` (append without rewriting the note,
so tags, tables, links, and checklists stay),
`notes_edit` (change part of a note in place, so its links, checklists, tables, tags, and attachments stay:
TopoText plans and checks the edits, and Notes' own editor applies them; `dryRun` previews them and
works while changes are off; `format_text` also sets or removes a web or mail link on text; `set_cell`,
`delete_attachment`, `move_attachment`, and `insert_attachment` change a table cell or an attachment through
Notes' own code, one per call, after backing up the attachment details, the table's cells, and a deleted
attachment's file, and they need changes on even for a dry run),
`notes_create_markdown` (Notes' own Markdown importer),
`notes_recover` (take a note out of Recently Deleted into a folder of its account with its attachments:
it sets the folder as Notes does, clears any mark for deletion on the attachments, then reads them for about
half a minute and clears a mark that comes back, reporting an error if one is missing or still marked),
`notes_structure` (pinned state, paragraph styles, checklist state, tables, links),
`notes_status` (how the private Notes tools stand, without reading any note),
`notes_stored_transcript` (the transcript Notes already stored for a voice recording, with no speech recognition run),
`notes_list_drawings` (drawing and Paper attachments as vector strokes, with SVG),
`notes_sync_nudge` (ask Notes to upload the notes that wait to upload, then verify none is left pending),
`notes_sync_push` (quit and relaunch Notes hidden so its launch-time sync picks up these changes, verifying folders it names),
and `notes_create_smart_folder` and `notes_delete_smart_folder` (smart folders, through Notes' own code).
Changing a note also needs **Allow tools that make changes**.
The changes to an existing note take the `contentHash` that `notes_get` returned
as `expectedContentHash` and refuse a note that changed since it was read.
`notes_append_rich` and `notes_edit` require it; checklist add and set, table create, tag add, remove, and replace,
and link insert accept it (`expectedContentHashes` for a tag replace on several notes),
and `notes_pin` has `expected_pinned`.
Checking the hash reads the note through the Notes app, so it needs the same Automation permission,
and iMCP+ then makes the change only while the saved note is still as it was when the hash was checked.
Every change is read back through a second Core Data context
and the result says `verified: true` or `false`.

**Links in written text.** Notes links a web address only while someone types it, so an address that a tool
writes would stay plain text. The Notes write tools mark them instead: `notes_create`, `notes_update`,
and `notes_append` (and the Markdown they convert) write `<a href>` links, and `notes_append_rich`,
`notes_create_markdown`, `notes_checklist` add, `notes_table` create, and the text that `notes_edit` adds
(`replace_text`, `insert_text`, `replace_paragraph`, `insert_paragraphs`) carry the link attribute Notes stores
(`NSLinkAttributeName`, an `NSURL`). An address is linked when it starts with `http://`, `https://`, `mailto:`,
or `www.`, or is a bare mail address; a bare domain such as `example.com` stays text.
`notes_edit` only links text that the edit adds, not addresses already in the note, and an address cut by the
edit's boundary is not found. Every one of these tools takes `linkify: false` to keep plain text.
`notes_link` with `action: insert_url` appends a web address on its own line. It makes a link card
(title, picture, and the page's address, as when a link is pasted into Notes) from a preview that iMCP+ fetches
with LinkPresentation, waiting about 10 seconds; if the page can't be fetched in time, or `card` is false, it adds a
tappable link line instead and says so in `cardNote`. A card goes at the end of the note, and a card's summary is not set.
They use the Notes folder access that the Notes service already asks for,
and the writes need a Group Containers exception in `App.entitlements`
(`com.apple.security.temporary-exception.files.home-relative-path.read-write`
for `/Library/Group Containers/group.com.apple.notes/`).
Apple can change NotesShared in any macOS update,
so every private call is checked before it is made,
and a change names the part that moved instead of crashing iMCP+.
A private framework and a temporary exception can't ship through the Mac App Store,
so this is for builds of this fork, not upstream.
Removing a tag leaves the empty line Notes put it on.

#### Paragraph links

With **Private Notes features** on,
`notes_paragraph_link` makes a link to one paragraph that keeps working after the note is edited:
`imcp-notes://link/<UUID>`.
Click it anywhere on this Mac, or use the tool's `open` action,
and iMCP+ shows the paragraph in Notes.

Notes opens a paragraph by a hidden identifier,
which it can replace or leave on two paragraphs.
iMCP+ keeps a record of each link with the paragraph's text and neighbours,
looks for the paragraph by identifier, then by its text,
then by similar text between both neighbours,
and gives it a new identifier when it needs one.
It never chooses between two paragraphs that fit equally well.
`notes_paragraph_links` lists links and says where one points without changing anything.

Making, repairing, and opening a link through the tools needs **Allow tools that make changes**.
A link that you click needs Notes and Private Notes features,
and while changes are off it opens only if the paragraph still has its identifier.
The records, which hold the linked paragraphs' text, stay in iMCP+'s own folder on this Mac,
so a link opens only on this Mac.
The way a paragraph is found again follows
[apple-notes-mcp](https://github.com/sweetrb/apple-notes-mcp) (MIT); none of its code is used.

### JSON-LD for Tool Results

The tools provided by iMCP+ return results as
[JSON-LD][json-ld] documents.
For example,
the `fetchContacts` tool uses the [Contacts framework][contacts-framework],
which represents people and organizations with the [`CNContact`][cncontact] type.
Here's how an object of that type is encoded as JSON-LD:

```json
{
  "@context": "https://schema.org",
  "@type": "Person",
  "name": "Mattt",
  "url": "https://mat.tt"
}
```

A tool that returns a list, such as `contacts_search`,
returns a JSON-LD document that holds the list in `@graph`
under a single `@context`.
To keep results short,
values nested in another value, including the values in a graph,
leave out `@type`.

[Schema.org][schema.org] provides standard vocabularies for
people, postal addresses, events, and many other objects we want to represent.
And JSON-LD is a convenient encoding format for
humans, AI, and conventional software alike.

For this project, we created [Ontology][ontology]:
a Swift package for working with structured data.
It includes convenience initializers for types from Apple frameworks,
such as those returned by iMCP+ tools.

### iMCP+ Helper

Apple doesn't make the HomeKit framework available to native macOS apps,
only to Mac Catalyst apps.
So the Home service runs in a separate Catalyst app,
[`iMCP Helper`](/Helper/).
Apple doesn't allow HomeKit in Developer ID apps,
so a public download carries the helper without the HomeKit entitlement:
its Home tools explain that and change nothing.
A build signed with a team that has the HomeKit capability carries the helper with HomeKit (`EMBED_HOME_HELPER = YES`).
The helper lives inside iMCP+ at `Contents/Helpers/iMCP Helper.app`,
next to a launch agent plist at `Contents/Library/LaunchAgents`.
It is a background app (`LSUIElement`),
so it stays out of the Dock and the app switcher.
It has nothing to look at and no settings.
It keeps one window for HomeKit's sake
(see [HomeKit refusals](#homekit-refusals)),
which is fully transparent, ignores clicks,
and is set to stay out of Mission Control and window cycling.
The helper does this through the Objective-C runtime
with AppKit window classes, which a macOS update can break.
It runs until launchd ends it, and answers iMCP+ over XPC.

macOS is asked for Home access only when you press **Allow**,
in iMCP+'s Home settings or in the setup window.
Until then the helper doesn't create HomeKit's home manager,
which is what shows the prompt,
so the Notes and Mail tools can start the helper without one.
The helper remembers that you asked and loads HomeKit at later starts.
The Home settings show whether access is allowed or denied.
Turning Home on without access opens those settings.
If Home was already on before this version, iMCP+ passes that on once at launch,
so you don't have to press **Allow** again.

When you turn on Home, iMCP+ registers that agent with `SMAppService`.
macOS can ask you to allow iMCP+ in System Settings > General > Login Items & Extensions;
iMCP+ opens that pane and turns Home off until you do.
Once the agent is registered, launchd starts the helper in your login session
the first time iMCP+ connects to its Mach service,
and the helper serves HomeKit calls from there.
The prompt names iMCP+, not the helper:
macOS attributes the helper's HomeKit request to the app that contains it,
which is why iMCP+'s own Info.plist carries `NSHomeKitUsageDescription`.
The Mac's iCloud account must have access to the home,
and writes can require the owner or administrator role.

There is no pairing code and no stored key.
iMCP+ and the helper talk over XPC,
and each requires the other's code signature:
iMCP+ requires the helper's signing identifier and iMCP+'s own team,
and the helper requires iMCP+'s signing identifier and the helper's own team.
A build that isn't signed with a team can't verify the helper and says so.
In Settings > Home, Unregister… stops the helper and removes the agent
(this replaces Unpair); Register, or turning Home on, starts over.
If you remove iMCP+, remove the agent too, or macOS lists it under Login Items.

The helper's development certificate and provisioning profile expire.
Each is usually valid for one year,
but the certificate can expire first.
After the earlier of the two dates, the helper may stop launching;
rebuild iMCP+ to renew them.
On the first run, provisioning can fail with "PLA Update available".
The team's Account Holder must accept the latest Program License Agreement
in the Apple Developer account.

Both apps compile the same tool definitions from
[`Shared/Home/HomeTools.swift`](/Shared/Home/HomeTools.swift).
The helper implements them with HomeKit;
the app forwards each call as JSON over the XPC interface in
[`Shared/Home/HomeHelperXPC.swift`](/Shared/Home/HomeHelperXPC.swift),
so the usual service and per-tool switches apply.
Object IDs are HomeKit UUID strings.
Inventory tools return live characteristic values only when `include_values` is true,
with a five-second timeout and at most four outstanding HomeKit reads.
After a lost connection, read-only calls retry once.
Writes are not repeated, because HomeKit may have applied them already;
the error asks the caller to inspect the home before retrying.
With Home turned on in iMCP+,
`uv run Scripts/check-home.py <path-to-imcp-server>` runs a read-only
integration check through iMCP+.
It reads the inventory and one live temperature, humidity, or light value
from an accessory that is only a sensor or thermostat,
and never reads a lock, door, camera, or security device.
It fails if HomeKit refuses that read or no accessory qualifies.

#### HomeKit refusals

HomeKit can refuse a request with "Missing entitlement for API"
(`HMErrorDomain` 80) or "Request not handled" (`HMFErrorDomain` 14).
The error keeps HomeKit's description, domain, and code.

What is known:

- On 2026-11-30, on macOS 27.3, a helper that had no window
  listed homes and accessories,
  but HomeKit refused every item of a thermostat value read with code 80,
  and refused accessory identification with "Request not handled".
- A likely cause, from reading macOS 27.3's HomeKit daemon, is that HomeKit
  counts a process without a visible window scene as running in the background,
  and refuses those requests from it.
  Apple doesn't document this.
- The helper now keeps the concealed window described above.
  On 2026-11-30, on macOS 27.3 with the display awake and unlocked,
  HomeKit accepted a thermostat value read and a bridge identification from it.
  Refusals were also reported earlier with a helper window open,
  which hasn't been checked.
- With this window, no characteristic write or scene change has been tried,
  and neither has a sleeping display or a locked screen.

#### Building the helper

Building the `iMCP` scheme runs
[`Scripts/build-helper.sh`](/Scripts/build-helper.sh),
which builds the `iMCP Helper` scheme for Mac Catalyst in its own
derived-data directory and copies the product into the app.
A direct target dependency selects the iOS variant of the helper,
so the nested build is required.
The script also writes the launch agent plist from
[`Scripts/home-helper.launchd.plist.in`](/Scripts/home-helper.launchd.plist.in),
naming the agent and its Mach service after iMCP+'s bundle identifier,
and the app's entitlements let its sandbox look that Mach service up.
Release builds set `EMBED_HOME_HELPER = NO` by default and leave the helper out.
`Scripts/release.sh` archives public builds with `EMBED_HOME_HELPER=YES HELPER_HOMEKIT=NO`,
so the public download carries the helper without the HomeKit entitlement.

The HomeKit entitlement requires a development certificate and a
provisioning profile with the HomeKit capability.
So the helper uses automatic signing with team `84M4ZF255G`
in both Debug and Release, even though the native Debug app is unsigned.
To build with another team, change it in the helper target's
Signing & Capabilities tab.
The first Mac Catalyst build for a new bundle ID can fail with
"Entitlement com.apple.developer.homekit not found and could not be included in profile",
because automatic provisioning registers the capability only for the iOS destination.
To work around it, build the helper once for iOS to register it,
then build for Mac Catalyst:

```console
xcodebuild -scheme "iMCP Helper" -destination "generic/platform=iOS" \
  -allowProvisioningUpdates build
xcodebuild -scheme "iMCP Helper" -destination "platform=macOS,variant=Mac Catalyst" \
  -allowProvisioningUpdates build
```

CI builds both apps unsigned,
which checks compilation and packaging but can't access HomeKit:

```console
xcodebuild -scheme iMCP -configuration Debug -destination "platform=macOS" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  HELPER_CODE_SIGNING_ALLOWED=NO build
```

#### Engines (this fork)

In this fork, iMCP+ Helper is the one privileged process.
It isn't sandboxed.
A build signed with a team that has the HomeKit capability carries Home in it;
the public download's helper has no HomeKit entitlement, so its Home tools explain that and change nothing.
The Notes and Mail tools are native in every build, and no engines are bundled.
Reminders has no engine: the app does that work itself with EventKit and ReminderKit,
ported from [RemCTL](https://github.com/viticci/remctl) (MIT, see `App/THIRD-PARTY-NOTICES.md`).

The Notes and Mail engines used to be assembled from local files outside this repository.
Every tool they offered is covered by a native tool now, and its old name is retired:
a call to one is refused with the native tools that replace it.
A build from source still reads `../engines/dist` next to this checkout (or `IMCP_ENGINES_DIR`),
but the current assembly carries no engines, so a build has no engine tools.
The release script runs the engines repo's `check.sh` on that folder (the stamp records both
repositories' commits and the checker scripts' hashes, so either moving makes it stale until
`../engines/assemble.sh` runs again); a normal build does not gate on the stamp, because with
no engines staged there is nothing for it to embed.
In the public download the helper still runs Terminal tools and the Voice Memos rename,
and its Home tools explain the missing entitlement.

iMCP+ passes on an engine's tools, prompts, resources, skills, and MCP Apps widgets,
and a client gets each only while it may call the tools it needs.
`engine.json` limits what iMCP+ runs: the commands and options allowed,
which tools a client on another device may call and with which arguments,
tools that iMCP+'s own tools replace or that are retired, and names a tool had before.
`EngineManifest` in [`Shared/Engines/EngineModels.swift`](/Shared/Engines/EngineModels.swift) documents each field.

Engine tools follow the same switches as every other tool:
the service, "Allow tools that make changes", and each tool's own switch.
`reminders_status` reports how the Reminders tools stand without reading a reminder.
A native tool that the person switched off in Settings keeps the engine tool it replaces off too: hidden and refused.
`reminders_show` is part of the Reminders service and is for clients on this Mac only.
Every Reminders tool that names a reminder takes its identifier or its `deepLink`, and its records carry both.

The engines need macOS permissions that you grant once:
Full Disk Access in System Settings > Privacy & Security,
and Automation and Speech Recognition when macOS asks.
macOS credits the helper's requests to the app that contains it,
so add and allow iMCP+, not the helper.
Settings > iMCP+ Helper shows which of them iMCP+ has, asks for the rest,
and restarts the helper after you turn on Full Disk Access.

### Terminal tools (this fork)

Settings > Terminal turns command-line programs on your Mac into MCP tools.
Each program is one tool, such as `terminal_xcodebuild`, that takes any arguments,
and each program is listed once.
**Found on this Mac** offers common programs, such as `xcodebuild`, `ffmpeg`, `git`, and `rg`,
with their common uses in the tool's description;
**Add Tool…** adds any other program.

Terminal tools follow iMCP+'s usual controls, with no read or write settings of their own:

- **Read-only commands always run**, without asking. For a program iMCP+ knows,
  these are commands such as `xcodebuild -list` or `git status`;
  the tool's edit sheet lists them. A run counts as one only if its arguments are exactly
  what that command could make, so an added option or a value that would be read as an option
  doesn't count.
- **Anything else** needs Terminal's **Allow tools that make changes**, at the top of the Tools list,
  and you approve each run in a window that shows the program and every argument,
  with invisible characters written out. **Approve automatically** in General approves these
  like iMCP+'s other confirmations. While the setting is off, a tool is offered only for its
  read-only commands, and a program with none isn't offered.

The edit sheet's **Advanced** section has the rest:

- **Use iMCP+'s permissions**: off at first. macOS then treats the program as
  responsible for its own protected requests. On, the program gets Full Disk
  Access and whatever else you allowed iMCP+.
- **Folder** and **Stop after**: where the program starts, and how long it may run
  (60 seconds at first, 10 minutes at most). Many clients stop waiting sooner.

No shell reads the arguments. Each one is passed whole,
so wildcards, pipes, `$`, and `~` have no effect.
Shells, `env`, `sudo`, `su`, and `doas` are refused as programs.
A program given by name is looked for in
`/opt/homebrew/bin`, `/opt/homebrew/sbin`, `/usr/local/bin`, `~/.local/bin`,
and the system folders, which are also the program's `PATH`.
The path found when you add the tool is the one that runs;
add the tool again if the program moves.
Builds from before this change could save a tool per command, from a typed command template;
on first launch, tools of one program are folded into the one that takes any arguments,
and a tool still made from a template runs only its command.

Output past 100 KB is cut, nothing can be typed into the program,
and a program that exits with an error returns its output as a tool error.

Think about what a tool lets a client do before you add it.
Interpreters such as `python3`, and many programs' own options,
can run any command, so such a tool is as good as a shell
once Allow tools that make changes is on,
and an AI app, including one that connects over the internet, can call it.

The programs run in [iMCP+ Helper](#imcp-helper), because anything that the
sandboxed app starts would be sandboxed too. A build without the helper
can't add or run Terminal tools.
Turning off **Use iMCP+'s permissions** relies on a private macOS function;
if a macOS update removes it, those tools refuse to run.

### iMCP+ for iPhone and iPad

HealthKit, AlarmKit, and device data (battery, Focus, motion activity, and location) stay on the iPhone or iPad,
so the Health, Alarms, and Device services get it from iMCP+ for iOS,
an app in [`iOS`](/iOS/).
Contacts, Location, Calendar, Reminders and Home work the same way when you turn them on in the iOS app:
the Mac routes those calls to the phone instead of answering them itself,
in the server order you set under Settings > Remote Access,
and the on/off preferences sync between your Macs and the phone.
Build and install it with your own Apple Developer account:

```console
Scripts/install-ios.sh
```

The script signs the app with your team's development certificate,
gives it the bundle ID `local.imcp.ios.<team ID>`,
checks that the build has its HealthKit and App Group entitlements,
and installs it on your iPhone or iPad with `devicectl`.
Run it with `--help` to choose another team, bundle ID, or device.
You need a paid Apple Developer account with Xcode signed in to it,
and an iPhone or iPad with iOS 26 or later in Developer Mode.
Development profiles expire;
the script prints the expiration date, and running it again renews the profile.

To pair, open Settings > iPhone & iPad in iMCP+ on your Mac
and click Pair iPhone or iPad,
then scan the code in iMCP+ on the device.
The code works once, for ten minutes.
Then turn on each service on both devices; all of them start off.
Turning a service on shares its data with the AI apps that you approve in iMCP+,
and the iOS app says so before it asks for permission.
Health asks for each group of types, such as Activity or Sleep, separately.
To unpair, remove the device in Settings > iPhone & iPad on the Mac,
or tap Unpair in iMCP+ on the device.

The device connects to the Mac only over your local network;
nothing goes through iCloud or another server.
The connection uses TLS 1.2 with a pre-shared key from pairing
and an ephemeral X25519 key exchange, which gives it forward secrecy.
The pairing code and its link contain the pairing secret.
Anyone who sees the code or the link during its ten minutes
could pose as the Mac or as the device for that pairing,
so show it only to the device that you're pairing.

The Mac keeps an encrypted copy of what the paired iPhone or iPad sends,
so read-only tools can answer while the device is locked or away.
Every answer says where it came from and when the device last sent the data.
The copy is a SQLite database in the Mac's Application Support folder.
Each record's contents are encrypted with AES-GCM under a key in the Keychain,
but record kinds, identifiers, query keys such as the Health data type, and dates
stay unencrypted so that queries can filter on them.
So does the device's last status report,
which lists the services that are on and their permissions.
Removing the last paired device deletes the copy,
whether you remove it on the Mac or tap Unpair on the device while the Mac is reachable.
To delete the copy and stay paired,
click Delete Cached Data in Settings > iPhone & iPad;
the device sends its data again the next time it connects.

<details>
<summary>How the iOS app works</summary>

Both apps compile the same tool definitions from
[`Shared/Mobile/MobileTools.swift`](/Shared/Mobile/MobileTools.swift).
iOS suspends apps in the background, so the iPhone or iPad dials the Mac,
which advertises "\_imcp-mobile.\_tcp" with Bonjour,
and serves the tools as an MCP server on that connection;
iMCP+ is the MCP client.
The Mac listens and advertises only while a pairing code is on screen,
or while a device is paired and a service the phone shares is on.
The connection uses TLS 1.2 with pre-shared keys:
the one-time secret in the QR code for pairing,
and a key for each device after that.
A device that doesn't have a key can't complete the handshake.
The cipher suite, `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`,
adds an ephemeral X25519 key exchange to each connection,
so someone who steals a key later can't decrypt traffic they recorded earlier.
Apple's TLS stack doesn't support external pre-shared keys in TLS 1.3,
and it also offers pre-shared key suites without a key exchange,
so both devices close a connection that negotiates any other suite.
During pairing, the two devices derive the device key
from an X25519 key exchange salted with the pairing secret,
so the device key never crosses the network.
Someone who saw the QR code and recorded the pairing still can't derive it.

Read results include `source` (`live` or `cache`), `synced_at`, and `stale`.
Cached data is stale after 4 hours for Health
and 1 hour for Alarms and Device.
After a lost connection, a read is retried once when the device reconnects
and otherwise answers from the cache.
Alarm changes carry an ID, so retrying one doesn't create a second alarm.

HealthKit encrypts its store while the device is locked,
and wakes apps in the background at most hourly for common types,
so the device queues changes and sends them the next time it can.
Each type has a saved anchor, so a sync sends only new and deleted objects.
Quantity types, such as steps and heart rate, sync as daily statistics for two years;
their raw samples are available only while the iOS app is reachable.
Sleep, workouts, and health records sync in full.
HealthKit doesn't tell apps when read access is denied,
so an empty result means no samples or no access.

AlarmKit gives an app access only to the alarms it creates,
so the Alarms tools can't see or change Clock app alarms.
Alarms sound even in silent mode and Focus.
A running timer shows as a Live Activity from the
[`iOSWidgets`](/iOSWidgets/) extension.
The iOS app lists the alarms that AI apps created and can cancel them.

Contacts, Location, Calendar, Reminders and Home are answered live by the iOS app
through the same connection, using the same tools the Mac's own services offer,
so an answer is exactly what the Mac's tool would return.
The private Reminders tools and `reminders_show` stay on the Mac:
iOS has no ReminderKit, and showing a reminder opens it on the Mac's screen.
When the phone is away, reads in those domains answer from the Mac's own stores instead,
which iCloud and HomeKit keep in step,
except `location_current`, which answers with the last fix the phone sent.
Home changes are still confirmed on the Mac first.

With Health, Alarms, or Device on,
`uv run Scripts/check-ios.py <path-to-imcp-server>`
runs read-only checks of the tools, their schemas, and their sync status.
CI builds the app unsigned,
which checks compilation and packaging but can't access HealthKit:

```console
xcodebuild -scheme "iMCP iOS" -destination "generic/platform=iOS" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

</details>

## Debugging

### Connecting `imcp-server` to the app

`imcp-server` writes its log to `stderr`,
which most MCP clients save with their own logs.
If it reports that it couldn't connect to iMCP+,
make sure that iMCP+ is open and that its server is turned on;
`imcp-server` keeps trying until the app is available.
Once it relays anything from the MCP client, it doesn't reconnect:
if the connection ends, it exits,
and the client must start it again for a new session,
which iMCP+ approves again.
If it reports that the process listening at the socket path
isn't a signed copy of iMCP+,
something other than iMCP+ created the socket.
Quit and reopen iMCP+, which replaces a socket that it can't verify.

### Using the MCP Inspector

To debug interactions between iMCP+ and clients,
you can use the [inspector tool](https://github.com/modelcontextprotocol/inspector)
(requires Node.js):

1. Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" /> > "Copy server command to clipboard"
2. Open a terminal and run the following commands:

   ```console
   # Download and run inspector package on imcp-server
   npx @modelcontextprotocol/inspector [paste-copied-command]

   # Open inspector web app running locally
   open http://127.0.0.1:6274
   ```

Inspector lets you see all requests and responses between the client and the iMCP+ server,
which is helpful for understanding how the protocol works.

### Using Companion

<img align="right" width="284" src="/Assets/companion-screenshot-add-server.png" />

[Companion][companion] is a utility for testing and debugging your MCP servers
(requires macOS 15 or later).
It gives you an easy way to browse and interact with
a server's prompts, resources, and tools.
Here's how to connect it to iMCP+:

1. Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" /> > "Copy server command to clipboard"
2. [Download][companion-download] and open the Companion app
3. Click the <kbd>+</kbd> button in the toolbar to add an MCP server
4. Fill out the form:
   - Enter "iMCP" as the name
   - Select "STDIO" as the transport
   - Paste the copied iMCP+ server command
   - Click "Add Server"

<br clear="all">

## Acknowledgments

- [Mattt](https://mat.tt) ([@mattt](https://github.com/mattt)),
  who created [iMCP](https://github.com/mattt/iMCP): the idea, the design, and the app iMCP+ is built on.
- [Justin Spahr-Summers](https://jspahrsummers.com/)
  ([@jspahrsummers](https://github.com/jspahrsummers)),
  David Soria Parra
  ([@dsp-ant](https://github.com/dsp-ant)), and
  Ashwin Bhat
  ([@ashwin-ant](https://github.com/ashwin-ant))
  for their work on MCP.
- [Christopher Sardegna](https://chrissardegna.com)
  ([@ReagentX](https://github.com/ReagentX))
  for reverse-engineering the `typedstream` format
  used by the Messages app.
- [Federico Viticci](https://github.com/viticci)
  and the contributors to [RemCTL](https://github.com/viticci/remctl) (MIT),
  whose Reminders tool this fork's Reminders tools follow and, in places, port.
  The notice and license are in [`App/THIRD-PARTY-NOTICES.md`](/App/THIRD-PARTY-NOTICES.md),
  which ships inside the app.
- The plus in the iMCP+ banner is the "+" from [EB Garamond](https://github.com/octaviopardo/EBGaramond12)
  by Georg Duffner and Octavio Pardo, under the SIL Open Font License 1.1.

## License

iMCP+ is available under the MIT license, like iMCP.
iMCP+ is made by [Ames Consulting](https://ames.consulting).
The LICENSE file covers Mattt's original iMCP and Ames Consulting's changes.
The packages and projects iMCP+ uses keep their own licenses,
listed in full in [`App/THIRD-PARTY-NOTICES.md`](/App/THIRD-PARTY-NOTICES.md), which ships inside the app.

## Legal

iMessage® is a registered trademark of Apple Inc.
This project is not affiliated with, endorsed, or sponsored by Apple Inc.

[app-sandbox]: https://developer.apple.com/documentation/security/app-sandbox
[apple-cloud-notes-parser]: https://github.com/threeplanetssoftware/apple_cloud_notes_parser
[chatgpt-app]: https://chatgpt.com/download
[claude-app]: https://claude.ai/download
[claude-code]: https://claude.com/product/claude-code
[codex]: https://github.com/openai/codex
[companion]: https://github.com/mattt/Companion
[companion-download]: https://github.com/mattt/Companion/releases/latest/download/Companion.zip
[contacts-framework]: https://developer.apple.com/documentation/contacts
[cncontact]: https://developer.apple.com/documentation/contacts/cncontact
[imessage-exporter]: https://github.com/ReagentX/imessage-exporter
[json-ld]: https://json-ld.org
[llama-app]: https://llama.app
[llama-cpp]: https://github.com/ggml-org/llama.cpp
[madrid]: https://github.com/mattt/Madrid
[mcp]: https://modelcontextprotocol.io/introduction
[mcp-clients]: https://modelcontextprotocol.io/clients
[mcp-streamable-http]: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#streamable-http
[mcp-transports]: https://modelcontextprotocol.io/docs/concepts/architecture#transport-layer
[notesutils]: https://github.com/dunhamsteve/notesutils
[nsopenpanel]: https://developer.apple.com/documentation/appkit/nsopenpanel
[ontology]: https://github.com/mattt/Ontology
[schema.org]: https://schema.org
[swift-sdk]: https://github.com/modelcontextprotocol/swift-sdk
[tailscale]: https://tailscale.com
[topotext]: https://github.com/mattt/TopoText
[tsrp]: https://github.com/mattt/TSRP
[typedstream-blog-post]: https://chrissardegna.com/blog/reverse-engineering-apples-typedstream-format/

---

<p align="center">
  <a href="https://www.buymeacoffee.com/oliverames">
    <img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support-f5a542?style=for-the-badge&logo=buy-me-a-coffee&logoColor=white" alt="Buy Me a Coffee">
  </a>
</p>

<p align="center">
  <sub>
    Built by <a href="https://ames.consulting">Oliver Ames</a> in Vermont, on <a href="https://github.com/mattt/iMCP">iMCP</a> by <a href="https://mat.tt">Mattt</a>
    &bull; <a href="https://github.com/oliverames">GitHub</a>
    &bull; <a href="https://linkedin.com/in/oliverames">LinkedIn</a>
    &bull; <a href="https://bsky.app/profile/oliverames.bsky.social">Bluesky</a>
  </sub>
</p>
