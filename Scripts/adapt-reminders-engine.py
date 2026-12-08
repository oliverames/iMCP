#!/usr/bin/python3
"""Fork only. Rewrites the product name in the staged Reminders engine's tool-facing text.

Usage: Scripts/adapt-reminders-engine.py <staged reminders engine directory>

iMCP offers the engine's tools as its own Reminders tools, so titles, descriptions, the server's
instructions and its widget say "Reminders" rather than the engine's product name. It changes only
the staged copies, and it stops without writing anything if a phrase is gone, so that a new version
of the engine is checked by hand. Runs under /usr/bin/python3 (Python 3.9).
"""

import pathlib
import sys

# Each phrase must appear at least once; every occurrence is replaced.
PHRASES = {
    "remctl_mcp.py": (
        # Its cards draw their own rounded edge, so the host's border would only add a second frame.
        ('    "prefersBorder": True,\n', '    "prefersBorder": False,\n'),
        ('SERVER_TITLE = "RemCTL Reminders"', 'SERVER_TITLE = "Reminders"'),
        ('"RemCTL exposes the user\'s Apple Reminders', '"These tools expose the user\'s Apple Reminders'),
        ('"Numeric reminder id from RemCTL results."', '"Numeric reminder id from earlier Reminders results."'),
        (
            '"List name. RemCTL resolves exact, case-insensitive, then emoji-prefixed matches."',
            '"List name, matched exactly, then case-insensitively, then after an emoji prefix."',
        ),
        ("but RemCTL could not read its", "but iMCP Pro could not read its"),
        ("metadata that RemCTL writes through ReminderKit", "metadata written through ReminderKit"),
        ("at least one RemCTL argument", "at least one Reminders command argument"),
        ("(RemCTL's --private)", "(the --private option)"),
        ("(private). RemCTL resolves it first", "(private). It is resolved first"),
        ('"Diagnose RemCTL"', '"Check Reminders Setup"'),
        ("Report RemCTL's installation and permission state.", "Report the Reminders tools' installation and permission state."),
        ('"Run RemCTL Command"', '"Run Reminders Command"'),
        ("Run any other RemCTL command", "Run any other Reminders command"),
        ('"Exact RemCTL argv items', '"Exact command argv items'),
        ("passed to RemCTL standard input", "passed to the command's standard input"),
        ('"Renders RemCTL results', '"Renders Reminders results'),
        ('"title": "RemCTL Reminders"', '"title": "Reminders"'),
        ("with RemCTL's MCP tools", "with iMCP Pro's Reminders tools"),
        ("# Apple Reminders with RemCTL\n", "# Apple Reminders\n"),
        ("RemCTL's MCP tools read and change", "These tools read and change"),
        ("numeric `id` in RemCTL results", "numeric `id` in Reminders results"),
        ('f"could not start RemCTL: {exc}"', 'f"could not start the Reminders engine: {exc}"'),
        ('"RemCTL could not start."', '"The Reminders engine could not start."'),
        ('f"RemCTL exited with status {result.returncode}."', 'f"The Reminders engine exited with status {result.returncode}."'),
        ("command arguments; RemCTL accepts", "command arguments; the Reminders engine accepts"),
    ),
    "remctl_mcp_widget.html": (
        ("<title>RemCTL Reminders</title>", "<title>Reminders</title>"),
        # A result iMCP marks as getting no card draws nothing.
        ('function renderResult() {\n  const result = state.result || {};\n', 'function renderResult() {\n  const result = state.result || {};\n  // iMCP marks a result that gets no card (cards only for changes, or a read action of a tool that changes things)\n  // for a client whose tool list predates the setting. Draw nothing and take no height.\n  if (isPlainObject(result._meta) && result._meta["imcp/view"] === "none") {\n    document.documentElement.dataset.hidden = "";\n    notify("ui/notifications/size-changed", { width: Math.ceil(window.innerWidth) || 1, height: 0 });\n    return;\n  }\n  delete document.documentElement.dataset.hidden;\n'),
        ("Waiting for RemCTL…", "Waiting for Reminders…"),
        ('name: "RemCTL Reminders"', 'name: "Reminders"'),
        ('meta.toolTitle : "RemCTL",', 'meta.toolTitle : "Reminders",'),
        # Lists drawn like the Reminders app (reminders-widget-apple.css), in the color Reminders uses for each view.
        ("</style>", (pathlib.Path(__file__).resolve().parent / "reminders-widget-apple.css").read_text(encoding="utf-8") + "</style>"),
        (
            "  return { mount };",
            "  const VIEW_COLORS = [[/today/i, '#007aff'], [/scheduled|upcoming|overdue|due/i, '#ff3b30'], [/flag/i, '#ff9500'],\n"
            "    [/completed|deleted/i, '#8e8e93'], [/list/i, '#007aff']];\n"
            "  function appleMount(root, p) {\n"
            "    mount(root, p);\n"
            "    const card = root.querySelector('.rw');\n"
            "    const title = String(p.toolTitle || '');\n"
            "    const match = VIEW_COLORS.find(([pattern]) => pattern.test(title));\n"
            "    const shell = root.querySelector('.rw-card');\n"
            "    if (match) for (const node of [card, shell]) if (node) node.style.setProperty('--accent', match[1]);\n"
            "    const count = root.querySelector('.rw-count');\n"
            "    if (count) count.textContent = count.textContent.replace(/[^0-9]/g, '');\n"
            "  }\n"
            "  return { mount: appleMount };",
        ),
    ),
}


def adapt(directory):
    directory = pathlib.Path(directory)
    changed = {}
    for name, phrases in PHRASES.items():
        path = directory / name
        text = path.read_text(encoding="utf-8")
        for old, new in phrases:
            if old not in text:
                sys.exit(f"error: {name} no longer says {old!r}; check the new engine version by hand.")
            text = text.replace(old, new)
        changed[path] = text
    # Write only once every phrase was found.
    for path, text in changed.items():
        path.write_text(text, encoding="utf-8")
    print(f"Adapted {sum(len(p) for p in PHRASES.values())} phrases in the Reminders engine.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: adapt-reminders-engine.py <staged reminders engine directory>")
    adapt(sys.argv[1])
