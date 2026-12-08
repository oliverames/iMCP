import Foundation
import MCP

/// A well-known command-line tool and ready-made commands for it.
///
/// The catalog is plain data. Discovery only offers an entry when its program is on the Mac,
/// and nothing is added until the person chooses it. Each entry becomes one tool that takes any arguments,
/// so that a program is listed once. Its ready-made commands are examples in that tool's description,
/// and the ones that only read run without asking.
struct TerminalCatalogEntry: Equatable, Identifiable, Sendable {
    struct Template: Equatable, Identifiable, Sendable {
        /// A name for the command. Before one tool per program, the tool's name after `terminal_`,
        /// and still accepted as a `catalog_name`.
        let name: String
        /// What the person sees when choosing among an entry's commands.
        let title: String
        let summary: String
        let command: String
        var parameterDescriptions: [String: String] = [:]
        var isReadOnly = false
        var timeoutSeconds = TerminalLimits.defaultTimeout

        var id: String { name }

        func definition(programPath: String) -> TerminalToolDefinition {
            TerminalToolDefinition(
                name: name,
                summary: summary,
                command: command,
                programPath: programPath,
                parameterDescriptions: parameterDescriptions,
                isReadOnly: isReadOnly,
                timeoutSeconds: timeoutSeconds
            )
        }
    }

    /// The program's name, looked for in the folders that iMCP Helper searches,
    /// or a full path for a program that must come from one place.
    let program: String
    let title: String
    let summary: String
    /// Arguments that print the version, such as `-version`.
    let versionArguments: [String]
    /// Whether the program must run to count as installed.
    /// Some programs in /usr/bin are stand-ins that only ask for developer tools.
    var mustRunToCount = false
    let templates: [Template]

    var id: String { program }

    /// The tool's name after `terminal_`: the program's own name.
    var toolName: String { TerminalToolDefinition.sanitizedName((program as NSString).lastPathComponent) }

    /// The commands that only read and can't take options from a client, which run without asking.
    var readOnlyCommands: [String] {
        templates.filter { template in
            template.isReadOnly && (try? TerminalCommand(template.command))?.acceptsOptions == false
        }.map(\.command)
    }

    /// The one tool for this program: any arguments, with the ready-made commands as examples.
    func definition(programPath: String) -> TerminalToolDefinition {
        var summary = summary + " Pass the arguments in args, one per item."
        if !templates.isEmpty {
            summary += " Common uses:"
            for template in templates {
                summary += "\n- \(template.title): \(Self.usage(of: template.command)). \(template.summary)"
            }
        }
        return TerminalToolDefinition(
            name: toolName,
            summary: summary,
            command: "\(program) {args...}",
            programPath: programPath,
            parameterDescriptions: [
                "args": "The arguments for \(title), one per item, as you would type them after it."
            ],
            readOnlyCommands: readOnlyCommands,
            timeoutSeconds: templates.map(\.timeoutSeconds).max() ?? TerminalLimits.defaultTimeout
        )
    }

    /// A command line without its program, for a description.
    static func usage(of command: String) -> String {
        let words = command.split(separator: " ", maxSplits: 1)
        return words.count == 2 ? String(words[1]) : ""
    }
}

enum TerminalCatalog {
    /// The git history command that runs without asking. A repository's own config and attributes
    /// can name commands for git to run, so every setting that could run one is overridden,
    /// nothing is fetched for a partial clone, and the repository must be `{repo}/.git` itself,
    /// so that config can't point its work tree or objects at another folder.
    static let gitLog =
        "git --no-pager --no-lazy-fetch -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.pager=cat"
        + " -c core.sshCommand=false -c protocol.allow=never -c log.showSignature=false -c gpg.program=false"
        + " -c gpg.ssh.program=false -c gpg.x509.program=false"
        + " --attr-source=4b825dc642cb6eb9a060e54bf8d69288fbee4904 -C {repo} --git-dir=.git --work-tree=."
        + " log --oneline --no-show-signature --no-ext-diff --no-textconv [-n {count:integer}] [-- {paths:text...}]"

    /// What git's read-only runs get in their environment: no system-wide config, and no prompts.
    static let gitEnvironment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"]

