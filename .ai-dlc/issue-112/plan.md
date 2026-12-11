# Plan — issue #112 (Outputs screen: drop the playing-guard confirm on enable; hide volume UI of unselected outputs)

Run: attended host session 2026-12-11 (user present and directing; the user is
the issue reporter). Base: `develop` @ `6a590f4`. Branch:
`fix/issue-112-outputs-ux`. The OpenHands software factory is NOT running on
this project (user statement 2026-12-11): this session plays orchestrator +
builder; an independent subagent adversarially reviews this plan before build,
and a separate independent subagent reviews the PR before merge (review-
integrity hard rules, PROCEDURE.md).

## INTENT

Issue #112 records two user decisions (2026-12-11), each reversing an earlier
decision — the docs must record the reversal so nobody "restores" the old
behaviour:

1. **Unguarded enable** — enabling an output while the server plays applies
   immediately; no "Server is playing" confirm dialog. Reverses the
   2026-10-22 playing-guard decision (scoped to enabling by issue #20;
   `docs/SCREENS.md` "Interaction design"). The PIN dialog for protected
   outputs stays — it is authentication, not a guard.
2. **Volume UI hidden for unselected outputs** — rows with
   `selected == false` render no volume slider and no numeric label. Reverses
   issue #19's "disabled (but visible)" OwnTone web-UI parity. Selected
   outputs keep slider + label + drag-state + commit-on-release. The row's
   semantics label drops the volume clause for unselected rows.

Acceptance criteria → R-ID → planned test:

