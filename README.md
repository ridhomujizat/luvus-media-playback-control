# Media Playback Control — a luvus module

What's playing, and ◀◀ ▶ ▶▶, without leaving the terminal. Reads macOS **Now
Playing**, so it works with whatever is actually making sound — Music, Spotify,
a browser tab — not one hardcoded app. The spectrum is a real FFT of the system
audio, not an animation.

![The bar widget and the MEDIA dock, both live](docs/screenshot.png)

```
top-right bar
  ♪ Mind Games — Sickick   ◀◀ ▶ ▶▶   0:10/4:19

sidebar
  MEDIA
      █▆▂▁
      ██████▃▄▅▅▇▃▂▃          16 bands × 3 rows, real FFT
      ███████████████▇
    ♪ Mind Games            ── click ──▶  focus the player
      Sickick                    right-click ──▶  seek, shuffle, repeat
      ▓▓░░░░░░░░ 0:10/4:19
      ◀◀          prev
      ▮▮         pause      ── click ──▶  each row is its own button
      ▶▶          next
```

## Install

```sh
go build -o bin/spectrum ./spectrum          # `module link` skips [[build]]
luvus module link "$PWD"                     # absolute path
luvus bar move --id nowplaying --region top-right
luvus ui dock move --id media --side left
```

Needs **macOS 14.4+** (Core Audio process taps) and **Go** to build the spectrum
analyser. `luvus module install` runs the build for you; `module link` does not,
hence the first line. Everything else is vendored or Apple's own.

The two `move` lines are needed because a linked module's surfaces are not
placed automatically. **A sidebar holds at most 3 docks**; if yours is full the
move returns `sidebar is full (max 3 docks)` and MEDIA silently never appears —
move something to the other side first.

## How it reads Now Playing

