---
name: imcp-files-safari
description: Read and change files in folders shared with iMCP on the Mac, and read Safari tabs, history, and bookmarks. Use when the user asks about a file on the Mac or what is open or bookmarked in Safari.
---

# Mac Files and Safari

- Files: start with Call Mac Tool `files_roots` (shared folders). List with `files_list`, read with Read Mac File, search with `files_search`, write with `files_write` (pass expectedModified or expectedSha256), move with `files_move`, trash with `files_trash`. iMCP never deletes for good.
- Safari: List Safari Tabs for open tabs; search history with `safari_history_search`; search bookmarks with `safari_bookmarks_search`; open a page with `safari_open_url` (write, confirms).
- Use the hash or modified-date guard on every replace.