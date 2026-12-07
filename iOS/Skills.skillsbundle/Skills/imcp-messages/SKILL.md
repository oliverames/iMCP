---
name: imcp-messages
description: Read and send iMessage and SMS from the Messages app on the Mac. Use when the user asks to list conversations, read messages, or send a text or photo to someone on the Mac.
---

# Mac Messages

- List conversations with Run Mac Tool `messages_chats`; read with `messages_fetch` by chatId.
- To text a person in the Mac's Contacts, use Message Mac Contact. For a phone number or email address the user gives, use Send Mac Message. Both confirm on the device, and the Mac then sends without its own window.
- Send a file with Run Mac Tool `messages_send_attachment` (name and base64).
- Never send without the user's explicit request. Success means Messages accepted the message, not that it was delivered.