| Issue AC | R-ID | Test |
|---|---|---|
| Enable while playing applies immediately — no dialog, one `/outputs/set` full-list | R-09 | T1 |
| Protected output: PIN dialog still precedes enable; no playing confirm anywhere | R-09 | T2 (+ existing controller-level wrong-PIN test `outputs_controller_test.dart:276-291`, unchanged) |
| Unselected rows render no slider, no numeric label; selected row keeps a live slider + label | R-09 | T3, T4 |
| Row semantics: volume clause only on selected rows | R-09 | T5 |
| Selected outputs unchanged (slider value, drag-state, commit-on-release) | R-09 | T3, T4 |
| Paused-path enable stays functional with no dialog | R-09 | existing `R-09 selection` test (unchanged; a dedicated paused no-dialog test was dropped as redundant — review round 1, finding 3) |
| Last-deselect confirm + stop flow unchanged (issue #20) | R-09 | the five existing #20 tests stay green, untouched |
| Docs + tests updated in the same PR; gates green | — | gates + PR body |

## APPROACH

File set (stays inside the issue's scope; no "while we're here" edits):

1. **`lib/src/ui/outputs_screen.dart`**
   - Delete `_withPlayingGuard` (lines 70–111) entirely. Its only caller is
     the enable path of `_onCheckbox`; with no decision to make on enable,
     the enable path no longer refetches player state. `_lastDeselectFlow`
     keeps its fresh-read + server-side stop (issue #20) untouched.
   - `_onCheckbox` enable path becomes: protected (`has_password ||
     needs_auth_key`) → new `_enableProtected` helper (PIN dialog →
     `outputs.enableWithPin`, bail on null/empty PIN); unprotected →
     `outputs.toggle(o.id)`. The `player` parameter stays (the deselect
     path uses it via `_lastDeselectFlow`).
   - `_OutputRow`: the numeric label (`SizedBox(width: 36 …)`, lines
     352–359) and the `Slider` (lines 370–380) render **only when
     `output.selected`**. Rendered sliders gate on `enabled` alone — the
     old "do not simplify back to `enabled` alone" trap comment (lines
     362–369) is replaced by the new contract comment citing issue #112
     (slider presence follows `selected` from the live slice; when rendered,
     the slider is always on a selected output).
   - Row `Semantics` label (lines 307–310): selected →
     `'<name>, <type>, selected, volume N'`; unselected →
     `'<name>, <type>, not selected'` (no volume clause).
   - Reword the multi-deselect branch comment (lines 124–129) so it no
     longer points at `[_withPlayingGuard]` (the reference dies with the
     method — review round 1, finding 2); the issue-#20 "silent
     multi-deselect" contract it carries survives, now cross-referencing
     the unguarded-enable decision (issue #112).
   - Class doc (lines 14–20): "Per-output volume sliders commit one …"
     becomes "Volume sliders on selected rows commit one
     `PUT /api/player/volume?output_id=…` on release (drag-state pattern,
     spike Finding 14)."
   - No conditional padding or layout tricks: an unselected row is simply
     shorter (Row-only column inside the same card). The pre-existing
     drag-state edge (a WS selection flip mid-drag leaves `_draggingId`
     set) behaves identically before and after — out of scope, unchanged.
2. **`lib/src/outputs/outputs_controller.dart`** — doc-comment only; no
   behavior change, no controller-test change. The `toggle` doc (lines
   151–154) ends "The playing-guard confirmation lives in the UI, not
   here." — false once the guard is deleted (review round 1, finding 1;
   grep-verified the only other guard reference in `lib/`). Replace that
   sentence with the recorded reversal, e.g. "Enabling is unguarded
   (issue #112, user decision 2026-12-11): no confirmation lives here or
   in the UI; the last-deselect confirm + stop are UI-side (issue #20)."
   A comment on code this change makes incorrect is not scope creep.
3. **`test/outputs_screen_test.dart`**
   - Fixture: player/stop/volume machinery stays (the #20 tests need it);
     update the two stale doc comments (lines 17–18 "so the screen's guard
     … can be exercised"; lines 61–62 "issue #19" disabled-slider note).
   - Replace group `playing guard on enabling (unit 004, user decision
     2026-10-22)` (lines 343–433, four tests) with group
     `R-09 enabling is unguarded (issue #112)`: T1, T2. The old group's
     paused test is NOT carried over — it covers the same paused-path
     behaviour as the existing `R-09 selection` test, and its only unique
     assertion (the playing-dialog string's absence while paused) is
     vacuous post-#112 and pinned on the playing path by T1 (review round
     1, finding 3; wording per round-2 NIT).
   - Replace group `R-09 volume control disabled for unselected outputs
     (issue #19)` (lines 607–696, two tests) with group
     `R-09 volume UI hidden for unselected outputs (issue #112, supersedes
     #19)`: T3, T4, T5.
   - Update the rendering test (lines 212–239): numeric labels only for
     selected rows — `'50'` findsOneWidget (Alpha, selected); `'60'`/`'70'`
     findsNothing (Beta/Gamma unselected). Names/types/checkboxes/lock
     marker assertions unchanged.
   - Groups `R-09 selection`, `R-09 PIN flow`, `R-09 conditional deselect
     guard (issue #20)` untouched.
4. **`docs/REQUIREMENTS.md`** — R-09 acceptance bullet (lines 133–135):
   replace the "disabled (but visible)" clause with "volume UI (slider +
   numeric label) **hidden** for every output where `selected == false`
   (issue #112, superseding #19's disabled-but-visible); slider presence
   follows the live `outputs` websocket update, not just the initial fetch".
   The #20 bullet (lines 136–140) and the R-N7 supervised note (lines
   141–142) stay verbatim.
5. **`docs/SCREENS.md`** — Outputs section: layout item 3 (lines 215–218:
   numeric label + slider become selected-rows-only); semantics bullet
   (lines 223–225: volume clause only for selected rows); replace the
   "Playing-guard dialog on enabling" bullet (lines 242–246) with "Enabling
   is unguarded (issue #112, user decision 2026-12-11 — supersedes the
   2026-10-22 playing-guard decision): while the server plays, enabling an
   output redirects/duplicates live audio onto it and the change applies
   immediately — no confirm. Protected outputs still go through the PIN
   dialog (authentication, not a guard)."; States table rows (lines 273,
   275): "checkboxes + sliders enabled/disabled" → sliders scoped to
   selected rows.
6. **`docs/SESSION-LOG.md`** — append the unit entry (gate 5); lands in the
   final commit per the factory-developer mapping (PROCEDURE.md).

Deliberately NOT touched: `docs/RELEASE-NOTES.md` (its
"disabled-but-visible" line at 155 is the historical record of what v0.1.0
shipped — history is not rewritten; the change lands in the next release
cut's notes); `ARCHITECTURE.md:187`, `PLAN.md` D20, `REQUIREMENTS.md` R-06
lines (SystemUI media-tile output-row context — unrelated to this screen);
the PIN dialog widget; all #20 deselect behaviour.

## TESTS

All in `test/outputs_screen_test.dart`, fakes only (`test/fakes/`), no
network, no `live` tag. Names cite R-09 + issue #112.

- **T1** `R-09 enabling is unguarded (issue #112)` ›
  "playing: enable applies immediately — no dialog, one /outputs/set with
  the full list" — fixture `state=play` (WS-notified); tap Gamma's checkbox
  → `find.text('Server is playing')` findsNothing; `fx.setCalls` has length
  1, `['a', 'c']`; Gamma's checkbox flips true. (Replaces the old
  guard-dialog tests 1, 2 and 4; regression hole: re-adding any playing
  dialog fails this test.)
- **T2** same group › "playing + protected: PIN dialog precedes the
  enable; no playing confirm anywhere" — tap Beta (protected) while
  playing → `PIN for Beta` dialog shown, no 'Server is playing' text; enter
  PIN → Unlock → one per-output PUT `{selected: true, pin: …}`; Beta
  checkbox true. (Pins that guard removal did not swallow or reorder the
  PIN path.)
- **T3** `R-09 volume UI hidden for unselected outputs (issue #112,
  supersedes #19)` › "unselected rows render no slider and no numeric
  label; selected row keeps a live slider" — exactly one `Slider` widget
  (Alpha, value 50.0, `onChanged`/`onChangeEnd` non-null); texts `'60'`
  and `'70'` findsNothing; dragging Alpha's slider commits one
  `PUT /api/player/volume` with `output_id=a`. (Regression hole: keeping
  disabled-but-visible renders 3 sliders → fails.)
- **T4** same group › "a WS outputs update moves the volume UI in place" —
  server flips selection over the websocket (Alpha off, Gamma on): Alpha's
  slider + label disappear, Gamma's appear (value 70.0, live); dragging
  Gamma's slider commits `output_id=c`. (Keeps the "follows live WS update"
  half of #19 under the hidden design.)
- **T5** same group › "row semantics: the volume clause only rides on
  selected rows" — semantics-tree assertions: Alpha's row label contains
  `volume 50`; Beta's and Gamma's row labels contain no `volume` clause
  (name/type/selected-state still present).
- Rendering test updated in place (group `R-09 rendering`): volume labels
  for selected rows only.
- Untouched green set: `R-09 selection` (2), `R-09 PIN flow` (2),
  `R-09 conditional deselect guard (issue #20)` (5).

## DEVICE

Host session owns the device pass (AGENTS.md § Maintenance model
carve-out). Device: Pixel 6 (`25071FDF600953`) if connected — verify via
`adb devices -l` first; otherwise a per-unit disposable AVD (created +
deleted by this unit). Never touch other sessions' emulators
(`emulator-5554` et al.). Pixel 6 discipline: keep the screen awake
(background-network firewall); fresh `uiautomator dump`/screenshot before
every tap (AGENTS trap 3).

- Pause checkpoint: `GET /api/player` → `state == pause` before any device
  action; snapshot `GET /api/outputs` selection before any mutation;
  restore the snapshot afterwards; re-verify pause immediately before the
  toggle.
- **D1 rendering** (no mutation): open Outputs → every unselected row shows
  no slider and no numeric label; the selected row(s) show slider + label.
  (If the live server happens to have every output selected, D1 needs one
  deselect — safe while paused, snapshot/restore applies.)
- **D2 unguarded toggle** (safe mutation): tap an unselected output's
  checkbox while the server is verified paused → the toggle applies
  immediately, no dialog; restore the selection to the snapshot afterwards.
- **D3 "no dialog while playing"**: WITHHELD on device — observing it
  requires starting playback (supervised, audio-safety hard rule 1).
  Substitute proof: T1 + T2 (fixture `state=play`). Recorded as a WITHHELD
  row in the PR body per the evidence rules.
- **D4 row semantics**: the Pixel 6 a11y bridge is dead (AGENTS.md) →
  WITHHELD on device; substitute proof: T5.

## SAFETY

One line per server/UI action the build or device pass may trigger
(AGENTS §1 classification):

- Widget tests / `flutter analyze` / `dart format` / `flutter build
  apk --debug`: no server interaction (fakes) — **unattended-safe**.
- Device pass reads `GET /api/player`, `GET /api/outputs` — **safe**.
- Output selection toggles while the server is verified paused — **safe**
  ("enabling/disabling outputs (no audio flows while paused)"); snapshot
  before, restore after, pause re-verified immediately before.
- **No playback-capable action anywhere**: no play/toggle/next/previous
  (all supervised on this server pair — next/previous are play-class per
  the 2026-11-27 measurement), none planned. No library mutation, no
  `PUT /api/update`, no `/api/rescan`.
- The app-behaviour change itself (enabling routes audio with no confirm)
  is a user product decision recorded in issue #112; the server stays
  paused for the whole unit.

## RISKS

- Collateral test breakage: four other files pump `OutputsScreen`
  (`volume_toaster_test.dart:703`, `app_drawer_test.dart:262`,
  `outputs_appbar_test.dart`, `mini_player_test.dart:340`). Checked: none
  asserts Outputs-row sliders or volume labels (they assert drawer/app-bar/
  mini-player/toaster concerns). The full-suite gate run is the backstop.
- Removing the guard also removes the enable-path `refreshState()`. The
  2026-10-23 C3 stale-slice lesson applied to the guard's *decision*; with
  no decision on the enable path there is nothing left to stale-read, and
  the last-deselect fresh read (still carrying the C3 contract) is
  untouched. Intentional reversal, recorded here so it is not "fixed"
  later by accident.
- Row-height change (unselected rows shorter) is intended; no golden or
  baseline-image tests exist (verified: no `matchesGoldenFile` under
  `test/`).
- No `VERIFY-LIVE:` items — the plan assumes no new endpoint or parameter;
  the server still serves `volume` for unselected outputs (the UI simply
  stops rendering it); `PUT /api/outputs/set` full-list semantics are
  already pinned by existing tests.
- OPEN-QUESTIONS: none.

## DELIVERY (GitFlow + review loop)

1. Plan converges through adversarial review (independent subagent,
   read-only, findings by severity + explicit verdict) until a
   no-corrections verdict; the final plan is posted to issue #112 as a
   comment and committed on the branch (this file).
2. Implementation per APPROACH/TESTS; gates re-run from the repo root:
   `flutter analyze` (0 issues), `dart format --output=none
   --set-exit-if-changed .`, `flutter test --exclude-tags live`,
   `flutter build apk --debug`. SESSION-LOG entry in the final commit.
3. Push branch; `gh pr create --base develop --head
   fix/issue-112-outputs-ux --title "<issue title>"` — body carries
   `Closes #112`, the plan path, gate evidence (command + output tail),
   the DEVICE pass rows (observed / WITHHELD + substitute proof).
4. Independent code review: a separate subagent (not the builder) reviews
   the exact PR head and posts its FULL report to the PR with the
   `## Agentic Review — PR #<pr> — round <r>` marker and one `VERDICT:`
   line (review-integrity hard rules). `CHANGES_REQUESTED` → fix round
   (fix or evidence-based rebuttal), re-review.
5. `CI_GREEN` (`gh pr checks`; one re-run on network-signature red per
   AGENTS, still red = stop), squash-merge `--delete-branch`, verify
   `MERGED`, then **explicit** `gh issue close 112 --comment "Fixed in PR
   #<pr> (squash <sha> to develop)"` — the keyword alone is never trusted.
6. `git checkout develop && git pull`.

## REVIEW LOG (adversarial plan review — independent read-only subagent)

- **Round 1** — `VERDICT: CORRECTIONS-REQUIRED`. Findings: (1) MAJOR —
  `outputs_controller.dart:153-154` doc comment ("The playing-guard
  confirmation lives in the UI, not here.") becomes false under the plan
  and the file was not in scope → fixed: new APPROACH item 2 (doc-only
  change recording the reversal). (2) MINOR — the multi-deselect comment
  (`outputs_screen.dart:127`) keeps a dangling `[_withPlayingGuard]`
  reference after deletion, and the class doc (lines 18–20) describes
  per-output sliders without the selected-rows scope → fixed: both added
  to APPROACH item 1. (3) NIT — the planned paused direct-toggle test was
  a strict subset of the existing `R-09 selection` test → fixed: dropped;
  the AC table now cites the existing test for the paused path. The
  reviewer independently re-derived and confirmed every other
  load-bearing claim (guard call graph + no unused-import fallout, line
  ranges, test-group counts, the four-file collateral claim incl. the
  NowPlaying-slider distinction in `volume_toaster_test`, doc citations,
  branch shape, DELIVERY compliance with PROCEDURE.md).
- **Round 2** — `VERDICT: NO-CORRECTIONS-REQUIRED`. All three round-1
  corrections verified as real edits in the plan text; the corrections
  introduced no new false claims (renumbering cross-references, updated
  citations, branch shape, and safety all re-checked). One NIT: the
  "strict subset" justification for dropping the old paused test
  overstated (the selection test does not assert the playing-dialog
  string's absence; the dropped assertion was vacuous post-#112).
  Resolved by adopting the reviewer's proposed wording verbatim in
  APPROACH item 3 — no plan-altering correction required, so the plan
  stands as approved.