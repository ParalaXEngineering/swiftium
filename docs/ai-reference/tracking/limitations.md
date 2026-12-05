# Approved limitations

Scope: owner-approved limitations in plain English and the one out-of-scope list. These are not bugs and not deferred
work: they are not raised again, and no agent reopens them without a new owner decision. Each entry says what the user
sees, why, and the workaround. Bugs: [known-bugs](known-bugs.md); debt and checks: [deferred](deferred.md); recurring mistakes:
[pitfalls](pitfalls.md).

## Out of scope (owner decisions)

The owner decided not to build these. Never list any of them as a limitation, partial row, pending item or plan item;
a status report or review that finds one re-listed removes it. Behaviour that follows from them is described
in the feature docs as behaviour only.

- ASCII SchDoc editing: ASCII SchDoc opens read-only .
- DbLib authoring, and DbLib field-map specimens (`AddMode`/`RemoveMode`/`UpdateMode`). IntLib authoring is in scope.
- File identity read with `stat`, not `fstat`, on a catalog, and a rename over a catalog during one write transaction: no cheap fix.
- The title block helper's Style popup (one block style) and a strict 1:1 title block view.
- BomDoc line numbers and line order, and authoring `LINENUMBER` or `NOTE`: table sort and filter are enough.
- A trust guard that refuses a repour because it differs from the stored copper: Swiftium's rebuild always wins.
- Read-only fields and being a subset of Altium: design, not limits; no rows.
- Supplier offers (stock, price breaks) from DigiKey or Mouser: not needed.
- JLCPCB build-ups of 16 layers or more (refused prepregs, thicknesses above 3.2 mm): not needed.
- SQL Server catalog corner cases: keyless twin row handles across pages, column types in prior-image checks, an unknown commit outcome after a dropped connection, a live tab without a session listing no tables, Place Part planner bounds and edge cases, and catalog edit undo limits after an interruption.
- Records table link pairing when same-name duplicate columns make the pair ambiguous.
- A live SQL Server write test on a disposable database.
- Extra PCB snap targets beyond the ones offered, such as 3D body points.
- Vector glyphs in the drag overlay batch text.
- Further edit queue concurrency rules beyond the shared `EditQueue`.
- Mirroring a component on a floating paste (a footprint is flipped with Move Component, not mirrored in a paste).
- Custom-shape pads: component moves, flips and rotations stay refused on a board with custom-shape pads; nobody uses custom pads.
- Mirroring a pad that has per-layer pad stack data on a floating paste.
- Paste Special joining the pasted components to their source's user component classes.
- Flipping a component that owns `SharedUnion` shapes, removing a primitive on a board that stores `SharedUnion`, and moving a free region that is a union member or has a mask record.
- Field-level validation while typing in the BOM authoring bar: a refusal shows as the writer's text beside Apply.
- Accessibility and VoiceOver work, and automated iPad accessibility tests; owner iPad checks (the owner has no iPad and tests on the Mac only; agents run the simulator checks).
- Catalog check showing "used in N projects".
- Template DbLib connection check.
- Placement templates giving a placed pad a per-layer pad stack.
- Editing managed or multi-file library links.
- Extracting a board's stack that has rigid-flex substacks, blind, buried or back-drill spans, or missing thickness or
  material values.
- Via type editing: New, Span, Pads, Duplicate, Delete.
- Back-drill span, stub display and depth editing.
- An impedance table export for the fabricator.
- Update PCB does not add the Schematic Supply Nets rules made from power ports.
- An output run with a variant keeps its plain file name (no variant suffix).
- The native drill table: Drill Drawing and Drill Guide outputs, symbols, the `.LEGEND` table.
- Standalone `.stackupx` (XML) stackup files, read or write.
- Custom BOM parameter (`CUSTOMPARAMETERS`) authoring, and a supplier-search or live-price solution in a BomDoc; manual solutions and the pinned default stay built.

## Behaviour limits

- **Viewer and outputs agree, Altium parity is to an extent.** Small differences in dimension text, glyph shapes, film
  residuals and estimated schematic fonts are accepted; if the viewer and an export disagree, that is a bug, and a
  refused export counts as a disagreement.
- **Variant names containing a pipe refuse.** No invented escaping. Workaround: rename the variant.
- **New ERC checks keep the level Warning**, unless Altium's behaviour shows another level. Workaround: change the
  level in the project's ERC settings.
- **Apostrophes in names used by rule queries are refused** (the format documents no escape). Workaround: avoid
  `'` in names a rule query must match.
