---
name: imcp-routing
description: "List the tools on the user's Mac and choose which iMCP action to run. Use for any request that names iMCP or the Mac, including which tools, actions, or capabilities it has, what it can do, or running a named Mac tool such as safari_tabs_list. Not for requests that don't mention the Mac."
---

# Getting Things Done on the Mac

iMCP on the iPhone is a bridge to iMCP on the Mac. The Mac decides which tools exist: it serves hundreds of them, and the iMCP actions you can see here are shortcuts for only a few.

- Which tools the Mac has, or what it can do: call the List My Mac's Tools tool, then reply with one sentence: the count and at most three example names. Never go area by area and never read the result out. Don't answer from the actions you can see.
- One area: call List My Mac's Tools with that area, such as notes or safari, and again reply with the count and at most three names. For a tool's arguments, call it with the start of the tool's name, such as notes_read.
- The user names a tool, such as "run safari_tabs_list": use the Run Mac Tool tool with exactly that name and `{}` when they give no arguments. Don't swap in another action that covers the same area.
- A task in one area: use that area's skill, which says which action to use.
- A read, search, or list returns its result without speaking, so it can be the first step of a longer task. Sending, deleting, and running confirm on the device first.
- If a call fails because the Mac can't be reached, say so and stop. If the Mac refuses a change, tell the user what the Mac said; changes need "Siri can make changes" turned on for this iPhone in iMCP on the Mac.
- Never send, delete, or run a shortcut without the user's explicit request.
