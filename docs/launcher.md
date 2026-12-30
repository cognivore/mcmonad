# The desktop launcher

*AI-assisted guide organization by GPT-6. Reasoning effort unavailable. Existing attribution is preserved below.*

## Finding an app or a window

McMonad ships a Spotlight-style overlay — one floating panel with switchable
**modes**, cycled with `Tab`:

- **Command mode** (`Opt+P`) — a command runner and app launcher. Type an app
  name and hit Return to launch it ("chrome", "librewolf"). Type `timer` to be
  asked for minutes, or set one inline: `timer 15 check on agents` starts a
  15-minute countdown labelled "check on agents".
- **Window mode** (`Opt+Shift+P`) — the fuzzy window search across every
  workspace. "I lost Google Chrome" → type `chr` → Return jumps to it. (This is
  the old `Opt+Shift+P` window picker; it now lives inside the launcher, and
  `Tab` flips to command mode.)

**A `!` before an app opens a new window here.** `chrome` takes you to a window
Chrome already has; `!chrome` opens one more on the workspace you are on.
`Ctrl+Opt+P` opens the launcher with the `!` already typed. It chooses the app's
own *New Window* menu command (*New* in document apps; English menus only) and
starts the app if it is not running. A card says so when the app has no such
command. If Karabiner turns Ctrl into Cmd in some apps, bind
`showSpotlight "new-window"` to `Cmd+Opt+P` as well.

`↑`/`↓` move the selection, `Return` activates it, `Esc` cancels (restoring the
window you came from).

## Screenshots

**Screenshots work in either mode**, including the `Opt+Shift+P` menu. Type
`screenshot` (or `scr`) and press Return to open the native macOS capture tools.
Prefix the name with seconds — `3 scr` or `3 screenshot` — to select a region,
then capture it 3 seconds after releasing the mouse. Press Esc during selection
to cancel. The selection overlay closes and restores the previous window before
the countdown starts. Captures use macOS's native timer, thumbnail, and configured
save destination; delays are non-negative whole seconds and do not block the WM.
On the first timed capture, macOS may ask for **Screen & System Audio Recording**
access for `MCMonadCore.app`. Enable it, then retry the command. This permission
is separate from Accessibility and from any grant to the Haskell process.

## Timers

**Running timers live in the menu bar.** While any timer is counting down, a
`⏱ 14:32` item appears in the menu bar showing the soonest one; its dropdown
lists every running timer and lets you cancel them. When a timer finishes it
chimes and a "time's up" banner appears. No timers running → no menu-bar
clutter.

The reminder offers **Snooze 5 min**, **Jump**, **Peek**, and **Dismiss**.
**Peek** jumps to the timer's origin workspace and restarts the interval that
just fired, keeping its description. For example, Peek on `timer 10 check build`
starts another 10-minute countdown; Peek after a 5-minute Snooze restarts those
5 minutes. Existing state files remain readable; timers saved before duration
tracking can still fire, Snooze, and Jump, but Peek is disabled for those timers.

## Permissions and recent items

**Permissions, audited from the inside.** The menubar dropdown's
*Permissions* section shows what the daemon itself sees: Accessibility,
Screen Recording, Microphone and Speech Recognition as granted or not,
whether the keep-awake guard is allowed in Login Items (below), the
identifier and team the running code is signed with (what macOS keys every
grant to), the bundle path, and whether the executable on disk has been
replaced since this process launched. That last line explains most phantom
prompts: a deploy replaces `MCMonadCore.app` while the old daemon is still
running, macOS stops recognising that process until the launcher restarts
it, and a naive check would ask for a grant that was never lost. The daemon
now recognises that state and asks for nothing. "Copy audit" puts the whole
list on the clipboard; the same lines are logged as `PERMS:` at startup.

**Every list is most-recently-used first.** Windows, apps and builtin
commands all sort by when you last focused or ran them; typing re-ranks by
match, with recency breaking ties.

## Local search and model requests

