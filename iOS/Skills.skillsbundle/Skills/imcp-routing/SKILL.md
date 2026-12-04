---
name: imcp-routing
description: Route a request to the right iMCP area on the Mac. Use when the user asks to do something with their Mac, notes, mail, messages, safari, files, reminders, calendar, home, or terminal and it is not clear which tool to use.
---

# Routing to the Mac

iMCP on the iPhone calls tools on the user's Mac over the network. The Mac must be reachable; if a call fails with a reachability error, say the Mac could not be reached and stop.

Pick the area, then use that area's tools:

- Notes, Mail, Messages, Safari, Files, Reminders, Calendar, Home, Terminal, and utilities each have their own skill. Prefer the most specific skill.
- If the user asks what the Mac can do, use the List Mac Tools tool.
- To call any tool directly, use the Call Mac Tool tool with the tool name and JSON arguments. Prefer a typed tool when one fits: Search Mac Mail, Read Mac Mail, Send Mac Message, List Safari Tabs, Read Mac File, Search Mac Files, Search Notes, Create Note, Search Contacts, Reminders Due Today, Calendar Events, Home Accessories, Now Playing, Call History, List Shortcuts, Fetch Voicemails, Run Mac Shortcut, List Mac Tools, Call Mac Tool.
- Read, search, and list tools return a value with no dialog so they can be chained. Send, delete, and run tools confirm on the device first.
- Never send, delete, or run a shortcut without the user's explicit request.