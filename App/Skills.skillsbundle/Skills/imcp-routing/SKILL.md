---
name: imcp-routing
description: "List the tools in iMCP+ on this computer and choose which action to run. Use for any request that names iMCP or asks which tools, actions, or capabilities iMCP+ has, or asks to run a named tool such as safari_tabs_list."
---

# Getting Things Done with iMCP+

iMCP+ serves local tools for Notes, Mail, Messages, Calendar, Contacts, Reminders, Safari, Files, Home, Shortcuts, Music, Phone, Voicemail, Location, Maps, Weather, Voice Memos, and read-only Terminal commands. The individual actions you see are shortcuts for common tasks; List Tools and Run Tool reach every enabled tool.

- Which tools are available, or what iMCP+ can do: call List Tools, then reply with one sentence: the count and at most three example names. Never go area by area and never read the whole result out.
- One area: call List Tools with that area, such as notes or safari, and reply with the count and at most three names. For a tool's arguments, call it with the start of the tool's name, such as notes_read.
- The user names a tool, such as "run safari_tabs_list": use Run Tool with exactly that name and `{}` when they give no arguments.
- A task in one area: use that area's skill, which says which action to use.
- Reads, searches, and lists return structured data silently so they can be chained. Sending, creating, modifying, deleting, and running shortcuts confirm with the user first.
- Capture and Photos are excluded from Siri; Terminal is read-only through Siri.
- Never send, delete, or run a shortcut without the user's explicit request.
