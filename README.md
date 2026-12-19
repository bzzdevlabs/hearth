# Hearth

A native macOS app for agentic work with local models: chat sessions that use tools, show widgets,
drive a built-in browser, delegate to subagents, and manage the models they run on.

Hearth is written in SwiftUI with no third-party dependencies. Models run in two local servers
that the app starts and stops by itself: [Ollama](https://ollama.com), and
[oMLX](https://github.com/jundot/omlx) for MLX models (its data stays in `~/.hearth`, apart from
any oMLX you run yourself). One more OpenAI-compatible server (LM Studio, llama.cpp) can be added
in Settings.

## What it does

- **Several sessions at once**, each with its own model, reasoning effort, working folder, tool
  selection and permission mode. Titles are written automatically. The list sorts by last
  activity, creation date or title.
- **Projects**: name a folder once with its model, reasoning effort, permissions, tools and standing
  instructions, then start sessions in it with one click from the sidebar. The instructions go at
  the end of the system prompt, so the model server's cache of its start is shared by every project.
- **Memory**: the model saves lasting facts (your preferences, or facts about one project) as Markdown files you can
  read and edit, and sees a short list of them at the end of its prompt; it reads one in full when it needs it.
  Global and per-project, off with one switch in Settings.
- **Tools**: read, write and edit files, search, run shell commands, web search and fetch, a
  per-session browser (navigate, read, click, type, screenshot), HTML widgets, a task list, and
  subagents that work in their own context.
- **Permissions**: read-only, ask, accept edits or autonomous, per session and per model, with
  per-tool rules. Every call is rated by what it can do to the machine (read, write, execute,
  network, browser). The approval prompt always shows the real command, never only its description.
- **Models**: a catalog with measured figures, download with progress (Ollama library, or
  Hugging Face for MLX models), delete, unload, a memory indicator that reports what is left for
  other apps, and per-model context and effort defaults. Models get readable names ("Inkling 2 Mini · 3-bit")
  that you can rename; the raw id stays in the details and in tooltips. The default model and the helper model
  can stay loaded together so neither is reloaded in the middle of a task.
- **MLX models tuned for the machine**: Hearth sets the server options that were measured fastest for a model
  (for Qwen4: its 13 GB lookup table left on disk, two drafted tokens per step), asks before a model may run the
  tokenizer code it ships, and lets you choose how much memory the server leaves to other apps.
- **Mistral models, if you want them**: with a Mistral API key, Mistral's cloud models (tools, reasoning, vision)
  appear in the model menus marked "cloud". Nothing changes for local models, and none of Mistral's is ever chosen
  for you; offline mode switches them off.
- **Works offline**: with *Offline mode* on (Settings), nothing leaves the Mac: the web tools are removed, downloads
  and the update check are off, the model is told there is no network, and the model server is started so that it
  contacts nothing. Checked by running Hearth and its server in a sandbox that blocks every non-local connection.
- **Playbooks**: short written procedures (debugging, Go, Rust, C and assembly, web, Python, design, brainstorming,
  presentations, data, writing) in `~/.hearth/playbooks`, yours to edit or extend. Hearth hands the model the ones
  that fit the folder and the request; the model can read the others.
- **Checks the work before finishing**: when the model says it is done after changing files, Hearth runs the
  folder's build and tests (Go, Rust, TypeScript, Python, make) and hands back any failure, twice at most.
- **One copy of a model for every account**: when `/Users/Shared/Hearth/models` exists, Hearth serves the MLX
  models in it instead of the account's own folder. The account that owns the folder downloads and removes
  models; the others use them.
- **Reasoning under control**: each effort level is a budget of reasoning tokens enforced by the MLX server
  (off 64, low 500, medium 2,000, high 8,000). Some local models ignore the level itself: Inkling 2 Mini planned
  for six minutes before writing at "low" and at "none" alike; with a budget it acts.
- **Always shows what is happening**: reading the conversation, reasoning, writing, or writing the next step,
  with the elapsed time and an estimate of tokens and speed.
- **Guards for small models**: a turn that only reasons without end is cut and asked to act; after several
  turns of commands with no file changed the model is asked to stop probing and name the cause.
- **Context management**: old tool results are trimmed and the conversation is summarised before
  the context fills up.
- **Plugins**: marketplaces and plugins made for Claude Code install from the command line; their skills, slash
  commands and local MCP servers are used, and Settings shows what is installed.
- **Web digests**: when a small helper model is set, it reads fetched pages and the top search
  results in a throwaway context and hands the session's model a short answer with sources. One
  `web_search` call with a question replaces a search plus several page reads.
- **Transcript**: the tool calls of a turn fold into one line ("Ran 2 commands, wrote 2 files"),
  reasoning into one expandable line, and written files appear as chips. The agent's to-do list
  sits just above the prompt. The **+** button (or a drag from Finder) attaches files and folders.
- **Side pane** with four tabs, resized by dragging its edge:
  - *Files*: the session's working folder as a tree, with `+`/`−` line counts against the last git
    commit; a file opens as a rendered preview (Markdown, HTML, images) or as source with syntax
    colours and change marks in the gutter.
  - *Browser*: the session's own browser.
  - *Tasks*: everything the agent ran (commands, file operations, web lookups, subagents) with its
    input and full output.
  - *Environment*: context use, working folder and git branch, model and permissions, connectors
    (tool groups, switchable), model servers and the memory the loaded models take.
- **Account and remote control**: sign in with a passkey ([Pocket ID](https://pocket-id.org), on a server of your
  own) and follow or steer sessions from a phone or another computer: the transcript as it is written, send a
  message, stop a run, answer permission prompts, start a session. The Mac opens no port: it keeps one outbound
  connection to a small relay (Cloudflare Workers, free plan) that passes messages it cannot read, because they are
  encrypted end to end between a browser you paired and the Mac. Off until you switch it on, and never active in
  offline mode.
- **Updates**: Hearth looks for a newer GitHub release once a day and asks before installing it. An
  approved update is downloaded, checked against the release's SHA-256 checksum, installed in
  place of the running copy, and the app reopens. *Hearth → Check for Updates…* does it on demand.

## How to use the main features

In the commands below, `Hearth` is the program inside the app:

```bash
alias Hearth=/Applications/Hearth.app/Contents/MacOS/Hearth
```

### Projects

A project is a named place to start sessions in: a folder, a model, reasoning effort, permission mode, tools and
standing instructions. Create one from the sort menu of the sidebar (*New project…*) or in Settings → Projects; the
"+" beside a project in the sidebar starts a session there, and ⌘N starts one in the project of the session you are in.

```bash
Hearth --project "My project" --prompt "Summarise the open TODOs"   # scripted session in a project
```

### Memory

The model keeps lasting facts with three tools: `remember`, `recall` and `forget`. A memory is global (your
preferences) or belongs to one project. Say "remember that…" or let the model decide; read, edit, add and delete
them in Settings → Memory, where one switch turns the feature off. Each memory is a Markdown file:

```
~/Library/Application Support/Hearth/memory/global/<name>.md
~/Library/Application Support/Hearth/memory/projects/<project id>/<name>.md
```

### Model names

Models are shown by a readable name (`Inkling-2-Mini-oQ3e-mtp` reads "Inkling 2 Mini · 3-bit"); the technical id
stays in a tooltip and in the Models window, where a right click renames a model.

```bash
Hearth --model-name mlx://Inkling-2-Mini-oQ3e-mtp    # prints: Inkling 2 Mini · 3-bit
```

### Helper model: session titles and web pages

A small second model names sessions and reads web pages for the main one (`web_fetch`, `web_search`), so the main
model receives a short answer instead of a whole page. The default is Gemma 4 E2B on the built-in MLX server: 4 GB
in memory, titles in half a second, a 10,000-token page in under ten seconds. Hearth picks it by itself once it is
installed (Models window, *Small & fast*), or:

```bash
Hearth --pull mlx://gemma-4-E2B-it-oQ4e-mtp
```

Choose another one, or none, in Settings. With offline mode on, the web tools are off and the helper only
names sessions.

### One copy of the models for every account

```bash
mkdir -p /Users/Shared/Hearth/models
mv ~/.hearth/models/* /Users/Shared/Hearth/models/
chmod -R go+rX,go-w /Users/Shared/Hearth
```

From then on every account's Hearth serves that folder. The account that owns it downloads and removes models; the
others use them.

A new account starts from `/Users/Shared/Hearth/defaults.json` when that file exists: the same format as an
account's own `settings.json`, with only the values every account should begin with, for example:

```json
{ "offline": true, "mlxMemoryGuard": "aggressive", "defaultModel": "mlx://Inkling-2-Mini-oQ3e-mtp" }
```

It is read once, on the account's first launch; the server key, tool rules and working folder are never taken from it.
Each account runs its own model server, one at a time: with Hearth open in two accounts, the second one says so and
asks to quit the first.

### Account and remote control

What runs where, and how to host it without paying anything, is in [deploy/README.md](deploy/README.md): Pocket ID
for sign-in, and the relay with the web UI ([relay/](relay/README.md)). Once both exist:

1. Settings → Account: enter the relay's address, press **Sign In…**. The browser opens; sign in with your passkey
   and confirm the code Hearth shows. The Mac is now linked to your account.
2. Switch **Allow remote control** on.
3. **Pair a Browser…** shows a QR code and a link, good once, for ten minutes. Scan it with the phone (or open the
   link on another computer), signed in to the same account. From then on that browser opens the relay's address
   and sees your sessions.

A paired browser can read sessions, send messages, stop a run, answer permission prompts and start a session. It
cannot change a session's permission mode, tools, model or folder, delete anything, or reach settings. Two things
are needed to get in: your passkey, checked by the relay, and the key made by pairing, checked by the Mac; the relay
and the identity provider cannot read or forge what is exchanged. Paired browsers are listed in Settings → Account
and can be revoked one by one; signing out forgets them all. Everything a remote browser does is written to
`remote.log` in Hearth's support folder. The protocol and the threats it was designed against are in
[docs/remote-control.md](docs/remote-control.md).

### Mistral models (cloud)

Create a key at [console.mistral.ai](https://console.mistral.ai) (API requests need pay-as-you-go credit or a paid
plan), then paste it in Settings → General → Mistral and press *Check*: Hearth says how many models the key can use.
The key is kept in the macOS Keychain, not in `settings.json`; *Remove* deletes it. Because the app is signed ad hoc,
macOS may ask again after an update whether Hearth may read it.

Mistral's chat models then appear in the model menus and in the Models window under "Mistral", marked "cloud", with
their real context length. A session on one of them sends its conversation, the files the model reads and the results
of its tools to Mistral's servers; Hearth says so under the prompt and once in the transcript. The helper model and
subagents use Mistral only if you choose a Mistral model for them in Settings. With offline mode on, Mistral models are
not offered, a session on one cannot send, and no request at all goes to Mistral.

```bash
MISTRAL_API_KEY=... Hearth --model mistral://mistral-large-latest --prompt "Summarise README.md"   # scripted, key not stored
```

`scripts/mistral-mock/server.mjs` imitates the API for tests (`--mistral-url http://127.0.0.1:<port>`, key `test`).

### Plugins and marketplaces

Hearth reads the marketplaces and plugins made for Claude Code. They are added from the command line and shown in
Settings → Plugins.

```bash
Hearth plugin marketplace add <folder | owner/repo | git URL>
Hearth plugin marketplace list
Hearth plugin marketplace update [name]
Hearth plugin marketplace remove <name>

Hearth plugin list --available            # what the marketplaces offer
Hearth plugin install <name>@<marketplace>   # shows what it contains and asks; -y to skip the question
Hearth plugin list [--json]
Hearth plugin disable <name>              # and: enable, uninstall
Hearth plugin mcp test [server]           # starts the plugin's MCP servers and lists their tools
```

What Hearth uses from a plugin:

| Part | Use |
|---|---|
| Skills (`skills/<name>/SKILL.md`) | listed to the model, which reads one with `read_skill` when it applies |
| Commands (`commands/*.md`) | typed as `/<plugin>:<command> arguments` (or `/<command>` when the name is unique) |
| MCP servers (`.mcp.json`, local stdio) | started on first use; their tools appear as `mcp__<server>__<tool>` and ask before running, like a shell command |
| MCP servers over HTTP, agents, hooks | shown in Settings, not used yet |

Plugin sources of type `npm`, `archive` and `command` are refused. Installing a plugin means trusting its author:
an MCP server is a program that runs on the Mac with your rights, and the install step prints its exact command line
first. Cloning a marketplace from GitHub needs the network; a folder works offline.

## Requirements

- macOS 14 or later on Apple Silicon
- Ollama (`brew install ollama`) and, for MLX models, oMLX: the [oMLX app](https://github.com/jundot/omlx/releases)
  in Applications (Hearth runs the server inside it; that build has the native kernels, which read prompts
  about a third faster), or `brew install jundot/omlx/omlx`
- Swift toolchain: Xcode, or the Command Line Tools alone

## Build and run

```bash
./scripts/build.sh
open build/Hearth.app
```

`scripts/typecheck.sh` checks the sources without producing a binary. With the Command Line Tools
alone the build uses the macOS 26 SDK (set `HEARTH_SDK` to choose another one).

## Releases

Pushing a version tag builds the app on GitHub's latest macOS runner and publishes
`Hearth-<version>-<arch>.dmg` and `Hearth-<version>-<arch>.pkg` (for example
`Hearth-0.1.0-arm64.dmg`) with their checksums in a GitHub release:

```bash
git tag v0.1.0 && git push origin v0.1.0
```

Nothing else triggers the pipeline. The same packages can be made locally with
`scripts/build.sh` followed by `scripts/package.sh`. The app is signed ad hoc, not with a Developer
ID, and is not notarised: on first launch macOS asks for confirmation in System Settings → Privacy
& Security.

## Choosing a model

`scripts/bench.py` runs 14 tool-use tasks plus speed and memory measurements against any installed
model (`--api openai` for an OpenAI-compatible server). `scripts/realtask/` runs one common
real-life task through the app itself — building a secured file-exchange web server with tests —
and checks the result with 41 black-box checks while `scripts/memwatch.py` records the impact on
the rest of the machine.

Measured on a MacBook Pro M1 Pro with 32 GB, reasoning effort low, 32k context:

| Model | Real task (41 checks) | Time | Speed | Memory when loaded |
|---|---|---|---|---|
| `inkling-2-mini:26b-a5b-nvfp4` (Ollama) | 41 | 10 min | 28 tok/s | 23.5 GB |
| `Inkling-2-Mini-oQ3e-mtp` (oMLX) | 41 | 10 min | 25 tok/s | 15 GB |
| `qwen3.5:4b-q4_K_M` | 9 (timed out at 30 min) | 30 min | 18 tok/s | 3.8 GB |
| `mimo-v2.6:9b-q4_K_M` | 5 (timed out at 30 min) | 30 min | 13 tok/s | about 8 GB |

`scripts/minitasks/` holds five small tasks with hidden checks (fix a package, write a log analyser, write an
expression evaluator, answer questions on messy CSV files, implement an invoicing rule set). Measured in
December 2026, one run each, the local models through Hearth on the M1 Pro, the Claude models through Claude Code:

| Model | Hidden checks passed (276) | Time for the five tasks | Turns per task |
|---|---|---|---|
| Claude Sonnet 5.5 | 276 | 2 min | |
| Claude Haiku 5.5 | 276 | 9 min (7 of them in one task) | |
| `Inkling-2-Mini-oQ3e-mtp` (oMLX, 14 GB, 22 tok/s) | 276 | 26 min | 5 to 10 |
| `Qwen4-35B-A3B-oQ2.5h-mtp` (oMLX, 15 GB, 44 tok/s) | 264 | 38 min (one task stopped at its 20 min limit) | 6 to 29 |

Qwen4 writes tokens twice as fast as Inkling 2 Mini and still finished later with a lower score: it took more
turns, wrote two to three times more text, and lost points on rules that need careful reading. On four of these
tasks an earlier Qwen4 run passed 204 of 205 checks in 52 minutes, and the same task took it between 7 and 49
turns from one run to the next. What separates these local models from the cloud models on small, well-specified
tasks is time first (10 to 20 times longer), then steadiness.

Inkling 2 Mini is the default, in its 3-bit oQ3e build on the MLX server. The Ollama build leaves little memory for other apps on a 32 GB
machine (7 % free at the median, memory-pressure warnings 28 % of the time during the task); the app
says so when memory gets tight. The oQ3e build did the same task with 21 % free and no warnings, at 12 % lower speed. On the 14 tool-use tasks it
scored 39/42 over three seeds against 42/42, missing the same task each time (a system-prompt rule
about the order of two calls).

## Automation

The app can be driven from the command line for tests: `--prompt`, `--then`, `--model`, `--mode`,
`--effort`, `--workdir`, `--report <file>`, `--snapshot <prefix>`, `--time-limit <s>`,
`--quit-when-done` and others. See the header of `Sources/Hearth/UI/Automation.swift`.
