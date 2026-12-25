# wispr-flow-media-pause

I built this for myself as a [Wispr Flow](https://wisprflow.ai) user: I use
an external USB audio interface, which doesn't get muted when playing
music/audio/audiobooks — so instead of muting the volume, this **pauses the
media**. You don't miss anything while transcribing via Wispr Flow. Enjoy.

A tiny macOS LaunchAgent: one Swift file, one small optional helper, no
dependencies.

## Why

Wispr Flow has a "Mute music while dictating" setting. It works by setting
the **system mute flag on your default output device** — and many USB audio
interfaces (Arturia MiniFuse, and anything else whose output level is a
hardware knob) expose **no mute control to macOS at all**. On those devices
Wispr's mute call fails with `kAudioHardwareBadObjectError`, the failure is
silently ignored, and your music plays straight through dictation and bleeds
into the microphone.

You can verify whether your interface is affected: with it selected as
output, press a volume key. If you get the "no control" HUD instead of a
moving volume bar, macOS has no software mute for that device and Wispr's
feature cannot work on it.

This tool sidesteps the whole problem: instead of muting the output device,
it **pauses the player** (Spotify, Apple Music and, optionally, browser tabs
such as YouTube) and resumes it afterwards. That works on any output device — and pausing is arguably nicer
than muting anyway, since you don't lose a chunk of the track.

## How it works

- Tails Wispr Flow's own log (`~/Library/Logs/Wispr Flow/main.log`) for the
  two lines Wispr emits around every dictation — reacting to what Wispr
  actually did, rather than guessing from hotkeys:
  - start: `Acquired recording mutex for startRecording`
  - stop: `audioRecorder: Stopping audio capture`
- Newer Wispr Flow builds (seen on 1.6.1948) no longer write that log at
  all. For those, `--trigger mic` instead checks every 150 ms whether **Wispr
  Flow itself** is capturing audio input (CoreAudio's per-process state,
  matched on bundle ID `com.electron.wispr-flow*`). It only reads whether the
  mic is in use, never any audio. Calls, Siri and other apps using the mic
  don't trigger it.
- For the lowest delay, `--trigger key` reacts to your Wispr dictation shortcut
  itself; see [Low latency](#low-latency---trigger-key).
- On start: checks Spotify and Apple Music via AppleScript (each check
  guarded with `if application "X" is running`, so it can never launch a
  player), pauses whichever are playing, and remembers exactly which.
- On stop: after a short delay (default 700 ms), resumes **only** the apps it
  paused — and skips any you manually resumed mid-dictation. If nothing was
  playing at start, it does nothing at stop: it will never start music you
  had stopped.
- Rapid stop/start (re-dictating immediately) keeps music paused with no
  blip. A generation counter discards stale in-flight queries, and (log
  trigger only) a 15-minute failsafe force-resumes if a stop is ever missed,
  so audio can't stay paused forever.
- Survives Wispr's log rotation (`tail -F`).
- On headphones (AirPods, etc.) music can't bleed into the dictation mic, so
  pausing is pointless — `--skip-output` skips it when the **current default
  output device's name** matches a comma-separated substring list, checked
  fresh on every start marker (stop still resumes normally, in case you
  switched output mid-dictation). Install with it via
  `./install.sh --skip-output AirPods`, and run `--probe` first to see the
  exact device name to copy.

## Install

Requires the Xcode Command Line Tools (`xcode-select --install`) for
`swiftc`.

```bash
git clone https://github.com/kierzio/wispr-flow-media-pause.git
cd wispr-flow-media-pause
./install.sh
```

That compiles the daemon to `~/.local/bin/wispr-media-pause`, installs a
LaunchAgent to `~/Library/LaunchAgents/`, and starts it. No sudo.

**Newer Wispr Flow?** Dictate once, then run
`ls ~/Library/Logs/"Wispr Flow"/main.log`. If there is no such file, install
with the mic trigger instead (macOS 14.2+):

```bash
./install.sh --trigger mic
```

**Fastest, and with YouTube** (macOS 14.2+; works on newer Wispr Flow builds
too):

```bash
./install.sh --trigger key --now-playing
```

**First run:** the first time it actually pauses a player, macOS shows a
one-time Automation permission prompt ("wispr-media-pause wants to control
Spotify") — approve it. Because of that prompt, the very first dictation's
pause may not land; every one after will. If a prompt was ever denied:
System Settings → Privacy & Security → Automation → `wispr-media-pause` →
enable the player app(s).

Then turn **off** Wispr Flow's own "Mute music while dictating" setting so
the two mechanisms never stack on devices where Wispr's mute does work.

## Low latency: `--trigger key`

The other triggers wait for Wispr to start recording, then launch
`osascript`, then wait for the player to fade out. This one:

1. Watches the shortcuts that start a dictation, read from Wispr's own
   settings (Fn by default; custom keys work, mouse buttons fall back to the
   mic state). It reads key state only for those keys and needs no Input
   Monitoring permission.
2. **Mutes the output immediately**, then sends the pause, and unmutes once
   every player reports it has paused. Spotify alone takes about 0.3 s to do
   so. Everything playing goes silent at the same moment.
3. Uses the mic state, as in `--trigger mic`, to tell when dictation ends. If
   the mic never opens, the press was not a dictation and media resumes.

Measured on a MacBook Air (macOS 26.6.2) with simulated key presses, the mute
usually lands 1-4 ms after the press is noticed (under 10 ms in every run
once warmed up), and presses are polled every 10 ms.

Worth knowing:

- The mute covers **all** sound on that output, for about 0.1-0.3 s (at most
  0.7 s), and only if something was playing. `--no-mute` turns it off.
- Outputs without a software mute, such as many USB interfaces, skip the
  mute, so you hear the player's own fade-out.
- If the tool is stopped or crashes mid-mute, the output is unmuted on exit or
  at the next start. An output you muted yourself is left alone.
- Any press of the shortcut pauses media briefly, including Fn+arrow keys.
- `--resume-delay-ms` is not used; media resumes when Wispr releases the mic.

### Browser audio: `--now-playing`

With `--trigger key`, also pauses any other app macOS lists as a media player:
YouTube in Chrome, for example. No browser extension, setting or permission is
needed. Only the apps that were playing are paused, and only those resume.

This relies on Apple's private MediaRemote framework, reached through
`/usr/bin/perl` because macOS 15.4+ only answers Apple-signed processes (the
technique comes from
[mediaremote-adapter](https://github.com/ungive/mediaremote-adapter)). A macOS
update could break it; Spotify and Apple Music would keep working. If several
tabs of one browser play at once, only the one the browser presents to macOS
is paused.

## Check it's working

```bash
~/.local/bin/wispr-media-pause --probe   # player/permission health check
tail -f ~/Library/Logs/wispr-media-pause.log
```

Play some music, dictate with Wispr, and watch the log:

```
[2026-08-15T19:14:54Z] start: paused Spotify
[2026-08-15T19:14:58Z] stop: resumed Spotify
```

## Flags

| Flag | Default | Purpose |
|---|---|---|
| `--trigger <log\|mic\|key>` | `log` | what signals a dictation: Wispr's log, Wispr Flow capturing the mic (for Wispr builds that no longer write the log), or the dictation shortcut (fastest) |
| `--now-playing` | off | also pause browsers and other media apps. Key trigger only |
| `--no-mute` | off | don't mute the output while players react to the pause. Key trigger only |
| `--log <path>` | `~/Library/Logs/Wispr Flow/main.log` | log file to tail (point at a scratch file to test) |
| `--resume-delay-ms <n>` | `700` | delay before resuming after a stop. Log and mic triggers only |
| `--failsafe-min <n>` | `15` | force-resume after this long if still paused; `0` disables. Log trigger only |
| `--probe` | — | print each player's state, the default output, and which apps are capturing the mic, then exit |
| `--skip-output <list>` | — | skip pausing when the default output device name matches any comma-separated substring, e.g. `"AirPods"` — for headphones, where music can't bleed into the mic |

## Limitations & risks (honest ones)

- **The log trigger depends on two exact strings in Wispr Flow's log** (verified against
  Wispr Flow 1.6.531). If a Wispr update rewords them, this breaks
  *silently* — music just plays through dictation again. To check: dictate
  once, then grep Wispr's `main.log` for the two marker strings above; if
  they're gone, update the constants in `main.swift`; if the file itself is
  gone, use `--trigger mic`.
- **The mic trigger depends on Wispr Flow's bundle ID** starting with
  `com.electron.wispr-flow`. To check: run `--probe` while dictating; it
  lists the bundle ID of every app capturing the mic.
- **Spotify and Apple Music only, unless you add `--now-playing`** (key trigger
  only). AppleScript can't reach browser audio.
- **Why not the system now-playing layer (MediaRemote) for everything?** It would be
  app-agnostic, but as of macOS 26 it no longer works for normal processes:
  reads report no session even while music is audibly playing, and commands
  are accepted but silently dropped. Verified live before switching to
  AppleScript. (Beware when testing that path yourself: with nothing
  playing, a dropped command is indistinguishable from a working one.)
  `--now-playing` gets around this with a helper, but stays opt-in.
- **Wispr Flow now has its own experimental "Pause music while dictating"**
  (Settings → Experimental). If that does the job for you, you don't need this
  tool. Don't run both.
- Log trigger tested on macOS 26.5.2 with Wispr Flow 1.6.531; mic trigger
  tested with Wispr Flow 1.6.1948; key trigger tested on macOS 26.6.2 with
  Spotify and YouTube in Chrome.

## Uninstall

```bash
./uninstall.sh
```

Removes the LaunchAgent, binary and helper; leaves
`~/Library/Logs/wispr-media-pause.log` behind for reference.

## License

MIT — see [LICENSE](LICENSE).
