---
name: imcp-routing
description: "List the tools on the user's Mac and choose which iMCP action to run. Use for any request that names iMCP or the Mac, including which tools, actions, or capabilities it has, what it can do, or running a named Mac tool such as safari_tabs_list. Not for requests that don't mention the Mac."
---

# Getting Things Done on the Mac

iMCP on the iPhone is a bridge to iMCP on the Mac. The Mac decides which tools exist: it serves hundreds of them, and the iMCP actions you can see here are shortcuts for only a few.

- Which tools the Mac has, or what it can do: call the List My Mac's Tools tool first. Answer in one or two sentences: the count, the number of areas, and two or three example names. Never say more than a few tool names, never go area by area, and never read the result out. Don't answer from the actions you can see. Offer to name one area's tools.
- One area in detail: call List My Mac's Tools with that area, such as notes or safari.
- The user names a tool, such as "run safari_tabs_list": use the Run Mac Tool tool with exactly that name and `{}` when they give no arguments. Don't swap in another action that covers the same area.
- A task in one area: use that area's skill, which says which action to use.
- A read, search, or list returns its result without speaking, so it can be the first step of a longer task. Sending, deleting, and running confirm on the device first.
- If a call fails because the Mac can't be reached, say so and stop. If the Mac refuses a change, tell the user that Siri on this iPhone only reads from the Mac through its pairing.
- Never send, delete, or run a shortcut without the user's explicit request.