    /// Folders and files that hold credentials, as globs that a folder search skips at any depth.
    static let credentialGlobs = [
        ".ssh", ".aws", ".gnupg", "keychains", ".netrc", ".git-credentials", "**/.config/gh",
        "**/Library/Application Support/imcp-server",
    ]

    /// rg's exclusions of `credentialGlobs`, case-insensitive. They come after the caller's own `--glob`,
    /// and the later glob wins in rg, so a caller's glob can't bring the folders back.
    static let rgExclusions = credentialGlobs.map { "--iglob " + TerminalCommand.quoted("!" + $0) }
        .joined(separator: " ")

    /// fd's exclusions of `credentialGlobs`, which override every other ignore rule.
    static let fdExclusions = (credentialGlobs + ["Keychains"]).map { "--exclude " + TerminalCommand.quoted($0) }
        .joined(separator: " ")

    /// Whether `command` is one of the catalog's current read-only commands for its program,
    /// whatever program path it names. Only these run without asking.
    static func isReadOnlyForm(_ command: TerminalCommand) -> Bool {
        let program = (command.program as NSString).lastPathComponent
        return entries.contains { entry in
            (entry.program as NSString).lastPathComponent == program
                && entry.readOnlyCommands.contains { line in
                    guard let form = try? TerminalCommand(line) else { return false }
                    return form.parts == command.parts && form.parameters == command.parameters
                }
        }
    }

    /// Whether a read-only run of `program` with these values stays within what its paths allow.
    /// `isInside` checks one more path that the program opens on its own.
    static func readOnlyRunAllows(
        program: String,
        values: [String: Value],
        isInside: (String) -> Bool
    ) -> Bool {
        switch (program as NSString).lastPathComponent {
        case "git":
            // The repository must be its own `.git` folder, not a file that points elsewhere.
            guard case .string(let repo)? = values["repo"] else { return true }
            return isInside((repo as NSString).appendingPathComponent(".git/HEAD"))
                && isInside((repo as NSString).appendingPathComponent(".git/objects"))
        case "jq":
            // A filter can import any .json file below the working folder.
            return !values.values.contains { value in
                guard let text = value.stringValue else { return false }
                return text.contains("import") || text.contains("include")
            }
        default:
            return true
        }
    }

