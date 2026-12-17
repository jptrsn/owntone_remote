# PR #117 device-verification captures (Pixel 6, 2026-12-16)

Two system volume-panel captures taken under otherwise identical
conditions (home screen foreground, app backgrounded, panel opened via a
volume keypress with `adb shell input keyevent`):

| File | Time | Build | What it shows |
|---|---|---|---|
| `before-cast-row.png` | 17:09 | 0.3.1 (release, pre-fix) | **Two** slider columns: the Cast glyph row (Chromecast icon — the reported "cast volume control") next to the music-note (STREAM_MUSIC) slider |
| `after-no-cast-row.png` | 18:42 | `fix/remove-cast-volume-control` @ `d09bef3` (debug) | **One** slider column: the music-note slider only — no cast row |

A third capture (19:09, post-fix build, taken after a volume-DOWN key
press with the app backgrounded) shows the same single-column panel and
is the panel referenced by the backgrounded-key routing evidence in
`docs/SESSION-LOG.md` (2026-12-16 device-pass entry); it is identical in
panel content to `after-no-cast-row.png` and is not committed to avoid
duplication.

The session-state evidence (pre-fix `volumeType=REMOTE,
controlType=FIXED, max=100` vs post-fix `volumeType=LOCAL,
controlType=ABSOLUTE, max=0, current=0`, no volume provider) comes from
`adb shell dumpsys media_session` and is quoted in the session log.
