---
name: imcp-routing
description: Decide which iMCP action to use for a request about the user's Mac. Use when the user asks what their Mac can do or which tools it has, names a Mac tool to run (such as safari_tabs_list), or wants something done on the Mac when it is not clear which tool fits. Not for a request that clearly belongs to one area, such as notes, mail, messages, files, Safari, reminders, calendar, home, or terminal, which have their own skills.
---

# Getting Things Done on the Mac

iMCP on the iPhone is a bridge to iMCP on the Mac. The Mac decides which tools exist: it serves hundreds of them, and the iMCP actions you can see here are shortcuts for only a few.

- Which tools the Mac has, or what it can do: call the List Tools on My Mac tool. Never answer from the iMCP actions you can see, and never list their names. Summarize the count and the areas, give a few example tool names, and offer to list one area in detail.
- One area in detail: call List Tools on My Mac with that area, such as notes or safari, to get each tool's description and arguments.
- The user names a tool, such as "run safari_tabs_list": use the Run Mac Tool tool with exactly that name and `{}` when they give no arguments. Don't swap in another action that covers the same area.
- A task in one area: use that area's skill, which says which action to use.
- A read, search, or list returns its result without speaking, so it can be the first step of a longer task. Sending, deleting, and running confirm on the device first.
- If a call fails because the Mac can't be reached, say so and stop. If the Mac refuses a change, tell the user that Siri on this iPhone only reads from the Mac through its pairing.
- Never send, delete, or run a shortcut without the user's explicit request.
