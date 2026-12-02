# Third-party notices

iMCP ships with the work of others. This file is bundled in the app so the notices travel with it.

## RemCTL

iMCP's Reminders tools follow the behavior of RemCTL and carry portions of its code, tables, and test cases.
Files with ported material say so in a header.

- Project: <https://github.com/viticci/remctl>
- Author named by the project: Federico Viticci
- Version ported from: 2.7.1, commit `7361bbec`
- Used from it: the names of Reminders' list icons, the Groceries locale rule, the order of ReminderKit calls for
  pinning a list, changing a list's Groceries settings, and moving a list into or out of a group, and the shape of the
  list, group, and sharee reads.
- Not used: its AppleScript fallbacks, its artwork and the exporter for it, and its widget.

The RemCTL license, in full:

```text
MIT License

Copyright (c) 2026 RemCTL contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
