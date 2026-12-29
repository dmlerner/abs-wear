# audio_service 0.18.19, patched for booksync (todo fdtg, 2026-11-28)

Copied from pub.dev (example/ and test/ left out). Only change:
`android/src/main/java/com/ryanheise/audioservice/AudioService.java`.

**Bug:** with `androidStopForegroundOnPause` (required by `androidNotificationOngoing: true`),
every pause took the service out of the foreground. Android 12+ refuses to start a foreground
service from the background, so a resume while the app wasn't on screen (the player resuming itself
after keyboard/voice input, Assistant or an alarm; a resume from the watch's media controls) left it
playing as a plain started service. About a minute later the system stopped the "idle" service
(`am_stop_idle_service`), then froze the app (`am_freeze`) and the audio stopped. On the Pixel Watch
that looked like the book pausing itself every minute or so.

**Patch:** on pause the wake lock is released at once but the service leaves the foreground only
after 10 minutes paused (Media3 keeps its service up after a pause for the same reason). A resume
within that window needs no new foreground start. `startForegroundService`/`startForeground` that the
system refuses no longer abort `enterPlayingState` (the wake lock and session still get set up).

To upgrade audio_service: re-copy the new version and re-apply the diff against pub.dev's copy.