On macOS 15.4+ Apple put `MRMediaRemoteGetNowPlayingInfo` behind a private
entitlement, so an ordinary process gets nothing back. The way around it is
**[ungive/mediaremote-adapter](https://github.com/ungive/mediaremote-adapter)**
(BSD-3, vendored under `vendor/`, same as boring.notch does): a Perl script that
`DynaLoader`s a small framework into Apple's own signed `/usr/bin/perl`, so the
entitlement check passes. Nothing here is entitled, signed, or installed.

That is also why this module is Perl and hardcodes `/usr/bin/perl` — the
dependency is not "a perl", it is *that* perl. Homebrew's would fail the check.

`media.pl test` verifies the trampoline still works on your macOS build. If
Apple ever closes the hole, that check goes red and the module stops, which is
the honest failure mode.

## How it stays current

`[[startup]]` launches one detached watcher per session, which reads the
adapter's `stream` — MediaRemote push notifications, not polling. But the
stream only fires on *real* changes; it does not tick, so the elapsed counter is
extrapolated locally (`elapsed + (now − timestamp) × rate`) and re-rendered once
a second while playing.

Every push is skipped when the rendered bytes are unchanged, so **a paused or
idle player costs nothing** — measured 0.01s of CPU over 6 seconds paused,
versus a push per second while playing.

Skipping a track makes the player report blank metadata for a beat before the
next one lands. Drawing that would flash "nothing playing" between every song,
so an empty payload is held for 1.5s before it is believed — long enough to ride
out a change, short enough that a real stop still registers.

The watcher is detached, so nothing would otherwise reap it when luvus quits.
It notices by watching its own `luvus` calls fail twice in a row, and exits.

## Layout

| | |
|---|---|
| `luvus-module.toml` | manifest — 1 bar, 1 dock, 9 actions, 3 settings |
| `media.pl` | watcher, renderer, controls, self-check |
| `spectrum/` | Go: Core Audio tap + FFT, built to `bin/spectrum` |
| `vendor/` | mediaremote-adapter, verbatim, with its BSD-3 LICENSE |

One file because the language was already free: the adapter forces the Perl
dependency, `JSON::PP` is core, and `select()` on the event stream with a
timeout is the thing that makes the once-a-second tick cost no extra processes.
A shell version would need a second process just for the timer.

## Settings

Five. Two of them replaced five vaguer ones; the source pair and the source-row
toggle came later.

| key | default | |
|---|---|---|
| `performance` | `balanced` | `smooth` / `balanced` / `low` — redraw cadence (16 / 10 / 4 fps) |
| `spectrum` | `medium` | `off` / `short` / `medium` / `tall` — height in dock rows (0 / 2 / 3 / 4) |
| `source` | `auto` | `auto` / `apple-music` / `spotify` / `custom` — which app to follow |
| `source_bundle` | *(empty)* | bundle id used when `source = custom` |
| `show_source` | `true` | source row above the spectrum, which is also the pin control |

**They apply immediately.** luvus passes settings in the environment, but only
at spawn — and the watcher outlives every change you make. So the environment
seeds the values and `settings.json` is polled for changes afterwards; flipping
`spectrum` stops or restarts the analyser in place, no restart needed.

### Following one app

`auto` shows whatever holds Now Playing, which is fine until a browser ad or a
video steals the slot mid-song and overwrites your track. Pinning a source makes
everything else invisible: a foreign payload is treated exactly like an empty
one, so the grace period holds your track rather than letting the intruder
through.

The dock's first row names the app being followed and whether it is locked to
it — `○ Spotify` while following anything, `◉ Spotify` when pinned — and
clicking it pins or unpins. It is drawn even when nothing is playing, so a pin
to the wrong app is always recoverable from the dock rather than only from
Settings. Turn it off with `show_source`.

**You never need to look up a bundle id.** The title row's right-click menu
offers “◉ Follow Brave Browser” — naming whatever is playing right now —
and writes `source = custom` plus the id for you. “○ Follow any app” puts it
back. The named options exist for the two common cases; the list is short on
purpose, because a hardcoded bundle id that turns out to be wrong is
indistinguishable from the feature being broken.

Transport follows the pin too. MediaRemote sends to whatever *it* thinks is
playing, which is not necessarily your pinned app — so for apps with an
AppleScript media dictionary (Music, Spotify) the command is addressed to the
app directly, falling back to MediaRemote for everything else.

A source change is applied to what is already on screen, via a one-shot
`adapter get`: the stream only speaks when something changes, so switching
would otherwise leave the old app's track showing, or blank the widget until
the next song.

## The spectrum is real

Sixteen bands, three dock rows tall, each bar the magnitude of an actual
frequency range of whatever your Mac is playing right now. No randomness, no timers driving the shape, nothing
simulated — kill the audio and the bars fall to the floor because the FFT says
so.

```
spectrum/          Go, built to bin/spectrum, runs as its own process
  tap.m            Core Audio process tap -> mono ring buffer   (the only ObjC)
  analyze.go       Hann window -> FFT -> log bands -> smoothing (pure Go)
  main.go          one line of normalized floats per frame, on stdout
media.pl           reads those lines, draws them
```

**Capture.** macOS 14.4+ can tap system output without a virtual device:
`AudioHardwareCreateProcessTap` with a global `CATapDescription`, wrapped in a
private aggregate device so an IOProc can be attached. The tap is `unmuted`, so
it never touches what you hear, and `private`, so it never appears as a device.
Audio arrives at 48 kHz stereo float32 and is downmixed to mono in the callback.
This works from a plain unbundled binary — no entitlement, no prompt.

**Analysis.** 2048-point Hann-windowed FFT (radix-2, hand-rolled, no
dependency), so 23 Hz bins at 43 ms latency. Bands are spaced by equal
*frequency ratio* from 40 Hz to 16 kHz — equal-Hz spacing would hand fifteen of
sixteen bars to treble nobody can distinguish. Each band takes the mean power of
its bins, converts to dB, and gets ~3 dB/octave of tilt above 200 Hz, because
recorded music sheds roughly that much per octave and without it every treble
bar sits on the floor. Attack 0.55, decay 0.80: quick to rise so transients
read, slower to fall so silence glides down instead of snapping.

**Height.** One row of block glyphs gives only 8 levels, so the display is
stacked: the chosen number of rows share one value, 8 levels each, 24 in total at
the default. `-mindb -62 / -maxdb -26` is calibrated against real playback so
that peaks reach the top row and the median sits mid-stack — a wider window
pins everything to the bottom row and wastes the height. Both are flags on
`bin/spectrum` if your listening level differs.

Note the dock is that many rows + 6 tall and **module docks do not
scroll** — raising it far can push the transport strip off a short sidebar
slot.

**It captures system output, not the Now Playing app.** Whatever is actually
making sound drives the bars, even when a different app owns the media keys.

### Proving it is real

`spectrum/analyze_test.go` drives the analyser with synthetic signals, so the
claims are checked rather than eyeballed:

| test | what it pins down |
|---|---|
| `TestToneLandsInItsOwnBand` | 60/250/1k/4k/9k Hz each peak in the band the log spacing predicts |
| `TestBassMidTrebleAreOrdered` | 80 Hz in the lower third, 8 kHz in the upper third, strictly ordered |
| `TestNeighbouringBandsStayQuiet` | a pure tone does not smear across the display |
| `TestSilenceDecaysToZero` | silence reaches exactly zero — and takes more than one frame doing it |
| `TestAttackIsFasterThanDecay` | rise beats fall, so the decay is a glide not a cut |
| `TestNoiseFillsEveryBand` | no band is silently empty from collapsed bin edges |
| `TestBarsStayInRange` | 8× full scale still yields 0..1, no NaN |

Substituting random values for the FFT output — the implementation the brief
rules out — fails five of the nine. That is the check that the suite has teeth.

```sh
cd spectrum && go test -v
```

### Cost

Measured over 15s of playback at `balanced` (10 fps):

| | CPU |
|---|---|
| analyser (capture + FFT) | **0.7%** |
| watcher (Perl) | 2.8% |
| luvus server | 2.7% |

The analysis is nearly free; almost all of it is spawning `luvus` ten times a
second to push the rows. `performance` is the knob — `low` cuts that to four,
and still looks alive. With `spectrum = off` the dock only redraws when the
clock changes, back to roughly one push a second.

## What depends on the app, not on this module

Now Playing is a request, and apps answer only what they implement:

- **Seek is often refused.** Chromium-based browsers reject it — you get a toast
  saying so. Music and Spotify accept it.
- **Shuffle and repeat** are accepted by apps that have those concepts; for a
  browser tab they are a no-op.
- **Artwork cannot be shown.** luvus has no graphics protocol: panes run a
  vendored `alacritty_terminal` parser whose only kitty support is the *keyboard*
  protocol, and DCS hook/put/unhook (the sixel path) is `unhandled`. Bar segments
  and dock rows are text, so `artworkData` is ignored. The spectrum works because
  block glyphs are text; a JPEG is not.
- **Focus needs Automation permission.** `open -b` no longer raises a running app
  on recent macOS (verified on 26.5), so focusing goes through AppleScript, and
  macOS will prompt the first time.

## Gotchas found the hard way

- **Bar widget ids are bare.** `--id nowplaying`, not
  `--id media-playback-control:nowplaying` — though the config file stores
  the namespaced form.
- **A segment's `action` must name an action declared in this manifest**, or the
  whole push is rejected with `module ... has no action X`. `media.pl test`
  cross-checks the renderer's action ids against the manifest for exactly this.
- **A dock row has exactly one click target.** A click hands the module
  `ROW_INDEX`, `ROW_TEXT` and `ROW_VALUE` — no column — so three glyphs sharing
  a row can only ever run one action. Extra actions come from the right-click
  menu, never from position in the text. Hence one transport control per row;
  the whole row is then the hit area, which beats aiming at a narrow glyph. The
  bar can do a horizontal strip because bar *segments* each carry an action.
  Each row is glyph-left, label-flush-right, padded to the spectrum's width, so
  the labels line up with each other and with the block above them.
- **The `progress` segment type cannot be built.** Its inner `value` (a `u64`) is
  shadowed by the shared optional `value` (a `String`) that every segment
  carries, so a number gives `expected a string` and a string gives
  `missing field value`. Hence the hand-drawn `▓░` bar in the dock.
- **`badge` segments take `text`**, not `badge`.
- **Bar segments are concatenated with no padding.** Adjacent text segments run
  together (`♪Title— Artist`), so every gap has to be a leading space you put
  there. Only `separator` brings its own spacing.
- **Avoid emoji-presentation glyphs in the bar.** `⏮⏸⏭` (U+23EE/23F8/23ED) are
  drawn two cells wide but measured as one, so the widget overflows and eats the
  character after it — the clock renders as `:37/3:54`. The geometric shapes
  `◂◂ ▮▮ ▸▸` have no emoji form, so drawn and measured width agree.
- **Enum options that look like numbers cannot be set.** `luvus module settings
  <id> spectrum 2` parses `2` as a number, which never matches the string option
  `"2"`, and the write is refused with `expects one of its options`. Hence
  `off/short/medium/tall` rather than `off/1/2/3`.
- **Settings reach a running command only at spawn.** A long-lived watcher has
  to poll `$LUVUS_MODULE_CONFIG_DIR/settings.json` itself, or every toggle looks
  broken until the user restarts it.
- **Seed settings by scanning `LUVUS_SETTING_*`, not from a hand-written list.**
  A list silently forgets whichever setting was added last, and an unseeded one
  sits at its code default in every spawned process — which reads as the feature
  being ignored. Reading `settings.json` afterwards also makes verbs run straight
  from a shell agree with what luvus shows.
- **File-scope `my $x = ...` runs in file order.** Anything called above its
  declaration sees `undef`, with no warning until it is used. Bitten twice here:
  once by a glyph table, once by the settings path.
- **The `separator` segment draws a dot.** If you do not want a `·` in the bar,
  do not use it — space the segments yourself with leading spaces, which you have
  to do anyway.
- **`state` accepts** `working · blocked · idle · done · unknown`, nothing else.
- **`ui dock push` is lenient** — it returns `ok` for rows it will not render,
  and one malformed row makes the whole push a silent no-op. Rows here are built
  with `JSON::PP->encode`, never string concatenation.
- **`luvus module link` does not re-read a changed manifest.** After editing it:
  `luvus module unlink media-playback-control && luvus module link "$PWD"`.

## Debugging

```sh
/usr/bin/perl media.pl test                       # 65 checks, non-zero if any fail
/usr/bin/perl media.pl dump                       # exactly what the bar and dock get
luvus module log media-playback-control     # what the actions did
cat ~/.luvus/modules/state/media-playback-control/daemon.log
```

`dump` matters because there is no way to read a dock's content back out of
luvus, and `ui dock push` answers `ok` even for rows it will not render.

The watcher's own stdout goes to `daemon.log` in the module state dir, not to
`module log` — it is detached, so luvus is not capturing it.

## Credits

[ungive/mediaremote-adapter](https://github.com/ungive/mediaremote-adapter) by
Jonas van den Berg, BSD-3-Clause — `vendor/LICENSE`. Found via
[boring.notch](https://github.com/TheBoredTeam/boring.notch), which solves the
same entitlement problem the same way.