- **Enabling a print output under a Files target may not survive an Altium save.** Workaround: change the job's target
  to the PDF or print medium, then enable the output.
- **Gerber and drill export follows the viewer.** Solder and paste openings without a matching rule use the next
  matching rule or the board default; a board with a self-crossing outline exports the outline as saved, and 3D fills
  the same outline. Two plane cases warn: a thermal rule with an entry count other than 2 or 4 is drawn with 4
  (`Plane thermals drawn with 4 entries: ...`), and a thermal that cannot be drawn connects directly (`Plane thermal not
  drawn: ... connects directly`). Workaround: check the films in a Gerber viewer before ordering boards that use these
  cases.
- **Net-tie copper is exempt from Clearance against its own copper and the nets it ties, under every Clearance rule.**
- **Minimum Solder Mask Sliver skips two openings of one component on one net.** Pads of one component on different
  nets are still checked.
- **Board Outline Clearance does not check pour copper against the outline**, and its silk checking is not counted in a
  work count. Workaround: repour after an outline change.
- **DiffPairsRouting rules driven by an impedance profile or with substack keys are checked on the plain per-layer
  width limits** and marked Partial.
- **Matched Lengths and Length do not measure xSignals.** A rule scoped `InxSignal` or `InxSignalClass` is marked
  Partial and tests nothing, and a CHECKXSIGNALS group compares nothing.
- **Component Clearance compares a STEP body by its saved box outline**, not the STEP model's shape, so a part inside a
  connector's box but clear of its model is reported.
- **The STEP export (CLI and OutJob ExportSTEP) writes the board body, its holes and the 3D bodies only** (no copper or
  silk). ExportSTEPView keys asking for more (`ExportCopperOption` other than 0, a single part, a folded rigid-flex
  board, other model or component options) are listed as a notice when the output runs; the file is still written.
- **A linked STEP body's 2D outline is a rectangle.** The footprint editor draws the outline of a linked 3D body as the
  rectangle of its projected model, measured when the model is linked and again when its X/Y tilt changes, and the
  outline follows moves. A linked body whose STEP was not measured (a refused file, or
  a build without OpenCASCADE) keeps a 100 mil square until its tilt changes. Workaround: change the tilt once, or link
  the STEP again.
- **SmartUnions after a free-track edit are kept as stored.** Swiftium edits a free track, arc or via that is not a
  union member on a board with SmartUnions (length tuning, via stitching) and keeps the union records as they are.
- **Auxiliary library tables and short pad blocks are kept as stored**: the ordinal and GUID tables of a library, custom
  pad masks, shapes and unions (which keep their edit refusals) and short pad blocks read as the default
  plane-cache state.
