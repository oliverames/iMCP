---
name: imcp-home
description: Control HomeKit accessories, scenes, rooms, and automations on the Mac. Use when the user asks to turn something on or off, run a scene, or check the temperature or state of a device.
---

# Mac Home

- Start with Call Mac Tool `homes_list` (authorization and primary home).
- Read values with `accessories_get` (include_values) or `characteristics_read`.
- Turn a device on or off with `characteristics_write` (characteristic UUID and value); run a scene with `scenes_execute`.
- Create scenes with `scenes_create`; rooms and zones with `rooms_create` and `zones_create`.
- A device that is off or out of range returns an error for that item, not the whole call.