_AI-assisted update (the screen index's reading and history, the routes to
Codex and Claude, and what is kept of questions, below): model
claude-opus-5-5; reasoning effort unavailable (not exposed by the harness)._

**Local window search can read inside windows.** mcmonad-core keeps an OCR index of
every window it manages, displayed or parked on a hidden workspace: each is
captured through ScreenCaptureKit (the window's own buffer, so a covered or
parked window reads like a visible one) and read locally with Vision. A
window's text is believed for as long as its pixels stay the same: a look
compares hashes of the capture's pixel strips with the last look's, reads
again only the rows that changed (whole lines, the window's width), and moves
the lines a scroll carried instead of reading them again. Typing at a
terminal prompt costs about 0.04 CPU-s, an unchanged window none. A query that matches no title is then matched against
that text; such rows show the matching line beneath the title with the words
highlighted. The index is **on by default** and needs the *Screen & System
Audio Recording* permission for `MCMonadCore.app` — the first run lists the
app in that pane and opens it; tick it and the index starts on the next cycle.
Opt out with `ocrIndex = False` in `mcmonad.hs`.

**The local index reads when you step away, and now and then while you work.**
After three minutes without input it makes one pass over every window,
displayed first and then parked, three windows that changed at a time. While
you type, click or scroll hard in a window (the HID system's event *counts*,
sampled every five seconds; never which keys), that window is looked at, and
again at most once every two minutes for as long as the input goes on —
wherever the window is by then. No window of the app that holds secure input
(a password field) is read, and nothing is read while the display sleeps
unless a `!` query asks. Enabling local OCR does not enable cloud monitoring. With monitoring enabled, `! what's up` explicitly re-reads every window before refreshing summaries. Window title changes update the launcher immediately, independently of OCR.

**It remembers a day.** Every distinct line read off a window, and every title
it had, is kept with when it was first and last seen; a line typed longer is
one line. Windows closed in the day stay in it, as closed, with the minutes
you worked in each window. Everything older than a day is forgotten, and the
history is capped (3,000 lines a window, 50,000 in all). It lives in
mcmonad-core's memory only: a restart forgets it, and `ocrIndex = False` (or
the brain turning the index off) empties it.

