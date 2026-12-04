---
name: imcp-messages
description: Read and send iMessage and SMS from the Messages app on the Mac. Use when the user asks to list conversations, read messages, or send a text or photo to someone on the Mac.
---

# Mac Messages

- List conversations with Call Mac Tool `messages_chats`; read with `messages_fetch` by chatId.
- Send text with Send Mac Message (recipient and text). It confirms on the device, and the Mac skips its own window for a Siri-confirmed send.
- Send a file with Call Mac Tool `messages_send_attachment` (name and base64).
- Never send without the user's explicit request. Success means Messages accepted the message, not that it was delivered.