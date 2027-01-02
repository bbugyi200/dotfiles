**My configuration files... These files are synced across multiple dev machines using
[chezmoi].**

[![CI Workflow](https://github.com/bbugyi200/dotfiles/actions/workflows/ci.yml/badge.svg)](https://github.com/bbugyi200/dotfiles/actions/workflows/ci.yml)

[chezmoi]: https://www.chezmoi.io

## Related research

The
[dotfiles collection in the public research index](https://github.com/bugyi-life/dev--research/blob/main/202612/public_repositories.md#bbugyi200dotfiles)
gathers design background for the features here. Topics without a dedicated section
include
[background usage polling](https://github.com/bugyi-life/dev--research/blob/main/202612/usage_probe_scope.md)
and
[editor processes that survive an update](https://github.com/bugyi-life/dev--research/blob/main/202611/editor_language_server_updates.md).

## SSH clipboard

On athena and apollo, remote copies in tmux go through the local tmux buffer and OSC 52
to the attached terminal. Use xc to copy, xp to read the Mac clipboard over SSH, and
clip2mac to push the last remote tmux copy manually. X11 forwarding is opt-in for GUI
apps with BAS_X11=1 bas athena. Run ssh_clip_doctor in a broken pane before restarting
anything. For design background, see the
[SSH clipboard research](https://github.com/bugyi-life/dev--research/blob/main/202611/mac_ssh_clipboard_xquartz_pbproxy/mac_ssh_clipboard_xquartz_pbproxy.md).

## DigitalOcean doctl on athena

On athena, `doctl_login` sets up or re-checks the token used for Apollo recovery. Run
`doctl_login` to check the connection, `doctl_login -r` to rotate the token, or
`doctl_login -l` to remove it. Removal does not revoke the token; revoke it in the
DigitalOcean control panel. Agents may run bare `doctl_login`; without a terminal, it
performs a read-only connection check.

## Agent video tools

On athena and apollo, agents probe, view, OCR, transcribe, and edit video with a shared
`/video` skill. `whisper_run` wraps `whisper-ctranslate2` (CUDA on athena, CPU on
apollo, default model `large-v3-turbo`). The monthly `run_onchange_install_video_tools`
installer keeps `yt-dlp`, Whisper, and PySceneDetect current via `uv tool`; system
packages (ffmpeg, tesseract, mediainfo, exiftool, mkvtoolnix, auto-editor) come from
reviewed `/sase_sudo` requests. Both hosts get the extras (PySceneDetect and
auto-editor); apollo also gets ffmpeg and tesseract, which athena already had. For
background on inspecting a clip with metadata, contact sheets, OCR, and transcription,
see the
[video tooling study](https://github.com/bugyi-life/dev--research/blob/main/202611/agent_video_tooling.md).

## Bob Mac Capture cutover

Control-Shift-Command-I (capture) and Control-Shift-Command-O (Bob Refs) are owned by
the native Bob Mac Capture app. Hammerspoon no longer registers the capture shortcut or
carries the retired WebView capture workflow and Lua capture grammar.

The last known-good pre-cutover chezmoi revision is
`3d841c1e9c6dac9f558709a6ba6ef36082c2c4d4`. To roll back, first turn off **Use
production Control-Shift-Command-I** in Bob Mac Capture Settings so the app returns to
the Control-Shift-Command-R development capture shortcut. Then restore and deploy the
old Hammerspoon feature:

```sh
git restore --source=3d841c1e9c6dac9f558709a6ba6ef36082c2c4d4 -- \
  home/dot_hammerspoon/init.lua \
  home/dot_hammerspoon/task_capture.lua \
  tests/hammerspoon/task_capture_spec.lua
chezmoi apply ~/.hammerspoon
```

Never leave both production hotkeys active during rollback. A targeted
`chezmoi apply ~/.hammerspoon` does not run chezmoi scripts, so follow it with
Hammerspoon's menu-bar **Reload Config** or a full apply.

## Hammerspoon config restarts

A full `chezmoi apply`/`chezmoi update` on macOS restarts Hammerspoon when any Lua file
under `home/dot_hammerspoon/` changed. The hook is
`home/.chezmoiscripts/run_onchange_after_restart_hammerspoon.tmpl`. It does nothing when
Hammerspoon is not running, since the new files load on its next launch. After stopping
Hammerspoon, the hook waits for LaunchServices to release the old instance and retries
the relaunch a few times; only if all attempts fail does the apply report an error, in
which case you start Hammerspoon manually. A new Hammerspoon Lua module must be added to
the hook's hash list: `tests/bash/hammerspoon_restart_hook_test.sh` fails until it is. A
targeted `chezmoi apply ~/.hammerspoon` does not run scripts, so use Hammerspoon's
menu-bar **Reload Config** or run a full apply instead.

## Region screenshots

Press **⌃⌥⇧S** to capture a selected screen region. The picker preloads the saved
default rectangle. Plain **⏎** captures it; **⌘⏎** also saves it as the default. **A**
or **⇧⏎** freezes the region in place and switches to annotation mode instead; **⇧⌘⏎**
annotates and also saves the default. The recording picker has no annotate mode: there
**⇧⏎** captures like **⏎** and **A** stays swallowed.

Picker keys:

| Key  | Action                                            |
| ---- | ------------------------------------------------- |
| ⏎    | Capture                                           |
| ⌘⏎   | Capture and save this rectangle as the default    |
| A    | Freeze and annotate                               |
| ⇧⏎   | Freeze and annotate                               |
| ⇧⌘⏎  | Freeze, annotate, and save as the default         |
| Esc  | Cancel                                            |
| ⌃⌥⇧V | Cancel and start a recording of that exact region |

In annotation mode, the region becomes a frozen image of itself and a thin white
hairline plus the annotate pill fade in. Drag to draw a red box with a white halo around
the thing that matters; the box sits just outside the dragged rectangle so it never
covers what it points at. A click without a drag drops a small red ring around a tiny
target. **⌥**-drag lays a solid redaction bar over a secret. Once a second box or ring
appears, every mark gets an auto-numbered badge so the prompt can say "2 is the stale
value". Redaction is opaque by design: there is no blur or pixelate mode because both
stay partially recoverable.

Annotate-mode keys:

| Input              | Action                                                     |
| ------------------ | ---------------------------------------------------------- |
| Drag (≥ 6 pt)      | Red box                                                    |
| Click              | Pin: a red ring centred on the click point                 |
| ⌥-drag             | Solid redaction bar (an ⌥-click with no area does nothing) |
| ⌘Z or ⌫ / ⇧⌘Z      | Undo the last mark (badges renumber) / redo                |
| ⏎                  | Send (ships the frozen capture unchanged with zero marks)  |
| Esc                | Cancel with no marks; with marks, arms a 2 s guard instead |
| Press/drag outside | Ignored, and drags that leave the region are clamped to it |
| Anything else      | Swallowed, including ⌃⌥⇧S and ⌃⌥⇧V (no re-entry)           |

**⏎** closes the overlay at once and the marks are baked offline into the
full-resolution PNG, which gets a fresh timestamped name and ships through the same
apollo/athena/clipboard path as a plain capture. The success notification gains a counts
suffix, for example
`Path copied: ~/tmp/screenshots/20261201_153012.png · 2 marks · 1 redaction`.

For design background on annotation and verified export, see
[Optional screenshot annotation and safe export](https://github.com/bugyi-life/dev--research/blob/main/202612/sshot_annotation/sshot_annotation.md).

Files and staging: annotation captures stage privately under
`~/tmp/screenshots/.staging/` (mode 0700) and the public name is claimed at ship time,
so drafts stay invisible and published bytes are never replaced. Files older than 24 h
are swept on the next staging run.

Fail-closed behavior: any render, validation, or verification doubt means nothing is
uploaded and the clipboard is untouched; the staged capture and its spec are kept for 24
h and the notification says so. To retry by hand, ship the kept pair explicitly:

```sh
macscrot --ship ~/tmp/screenshots/.staging/ID.png \
  --marks ~/tmp/screenshots/.staging/ID.marks.json
```

The
[reader-perspective study](https://github.com/bugyi-life/dev--research/blob/main/202612/screenshot_annotation__mus.md)
checks what the recipient retrieves, including a scaled preview.

## Region screen recording

Press **⌃⌥⇧V** to record a selected screen region. The selector is the same drag /
⌘-drag / corner-handle picker as the screenshot chord (**⌃⌥⇧S**), drawn in recording
red. Enter starts the recording; ⌘Enter also saves that rectangle as the default. **M**
toggles the microphone (off by default). Esc or ⌃⌥⇧V cancels the selector. Press ⌃⌥⇧V
again while recording to stop and upload.

To discard a live clip, double-press **⌃⌥⇧X** within 3 seconds. The first press arms a
red pill; a second press deletes the clip without uploading. A single press times out
and keeps recording. The menu-bar **Discard Recording… ⌃⌥⇧X** row arms the same choice;
while armed, **Discard Now** confirms and **Keep Recording** cancels.

Selector keys:

| Key     | Action                                            |
| ------- | ------------------------------------------------- |
| Drag    | Draw a new box                                    |
| ⌘-drag  | Move the box                                      |
| Corners | Resize                                            |
| F       | Select the whole screen                           |
| W       | Snap to the frontmost window under the pointer    |
| ⏎       | Start recording                                   |
| ⌘⏎      | Start and save this rectangle as the default      |
| M       | Toggle microphone for this clip                   |
| K       | Cycle key overlay: all → chords → off (this clip) |
| Esc     | Cancel                                            |
| ⌃⌥⇧V    | Cancel (same chord)                               |
| ⌃⌥⇧X    | Cancel selector                                   |

While the screenshot picker is open, ⌃⌥⇧V starts a recording of that exact region. While
the recording picker is open, ⌃⌥⇧S captures a still of that exact region.

The recording chrome (corner brackets, hairline, and timer pill) sits outside the
recorded pixels. While recording, **⌃⌥⇧V** stops and uploads; double-press **⌃⌥⇧X** to
discard without uploading. The menu rows offer **Stop & Upload** and **Discard
Recording…**. Cursor and click flashes are on; system audio is not captured. A 10-minute
cap stops the clip automatically, with an orange warning from 9:00. The menu bar shows
the timer, a spinner while the clip encodes and uploads, then a green check for 3
seconds.

While recording:

| Key or menu row             | Action                       |
| --------------------------- | ---------------------------- |
| ⌃⌥⇧V                        | Stop and upload              |
| ⌃⌥⇧X twice within 3 seconds | Discard without uploading    |
| Discard Recording… ⌃⌥⇧X     | Arm the discard confirmation |
| Discard Now                 | Confirm deletion             |
| Keep Recording              | Cancel the armed discard     |

Every live, non-probe recording also shows a fading line of the keys you type, inside
the recorded region at the bottom-right. This is an explicit exception to the
chrome-outside rule: the keycast is content, not chrome. It shows all keys by default,
with printable runs coalesced, repeats collapsed, and entries expiring after about 2 s.
Chords mode shows ⌃/⌥/⌘ combinations and non-printing keys, never typed text. The **Show
Keys** menu row cycles all → chords → off for the current clip. The recorder chords
(⌃⌥⇧V, ⌃⌥⇧X, ⌃⌥⇧S) are never shown. Secure input and password apps (1Password, Keychain
Access, Passwords, Bitwarden) blank the overlay and show a dim `🔒 secure` chip instead.

Privacy warning: shown keys are baked into the video pixels and copied to apollo and
athena with the clip. Use K → off, the **Show Keys** menu row, or Discard for sensitive
clips. If passwords are routinely typed in clips, flip `KEYS_DEFAULT` to `"chords"` in
`screen_recording_model.lua`.

The exact keys that were shown also ship inside the MP4 as a `Keystrokes` subtitle
track. It contains only what the overlay showed, and `#svid` surfaces it as a
`Keystrokes:` WebVTT file. For design background on the overlay's recording scope and
privacy rules, see the
[keystroke overlay study](https://github.com/bugyi-life/dev--research/blob/main/202611/macrec_keystroke_overlay/macrec_keystroke_overlay.md).

Clips land at `~/tmp/screencasts/YYYYMMDD_HHMMSS.mp4` on the Mac, apollo, and athena.
Apollo is skipped below 5 GiB free and pruned to at most 2 GiB of clips. Agents fetch
clips with `svid_fetch` or the `#svid` macro.

`macrec` is the detached recorder. Useful commands:

| Command          | What it does                               |
| ---------------- | ------------------------------------------ |
| `macrec status`  | Live session plus recent clips             |
| `macrec discard` | Delete the active recording without upload |
| `macrec retry`   | Re-upload the newest failed session        |
| `macrec recover` | Take over an orphaned session and ship it  |
| `macrec doctor`  | Run the on-device capture probes           |

A recording survives a Hammerspoon restart: `screen_recorder.lua` re-adopts a live
session from `macrec status`, or recovers an orphan, and never overwrites newer
clipboard content. If an orphan has a pending discard marker, `macrec recover` finishes
the deletion instead of shipping the clip.

A slow recorder start no longer blocks a playable capture: `macrec_ship` checks that the
raw recording has a readable video stream with at least one decodable frame, and logs
the wall-minus-duration timing difference as `gap=` in `macrec.log` for diagnosis.

A failed upload leaves `⚠ rec` in the menu bar with Retry, Reveal, Show Log, and
Dismiss. When a failure happens before any clip is saved, the notification names the
reason instead of pointing at a nonexistent MP4. Dismiss records
`macrec ack ID dismissed`, so that failure stays resolved across status refreshes and
Hammerspoon restarts. `macrec doctor` probe sessions are self-tests: they never draw
recording chrome, notify, or count as failed or orphaned recordings, and
`macrec retry`/`recover` skip them when picking the newest session. For design
background on recorder lifetime, recovery, and delivery, see
[Region recording from a single shortcut](https://github.com/bugyi-life/dev--research/blob/main/202611/region_recording_keymap/region_recording_keymap.md).

## Pomodoro menu bar

Hammerspoon shows the current Bob Pomodoro as one status item in the fixed order
**swatches theme (duration) · 🍅 status**, with `→ stop time` inserted once overdue and
`⇥ last end · worked total` while idle. The `⇥` mark is the end of today's last closed
Pomodoro, from bob's `[LAST HHMM-HHMM]` token; any closed timed row counts, including
off-clock sessions. It uses the stop time's ordinary-foreground, monospaced, zero-padded
24-hour style, and it never flashes. Each non-exempt theme of the running session gets a
colored `■` (`hs.styledtext`) before the name, using that hue's light or dark hex for
the menu-bar appearance. Composite names such as `BOB + DECKS` get one square per
component. The title text itself is never tinted: red and green already mean overdue and
worked. Hue comes from `bob themes list -a -f json` on the same re-sync as
`bob pomodoro --show-stale --worked --last --gaps` and is cached until the next re-sync.
An exempt theme, a name the catalog does not know, or a failed/unparsable themes call
means no swatch and an unchanged title. The 🍅 sits immediately before the countdown,
separated by exactly one ordinary space (plus the padded overdue status's own
no-break-space margin), so it identifies the digits to its right. The 🍅 accompanies
current-session countdowns and overdue status only; the idle item has no tomato. While
running, the duration names the session's scheduled length; the stop time returns once
the session is overdue, when the scheduled endpoint is the useful fact. The stop time is
zero-padded 24-hour `HH:MM`, matching the ledger convention.

| State                               | Example title                            |
| ----------------------------------- | ---------------------------------------- |
| Running                             | `■ DEEP WORK (50m) · 🍅 12:34`           |
| Composite running                   | `■ ■ BOB + DECKS (50m) · 🍅 12:34`       |
| At the stop time                    | `■ DEEP WORK (50m) · 🍅 00:00`           |
| Recently overdue                    | `■ DEEP WORK (50m) → 10:15 · 🍅 +00:01`  |
| Last second before escalation       | `■ DEEP WORK (50m) → 10:15 · 🍅 +09:59`  |
| Ten minutes overdue and later       | `■ DEEP WORK (50m) → 10:15 · 🍅 OVERDUE` |
| Exempt or unknown theme             | `GTD (50m) · 🍅 12:34`                   |
| Session without a name              | `UNTITLED (50m) · 🍅 12:34`              |
| Unnamed session with linked tasks   | `sase (50m) · 🍅 12:34`                  |
| Duration unknown (degenerate range) | `■ DEEP WORK → 10:15 · 🍅 12:34`         |
| No session yet today                | `0h0m`                                   |
| No current session                  | `⇥ 14:35 · 1h35m`                        |
| No session, reminder step           | `⇥ 14:35 · 1h35m φ 5m`                   |

The duration is the scheduled session length in whole minutes (`5m`, `25m`, `50m`,
`90m`, `120m`), derived from the ledger range with midnight wrap (`2330-0020` → `50m`).
It renders in the ordinary menu-bar foreground, matching the surrounding context. A
zero-length range or invalid input means unknown: the duration is omitted and the
running title falls back to `→ HH:MM`, so every current-session title keeps at least one
time anchor plus the status.

The running countdown digits stay in the ordinary menu-bar foreground for the whole
session, including `00:00` and a session whose duration is unknown. They use a bold
monospaced face, falling back to the regular monospaced face when bold is unavailable.
From `+00:01` through `+09:59`, the `+MM:SS` countdown is alert red (`#E3413B`). For the
first ten seconds of every overdue minute — `+00:01`–`+00:10`, then `+01:00`–`+01:10`,
`+02:00`–`+02:10`, …, `+09:00`–`+09:10` — it flashes at 1 Hz like the `OVERDUE` badge:
red text alternating with white (`#FFFFFF`) on the same red, in the countdown's
monospaced face. For the rest of each minute (from `:11`) it holds steady red. The count
carries one no-break space on each side in every overdue frame, the same padding as the
`OVERDUE` badge, so the item keeps one width from `+00:01` through `+09:59` and never
shifts when a pulse starts or stops. At and after ten minutes overdue, the status is
`OVERDUE` and that badge flashes between red text and white on the same red. Without a
session, the item shows today's worked total as `<H>h<M>m`, supplied by bob's
`[WORKED <minutes>m]` line from today's closed Pomodoros. The label is green (`#30d158`)
with no tomato; for example, `95m` is `1h35m`. Between each 10-second flash step it
rests for a Fibonacci number of minutes — 1m, 1m, 2m, 3m, 5m, 8m, … uncapped — so the
steps fall at 1:00, 2:10, 4:20, 7:30, 12:40, 20:50, … counted from today's last closed
end when bob's `[LAST HHMM-HHMM]` token is present, so `φ Nm` tracks the true open gap,
and from when the idle label appeared when no last end is known: bold green text
alternates at 1 Hz with a filled pill of dark forest-green `#062E14` on `#30d158`, the
same cadence as `OVERDUE`. Each step names the rest it just took as `φ Nm`
(`⇥ 14:35 · 1h35m φ 5m`), shown through the whole step in both frames and gone between
steps. The whole label is one pill with a regular-weight `φ` separator. Its width
changes at reminder-step boundaries and when today's worked total changes, which only
happens when the ledger changes. Without a last end, the sequence re-anchors when the
label appears (after a session ends, after a command or parse failure hides the item, or
after a Hammerspoon reload) and when the Mac wakes or unlocks while it is showing,
always restarting at `φ 1m`. With a last end, wake and unlock keep that ledger end. Both
idle frames pad the pill with a no-break space at its outer edges so the item never
changes width mid-step. Theme, duration, separator, arrow, stop time, `⇥` mark, and the
tomato stay in the ordinary foreground. Theme swatches are the one exception: they use
the catalog hue's light/dark hex and never color the name. A mid-tone wallpaper directly
under a transparent menu bar can undercut any fixed color, including the system's own
labels; turning on Accessibility › Display › Reduce transparency restores a uniform
surface.

Long themes are bounded to 24 Unicode code points including the final ellipsis; the full
theme stays in the tooltip and dropdown. The tooltip leads with `full theme (duration)`
and `Stops at HH:MM`, and the dropdown first item is `full theme (duration) → HH:MM`;
without a known duration they stay as `full theme` and `full theme → HH:MM`. The tooltip
and dropdown carry no tomato and keep the raw `bob pomodoro` line and `Last sync`
details. Without a session, the tooltip is `No current Pomodoro · 3h50m worked today`,
then a disabled Gap Time line `Gap time today 6h 00m · 37% tracked` when bob's
`[GAPS <minutes>m <percent>%]` token is present (omitted when there is no span), plus
`BUILD (5m) ended at 14:35` when a last end is known (without a known duration it reads
`BUILD ended at 14:35`). The title stays the worked total with the optional `⇥` mark;
Gap Time never appears there. Without a session, the dropdown's first row names today's
worked total, the next disabled row is that Gap Time line when the token is present, the
next names the last closed session as `BUILD (5m) ended at 14:35`, and it also shows a
disabled `Next reminder at HH:MM · φ Nm` row previewing the next flash step. At and
after ten minutes overdue, the `OVERDUE` badge flashes between red text and
white-on-red; in every state only the status run ever flashes, and the swatches, theme,
duration, arrow, stop time, separator, `⇥` mark, and tomato never do. The menu re-syncs
within about a second when today's daily note changes on disk (an Obsidian edit, a `bob`
command, or a vault-sync pull), polls `bob pomodoro --show-stale --worked --last --gaps`
every 60 seconds as a safety net (every 15 seconds if the file watcher cannot start),
refreshes on wake and unlock, offers a manual Refresh item, and re-syncs once when
crossing zero. A `[WORKED <minutes>m]` result shows the worked total, an empty result
falls back to `NO POMODORO`, and command or parse failures hide the item. Unknown idle
tokens other than the optional `[GAPS …]` and `[LAST …]` also hide the item. The
dropdown shows a snapshot taken when it opens, stays open while the title keeps
updating, and shows fresh details when reopened. The Mac's installed `bob` must support
`--worked` before this config is applied; a `bob` that rejects `--gaps` (exit 2) retries
without it, keeping `--last`, and a `bob` that also rejects `--last` gets one more retry
without it, so the item keeps the worked-only title until `bob` is upgraded.

## Highlights tab keys

While Highlights is frontmost, a `\` leader closes tabs in its focused window:

| Keys | Action                                           |
| ---- | ------------------------------------------------ |
| `\\` | Close every other tab, keeping the selected tab  |
| `\<` | Close every tab to the left of the selected tab  |
| `\>` | Close every tab to the right of the selected tab |
| `\u` | Reopen the last batch these keys closed          |

Press `\`, then the second key within 1 s. The leader stays active only while Highlights
is frontmost and only touches the focused window; other Highlights windows stay open.
`\` types normally in text fields and in the Bob Refs panel. A save dialog stops the run
with the dialog left up. These closes skip Bob Refs' ⇧⌘T closed-tab stack, and `\u`
reopens only the last batch (in memory only; a reload forgets it). Hammerspoon owns this
binding instead of Bob Mac Capture because the leader needs an active event tap, and
because a full apply restarts Hammerspoon while the app would need a signed rebuild.

`⌃⇥` selects the next tab and `⌃⇧⇥` selects the previous one, in the focused window,
wrapping at the ends. Holding the chord keeps cycling. Hammerspoon performs the switch,
so it works wherever focus is inside Highlights. A Bob Capture or Refs panel keeps its
own `⌃⇥` panel switch. With the tab bar hidden, the Window menu's Show Next/Previous Tab
is used instead.

## Highlights page keys

While the PDF view in Highlights has focus, use these keys to move between physical PDF
pages and scroll through the document:

| Keys   | Action                        |
| ------ | ----------------------------- |
| `gg`   | Jump to the first page        |
| `G`    | Jump to the last page         |
| `<N>g` | Jump to page N                |
| `<N>G` | Jump to page N                |
| `⌃O`   | Jump back through jumps       |
| `⌃I`   | Jump forward again after `⌃O` |

Each `gg`, `G`, `<N>g`, and `<N>G` jump goes to the top of the page. N is the physical
page number shown in Highlights' `Page N of M` title, not a printed page label. A count
outside `1–M` shows an alert and does not move. Finish a sequence within 1 s of its
previous key.

For example, on page 30, `2g` jumps to page 2 and `⌃O` returns to page 30. `⌃O` keeps
walking back through earlier jumps; when there are no earlier jumps it shows
`No earlier page`. `⌃I` goes forward again through the pages `⌃O` walked back over; when
there are no later pages it shows `No later page`. When live scrollbar geometry is
readable, `⌃O` and `⌃I` record and restore the measured vertical position (falling back
to the page top if geometry is unavailable). A new `gg`, `G`, `<N>g`, or verified URL
jump clears the pages ahead. The history is per PDF, records only jumps made with these
keys or `bob-highlights-page` URL requests, and lives in memory, so a Hammerspoon reload
or restart may forget it. `⌃I` is Control-I and does not interfere with `⌃⇥` tab
switching.

These keys type normally in text fields, the Bob Refs panel, and windows without a PDF.
Keep Bob Mac Capture's “In Highlights, open Bob Refs with” setting at Command-O or Off;
Control-O would collide with `⌃O`.

### Scroll keys

| Keys        | Action                                       |
| ----------- | -------------------------------------------- |
| `⌃D` / `⌃U` | Scroll down or up half the visible height    |
| `⌃E` / `⌃Y` | Scroll down or up about one line (20 points) |

Holding a key keeps scrolling. The top and bottom stop scrolling quietly. These scrolls
are not jumps, so `⌃O` does not return across them. A count before a scroll key is
ignored, and scroll keys do nothing while a page jump or tab close is running.

Scroll keys pass through in text fields, the Bob Refs panel, and windows without a PDF.
Control-D, Control-E, and Control-Y keep their usual text-editing meaning there.

### Open at a page from Obsidian

Obsidian and Bob Mac Capture can request a physical page with
`hammerspoon://bob-highlights-page?path=<encoded absolute PDF path>&page=<N>[&y=<0..1>]`.
The optional `y` parameter is a top-to-bottom normalized page fraction in `[0, 1]` used
by Bob Mac Capture link hints to land at an internal `/GoTo` anchor; omitting `y` (used
by Obsidian and plain page requests) retains page-top navigation. Both this receiver and
Bob Mac Capture must be updated for anchored handoffs. The handler acts only on that
exact PDF when it is already in front in Highlights; it never opens files or launches
apps. After a verified jump, Highlights alerts `Page 4 of 44`. When the jump moved from
another page, the alert adds ` · ⌃O back to p. 30` (using the measured departure page
for anchored jumps), and `⌃O` / `⌃I` restore the measured positions when available.

## Internet ping menu bar

Hammerspoon shows internet connectivity as one status item beside the Pomodoro item. The
glyph is the verdict (`✓` usable, `✗` not, `◌` unknown), color is quality (green good,
amber impaired, red broken, gray unknown), and the text is the one fact that explains
the color: a ping count, a latency, or `web`. The red pill means pings are dark and the
web check failed. Counts are always ping evidence; the copy never claims ICMP is
blocked, and it never uses offline wording for the web tier. A single dropped ping never
flips the title, a web verdict stands until the next one lands, and nothing is bold
except the pill, so the Pomodoro item stays primary.

One ping stream feeds both this item and the tmux status bar. Hammerspoon is the
preferred producer: it pings 8.8.8.8 every 10 s with `-W 500` (about 1.5 s on this
macOS), records each reply's RTT, and both displays render the same shared 30-sample
window, so they always agree. `tmux_ping` only reads while a fresh Hammerspoon heartbeat
exists and falls back to pinging when Hammerspoon is not running, broken, or unable to
write. That fallback is ping-only: it can show the slow tier from recorded RTTs, and it
never runs a web check. Handover is self-healing in both directions: Hammerspoon claims
the stream by writing its heartbeat and tmux backs off on its next redraw, while tmux
resumes pinging within about 15 s when Hammerspoon stops. At most one extra ping happens
during a handover. Nobody pings while the Mac is locked: Hammerspoon stops pinging but
keeps refreshing its heartbeat, so tmux does not take over either. With Hammerspoon not
running, tmux keeps working on its own.

The title is a glyph plus a field padded to five code points whenever it shows a count
or a latency (`✓ 27/30`, `✓ 1.4s`), so those titles never jitter. When every one of the
last 30 pings answered and the window is online, the title is just a green `✓` and the
item narrows. The count comes back as soon as a miss enters the window, and it also
shows while a fresh window is still filling (after start or a sleep reset). `web` is a
fixed word, so it is not padded and the item narrows the same way. The count and latency
use Menlo regular; the glyph uses the default menu bar face. Latency uses one decimal
under 10 s (`0.5s`–`9.9s`) and whole seconds above (`10s`). The tooltip names the
header, the ping score (`N of M pings answered (P%)`), and the last round-trip time when
the newest sample was a reply.

Opening the item shows a snapshot taken when it opens: a tier-colored header glyph, a
colored 30-cell history strip (`●` fast, `◐` slow, `○` no reply, `·` empty), the ping
score over its span, the last ping, a web-check row when a verdict is at most 300 s old,
a Network Settings shortcut that opens System Settings → Network, and Copy Diagnostics.
The dropdown stays open while the title keeps updating, and shows fresh details when
reopened. If styled text fails, rows fall back to plain text. If the shortcut cannot
open Settings, it shows a brief alert naming the manual fallback and logs the failure.

To change the size, edit `window_size` in `~/.config/ping_window/config` (chezmoi source
`home/dot_config/ping_window/config`), keep it in 3–99, and both displays switch within
one 10 s tick with no reload. A window older than the new span is not reset by a size
change.

### Title vocabulary

| Tier            | Menu bar                                                         | tmux (exact)                                            |
| --------------- | ---------------------------------------------------------------- | ------------------------------------------------------- |
| online, perfect | green `✓`                                                        | `#[fg=green]✓#[default] \| `                            |
| online          | green `✓` + `29/30` (Menlo, label color)                         | `#[fg=green]✓#[default] 29/30 \| `                      |
| slow            | amber `✓` + `1.4s` (Menlo, label color, padded to 5 code points) | `#[fg=#ffc777]✓#[default] 1.4s \| `                     |
| web             | green `✓` + `web` (menu bar font, secondary label, no padding)   | `#[fg=green]✓#[default] #[fg=#828bb8]web#[default] \| ` |
| lossy           | amber `✓` + `26/30`                                              | `#[fg=#ffc777]✓#[default] 26/30 \| `                    |
| down            | red `✗` + red `29/30`                                            | `#[fg=red]✗#[default] 29/30 \| `                        |
| offline         | white bold `✗ 0/30` on a red pill                                | `#[fg=white,bg=red,bold] ✗ 0/30 #[default] \| `         |
| stale           | gray `◌` + gray `27/30` (or `–`)                                 | `#[fg=#828bb8]◌ 27/30#[default] \| `                    |

Slow is the upper median of the last 3–5 reply RTTs at or above 500 ms, or a fresh
`web=ok` whose TCP handshake is at or above 500 ms while pings are dark. Web is a dark
or lossy ping window with a fresh `ok` web verdict (a single dropped ping stays a green
count; the title says `web` only below 90%). Offline is 3 or more trailing misses once
the web check has failed, or in tmux-only mode where no web checker runs.

### Web check

When Hammerspoon records a missed ping and the session is not paused, it starts an HTTP
check against `http://captive.apple.com/hotspot-detect.html` unless a check is already
in flight or one started in the last 10 s. The check is `/usr/bin/curl` with an 8 s
overall deadline, a 6 s connect timeout, no redirects, and no proxy. A 200 response
whose body contains `Success` is `ok`; any other HTTP response is treated as a captive
portal (`sign-in required?` in the header); a timeout, connect failure, or DNS failure
is `fail`. The handshake time (`time_connect − time_namelookup`) is the web RTT,
comparable to a ping RTT, so `✓ 2.1s` means the same thing on either channel. A verdict
stays current for 15 s, and an in-flight `check=` token lets the last verdict stand
until the next one lands so a re-check never opens a gap that would flash the pill. For
design background on why a working browser can coexist with zero ping replies, see
[Why a working browser can coexist with zero ping replies](https://github.com/bugyi-life/dev--research/blob/main/202611/tmux_ping_false_offline/tmux_ping_false_offline.md).

### Traffic

| Situation                             | Traffic                                                               |
| ------------------------------------- | --------------------------------------------------------------------- |
| Unlocked, tmux client attached        | 1 ping / 10 s                                                         |
| Unlocked, pings failing (Hammerspoon) | 1 ping / 10 s + at most 1 web check / ~10 s (~1–2 KB, under 0.7 MB/h) |
| Locked, tmux client attached          | none                                                                  |
| Unlocked, no tmux client              | 1 ping / 10 s                                                         |
| Hammerspoon not running (ping-only)   | tmux pings 8.8.8.8 every 10 s; no web checks                          |
| Mac asleep                            | none                                                                  |

Web-check traffic is zero on a healthy network. Checks run only after a missed ping, and
never while the Mac is locked or asleep.

### State v2

The shared window lives in `~/tmp/tmux_ping_state`: one LF-terminated line of

```text
<heartbeat> <producer> <sampled> <results>[ <key>=<value>]...
```

`heartbeat` is the producer's latest write, `producer` is `hammerspoon` or `tmux`,
`sampled` is when the newest sample was sent (`0` when empty), and `results` is 1–99
characters of `1` (fast reply), `s` (reply at or above 500 ms), or `0` (no reply),
oldest first (`-` when empty). Optional tokens, emitted in this order and omitted when
absent:

```text
rtt=<ms>[,<ms>]…       1–5 integers: the newest reply RTTs, oldest first
web=<v>,<at>,<ms|->    v ∈ ok|fail|portal; at = epoch the verdict landed;
                       ms = TCP handshake ms
check=<epoch>          a web check started at <epoch> and has not landed yet
```

Unknown keys are ignored. A known key with a malformed value counts as absent; the line
stays valid, and the last occurrence wins. Every write carries `web=` and `check=`
forward unchanged unless that writer is the one setting them. Writers replace the file
atomically, so readers never lock. A window older than the window span (size × 10 s, 300
s by default) is dropped on the next sample, so no window spans a sleep or a long pause.
A v1 four-field line is a valid v2 line.

### Events log and diagnostics

Hammerspoon appends every start, tier change, web-verdict change, and ping/curl tool
error to `~/tmp/ping_window_events.tsv`. Each line is `<time>\t<event>\t<detail>`
(ISO-8601 local time with offset). The file is capped at 2000 lines and trimmed to the
newest 1000 at startup and whenever it grows past the cap. Every event is also mirrored
to the Hammerspoon console.

**Copy Diagnostics** copies a plain-text report to the pasteboard and alerts
`Ping diagnostics copied`. The report is a timestamp, the tier, title, and header, the
raw state line, the ping argv and last ping exit/RTT, the web verdict and its detail,
and the last 20 event lines.

Hold ⌥ while opening the menu for **Preview All States**. It steps the title through
perfect, count, slow, web, lossy, down/checking, offline, offline/portal, and stale for
2.5 s each with an alert naming the label, then restores the live title. The preview
never writes the state file or the events log.

### Troubleshooting

If the title looks wrong while pages still load, run these before the condition clears:

```sh
gw=$(route -n get default | awk '/gateway/{print $2}')
ping -n -c 5 -W 5000 8.8.8.8 | tail -3     # replies 1200+ ms → late; none → lost
ping -n -c 3 -W 1500 "$gw"   | tail -2     # the Wi-Fi/hotspot hop itself
curl -s -o /dev/null --max-time 10 \
  -w 'http %{http_code} connect %{time_connect}s total %{time_total}s\n' \
  http://captive.apple.com/hotspot-detect.html
# 200+fast → ICMP-blind; 200+slow → slow; 000 → outage
```

Then Copy Diagnostics and keep `~/tmp/ping_window_events.tsv`.

### Limits

- tmux-only mode is ping-only: the slow tier works from RTTs, there is no web tier, and
  the pill still fires after 3 trailing misses.
- An outage that starts while showing `✓ web` stays `✓ web` until the next check fails
  (within about 20 s).
- Links with RTT above about 3 s may fail the 8 s web check and show red.
- The cause of ICMP silence (late replies versus a path that drops ICMP) cannot be
  determined from here.

## tmux battery

The Mac's tmux status bar ends with a battery segment after `cpu`/`mem`, so the right
side reads `… cpu 54% mem 86% 󰂀 72%`. The segment is one Nerd Font glyph plus the charge
percent: the glyph fill tracks the level, and the same rule as the rest of the bar
applies — color means something is happening or needs attention, and calm states stay
dim. The palette matches the bar (dim `#828bb8`, amber `#ffc777`, green activity, and
the white-on-red pill).

| State                 | Meaning                    | tmux (exact)                                     |
| --------------------- | -------------------------- | ------------------------------------------------ |
| dim level glyph + `%` | on battery, above 20%      | ` #[fg=#828bb8]<g> #[default]72%#[default]`      |
| amber level glyph+`%` | draining at 20% or less    | ` #[fg=#ffc777]<g> 18%#[default]`                |
| red pill              | draining at 10% or less    | ` #[fg=white,bg=red,bold] <alert> 7% #[default]` |
| green charging glyph  | charging, finishing charge | ` #[fg=green]<chg> #[default]64%#[default]`      |
| dim plug glyph + `%`  | plugged in, not charging   | ` #[fg=#828bb8]<plug> #[default]100%#[default]`  |

The thresholds are `WARN_AT=20` (amber at 20% or less) and `CRIT_AT=10` (red pill at 10%
or less), both inclusive, and warnings apply only while draining: at 7% and charging the
segment shows a green charging glyph and a default-colored `7%`. Percentages always
show, including `100%` on AC, so the segment never appears and vanishes at random.

The data source is one `LC_ALL=C pmset -g batt` fork per 2 s tick, costing about 10–20
ms. On non-macOS hosts, desktop Macs, and whenever no battery line parses (missing
battery, `present: false`, or a bad percent), the script prints nothing and those bars
stay exactly as they are.

Fonts: kitty 0.36 and later bundles the glyphs (`SymbolsNerdFontMono`), so nothing needs
installing on the Mac; any other terminal needs a Nerd Font v3. The
[tmux roost segment](#tmux-roost) is another example of a status display with a separate
service-owned data source.

### Troubleshooting

Run the segment and its data source by hand, then reload tmux from a login shell (the
live Mac server uses `TMUX_TMPDIR=$HOME/tmp/tmux`, which only a login shell sets, so a
bare `ssh hypnos tmux …` cannot reach it):

```sh
~/bin/tmux_battery
LC_ALL=C pmset -g batt
tmux source-file ~/.config/tmux/tmux.conf
```

## tmux roost

During a [Roost closed-lid session](https://github.com/bbugyi200/roost) (see the
[bounded-session overview](https://github.com/bugyi-life/dev--research/blob/main/202611/mac_closed_lid_awake_sessions/mac_closed_lid_awake_sessions.md)),
the Mac's tmux status bar shows a bird glyph and the time left between `mem` and the
battery, so the right side reads `… cpu 54% mem 86% 󱗆 1:42 󰂀 72%`. `~/bin/tmux_roost`
reads the one-line status that roost's daemon rewrites every 5 s at
`/var/run/roost/status` (`off`, or
`on <remaining_s> <ends_at_epoch> <normal|ending|problem>`) and prints nothing when
there is no session, roost is not installed, or the line does not parse.

The
[shared monitoring interface study](https://github.com/bugyi-life/dev--research/blob/main/202612/public_monitoring_interfaces/public_monitoring_interfaces.md)
explains the boundary between the daemon's status and this display.

| State      | Meaning                              | tmux (exact)                                      |
| ---------- | ------------------------------------ | ------------------------------------------------- |
| dim bird   | session running                      | ` #[fg=#828bb8]<bird> #[default]1:42#[default]`   |
| amber bird | 10 minutes or less left, or `ending` | ` #[fg=#ffc777]<bird> 0:08#[default]`             |
| red pill   | the daemon reports a `problem`       | ` #[fg=white,bg=red,bold] <bird> 1:42 #[default]` |

The time left is `ends_at_epoch - now`, rounded down to the minute and clamped at
`0:00`, so a stale file counts down instead of freezing. With no session the script
forks nothing; during one it forks a single `date +%s`. The glyph is nf-md-bird
(U+F15C6), which kitty's bundled `SymbolsNerdFontMono` includes. The status-right
reserve (36 columns) counts the worst-case roost pill, so `cpu`/`mem` survive narrow
clients during a session.

roost's preferences live in `~/.config/roost/config.toml` (Mac only). Every key there is
commented out at its default; `roost config show` prints each value and its source.

```sh
~/bin/tmux_roost
cat /var/run/roost/status
```

## Freeing disk space

Run `reclaim` on any machine. It scans for up to a minute, shows one screen and asks one
question. Nothing is deleted before you answer.

```
 athena                                                281 GiB free of 875 GiB
 ██████████████████████████████████████████████░░░░░░░░░░░░░░░░░░░░░  68% used
 Last run 9 days ago deleted 3.1 GiB

 SAFE                                        rebuilt when needed, or leftovers
  1  Old npx installs             2.1 GiB   14 not used for 30 days
  2  Python tool caches           1.6 GiB   117 in projects idle for a week
  3  Old Claude Code versions     630 MiB   2 older, keeping the current one

 YOUR CALL                                                       gone for good
  4  Bob plugin backups           960 MiB   113 over 14 days old, newest 20 stay
  5  Browsers and models          2.0 GiB   huggingface, idle 44 days

 NEEDS SUDO
  6  Old snap versions            420 MiB   7 disabled

 SLOW                                                other tools' own cleaners
  7  Disk sweeper                       ?   about 4 min, last ran 52 minutes ago
  8  SASE cleanup                       ?   can take 10 minutes or more

 LEFT ALONE
      8.7 GiB  ~/tmp/old_tmp                   yours to judge, idle 71 days
            ?  Muse chats                      incomplete session index

 Enter deletes 1-3 (4.3 GiB). Choose 1 3-8, ?8 for details, or q to quit.
 >
```

- **Enter** deletes only the Safe rows on the screen.
- **Numbers** such as `1 3-5` delete exactly those rows. Anything that is not Safe first
  says what you would lose and asks once more.
- **`?4`** lists the paths, sizes and ages in row 4 and why the rule chose them.

| Command                           | Does                                                    |
| --------------------------------- | ------------------------------------------------------- |
| `reclaim`                         | The screen above. Without a terminal, only the preview  |
| `reclaim apollo`                  | The same on another machine, through `ssh`              |
| `reclaim -n`                      | Preview only                                            |
| `reclaim -n -v`                   | Also lists every path, and why everything else stays    |
| `reclaim --yes`                   | Deletes the Safe rows without asking                    |
| `reclaim --yes --only muse-chats` | Deletes what that rule offers. Repeat `--only` for more |
| `reclaim --need 30G`              | Cleans up without asking until 30 GiB is free, as below |
| `reclaim --where`                 | Only reports what holds the most space                  |
| `reclaim --json`                  | A preview for scripts, or the result of a cleanup       |

`reclaim --help` lists the rule names. With `--yes`, without a terminal or in an agent's
shell, `reclaim` prints `sudo` commands instead of running them. It exits with 0 when
all is well, 1 when a deletion failed or another `reclaim` is running, and 2 for bad
arguments or when it could not check what running programs use. With `-v`, things that
one rule kept for one reason share a line; `--json -v` lists each path.

**`reclaim --need 30G`** is the one command for a full disk. It measures the free space
on the disk that holds your home folder, and `30G` means 30 GiB.

1. It deletes every Safe row, plus the rules Bryan has authorized: `temp-files`,
   `landed-clones`, `browsers-models` and `other-caches`. Small rows are included, and
   this step always finishes. The list is the `authorized` mark in `rules.py`.
2. If that is not enough, it runs `disk-sweeper`, checks again, and then runs
   `sase-cleanup`.
3. If it is still short, it prints the `--where` report.

It exits with 0 when the target is met and 3 when it is not. A deletion that failed is
printed but does not change that. 1 means that another `reclaim` is running or that it
was stopped, and 2 means a safety check failed. It never runs `sudo`.

**`reclaim --where`** deletes nothing. It lists the 15 areas that would free the most,
how long each has been idle, who owns it and what clears it, or says that nobody is
known to. A file with hard links counts only where all of its links are in one area. The
work is shared between up to eight processes and took 34 to 62 seconds on Apollo,
depending on its load. If `--scan-seconds` runs out first, it says so and marks sizes
that are too small with `+`. To name another owner, add a line to `areas.py`.

Every item passes the same checks when it is found and again just before it goes: a real
path inside its rule's folder, old enough, yours, not in use, and not holding a Git
repository. Only `landed-clones` may delete clones, and only when GitHub has every
commit and staged change in them. Just before and after the move it also looks for
repositories that borrow their objects, which can take a minute or two. Items are first
moved into `~/.local/state/reclaim/trash`, checked once more, then deleted. If a run is
interrupted there, the next one shows what is left. Python tool caches stay when they
also hold files their tool did not write, such as saved CI reports.

**To add a rule**, write a finder in `home/lib/reclaim/finders.py` that yields a
`Candidate` for each path, with a `check` for anything the shared guards cannot know.
Add a `Rule` with its tier, folder and age to `rules.py`. In `test/test_finders.py`,
cover the oldest item it keeps and the youngest it deletes. `just test-python` runs the
tests on the default Python and on 3.9, which is what macOS ships.

## Deleting things under `/tmp`

On `athena`, `/tmp` is a **32G tmpfs** — RAM-backed, shared by every numbered sase
workspace, and it has hit `ENOSPC` in practice. Two rules follow from that, and they
matter most for agents, whose shells are initialized from this repo's `~/.profile` and
`~/.config/aliases.sh`.

**1. A cleanup aimed at `/tmp` must reach the real `rm`.** The XDG trash spec requires
the trash to live on the _same filesystem_ as the file, so "trashing" something under
`/tmp` just moves it to `/tmp/.Trash-$UID` and frees zero bytes. There is no longer an
`rm` → `trash` alias in `aliases.sh`, so a plain `rm -rf /tmp/…` is fine today. But
`trash`, `trash-put`, and nvim's file-delete mapping still trash things, and any future
shell that re-aliases `rm` would silently turn every `/tmp` cleanup into a no-op for
space. When in doubt, use `/usr/bin/rm` or `command rm` so no alias or function can
intercept it. `alias r='/bin/rm'` is the shorthand for this.

**2. Trash that does land on a temp filesystem gets purged automatically.**
`~/bin/tmp_trash_empty` empties the trash directories under `/tmp` and `$TMPDIR`;
`~/.profile` runs it in the background with `--periodic` (at most once every 24h). Run
it by hand — `tmp_trash_empty -n -v` to preview, `tmp_trash_empty` to purge — if you
need the space back now.

Agent shells (`SASE_AGENT`, and `CLAUDECODE` sessions too) remove every alias whose
value runs `sudo`, `doas`, or `pkexec`. A command such as `du` can otherwise expand to
`sudo ncdu`; non-interactive shells cannot enter a password, so this only fails and
sends root a security notice. The guard is `~/.config/zsh/agent_alias_guard.zsh`,
sourced at the end of `~/.zshrc`. A PATH shim at
`~/.local/libexec/sase-agent-guard/sudo` also refuses raw `sudo`, `doas`, and `pkexec`
in shells marked by `SASE_AGENT`, `LC_SASE_AGENT`, or `CLAUDECODE`. Tailnet SSH forwards
the `LC_SASE_AGENT` marker so remote agent shells activate the same guard. Refused
commands are recorded in `~/.local/state/sase-agent-guard/blocked.log` (or under
`$XDG_STATE_HOME`). The reviewed `sase sudo` path calls `/usr/bin/sudo` by absolute path
and is unaffected. A human in an agent-spawned shell can still type `/usr/bin/sudo`.

## Crontabs

Every machine's user crontab comes from one place: the `cron:` key in
`home/.chezmoidata.yaml`. Each enrolled machine's crontab holds one block between
`# BEGIN chezmoi-cron` and `# END chezmoi-cron`; `chezmoi update -a` reinstalls that
block when it changes and never touches the lines outside it. Every job runs through
`~/bin/cronrun`, which logs to `~/.local/state/cron/<job>.log` and mails only failures.
Run `cronctl --help` for the full command list.

To change a job:

1. Run `cronctl edit` (or `vcron`). It opens the data in `$EDITOR`, then checks it and
   shows the diff for this machine.
2. Commit and push.
3. Run `chezmoi update -a` on each affected machine, or `cronctl apply <machine>...`
   from any machine.

Check the result with `cronctl status --all`, and read a job's output with
`cronctl logs <job> --machine <machine>`. Never use `crontab -e` for a lasting job, and
never edit inside the managed block: the next sync overwrites it.

The Mac's hourly `sase-update` job runs `~/bin/sase_update_when_idle`, which updates
SASE at most once a day: on AC power, with no agent running, at night or once an update
is overdue and nobody is using the Mac. `sase_update_when_idle --dry-run` prints each
condition and the decision. After a failed update the job keeps failing until one
succeeds, so `cronrun` sends its daily reminder instead of a false recovery.