The index keeps its readings in memory and does not write screenshots or OCR
text to disk, logs or the Haskell socket. **Cloud features are a separate
disclosure:** a confirmed search or opted-in monitoring sends window metadata
and OCR excerpts (for a search, also lines from the day's history) through the
installed Codex CLI to OpenAI, and, only when Codex gives no answer, through
the installed Claude CLI to Anthropic. `--ephemeral` and
`--no-session-persistence` keep both CLIs from writing a local session; they do
not establish provider retention. Ordinary window search stays local.

**"where is …" asks a model.** Type or say `where is the deploy terminal`
(`where's`, `where are`, `where did I put` work too) in either mode and
press Return, then confirm **Send this search**. Voice requests require the
same confirmation. Cancel sends nothing. This approves one search and does
not enable background monitoring. The launcher hands the question, together with every window
(workspace, app, title, focus, an excerpt of its recognised text, and from the
day's history the lines and titles it had *earlier*, each with when it was
seen — those matching the question first — and when you last worked in it)
and the windows closed in the day, to the model, and shows the whole exchange
while it thinks: the prompt as sent, the exact command line of each CLI asked,
and the answer as it comes, over a muted spinner. The model is told the evidence is snippets
read rarely and mangled by OCR, and to reconstruct what each window was for
before answering. The result is a list of windows with their workspace and
the model's one-line reason, quoting fragments with their times, the
question's words highlighted in it; Return focuses one, Esc goes back to the
query. A closed window that answers it shows when it was closed and where.

The question goes first to the Codex CLI already on the Mac (`codex exec
--json`, the engine the Codex SDK drives; model `gpt-6-astra`, the newest
Astra, at medium effort) on your own ChatGPT login, locked down: none of your
Codex configuration, rules, MCP servers, hooks or plugins
(`--ignore-user-config`, `--ignore-rules`); every feature that gives the model
a tool disabled, and what the model still declares failing closed (code mode
has no host; a sub-agent cannot load an ephemeral thread); the question's own
instructions in place of Codex's, with no AGENTS.md or environment context;
`--ephemeral` and history off, so no rollout, history line or memory is
written; a read-only sandbox in an empty working directory; an environment
allowlist (an `OPENAI_API_KEY` the daemon happens to carry is not passed on).
A stream that shows any tool call is refused at once and the CLI stopped. The
schema and instructions Codex reads are fixed text in a private temporary
directory; the prompt itself goes only on stdin.

Only when Codex gives no usable answer — no CLI, a failure, an answer out of
shape, or no answer within 70 seconds — does the question go to the Claude
Code CLI (`claude -p`, the Agent SDK's engine, model `claude-fable-5-1` at low
effort) on your own Claude login, in the time left of 115 seconds, locked down
the way laptop-pool runs its workers — an environment allowlist (an
`ANTHROPIC_API_KEY` the daemon happens to carry is not passed on), no tools, no
MCP servers, no settings, no CLAUDE.md or memory, nothing to ask, no session
written, an empty working directory, at most 4 turns and 16,000 output tokens
a turn — and its answer is believed only if the session says it was exactly
that. When neither answers, the launcher shows both reasons. A CLI still
running when its question is answered, cancelled or out of time gets SIGTERM,
then SIGKILL two seconds later: it holds the prompt. Every `@` in the prompt is
escaped, so screen text cannot make a CLI attach a file. The CLIs are looked
for in `~/.local/bin`, `~/.nix-profile/bin`, `/etc/profiles/per-user/$USER/bin`,
`/opt/homebrew/bin`, `/usr/local/bin` and `PATH`. There is no Messages API
route, OpenAI's or Anthropic's: its tokens cost money the subscriptions already
cover. The CLIs, Claude's login and what is kept of questions are set in
`~/.config/mcmonad/claude.json` (all optional; read at every question; `sdk` is
Claude's section, named before Codex came):

```json
{ "codex": { "cli": "/Users/you/.local/bin/codex" },
  "sdk": { "cli": "/Users/you/.local/bin/claude",
           "oauthTokenCommand": ["rageveil", "show", "claude.ai/oauth-token"] },
  "retention": { "receipts": "log", "hours": 24 } }
```

`oauthTokenFile` names an owner-only file (`chmod 600`) instead of a command;
the command runs with no input and its output must be one token. Without the
file each CLI uses its own login.

**What is kept of a question once it is over** is a receipt, in
mcmonad-core's memory, for `retention.hours` (1 to 168; 24 by default): which
feature asked, which CLIs it went to and how each run ended (its result, or a
reason such as `exit-3`, `no-cli` or `refused-session`), how long each took,
turns and tokens, and how many windows or workspaces the answer named. A receipt has no field for text: not
the question, the screen text, the answer, or an error's words. The menu
bar's **Questions to models** lists them. With `"receipts": "log"` (the
default) each is also one line of `~/Library/Logs/mcmonad-core.log`:

```
ASK: id=3f2a91c0 kind=where-is end=answered seconds=5.2 named=2 dropped=0 run=codex:gpt-6-astra:medium:answered/completed,5.2s,tokens=9084+47,cache=0+0
ASK: id=04ad6975 kind=where-is end=answered seconds=11.3 named=1 dropped=0 run=codex:gpt-6-astra:medium:failed/exit-1,0.1s run=claude:claude-fable-5-1:low:answered/success,11.3s,turns=2,tokens=2+143,cache=1179+815
```

`"receipts": "memory"` keeps them out of the log. The question's text itself
is held only for the call and, after it, only where the launcher shows it; no
setting writes it anywhere. Dollars are not counted: the subscriptions
carry the cost, so there is no dollar ceiling either.

## Timed monitoring

**What's up runs for an hour when you turn it on.** In the mcmonad menu,
choose **Turn on What's up for 1 hour…** and review what you will share.
Open the menu again to see the minutes left or to stop early.

Type or say `what's up` to see cached summaries and their supporting evidence.
Return takes you to the workspace. Each explicit request adds 15 minutes to
the current deadline, including `! what's up`, which first reads every window
and can refresh immediately. If you turn monitoring on at 10:00 and ask at
10:20 and 10:50, it stops at 11:30. Background scans, automatic refreshes and
leaving the panel open add no time. Time asleep counts. While monitoring is
off, asking for the index shows how to turn it on and sends nothing.

Monitoring can send workspace names, app names, window titles, focus and
window identifiers, and OCR excerpts to OpenAI through Codex. If Codex gives
no usable answer, Claude can send them to Anthropic. This includes covered
windows and hidden workspaces. Excerpts are limited to 500 characters per
window and 40,000 characters in total, plus truncation markers. Titles and
metadata are included separately.

At expiry or manual stop, mcmonad cancels queued refreshes, stops the active
CLI and clears summaries. It cannot recall data already sent. Restarting
mcmonad-core starts with monitoring off, even if an earlier version saved
an always-on preference. The local screen index has its own setting.
`ocrIndex = False` removes OCR excerpts. Window titles can still be shared
during a monitoring session.

_AI-assisted update to timed monitoring by GPT-6. Reasoning effort unavailable._

While monitoring is enabled, answers are cached per workspace and kept current by what the window
manager itself reports. Opening the cached view uses no model call. A workspace
that has stayed the same keeps its previous summary.
Every layout snapshot and every OCR re-read updates a per-workspace
fingerprint. A change to a workspace's window set (windows added, removed,
moved) refreshes just the changed workspaces in the background after a
three-second quiet period. A change only to titles or recognised text also
refreshes in the background, but only once that workspace's summary is ten
minutes old, so a terminal repainting all day costs a call every ten minutes
at most. Automatic calls run only while idle, are batched and at least twenty seconds apart. Rows being
refreshed while the panel is open say "(refreshing…)" and update in place.