    static let entries: [TerminalCatalogEntry] = [
        .init(
            program: "/usr/bin/xcodebuild",
            title: "xcodebuild",
            summary: "Builds, tests, and inspects Xcode projects. Only Apple's copy in /usr/bin.",
            versionArguments: ["-version"],
            mustRunToCount: true,
            templates: [
                .init(
                    name: "xcodebuild_list",
                    title: "List schemes and targets",
                    summary: "Lists the targets, configurations, and schemes of an Xcode project or workspace.",
                    command: "/usr/bin/xcodebuild -list [-workspace {workspace}] [-project {project}]",
                    parameterDescriptions: [
                        "workspace": "Path to an .xcworkspace. Give this or project.",
                        "project": "Path to an .xcodeproj. Give this or workspace.",
                    ]
                ),
                .init(
                    name: "xcodebuild_build_settings",
                    title: "Show build settings",
                    summary: "Shows the build settings of one scheme, such as the product name and bundle identifier.",
                    command:
                        "/usr/bin/xcodebuild -showBuildSettings [-workspace {workspace}] [-project {project}] -scheme {scheme} [-configuration {configuration}]",
                    parameterDescriptions: [
                        "workspace": "Path to an .xcworkspace. Give this or project.",
                        "project": "Path to an .xcodeproj. Give this or workspace.",
                        "scheme": "The scheme to read.",
                        "configuration": "Debug or Release. The scheme's default when left out.",
                    ]
                ),
                .init(
                    name: "xcodebuild_build",
                    title: "Build a scheme",
                    summary:
                        "Builds one scheme of an Xcode project. Prints only warnings and errors. Use a derived data path that is not the default when other builds may be running.",
                    command:
                        "/usr/bin/xcodebuild build -quiet [-workspace {workspace}] [-project {project}] -scheme {scheme} [-configuration {configuration}] [-destination {destination}] [-derivedDataPath {derived_data}]",
                    parameterDescriptions: [
                        "workspace": "Path to an .xcworkspace. Give this or project.",
                        "project": "Path to an .xcodeproj. Give this or workspace.",
                        "scheme": "The scheme to build.",
                        "configuration": "Debug or Release. The scheme's default when left out.",
                        "destination": "For example platform=macOS or platform=iOS Simulator,name=iPhone 17 Pro.",
                        "derived_data": "A folder for build products, such as /tmp/build.",
                    ],
                    timeoutSeconds: 600
                ),
                .init(
                    name: "xcodebuild_test",
                    title: "Run tests",
                    summary: "Runs the tests of one scheme and prints the results.",
                    command:
                        "/usr/bin/xcodebuild test [-workspace {workspace}] [-project {project}] -scheme {scheme} [-destination {destination}] [-derivedDataPath {derived_data}] [-only-testing {only_testing}]",
                    parameterDescriptions: [
                        "workspace": "Path to an .xcworkspace. Give this or project.",
                        "project": "Path to an .xcodeproj. Give this or workspace.",
                        "scheme": "The scheme whose tests run.",
                        "destination": "For example platform=macOS or platform=iOS Simulator,name=iPhone 17 Pro.",
                        "derived_data": "A folder for build products, such as /tmp/build.",
                        "only_testing": "One test target, class, or method, such as MyTests/MyClass/testThing.",
                    ],
                    timeoutSeconds: 600
                ),
            ]
        ),
        .init(
            program: "ffmpeg",
            title: "ffmpeg",
            summary: "Converts audio and video. These commands use the Mac's hardware encoders.",
            versionArguments: ["-version"],
            templates: [
                .init(
                    name: "ffmpeg_convert_h264",
                    title: "Convert to H.264 (VideoToolbox)",
                    summary:
                        "Converts a video to H.264 with the Mac's hardware encoder. The output extension picks the container, such as .mp4. Won't replace an existing file.",
                    command:
                        "ffmpeg -hide_banner -nostdin -i {input} -c:v h264_videotoolbox [-b:v {bitrate}] -c:a aac {output}",
                    parameterDescriptions: [
                        "input": "Path to the source file.",
                        "bitrate": "Video bitrate, such as 5M. A default when left out.",
                        "output": "Path of the new file.",
                    ],
                    timeoutSeconds: 600
                ),
                .init(
                    name: "ffmpeg_convert_hevc",
                    title: "Convert to HEVC (VideoToolbox)",
                    summary:
                        "Converts a video to H.265 (HEVC) with the Mac's hardware encoder, tagged so that Apple players open it. Won't replace an existing file.",
                    command:
                        "ffmpeg -hide_banner -nostdin -i {input} -c:v hevc_videotoolbox -tag:v hvc1 [-b:v {bitrate}] -c:a aac {output}",
                    parameterDescriptions: [
                        "input": "Path to the source file.",
                        "bitrate": "Video bitrate, such as 5M. A default when left out.",
                        "output": "Path of the new file, such as a .mp4 or .mov.",
                    ],
                    timeoutSeconds: 600
                ),
                .init(
                    name: "ffmpeg_extract_audio",
                    title: "Extract audio",
                    summary: "Saves the audio of a video as AAC. Won't replace an existing file.",
                    command: "ffmpeg -hide_banner -nostdin -i {input} -vn -c:a aac [-b:a {bitrate}] {output}",
                    parameterDescriptions: [
                        "input": "Path to the video.",
                        "bitrate": "Audio bitrate, such as 192k.",
                        "output": "Path of the new file, such as a .m4a.",
                    ],
                    timeoutSeconds: 300
                ),
                .init(
                    name: "ffmpeg_encoders",
                    title: "List encoders",
                    summary: "Lists the encoders in this copy of ffmpeg, including the VideoToolbox ones.",
                    command: "ffmpeg -hide_banner -encoders",
                    isReadOnly: true
                ),
            ]
        ),
        .init(
            program: "ffprobe",
            title: "ffprobe",
            summary: "Shows the format, streams, and length of an audio or video file.",
            versionArguments: ["-version"],
            templates: [
                .init(
                    name: "ffprobe_media_info",
                    title: "Show media info",
                    summary: "Shows the container, streams, codecs, and duration of a media file, as JSON.",
                    command:
                        "ffprobe -hide_banner -v error -protocol_whitelist file -show_format -show_streams -of json {input}",
                    parameterDescriptions: ["input": "Path to the media file."],
                    isReadOnly: true
                )
            ]
        ),
        .init(
            program: "rg",
            title: "ripgrep (rg)",
            summary: "Searches the text of files in a folder, quickly.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "rg_search",
                    title: "Search file contents",
                    summary: "Finds lines that match a pattern in the files of a folder, skipping ignored files.",
                    command:
                        "rg [--ignore-case] [--fixed-strings] [--hidden] [--glob {glob:text}] [--max-count {limit:integer}] "
                        + TerminalCatalog.rgExclusions + " -- {pattern:text} {folder}",
                    parameterDescriptions: [
                        "pattern": "What to find, as a regular expression.",
                        "folder": "The folder to search.",
                        "glob": "Only files that match, such as *.swift.",
                        "limit": "The most matches per file.",
                    ],
                    isReadOnly: true
                ),
                .init(
                    name: "rg_list_files",
                    title: "List files",
                    summary: "Lists the files of a folder, skipping ignored files.",
                    command: "rg --files [--hidden] [--glob {glob:text}] " + TerminalCatalog.rgExclusions
                        + " -- {folder}",
                    parameterDescriptions: [
                        "folder": "The folder to list.",
                        "glob": "Only files that match, such as *.md.",
                    ],
                    isReadOnly: true
                ),
            ]
        ),
        .init(
            program: "fd",
            title: "fd",
            summary: "Finds files and folders by name.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "fd_find",
                    title: "Find files by name",
                    summary: "Finds files and folders whose names match a pattern.",
                    command:
                        "fd [--hidden] [--extension {extension:text}] [--type {type:text}] "
                        + TerminalCatalog.fdExclusions
                        + " -- {pattern:text} {folder}",
                    parameterDescriptions: [
                        "pattern": "Part of the name, as a regular expression.",
                        "folder": "The folder to search.",
                        "extension": "Only files with this extension, such as pdf.",
                        "type": "f for files, d for folders.",
                    ],
                    isReadOnly: true
                )
            ]
        ),
        .init(
            program: "jq",
            title: "jq",
            summary: "Reads and reshapes JSON files.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "jq_query",
                    title: "Query a JSON file",
                    summary: "Runs a jq filter on a JSON file and prints the result.",
                    command: "jq [--raw-output] [--compact-output] {filter:text} {file}",
                    parameterDescriptions: [
                        "filter": "The jq filter, such as .items[].name.",
                        "file": "Path to the JSON file.",
                    ],
                    isReadOnly: true
                )
            ]
        ),
        .init(
            program: "git",
            title: "git",
            summary: "Shows the state and history of a git repository.",
            versionArguments: ["--version"],
            mustRunToCount: true,
            templates: [
                // Status and diff read the working tree, where a repository's own attributes and config
                // can run filter commands, so they ask first.
                .init(
                    name: "git_status",
                    title: "Status",
                    summary: "Shows the branch and the changed files of a repository.",
                    command: "git --no-optional-locks -C {repo} status --short --branch",
                    parameterDescriptions: ["repo": "Path to the repository."]
                ),
                .init(
                    name: "git_log",
                    title: "History",
                    summary: "Shows recent commits of a repository, one line each.",
                    command: TerminalCatalog.gitLog,
                    parameterDescriptions: [
                        "repo": "Path to the top folder of the repository.",
                        "count": "How many commits. The 20 latest is a good start.",
                        "paths": "Only commits that touched these files or folders.",
                    ],
                    isReadOnly: true
                ),
                .init(
                    name: "git_diff",
                    title: "Diff",
                    summary: "Shows the changes in a repository that are not committed yet.",
                    command: "git --no-pager --no-optional-locks -C {repo} diff [--staged] [--stat] [-- {paths...}]",
                    parameterDescriptions: [
                        "repo": "Path to the repository.",
                        "staged": "Show what is staged for the next commit instead.",
                        "stat": "Show only a summary of the files that changed.",
                        "paths": "Only these files or folders.",
                    ]
                ),
            ]
        ),
        .init(
            program: "claude",
            title: "Claude Code (claude)",
            summary: "Runs Claude Code, Anthropic's coding agent, and manages its MCP servers and plugins.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "claude_version",
                    title: "Show the version",
                    summary: "Prints the installed Claude Code version.",
                    command: "claude --version",
                    isReadOnly: true
                ),
                .init(
                    name: "claude_mcp_list",
                    title: "List MCP servers",
                    summary: "Lists the MCP servers that Claude Code is set up with, and whether each one connects.",
                    // Starts each server and connects to it, so it asks first.
                    command: "claude mcp list",
                    timeoutSeconds: 120
                ),
                .init(
                    name: "claude_plugin_list",
                    title: "List plugins",
                    summary: "Lists the installed Claude Code plugins.",
                    command: "claude plugin list",
                    isReadOnly: true
                ),
                .init(
                    name: "claude_print",
                    title: "Ask Claude Code",
                    summary:
                        "Runs one prompt without a conversation and prints the answer. It can read and change files.",
                    command: "claude -p {prompt}",
                    parameterDescriptions: ["prompt": "What to ask or tell Claude Code."],
                    timeoutSeconds: 600
                ),
            ]
        ),
        .init(
            program: "brew",
            title: "Homebrew (brew)",
            summary: "Installs, upgrades, and lists command-line programs and apps from Homebrew.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "brew_list",
                    title: "List installed packages",
                    summary: "Lists the installed formulae, or apps with --cask, optionally with their versions.",
                    command: "brew list [--versions] [--cask]",
                    isReadOnly: true
                ),
                .init(
                    name: "brew_info",
                    title: "Show package info",
                    summary:
                        "Shows a formula's or app's description, version, dependencies, and whether it is installed.",
                    command: "brew info [--cask] {name}",
                    parameterDescriptions: ["name": "The formula or app, such as ripgrep."]
                ),
                .init(
                    name: "brew_search",
                    title: "Search packages",
                    summary: "Finds formulae and apps whose names match some text.",
                    command: "brew search {query}",
                    parameterDescriptions: ["query": "Part of the name, or /regex/."],
                    timeoutSeconds: 120
                ),
                .init(
                    name: "brew_outdated",
                    title: "List outdated packages",
                    summary: "Lists the installed formulae, or apps with --cask, that have newer versions.",
                    command: "brew outdated [--cask]",
                    timeoutSeconds: 120
                ),
                .init(
                    name: "brew_deps",
                    title: "Show dependencies",
                    summary: "Shows what a formula depends on, as a tree.",
                    command: "brew deps --tree {name}",
                    parameterDescriptions: ["name": "The formula, such as ffmpeg."]
                ),
                .init(
                    name: "brew_install",
                    title: "Install a package",
                    summary: "Installs a formula, or an app with --cask.",
                    command: "brew install [--cask] {name}",
                    parameterDescriptions: ["name": "The formula or app, such as ripgrep."],
                    timeoutSeconds: 600
                ),
                .init(
                    name: "brew_upgrade",
                    title: "Upgrade packages",
                    summary: "Upgrades one package, or every outdated one when no name is given.",
                    command: "brew upgrade [{name}]",
                    parameterDescriptions: ["name": "The formula or app to upgrade."],
                    timeoutSeconds: 600
                ),
            ]
        ),
        .init(
            program: "gh",
            title: "GitHub CLI (gh)",
            summary: "Reads pull requests, issues, and workflow runs on GitHub.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "gh_pr_list",
                    title: "List pull requests",
                    summary: "Lists the pull requests of a GitHub repository.",
                    command: "gh pr list --repo {repo} [--state {state}] [--limit {limit:integer}]",
                    parameterDescriptions: [
                        "repo": "The repository, as owner/name.",
                        "state": "open, closed, merged, or all.",
                        "limit": "The most pull requests to list.",
                    ]
                ),
                .init(
                    name: "gh_pr_view",
                    title: "Show a pull request",
                    summary: "Shows a pull request with its description and checks.",
                    command: "gh pr view {number:integer} --repo {repo}",
                    parameterDescriptions: [
                        "number": "The pull request number.", "repo": "The repository, as owner/name.",
                    ]
                ),
                .init(
                    name: "gh_issue_list",
                    title: "List issues",
                    summary: "Lists the issues of a GitHub repository.",
                    command: "gh issue list --repo {repo} [--state {state}] [--limit {limit:integer}]",
                    parameterDescriptions: [
                        "repo": "The repository, as owner/name.",
                        "state": "open, closed, or all.",
                        "limit": "The most issues to list.",
                    ]
                ),
                .init(
                    name: "gh_issue_view",
                    title: "Show an issue",
                    summary: "Shows an issue with its description and comments.",
                    command: "gh issue view {number:integer} --repo {repo} --comments",
                    parameterDescriptions: ["number": "The issue number.", "repo": "The repository, as owner/name."]
                ),
                .init(
                    name: "gh_run_list",
                    title: "List workflow runs",
                    summary: "Lists recent workflow runs of a GitHub repository.",
                    command: "gh run list --repo {repo} [--limit {limit:integer}]",
                    parameterDescriptions: [
                        "repo": "The repository, as owner/name.",
                        "limit": "The most runs to list.",
                    ]
                ),
            ]
        ),
        .init(
            program: "/usr/bin/sips",
            title: "sips",
            summary: "Reads and changes image size and format. Part of macOS.",
            versionArguments: [],
            templates: [
                .init(
                    name: "sips_image_info",
                    title: "Show image info",
                    summary: "Shows the size, format, color profile, and other properties of an image.",
                    command: "/usr/bin/sips --getProperty all {file}",
                    parameterDescriptions: ["file": "Path to the image."],
                    isReadOnly: true
                ),
                .init(
                    name: "sips_convert",
                    title: "Convert an image",
                    summary: "Saves a copy of an image in another format. Replaces the output file if it exists.",
                    command: "/usr/bin/sips --setProperty format {format} {input} --out {output}",
                    parameterDescriptions: [
                        "format": "jpeg, png, heic, tiff, gif, or bmp.",
                        "input": "Path to the image.",
                        "output": "Path of the new file.",
                    ]
                ),
                .init(
                    name: "sips_resize",
                    title: "Resize an image",
                    summary: "Saves a smaller copy of an image whose longest side is the given size.",
                    command: "/usr/bin/sips --resampleHeightWidthMax {pixels:integer} {input} --out {output}",
                    parameterDescriptions: [
                        "pixels": "The longest side, in pixels.",
                        "input": "Path to the image.",
                        "output": "Path of the new file.",
                    ]
                ),
            ]
        ),
        .init(
            program: "/usr/bin/mdfind",
            title: "mdfind",
            summary: "Searches with Spotlight. Part of macOS.",
            versionArguments: [],
            templates: [
                // Spotlight returns whatever it indexed below the folder, including credential folders,
                // and can't be told to skip them, so a search asks first.
                .init(
                    name: "spotlight_search",
                    title: "Search with Spotlight",
                    summary: "Finds files that match a Spotlight query, such as words in their content or name.",
                    command: "/usr/bin/mdfind [-onlyin {folder}] {query}",
                    parameterDescriptions: [
                        "query": "Words to find, or a query such as kMDItemKind == \"PDF Document\".",
                        "folder": "Only look in this folder.",
                    ]
                ),
                .init(
                    name: "spotlight_find_by_name",
                    title: "Find by file name",
                    summary: "Finds files whose names contain some text, using Spotlight.",
                    command: "/usr/bin/mdfind [-onlyin {folder}] -name {name}",
                    parameterDescriptions: [
                        "name": "Part of the file name.",
                        "folder": "Only look in this folder.",
                    ]
                ),
            ]
        ),
        .init(
            program: "/usr/bin/mdls",
            title: "mdls",
            summary: "Shows the Spotlight details of a file. Part of macOS.",
            versionArguments: [],
            templates: [
                .init(
                    name: "spotlight_file_info",
                    title: "Show file details",
                    summary:
                        "Shows what Spotlight knows about a file, such as its kind, size, dates, and where it came from.",
                    command: "/usr/bin/mdls {file}",
                    parameterDescriptions: ["file": "Path to the file."],
                    isReadOnly: true
                )
            ]
        ),
        .init(
            program: "/usr/bin/plutil",
            title: "plutil",
            summary: "Reads property list files. Part of macOS.",
            versionArguments: [],
            templates: [
                .init(
                    name: "plist_read",
                    title: "Read a property list",
                    summary:
                        "Prints a .plist file, such as an app's Info.plist or a preferences file, in readable form.",
                    command: "/usr/bin/plutil -p {file}",
                    parameterDescriptions: ["file": "Path to the .plist file."],
                    isReadOnly: true
                )
            ]
        ),
        .init(
            program: "pandoc",
            title: "pandoc",
            summary: "Converts documents between formats, such as Markdown, Word, and HTML.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "pandoc_to_text",
                    title: "Read a document as text",
                    summary: "Prints the text of a document, such as a .docx or .html file, as plain text.",
                    command: "pandoc --sandbox --to plain {input}",
                    parameterDescriptions: ["input": "Path to the document."],
                    isReadOnly: true
                ),
                .init(
                    name: "pandoc_convert",
                    title: "Convert a document",
                    summary:
                        "Converts a document to another format. The output extension picks the format, such as .docx, .html, or .md. Replaces the output file if it exists.",
                    command: "pandoc {input} --output {output}",
                    parameterDescriptions: [
                        "input": "Path to the document.",
                        "output": "Path of the new file.",
                    ]
                ),
            ]
        ),
        .init(
            program: "yt-dlp",
            title: "yt-dlp",
            summary: "Looks up and downloads video and audio from web pages.",
            versionArguments: ["--version"],
            templates: [
                .init(
                    name: "ytdlp_info",
                    title: "Show video details",
                    summary: "Shows the title, length, and uploader of a video page, without downloading it.",
                    command:
                        "yt-dlp --skip-download --no-playlist --print \"%(title)s | %(duration_string)s | %(uploader)s\" -- {url}",
                    parameterDescriptions: ["url": "The page address."]
                ),
                .init(
                    name: "ytdlp_download",
                    title: "Download video or audio",
                    summary: "Downloads a video, or only its audio, into a folder.",
                    command: "yt-dlp --no-playlist [--extract-audio] --paths {folder} -- {url}",
                    parameterDescriptions: [
                        "url": "The page address.",
                        "folder": "The folder to save into.",
                        "extract_audio": "Save only the audio.",
                    ],
                    timeoutSeconds: 600
                ),
            ]
        ),
        .init(
            program: "magick",
            title: "ImageMagick (magick)",
            summary: "Edits and converts images.",
            versionArguments: ["-version"],
            templates: [
                .init(
                    name: "magick_identify",
                    title: "Show image info",
                    summary: "Shows the format, size, and color depth of an image.",
                    command: "magick identify {file}",
                    parameterDescriptions: ["file": "Path to the image."]
                ),
                .init(
                    name: "magick_convert",
                    title: "Convert or resize an image",
                    summary:
                        "Saves a copy of an image, in the format of the output's extension, optionally resized to fit a size. Replaces the output file if it exists.",
                    command: "magick {input} [-resize {size}] {output}",
                    parameterDescriptions: [
                        "input": "Path to the image.",
                        "size": "Fit inside this size, such as 1200x1200.",
                        "output": "Path of the new file, such as a .jpg or .png.",
                    ]
                ),
            ]
        ),
        .init(
            program: "exiftool",
            title: "ExifTool",
            summary: "Reads and removes the metadata of photos, videos, and documents.",
            versionArguments: ["-ver"],
            templates: [
                .init(
                    name: "exiftool_read",
                    title: "Read metadata",
                    summary: "Shows the metadata of a file, such as camera, date, and location.",
                    command: "exiftool {file}",
                    parameterDescriptions: ["file": "Path to the file."],
                    isReadOnly: true
                ),
                .init(
                    name: "exiftool_strip",
                    title: "Remove metadata",
                    summary: "Removes the metadata from a file, in place. The original is not kept.",
                    command: "exiftool -all= -overwrite_original {file}",
                    parameterDescriptions: ["file": "Path to the file."]
                ),
            ]
        ),
    ]
}
