---
name: imcp-calendar-contacts
description: Read and change Calendar events and Contacts on the Mac. Use when the user asks what is on the calendar, to add or move an event, or to look up a contact on the Mac.
---

# Mac Calendar and Contacts

- List calendars with Run Mac Tool `calendars_list`; read events with `events_fetch` (give start and end).
- Create with `events_create`; update with `events_update` (pass occurrence and span for a recurring event); delete with `events_delete` after confirming.
- A person the user names is a Mac Contact you can find yourself, with their phone numbers and email addresses. To text them from the Mac, use Message Mac Contact. The user's own card is Run Mac Tool `contacts_me`.
- Confirm before deleting or moving an event.