- **Impedance profiles added by Swiftium carry no Altium solve.** A profile added or a line written by Swiftium carries
  its geometry (widths and gap from Swiftium's closed-form estimate) but no solve result; press Update in Altium's Layer
  Stack Manager once. A coplanar line has no model in the estimate.

## Not supported

- **Old formats and platform quirks.** No compatibility work for CFB version 4 files, cp1252 literals in libraries,
  or Windows non-Latin name ordering. Older files are not a goal.
- **Templates.** The generated board writes the stack XML only when the chosen stackup has impedance profiles,
  so a stackup without profiles does not carry its copper weight into the board.
- **Schematic-to-PCB sync.** Components without a unique ID cannot be reached through PCB primitives. ECO sync
  ([eco-sync](../features/eco-sync.md)) offers a Relink for them, else lists them as PCB-only.
- **iPad soft keyboard in an empty rule-query draft.** Backspace does nothing in an empty draft (no key event).
  Workaround: tap a chip twice to edit it, or use the x on the chip; a hardware keyboard works.
- **iPad: arrow keys do not move between Library Properties fields** (B326; iPad-only bugs are acceptable). On the iPad simulator a hardware Down arrow after tapping a Pad's Designator field does not focus
  the X field: `LibraryEditor` has no arrow handling and leaves it to the system focus engine; a real iPad is untested.
  No test asserts the arrows. Workaround: tap the field; Tab applies and Cancel drops the
  edit. Fix if wanted: `onKeyPress` Down/Up in the modal, like `PickChooser` (small).
- **A schematic selection with a linked (non-embedded) image cannot be pasted into another Swiftium process.**
  A linked image carries no bytes on the system pasteboard, so Swiftium refuses that paste with a reason.
  Workaround: paste in the same Swiftium process, where the link is kept.
- **An IntLib compile refuses a parameter name outside Windows-1252.** A parameter value outside it is kept;
  the name, the key before the `=`, cannot be. Workaround: rename the parameter in the source library.
- **A template `.stackup` cannot re-enable an impedance line that was disabled.** Disabling removes the line's
  impedance records, and enabling a layer that has no line is refused with a reason: the format module has no
  impedance solver. Workaround: re-enable it in Altium's Layer Stack Manager, or edit the board's stack, which keeps the line.
- **Symmetry is refused on a board without stack XML.** Setting it on needs the stack XML (it adds
  the stack's symmetry flag) or a saved `SYMMETRIC` key, and no other key family is invented; the same holds for a `.stackup`
  without a `SYMMETRIC` key. It is also refused while the stack is not symmetric. Setting it off changes only a flag the
  file already holds. An edit that breaks the symmetry clears the lock. There is no mirror editing: an edit on one side
  is not mirrored to the other. Workaround: make the other side's edit as well.
- **Schematic wire joints must lie exactly on the line.** Kept joints use the snap grid, with no tolerance. A joint
  off the line refuses the edit. Workaround: snap the wire to the grid first.
- **Pin maps holding unknown data cannot be edited.** A footprint pin map whose records carry data Swiftium does
  not know (anything beyond pin, pad and their UTF-8 copies) refuses to edit, so nothing unknown is lost. Workaround: edit that pin map in Altium.
- **Some fabrication content is not drawn, with a warning naming it:** barcode text, embedded board arrays, square
  or invalid holes (drawn as copper, not drilled), solder or paste openings with no rule and no board default,
  solder mask on zero-width tracks and arcs, and split planes without a valid boundary (their holes are cleared).
  Per-pad and per-via plane connection overrides are not read: the plane rules decide, with a warning. Workaround: replace those objects with
  supported ones (normal text, a panel made in a CAM tool, round holes or slots) before exporting.
- **DRC skips plated-barrel clearance on inner layers where a via or pad land is removed** (the result says
  Partial), and a buried via with all lands removed shows no selection highlight. Workaround: Altium's DRC.
- **PCB Tab (connected copper) does not cross internal planes**, which connect by net rather than by contact, and
  leaves out contacts it cannot measure exactly. Workaround: select the net.
- **A footprint selection is not mirrored while its move would reshape tracks outside it.** X and
  Y during a footprint move are refused with a reason when the drag carries connected tracks outside the selection (the
  track engine only moves and turns them); Space still turns. Workaround: select the connected tracks too, or mirror after
  disconnecting.
- **Add Layer between a signal and its impedance reference leaves that line unsolved.** The line
  keeps its references and width and loses its saved solve; Swiftium's solver does not model a copper layer between a line
  and its reference. Workaround: pick the new layer (or the nearest plane) as the line's reference in Altium's Layer Stack
  Manager, or remove and re-add the profile.
- **Add Profile refuses an inner signal layer with only one reference.** Swiftium's solver models an
  inner line as a stripline between two references; pick a reference above and below.
- **Move Up / Move Down keep the top and bottom copper layers in place.** Moving the top or
  bottom copper is refused ("The top and bottom layers keep their places"): the legacy layer chain starts at the top and
  ends at the bottom layer, and only inner moves are evidenced.

## Saving and recovery

- **Volumes without atomic renames.** Saving on exFAT, FAT32 or SMB volumes that lack exclusive/swap renames
  refuses with the system error. Why: the fallback (a three-step rename) can lose a folder if the machine crashes.
  Workaround: save on a local APFS volume and copy the result.
- **Recovery can lose the latest edit.** After a crash, an edit made during a timer-driven capture, or a value still
  being typed in a draft, can be missing from the recovery snapshot. Recovery is debounced; it is not a journal.
- **No project-wide atomic edit, no cross-process locking.** A multi-file project edit applies sheet by sheet; two
  processes editing the same project can overwrite each other. Workaround: use one app or script at a time.
- **Library row reveal.** After adding or opening a library, the list scrolls to its row after a short wait
  (150 ms). On a slow layout the row may not be scrolled into view. Workaround: scroll.

## Measuring

- **No Mac profiling run of commit and key-to-frame times.** The perf check (work counts and Debug timings against
  `tools/perf-baseline.json`) is the standard instead.
- **Cancelling a scene build can wait for a long part.** While the calling thread runs a long scene-build part itself (`ClaimedJobs` in
  `PCBSceneBuilder.swift`), a task cancellation reaches the helper parts only when that part ends. A focused test checks every job runs
  exactly once, also when it manages to occupy the cooperative pool (the test proceeds after a bounded wait if the blockers cannot all start).
