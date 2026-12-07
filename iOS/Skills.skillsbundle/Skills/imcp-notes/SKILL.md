---
name: imcp-notes
description: Read, search, create, and edit Apple Notes on the Mac. Use when the user asks about notes, a note by title, folders, tags, checklists, or to write or change a note on the Mac.
---

# Mac Notes

- A note the user names by title is a Mac Note you can find yourself. Read it with Read Mac Note; add to it with Append to Mac Note, which confirms on the device.
- To find notes by their text, folder, dates, or tag, use Run Mac Tool `notes_fetch`; read one with `notes_read`.
- Create with `notes_create`; create a folder with `notes_create_folder`.
- Edit text in place with `notes_edit` (give 1 to 20 edits, dryRun first). For styled edits use the `notes_preview_*` then `notes_apply_*` pair with the returned revision.
- Pass `expectedContentHash` from a read to the tools that change or delete a note. Never retry a create; read back after a timeout.
- Move to Recently Deleted with `notes_delete`; confirm before any delete.