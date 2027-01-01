# Tamtoot

Tamtoot is a **free code and plain-text editor** and an extensible Flutter IDE for tablets and desktop windows. It includes an original editor engine, resizable tool panels, language packages, Git integration, and light and dark themes. Markdown (`.md`) files open with source editing and a live rendered preview. Raster images open in a closable preview tab; SVG opens as a code + live preview split.

## [Download Tamtoot on Google Play](https://play.google.com/store/apps/details?id=dev.tamtoot.tamtoot)

[Документация на русском языке](docs/ru/README.md)

[Privacy Policy / Политика конфиденциальности](https://3dcafe.github.io/tamtoot/privacy/)

[Accessibility statement and reporting barriers](ACCESSIBILITY.md)

[Current agent runtime](docs/opencode-runtime.md) · [Native agent tools (legacy)](docs/agent-native-tools.md) · [Local Ollama agent setup](docs/local-model-agent.md) · [Desktop agent test workflow](docs/agent-testing.md)

## Release notes

[Tamtoot 0.1.17 — English release notes](docs/releases/0.1.17.en.md) · [Tamtoot 0.1.17 — что нового](docs/releases/0.1.17.ru.md)

**0.1.17 highlights** — A compact Android layout, call hierarchy with inline previews, separate counts for calls from tests, adaptive local model settings, persistent checkpoints and repeatable web page checks.

[Tamtoot 0.1.16 — English release notes](docs/releases/0.1.16.en.md) · [Tamtoot 0.1.16 — что нового](docs/releases/0.1.16.ru.md)

[Tamtoot 0.1.15 — English release notes](docs/releases/0.1.15.en.md) · [Tamtoot 0.1.15 — что нового](docs/releases/0.1.15.ru.md)

[Tamtoot 0.1.14 — English release notes](docs/releases/0.1.14.en.md) · [Tamtoot 0.1.14 — что нового](docs/releases/0.1.14.ru.md)

[Tamtoot 0.1.13 — English release notes](docs/releases/0.1.13.en.md) · [Tamtoot 0.1.13 — что нового](docs/releases/0.1.13.ru.md)

[Tamtoot 0.1.12 — English release notes](docs/releases/0.1.12.en.md) · [Tamtoot 0.1.12 — что нового](docs/releases/0.1.12.ru.md)

[Tamtoot 0.1.11 — English release notes](docs/releases/0.1.11.en.md) · [Tamtoot 0.1.11 — что нового](docs/releases/0.1.11.ru.md)

[Tamtoot 0.1.10 — English release notes](docs/releases/0.1.10.en.md) · [Tamtoot 0.1.10 — что нового](docs/releases/0.1.10.ru.md)

[Tamtoot 0.1.9 — English release notes](docs/releases/0.1.9.en.md) · [Tamtoot 0.1.9 — что нового](docs/releases/0.1.9.ru.md)

[Tamtoot 0.1.8 — English release notes (in progress)](docs/releases/0.1.8.en.md) · [Tamtoot 0.1.8 — что нового (дополняется)](docs/releases/0.1.8.ru.md)

[Tamtoot 0.1.7 — English release notes (in progress)](docs/releases/0.1.7.en.md) · [Tamtoot 0.1.7 — что нового (дополняется)](docs/releases/0.1.7.ru.md)

[TamToot 0.1.6 — English release notes](docs/releases/0.1.6.en.md) · [TamToot 0.1.6 — изменения на русском](docs/releases/0.1.6.ru.md)

[TamToot 0.1.5 — English release notes](docs/releases/0.1.5.en.md) · [TamToot 0.1.5 — изменения на русском](docs/releases/0.1.5.ru.md)

[TamToot 0.1.4 — English release notes](docs/releases/0.1.4.en.md) · [TamToot 0.1.4 — изменения на русском](docs/releases/0.1.4.ru.md)

[TamToot 0.1.3 — English release notes](docs/releases/0.1.3.en.md) · [TamToot 0.1.3 — изменения на русском](docs/releases/0.1.3.ru.md)

[TamToot 0.1.2 — English release notes](docs/releases/0.1.2.en.md) · [TamToot 0.1.2 — изменения на русском](docs/releases/0.1.2.ru.md)

## Features

- A custom Canvas-based editor with syntax highlighting, selection, automatic indentation, bracket and quote pairing, language-aware comment toggling, code folding, undo/redo, search and replace, keyboard shortcuts, mouse selection, and touch input.
- Create project files and folders from the Solution **+** menu. Language packages provide file templates (C# classes/interfaces, Dart classes, Flutter widgets and other formats); filenames and extensions remain editable. [File template format](docs/file-templates.md).
- Multiple document tabs and recovery of unsaved documents between sessions.
- A project tree that expands directories **in place**. Opening a child folder keeps the project root and sibling folders visible. Directory contents load on demand.
- Subtle Explorer indicators, also aggregated onto parent folders:
  - `●` — unsaved editor changes;
  - `M` — changes relative to Git HEAD;
  - `?` — a new, untracked file;
  - `↑` — changes in commits not reachable from the locally known upstream.
- Git clone/fetch/pull/push and local repository operations through the existing pure-Dart Smart HTTP client.
- Versioned Dart, C#, Python, PHP, Kotlin, Java, HTML, JavaScript, TypeScript, XML, Razor, CSS, SCSS, Markdown and configuration language packages, plus declarative language package installation.
- Live Markdown preview and syntax-aware TypeScript folding.
- Angular project detection and a resizable interactive website preview beside the editor, using native system WebViews. [Preview setup and platform requirements](docs/angular-preview.md).
- Git file context actions, including **Add to .gitignore**; private saved credentials and a repository access test.
- Midnight Ink and Porcelain themes. The active theme is saved immediately as an **IDE-wide preference**, including when selected in **Tools → Settings**.
- A command registry, editable keybindings, font settings, and tab preferences.

Git status is cached for the open project. Opening the Git tab or returning to the app reuses that cache. Status refreshes on project open, after saved file changes or agent edits, after Git operations, and through the Git or Explorer refresh buttons. Changed paths are collected and updates are batched; unsaved editor changes appear without scanning the disk. There is no periodic status scan. Changes made outside Tamtoot require manual refresh. Git never fetches or pushes automatically. The upstream information reflects the last clone/fetch/push: if there is no upstream or the current Git provider cannot read its history, Explorer shows a status note instead of guessing.

## Run locally

The project is tested with **Flutter 3.44.0 / Dart 3.12.0**. Add your Flutter SDK's `bin` directory to `PATH`, then run:

```sh
flutter pub get
flutter run -d macos
# Or use Chrome / a connected Android device:
flutter run -d chrome
flutter devices
flutter run -d <device-id>
```

The project was verified with Flutter 3.44.0. The SDK may be installed anywhere;
add its `bin` directory to `PATH` instead of relying on a machine-specific path.

```sh
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --release
flutter build macos --debug
flutter build web
```

## Android CI artifacts on GitVerse

[Build Android APK](.gitverse/workflows/build-apk.yml) runs automatically on pushes to `master`, on `v*` tags, and manually through **CI/CD → Build Android APK → Run workflow**.

The workflow installs Java, Android SDK and the pinned Flutter SDK, runs formatting checks, static analysis and tests, builds a release-mode APK, and uploads it as a downloadable artifact. Open a completed run and download **tamtoot-apk** from its artifacts section. Artifacts are retained for **14 days**. CI/CD must be enabled in the repository settings.

The workflow **does not publish to app stores or create store releases**. The current Android release configuration uses a debug signing key, so these are test/preview artifacts. Before distributing through stores, configure a persistent release signing key and the store-specific versioning/package requirements; ephemeral CI debug keys are not suitable for maintaining installed release updates. No signing credentials are committed to this repository.

The existing Windows workflows remain available separately.

## Everyday use

- **File**: new/open/save/save as/save all, open a file from the device, create/open project, clone repository. Android uses the system document picker and keeps permission to save later edits back to the selected file.
- **Edit**: undo/redo, clipboard, find and replace.
- **View**: show/hide panels, switch theme, reset layout, command palette.
- **Tools → Settings**: theme, font, size, tabs, and keybindings.
- **Tools → Install language package**: install versioned `language.json`, `syntax.json`, and optional `snippets.json` without rebuilding the IDE. The bundled languages and their extensions are documented below instead of being enumerated in the application UI.

**File → New project…** creates an empty project folder and opens it. On Windows, Linux, and macOS, choose a parent folder on disk; cloning also creates a child folder there. On Android and iOS, new and cloned projects stay in the app’s `TamtootRepos` storage. New projects never overwrite an existing folder.

Drag panel dividers to resize. Click folders to expand or collapse them, and files to open them. Tap in the editor to position the cursor; double-click selects a complete word, and long-press and drag selects text on touch devices. Click the triangle beside a class or method line to collapse or expand its body. Ordinary touch dragging scrolls the document.

Output uses one selectable text surface, so several log lines can be copied at once. Each entry includes its local completion time. Use **Clear** in the Output header to remove the current log.

C#, Dart, Java, Kotlin, PHP and TypeScript show code-template suggestions alongside project symbols. Type a template prefix (for example, `prop`, `foreach`, `stateful` or `dispose`) and accept with Tab, Enter or a click. Templates keep the current indentation and also work without an open project. Suggestions are hidden in strings and comments.

Angular projects detected from root `angular.json` or an `@angular/core` dependency in root `package.json` also offer `ngcomponent`, `ngservice`, `ngsignal` and other framework templates in TypeScript, plus `ngif`, `ngfor` and bindings in HTML. Modern Angular APIs/control-flow templates require a compatible installed Angular version; individual API snippets describe required imports.

React projects detected from a `react` dependency in root `package.json` offer `rccomponent`, `rcstate`, `rceffect` and other JSX/hooks templates in JavaScript and TypeScript. Hook descriptions list required imports; imports are not added automatically. PHP provides class/script file templates and project member suggestions after `->`, `?->` and `::`.

Editor performance: folding regions and visible-line maps are reused until the document or folding state changes. A bounded cache reuses native text layouts while moving the cursor and scrolling. Syntax caches receive changed-line ranges; active-file completion reparses affected lines and stops when parser state converges. Structural or line-count changes can require rescanning the remaining suffix.

Use **Edit → Toggle comment** or the editor context menu to comment or uncomment selected lines. `Ctrl/⌘+/` runs the same action. Enter preserves indentation and increases it after a language block opener; typing an opening bracket or quote wraps selected text.

Common shortcuts: `Ctrl/⌘+S` saves, `Ctrl/⌘+Z` undoes, `Ctrl/⌘+Shift+Z` redoes, `Ctrl/⌘+F` finds, and `Ctrl/⌘+Shift+P` opens commands.

Programming ligatures are disabled in the editor and Git diff. Operators such
as `!=`, `==`, `=>`, `>=` and `<=` are always displayed as the characters stored
in the file instead of being merged into typographic symbols by the code font.

On startup, Tamtoot reopens the most recent project in history. If there is no project or its folder is unavailable, the project tree stays empty; no demo tabs are created. Existing user drafts are still recovered. Unmodified demo tabs from older installations are removed automatically, while edited drafts and real files are preserved.

Solution initially shows the current project tree. On desktop, use **File → Add folder to workspace…** to attach more folders to the same Solution; each root expands independently and an additional root can be removed with its close button. The first folder remains the primary project for Git, Flutter, Requests and `.tamtoot` settings. Agents can read and edit every attached folder: primary paths stay unchanged and additional folders use explicit `@folder/...` prefixes. The folder set is restored with the session. Open documents remain in the central editor tabs, and recent primary projects are available through **File → Open project…**. Hover the folder icon above the tree to see the primary repository name, branch and location.

The application saves session data after a 450 ms idle period and when it moves into the background. Theme changes are persisted immediately. Session recovery is separate from saving the actual file. Force-quitting during a pending write may lose the latest unsaved changes.

## Language highlighting

Use **Edit → Find in project** or **Ctrl+Shift+F** (**⌘Shift+F** on macOS) to search the open project. Results show file paths, line numbers and text previews; tap a result to open and select the occurrence. Search supports case matching and uses unsaved contents of open files. It skips dependency/build folders and `.tamtoot`, ignores binary or oversized text (over two million characters), and caps results at 500. Unreadable entries are counted as skipped. Search starts after a short typing delay and cancels when the query changes or the dialog closes. No additional dependencies are required.

Bundled language packages are versioned independently; their manifests record the package versions. File extensions are matched without case sensitivity:

| Language | Extensions | Highlighting |
| --- | --- | --- |
| HTML | `.html`, `.htm` | Tags, attributes, quoted values, entities, doctype, multiline comments and CDATA |
| JavaScript | `.js`, `.jsx`, `.mjs`, `.cjs` | Module/async keywords, built-ins, calls, operators, numeric literals including BigInt, strings, multiline templates and comments |
| Dart | `.dart` | Expanded keywords and built-in types, annotations, calls, hexadecimal/exponent numbers, raw/triple-quoted strings and nested block comments |
| Dockerfile | `Dockerfile`, `Dockerfile.*`, `Containerfile`, `Containerfile.*`, `.dockerfile` | Instructions, comments, variables, flags and quoted strings |
| YAML | `.yaml`, `.yml`, including Docker Compose and GitHub Actions files | Mapping keys, quoted strings, comments, numbers, booleans/null, anchors, aliases and document markers |
| JSON | `.json`, including `package.json` and application configuration | Property names, escaped strings, numbers, booleans/null and punctuation; object/array file templates |
| C | `.c`, `.i` | Preprocessor directives, types, keywords, functions, strings, characters, numbers and multiline comments |
| C++ / headers | `.cpp`, `.cc`, `.cxx`, `.c++`, `.C`, `.ii`, `.I`, `.h`, `.hpp`, `.hh`, `.hxx`, `.h++`, `.ipp`, `.tpp`, `.inl` | C-compatible highlighting, modern C++ keywords, templates and multiline raw strings |
| Intel assembly | `.asm`, `.inc` | NASM/MASM-style labels, directives, instruction positions, x86/x64 and SIMD registers, immediates and semicolon comments |
| GNU assembly | `.s`, `.S` | AT&T register/immediate prefixes, directives and hash comments |
| ARM assembly | `.arm`, `.armasm`, `*.arm.s` / `*.arm.S` | ARM registers, immediate operands, labels, directives and `@` comments |
| AArch64 assembly | `.aarch64`, `.arm64`, `*.aarch64.s` / `*.arm64.s` (also `.S`) | AArch64/SIMD/SVE register names, immediate operands, labels, directives and `//` comments |

[C, C++ and assembly dialects: editing support and limitations](docs/c-cpp-assembly.md).

[Unity projects: C# templates, ShaderLab/HLSL, and asset formats](docs/unity-projects.md).
| C# | `.cs` | Contextual keywords, attributes, directives, escaped identifiers, numeric suffixes, verbatim/interpolated/raw strings and block comments |
| TypeScript | `.ts`, `.tsx`, `.mts`, `.cts` | Types, generics, properties, decorators and template interpolation |
| PHP | `.php`, `.phtml`, `.php8` | Tags, variables, types, attributes, methods, properties, strings and comments |
| Python | `.py`, `.pyw`, `.pyi` | Keywords, built-in types, decorators, calls, numbers, prefixed/triple-quoted strings and line comments |
| Kotlin | `.kt`, `.kts` | Keywords, built-in types, annotations, escaped identifiers, calls, raw strings and nested block comments |
| Java | `.java` | Keywords, primitive types, annotations, calls, numeric suffixes, text blocks and block comments |

Multiline states remain correct when scrolling into the middle of a document. Editing a preceding delimiter invalidates the cached suffix. Existing single-line regex language packages remain supported.

Python, Kotlin and Java also provide templates in **New file…**: Python modules/classes, Kotlin classes/main functions/scripts, and Java classes/main classes/interfaces. Their support covers editing and syntax coloring; dedicated execution, debugging and semantic completion are not included.

This is syntax coloring, not semantic analysis. Selected language packages distinguish string interpolation; JavaScript regular-expression detection remains heuristic. Full embedded-language/JSX parsing, compiler diagnostics and code execution are not supplied by these packages. Code templates appear in the editor suggestion list and support indentation and Undo.

Project naming rules are available in **Settings → Project naming**. Eight programming languages have editable presets for types, methods, variables, properties and constants. Recognized nonconforming declarations get green advisory underlines; rules can be disabled per kind or for the project, and each project keeps its own local profile. No identifiers are renamed automatically. [Naming rules, presets and limitations](docs/naming-conventions.md).

For Dart, C#, Java, Kotlin, PHP, TypeScript and JavaScript files, typing an identifier or `.` after a variable opens lightweight project-aware suggestions. The list includes local variables, parameters, methods, fields, properties and constants. Each item shows its signature or type and the nearest preceding line or block comment, so API documentation remains visible while writing code. Tamtoot prioritizes members whose declaring type matches a local variable declaration or constructor expression. This index is lexical rather than a full compiler or LSP, so scope and type inference are intentionally limited.

Press **Ctrl+Space** to request suggestions explicitly. Dart calls offer named argument hints from indexed function signatures: `greet(ti` can insert `title: `. Already supplied arguments are omitted. Files importing `package:flutter/...` also get argument hints for 14 common widget constructors (including Container, Text, Row/Column, Scaffold and FutureBuilder), even without an open project. Required parameters and types are shown in the popup. These are a curated subset, not SDK analysis; project hints currently depend on the signatures recognized by the lexical index. Dart indexing supports multiline function signatures, default and named constructors, generic types and callback parameters; choosing a function before an existing `(` preserves the parentheses. Additional Dart templates include `constructor`, `copyWith`, `toJson`, `fromJson`, `futureBuilder`, `layoutBuilder` and `setState`. Templates use example names that need adapting; imports are not inserted automatically.

For Flutter layout edits, select a complete widget constructor expression and use **Edit**, the editor context menu or the command palette: **Wrap with Padding / Center / Expanded / Column / Row**. **Remove widget wrapper** extracts a constructor child from common single-child wrappers, or from a Row/Column containing one child. Removing a wrapper also removes its layout properties. Expanded needs a suitable Flex parent. Transformations preserve multiline string contents, indentation and trailing commas, with one Undo step. Partial selections, variable children and multiple children cannot be unwrapped.

Flutter argument values are suggested after `name:`: alignments, EdgeInsets, colors, overflow, clipping, text direction, flex fit and booleans. Type a full prefix (`Colors.blu`) or a member prefix (`center`) and accept with Tab/Enter; the entire prefix is replaced. Empty value positions also support Ctrl+Space. The new layout actions and value hints require an unrestricted, unprefixed `material.dart`, `widgets.dart` or `cupertino.dart` import; Colors requires material.dart. Imports are not added automatically and values come from a curated API subset.

Press `Tab` or `Enter` to accept the highlighted completion. `Escape` closes the list and the arrow keys change the selected item.

The project index runs asynchronously and reparses only files whose SHA-1 content hash changed. Its local cache is stored in `.tamtoot/cache/completions-v2.json` and ignored by Git. Tamtoot checks for changes at most once every ten seconds when completion is requested, while the current unsaved document is indexed directly in memory without content hashing. Dependency and generated directories (`node_modules`, `build`, `.dart_tool`, `.git`, `obj`) are excluded from indexing. File enumeration still traverses the project, and eligible source files are read during a refresh to compare hashes; this is not a filesystem watcher.

## Commit and push from the IDE

Open a cloned project and select the **Git** tab beside **Solution** in the sidebar. The same controls are available through **Git → Commit and push…** and the command palette.

1. Use the checkboxes to select the files to include, including additions or deletions. Selected unsaved editor changes are saved before committing. Files not selected remain outside the commit.
2. Enter a commit message and click **Commit**. The main panel stays focused on changed files and their diffs.
3. Open the gear menu to configure the remote URL, author name, author email, HTTPS username and access token. The identity and remote are stored in the repository Git configuration. Credentials stay in memory while this Git view is open and are never written to settings or repository files.
4. Use the compact Pull, Push and Sync buttons at the top. The history button refreshes refs over Smart HTTP and combines local and remote commits. It shows commit titles, full messages, hashes, authors, email addresses, committers and dates. Open a commit to see added, modified and deleted files; open a file to inspect its before/after text diff.

Use **Pull** to fetch the current branch from `origin`. Pull requires a clean working tree and no unsaved project editors, so it cannot overwrite local work. It fast-forwards when possible. For divergent histories it performs a three-way merge and creates a merge commit when local and remote changes do not conflict. If both sides changed the same path, it leaves the working files untouched and reports every conflicting path. Open files and Solution refresh after a successful pull. Progress and results are written to Output.

The Git panel provides separate directional actions: **Pull changes** uses a download icon, **Push commits** uses an upload icon, and **Sync** uses a bidirectional icon. Sync performs the same safe pull first and pushes local commits only after pull succeeds.

Push and Sync require an HTTPS access token with repository write permission.
New projects without Git can use **Push first commit** on the Git tab: it initializes a local repository if needed, attaches an empty GitHub HTTPS remote, creates the first commit when missing, and pushes it. Creating a repository via the GitHub API is optional.
Git settings save the username and token in local application preferences for
that remote URL; credentials are never written into the remote URL, project,
`.git/config`, or commits. A missing token opens Git settings before Push, while
HTTP 401 and 403 responses are reported as authentication or permission errors.

Commit and push are separate operations: a failed push leaves the local commit available for retry. The Git view shows progress and errors; Explorer indicators refresh after successful operations. Push verifies the remote's unpack/ref status, refuses non-fast-forward updates and sets the current branch's upstream after success. No new dependencies or system Git executable are required by the application.

File selection is whole-file staging for one commit, not a persistent staging UI. The client reads standard Git v2/v3 indexes and packed object databases produced by Git for Windows and macOS Git, and writes a portable v2 index. Existing staging from another client is never overwritten. Automatic merge covers non-conflicting whole-file changes; an interactive conflict editor is not implemented. Index v4, split/sparse indexes, detached HEAD commits, symlink/submodule edits, hooks and signing are not supported. Repository `.gitignore` files and `.git/info/exclude` filter untracked files; native desktop traversal prunes ignored directories before reading them. Global `core.excludesFile` is not applied. Private `.tamtoot` metadata is excluded; shared HTTP requests and their project environment are visible to Git. Web push additionally depends on the remote host allowing browser requests (CORS).

## Compare and discard changes

Click a filename in the Git changes list to compare **HEAD → current content**, including unsaved editor changes. Added and removed lines have separate colors and line numbers. Right-click a file in Solution or Git (long-press on touch devices) for **Compare with HEAD** and **Discard changes…**.

Discard requires confirmation. It restores a tracked file to its last committed contents, including deleted files, and reloads its open editor. For an untracked file, the confirmation explicitly offers deletion. Cancel preserves everything. A stale review, changed HEAD or existing external staging prevents restoration.

Text comparison supports UTF-8 files up to a combined 2 MiB preview limit. Binary files show an explanatory message; large changed text spans use a bounded replacement view. Line endings are normalized only for display; restoration uses the original committed bytes.

## HTTP Requests

Open **Requests** beside Solution and Git, or choose **Tools → HTTP Requests…**. Requests can be organized in nested folders, edited, renamed, moved, deleted and run individually or as a selected batch. Empty folders contain a `.keep` marker, so they appear immediately and can be committed. Right-click or long-press a request to duplicate it beside the original. Batch execution can run sequentially or in parallel with a maximum of five concurrent requests, with an optional stop-on-error mode.

Each run writes its local completion time, status and duration to Output. A result row shows a short preview; open it for a large selectable response viewer with separate Body and Headers tabs. JSON bodies are formatted automatically, while HTML and other text remain available without truncating the detailed view.

Requests support GET, POST, PUT, PATCH, DELETE, HEAD and OPTIONS; query parameters and headers can be enabled independently. Bodies support JSON, text and URL-encoded forms. Project authorization can be inherited, disabled or overridden with a bearer token. `{{variable}}` placeholders are resolved in URLs, query parameters, headers, bodies and tokens. Runtime values override local secrets, which override shared project variables.

Project request files live under `.tamtoot/requests/**` and shared variables live in `.tamtoot/environment.json`. These files appear in Tamtoot's Git view so a team can commit and exchange them with the rest of the project. Secrets belong in `.tamtoot/environment.local.json`; this file is excluded from Tamtoot Git operations and from the repository `.gitignore`. If a literal project or request bearer token is entered, Tamtoot moves it into the local environment and stores only a `{{variable}}` reference in the shared file.

Request documentation is ordinary Markdown beside its request. Use **New Documentation** to create it or **Attach Markdown** to link an existing neighboring `.md` file. Request and environment files use version 1 JSON and reject unsupported versions or paths outside their project folders.

## Signed Android App Bundle

The manual GitHub workflow [Build signed Android AAB](.github/workflows/build-android-aab.yml) creates a release App Bundle without committing signing credentials. Configure the four repository secrets described in [the Russian Android release guide](docs/ru/android-release.md), run the workflow from **Actions**, and download the `tamtoot-android-aab` artifact. A local key created for publishing must be backed up securely; losing it can prevent future updates of the installed application.

The separate [Build and upload AAB to RuStore](.github/workflows/upload-rustore.yml) workflow builds the same signed bundle, creates a RuStore draft through the official API, uploads the AAB, and can optionally submit it for moderation. Its RuStore key ID, private key and developer email are read only from GitHub Secrets.

## Model profiles and prompts

Open a project, then go to **Tools → Settings → Model profiles and prompts**.
Create a profile with a display name and model name. Each profile has an editable
system prompt, user prompt template and optional JSON object of
API parameters. **Reset prompts** restores the built-in templates; **Save profile**
persists edits. Profiles can be selected, edited and deleted independently.

For a new profile, choose **Ollama**, **LM Studio**, **LocalAI**, **OpenAI** or
**Anthropic** from **Model server**. Tamtoot fills in the provider, API format and
standard endpoint automatically; the profile ID is generated from its display
name. URLs and provider details remain available under **Advanced connection
settings** for custom servers. **Check connection** verifies that the API is
reachable and compatible, loads its model list when supported, and confirms
whether the selected model is available. This check does not send a prompt.
Custom compatible profiles accept a base URL, a `/v1/models` discovery URL or a
full request endpoint and normalize it to the selected API format.

- Profiles: `.tamtoot/agents/models/<profile-id>.json` (schema version 1).
- Shared instructions: `.tamtoot/agents/instructions.md`, saved separately and
  appended to every profile's system prompt.
- Template variables: `{{task}}`, `{{file_path}}`, `{{file}}`, `{{selection}}`.
  Preview uses the task entered in the dialog and the active editor, including
  unsaved content. Substitution happens once; file contents are not reinterpreted
  as templates.

**Preview prompts** displays the resolved request locally. **Run model…** sends it
through OpenAI Responses, OpenAI-compatible Chat Completions, Anthropic Messages,
or Ollama Chat. The API key is entered in the run window, stays in memory only,
and is cleared when the request finishes. Error messages redact the supplied key.
Common credential and request-structure parameter names are rejected in profiles.

For Ollama, press **Detect Ollama**. Tamtoot queries `/api/tags`, offers the models
reported by the server, reads context metadata from `/api/show`, and uses native
streaming `/api/chat`. The default address is `http://localhost:11434`; HTTP is
also accepted for private-network addresses, while public endpoints require HTTPS.

The profiles belong to the open workspace and are reloaded from disk when the
editor opens. External changes are detected before saving or deleting. The Git UI
excludes these agent settings, so they remain local when committing through
Tamtoot. Existing browser folder stores support profile files;
actual browser permission behavior requires a writable folder grant.

## .NET run and project detection (desktop)

On Windows, Linux and macOS, **Tools → Settings → .NET SDK** accepts the absolute `dotnet` executable or installation folder. Leave it empty to search environment variables, PATH and standard installation folders. **Test .NET** lists installed SDKs without building a project.

The launch toolbar detects Flutter (`pubspec.yaml` with a Flutter SDK dependency) and C# / .NET (`.csproj`) projects, displays their type and path, and lets you select a target when several are found. Unknown types are explicitly labelled. **Run** starts the selected runnable project; **Run → Run .NET** allows a manual attempt when the executable type cannot be inferred. **Watch .NET** uses SDK hot reload and **Stop .NET** stops the process; logs appear in Output. Dirty documents are saved before launch.

.NET commands use the installed SDK without an editor plugin. Debug configuration does not attach a debugger: C# breakpoints, stepping and variable inspection require a separate debug adapter, which is not bundled or automatically installed. These controls are desktop only. [Detailed .NET setup and limitations in Russian](docs/ru/dotnet-run.md).

## Flutter run and debug (desktop)

On Windows, Linux and macOS, **Tools → Settings → Flutter SDK** accepts the absolute SDK folder path. **Test Flutter** runs `flutter --version --machine`, displays SDK versions and discovers devices with `flutter devices --machine`. It verifies CLI communication, not the complete build toolchain. The **Device** dropdown shows friendly device names; **Refresh** discovers connected devices and running emulators. IDs are saved internally. Settings are saved for the user; the default entry point is `lib/main.dart` and the default target is the current desktop. Initialize a Windows SDK with `flutter --version` once before using it here.

Open a local Flutter project containing `pubspec.yaml`. The toolbar and **Run** menu provide Run, Debug, Stop, Hot reload and Hot restart. Modified documents are saved first; cancelling a save cancels the launch/update. **View → Debug** provides Pause, Continue, Step over/into/out, call stacks and variables. Use **Run → Toggle breakpoint at cursor** in a saved `.dart` file to add/remove a breakpoint. Breakpoints currently last for the window session. Build output and application logs appear in Output.

Tamtoot uses `flutter debug-adapter` from your SDK; no editor plugin is needed. Controls are hidden on Android, iOS and Web. Native platform build dependencies are still required. **Desktop macOS builds disable App Sandbox to run the selected external SDK and its build tools with normal user permissions. Restart the rebuilt app after entitlement changes. This configuration is for distribution outside the Mac App Store.** Native code debugging, attach, conditional breakpoints, watches and Flutter Inspector are not included.

[Detailed setup and usage in Russian](docs/ru/flutter-run-and-debug.md). Protocol reference: [Flutter DAP](https://github.com/flutter/flutter/blob/main/packages/flutter_tools/lib/src/debug_adapters/README.md).

## Agent, YOLO and headless mode

Open **Tools → Agent…**, choose a saved model profile, enter a task and run it.
The agent has bounded tools to list/read/write project files and call connected
MCP tools. Tamtoot targets mobile devices, so every agent request explicitly
forbids attempts to run tests, builds, interpreters, debuggers, shells or other
executables. File writes require one-time approval in normal mode.

**Enhance privacy** in the Agent panel is an optional, remembered setting. Its
first request contains the task and the built-in agent protocol, without the
automatic file index, custom/project instructions, retained project memory or
compiler-error file excerpts. The agent discovers relevant locations through
small listings/search results and reads one excerpt at a time, up to 40 lines
and 2000 characters. Search results contain locations rather than source text.
Literal URL authorities (including credentials), recognizable domain names,
IPv4 addresses and bracketed IPv6 addresses are replaced with run-local aliases
before model requests, including recovery requests and text attachments. Aliases
are restored locally in tool actions so edits preserve actual addresses.
Private runs do not update project memory. Hooks and MCP are disabled; image,
PDF and other binary attachments are rejected before sending.

This reduces disclosure rather than providing complete anonymization: requested
code/text excerpts still reach the selected provider, filename-like dotted names
are excluded from bare-domain detection, and other secrets or obfuscated hosts
are not covered. The provider endpoint and API authentication still work normally.

The visible conversation is restored per project from
`.tamtoot/agents/chat_history.json`; clearing the chat also removes that local
file. The paperclip accepts any file type. On desktop and supported tablet
drag-and-drop surfaces, files can also be dragged into the visible Agent tab. A
task can contain up to four files, 8 MiB each and 12 MiB in total; support for
binary content still depends on the selected model API.

Context is loaded incrementally to limit token use. Attachments are sent only on
the analysis request, a compact project index is supplied once, and the model
uses path/text search plus ranged file reads to choose relevant code. Listings
and search results remain in a bounded investigation history, while up to eight
recent file excerpts remain available across model requests. Small changes use
exact fragment replacement so the model does not need to rewrite a large file.
When the combined prompt grows, Tamtoot compacts old tool messages, searches and
source excerpts locally. Recent exact excerpts stay available for safe edits;
older context becomes a short navigation summary. Compaction requires no extra
model call and therefore consumes no additional API tokens.

**YOLO Mode** auto-approves these actions after a visible first-use warning and a
clean-Git check. It has a 600-second default timeout, a configurable consecutive
mistake limit, an iteration limit, a live log and a **Stop** button. The agent
verifies edits by reading changed files and reports that runtime checks were not
executed in the mobile IDE.

For scripts and CI:

```sh
TAMTOOT_API_KEY=... dart run bin/ide_agent.dart -y --profile local-code "fix the tests"
cat README.md | dart run bin/ide_agent.dart --json "summarize"
```

The CLI reads profiles from the current repository, supports `--timeout` and
`--max-consecutive-mistakes`, emits line-delimited JSON with `--json`, accepts
piped input, handles Ctrl+C, and returns a nonzero status on failure. Compile
`bin/ide_agent.dart` with `dart compile exe` to install it as `ide-agent`.

## Hooks, MCP and Kanban

Executable project hooks live at `.tamtoot/hooks/<HookType>` and receive JSON on
stdin. Supported lifecycle names are `TaskStart`, `UserPromptSubmit`,
`PreToolUse`, `PostToolUse`, and `TaskCancel`. A JSON response may set `cancel`, `errorMessage`,
and `contextModification`. Hooks have a 10-second timeout and their state appears
in the Agent log.

Configure MCP under **Tools → Settings → MCP servers**. The project file
is `.tamtoot/mcp.json`; both STDIO servers and Streamable HTTP/SSE servers are
supported. The editor can test connections and list tools, and Agent can call
them with the same normal/YOLO approval rules. Header values are stored verbatim,
so do not commit long-lived secrets.

**Tools → Agent Kanban…** stores cards in `.tamtoot/agents/kanban.json` with Todo,
In Progress, Review and Done states. Cards can express dependencies. Starting a
ready desktop card creates an isolated `tamtoot/<card-id>` Git worktree under
`.tamtoot/worktrees/`; Tamtoot adds its metadata folder to the repository's local
Git exclude file.

## Current limitations

This is an actively developed foundation, not a production compiler/debugger environment. Full LSP integration, PTY terminals, native code debugging, executable third-party extension hosting, advanced docking/drag-and-drop, and independent split editor groups are still future work. Placeholder panels identify unavailable providers explicitly.

The editor virtualizes visible lines with overscan. Storage currently uses an indexed string with O(n) edits. IME and session persistence still transfer the full document. Syntax highlighting is lexical, with cached continuation states for multiline comments and strings. Folding, diagnostics, snippets and multiple cursors have extension/model boundaries, while their complete UI is not implemented.

Platform file access differs: desktop supports local files/folders; Android uses system document selection and SAF export; Web file/folder capabilities depend on browser support and permission; the iOS export provider remains incomplete. macOS may require reopening a sandbox-protected folder after restart because security-scoped bookmarks are not implemented.

The existing Git client has limitations around advanced staging, ignore rules, shallow histories and linked or bare repository layouts. Unsupported Git reads are reported in Explorer; ordinary file browsing remains available. Kanban currently creates and tracks worktrees, but automated dependency scheduling, inline diff review, auto-commit/PR and persistent multi-agent teams remain future work.

## Architecture and documentation

The editor, command system, layout model, schemas and language definitions are independent of Flutter widgets and Riverpod. Riverpod connects application state to the UI. Platform access is behind providers; plugins do not receive internal state providers.

- [Original specification](docs/specification.md)
- [Requirements matrix](docs/requirements.md)
- [Architecture](docs/architecture.md)
- [Versioned formats](docs/schemas.md)
- [Models, Agent, hooks, MCP and Kanban](docs/agents.md)
- [Public extension API](docs/extension-api.md)
- [Foundation verification](docs/verification.md)
- [Russian documentation](docs/ru/README.md)

Some development documentation is currently in Russian.

## License and authorship

Tamtoot is free and open under the [MIT License](LICENSE).

**Use it however you like** — copy, modify, study, ship, and fork. Original
authorship belongs to **Latin Nikolay**.

See also [CONTRIBUTING](CONTRIBUTING.md), [CODE_OF_CONDUCT](CODE_OF_CONDUCT.md),
and [SECURITY](SECURITY.md).

## Third-party notices

JetBrains Mono is bundled under the [SIL Open Font License](assets/fonts/OFL.txt), from the official JetBrains/JetBrainsMono repository. UI icons are Material Icons supplied with Flutter. Microsoft branding and assets are not used.
