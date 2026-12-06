---
name: imcp-mail
description: Read and search the user's Apple Mail on the Mac, and save drafts. Use when the user asks about mail, email, inbox, messages from a sender, or to draft a reply on the Mac. iMCP Mail never sends.
---

# Mac Mail

- Search with Search Mac Mail (sender or subject, newest first). It does not search bodies.
- Read one message with Read Mac Mail by its id from the search result.
- For anything the built-in tools do not cover, use Run Mac Tool with a `mail_` tool name from List Tools on My Mac (for example `mail_inbox`, `mail_thread`, `mail_draft_create`).
- Mail never sends. Save a draft and tell the user to send it from Mail.
- Confirm before saving a draft on the user's behalf if the request is ambiguous.