Local diagnostic logs use salted title hashes rather than raw titles. Debug
event logging and IPC decode failures also withhold window content. File logs
rotate daily and keep two archives by default; that policy applies only to
mcmonad's local log files, not to information sent to a provider.

## The Later inbox

**"later …" saves it for when this is done — when mcmonad is built with it.**

*AI-assisted update (this section): model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).*

Type or say `later <note>` (or `todo <note>`) in any mode and press Return:
the note is saved, with a screenshot of the window the launcher opened over
and the text read off it on-device, as an issue in a personal
beads (https://github.com/gastownhall/beads) (`bd`) database, and focus goes
back to that window. `later p1 <note>` sets a priority (0 highest, 4
lowest). `later` on its own saves the window as it is, under its title.

`Tab` reaches the **Later** mode: what is started (▸), then what is ready
(◆) by priority and oldest first, then what is snoozed or blocked (◇).
Typing searches them; saved beads also turn up in the command search, and
"graph" finds the inbox's page. Return on a bead offers:

- **Start**: mark it started, put a prompt on the clipboard, and go back to
  the window it was saved from, or to its workspace if that window has
  closed. The prompt is the note plus the screenshot's path and the bead's
  id, with the commands that show and close it, so the agent you paste it
  into can close the bead when the work is done.
- copy the prompt only, open the screenshot, snooze until tomorrow, done.

While anything is ready, a `◆ 3` item in the menu bar keeps the count in
sight; its menu lists the beads, opens the launcher on any of them, and
opens the inbox as a page. It disappears when nothing is ready.

Everything about the beads is decided by `later`, from
beads-mcmonad (https://forge.sweater.vac.fere.me/okashi-tech/beads-mcmonad),
which is bound to a bd. mcmonad captures the window and asks `later` the
rest over a small versioned JSON protocol. The same `later` is on your PATH:
`later view` opens the inbox as a page with its dependency graph, every
screenshot and everything saved; any bd command works on the inbox
(`later ready`, `later show later-a1b`, `later close later-a1b`), so agents
and terminals see the same beads, and a bead closed there leaves the
launcher at the next refresh (on open, and every minute).

Build it in with home-manager:

```nix
services.mcmonad.later = beads-mcmonad.packages.${pkgs.stdenv.hostPlatform.system}.later;
```

or, without home-manager, `mcmonad-app.override { later = …; }`. The app is
then built with `later` inside MCMonadCore.app; an app built without it has
no Later mode, no menu-bar item and no later rows. Bind a key to the Later
mode with `showSpotlight "later"`.

Unlike the screen index, saving **writes what was on screen to disk on
purpose**: the screenshot and the window's text, in the inbox
(`~/.local/share/later` by default) and nowhere else; nothing is sent
anywhere. Capturing needs the same *Screen & System Audio Recording*
permission as the index; without it the note is saved without them, and the
bead says why. Logs record bead ids and outcomes, never notes or text.

## Keep awake

_AI-assisted update (Keep awake, below): model claude-opus-5-5; reasoning
effort unavailable (not exposed by the harness)._

**Keep awake: close the lid, and everything keeps running, locked and
dark.** Type `awake 2h` in the launcher, in either mode (`Opt+P` or
`Opt+Shift+P`), and press Return; or choose *Keep awake* in the menubar
dropdown (30 minutes to 4 hours), or run `awake 2h` in a terminal. A length
is minutes (`awake 90`), hours (`awake 2h`) or both (`awake 1h30m`), and
dictation's "awake 2 hours" works too. Before you press Return the launcher
shows what awake will do ("2:00 · 64% · floor 20%") or why it will not; while
a session runs, `awake` offers *Stop*. A session locks the screen with
macOS's own Lock Screen (a
password is needed at once, whatever your screen-saver delay) and turns
every display off. The Mac then stays awake, even with the lid closed and on
battery, until time is up, the battery reaches 20% (`awake 60 --floor 30`
for another floor) or macOS reports serious thermal pressure; then it goes
to sleep. A session whose lock does not take within five seconds does not
start. While one runs, the dropdown shows the time and charge left, any
warning, the other processes holding the Mac awake (a forgotten
`caffeinate`), and *Stop*, which brings normal sleep back without sleeping.
`awake check` shows what it sees and what it would do; `awake stop` ends a
terminal session from elsewhere.

Only root can keep a Mac with its lid closed awake, so a small root guard
does that one thing, and only while a live session asks it to: if the
session ends, crashes, or mcmonad-core exits, normal sleep is back within two
seconds, and the Mac sleeps at once if its lid is closed. The guard is
registered when mcmonad-core starts; **allow MCMonadCore once in *System
Settings → General → Login Items & Extensions*** (the dropdown links there,
and *Permissions* shows it). Until you do, a session ends after fifteen
seconds and says why.

awake is its own program, in [`contrib/awake/`](../contrib/awake/README.md) (Rust): it decides
everything and mcmonad shows its words. Both of its programs are built into
`MCMonadCore.app/Contents/Helpers`; home-manager puts `awake` on your PATH
and signs them with `services.mcmonad.signingIdentity`, which the guard
needs to run (it must share the app's team).

## Voice input

**Voice input — on by default.** The launcher starts listening the moment it
opens: just speak. "timer 15 check on agents", "chrome", "librewolf". The first
keystroke hands off to the keyboard (so dictation never fights your typing);
`⌘L` or the mic button toggles listening back on. Transcription uses Apple's
`Speech.framework` **on-device** (free; nothing leaves your Mac). First use
prompts for Microphone and Speech Recognition permission; if you decline, the
mic affordance hides and everything else keeps working.

> **Note on `Opt+P` and Karabiner.** If your Karabiner config remaps `Opt+P`
> (the starter pack (https://github.com/geosurge-ai/nixvana-ii) maps it to
> macOS Spotlight), Karabiner eats the key before McMonad's Carbon hotkey sees
> it. Remove that rule to let `Opt+P` reach the McMonad launcher, or bind the
> launcher to a different key with `showSpotlight "command"` in your config.
