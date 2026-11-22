# Mirror tree, Part 2 (IDs and reconcile): decisions and carry-over

Part 2 built on branch `mirror-tree`, commits df1368e..e0c01bd, 1241 tests passing. Not merged to `main`.

## Decisions made during the build (controller rulings)

- R1 → superseded by R3.
- R2: raw PikPak places for move *targets* use the tree spelling (configured entry, then disk).
- R3: directory IDs are decided run-wide in one call (`Update-DirectoryIds`): read all ID files, decide per ID over
  all holders (config pin > index > first holder in listing order), then write. Nothing returned goes stale.
- R4: contested IDs (copies the app cannot tell apart) are settled by an order-independent fixpoint: every folder
  tied to an unresolved copy waits for the owner; one question per contested ID.
- R5: moves are planned from where each folder sits after the earlier moves (ancestor-adjusted) and run strictly
  in order; descendants of a kind-changed folder are left to the conversion.
- R6: swaps and chains converge via a temporary `.pikpak-move-<hex>` name; the first refused/failed move stops the
  rest (`move-deferred`).
- R7: the PikPak ID search reads in path order (deterministic), a failed read is never "not found", names are
  decoded lazily in small batches.
- R8: a failed search skips the regions holding unknown IDs (never uploaded as new).
- R9: move *sources* are spelled exactly as recorded in the index.
- R10: IDs searched and not found are remembered (`id-searched.json`) and never searched again.
- R11: a move marks the touched regions `ResyncPending` until a successful sync.
- R12: folder identity checks run before reconcile; failing folders get no ID writes or moves.
- R13: a move into a region that will not sync this run (skipped, paused, unselected) is held back and its source
  region is skipped (`move-deferred`). Owner can revisit: holding back means a folder moved into a paused folder
  waits until resume instead of being re-uploaded.
- R14: encrypted regions skip folders holding `.pikpak-sync.json`; a set-up folder's recorded kind is never
  overwritten.
- R15: IDs minted on this PC never trigger a PikPak search.
- R16: nested same-kind set-up folders carry their config Id and `set:true`.
- R17: IDs are lower-cased everywhere; unreadable index files are kept as `.bad`.
- Paused folders get ID files written locally (pause ≠ stop; nothing uploaded).
- Accepted: a displaced subfolder whose moved parent's new path is deeper may sit one run in the wrong PikPak
  folder; unindexed duplicate copies keep "first holder in listing order".

## Parked

- Removing a plain folder nested inside an encrypted one (`folders.remove`) leaves its `.pikpak-sync.json`, so the
  encrypted parent no longer syncs it. This matches "stop means stop"; Part 4 must replace remove with a visible
  Stopped entry (Start sync) so the owner sees it.

## Carry to Part 3 (migration)

- Write the config Id + `set:true`, lower-cased, into every set-up folder's `.pikpak-id`.
- On any relocation (migration or restore) rewrite `Remote = Get-PlainPlace(Local)` under `Layout = 'tree'`.
- Validate `kind` when reading ID files and check body kind vs file type (re-add trusts it).
- Tree.ps1 exclude sort relies on `[Array]::Sort` with a typed `hashtable[]`; make it robust.
- Suppress "mapping changed" toasts for folders the migration moved (Part 1 R9).

## Carry to Part 4 (app)

- Stopped entries + Start sync / Start sync for all subfolders (also resolves the parked item).
- Conversions: move unchanged-kind set-up folders under a converted parent server-side; reconcile all regions,
  not only `-OnlyFolders`; restore real purge of old encrypted copies (Part 1 R6).
- An encrypted root still holding `.pikpak-sync.json` lists nothing below it for one run after conversion.
- Target regions failing the ID check / crypt / place errors are not listed, so moves into them aren't held back
  (re-upload, no loss); a paused nested same-kind entry likewise.
- Orphaned `.pikpak-move-` places (PC folder deleted afterwards) need a repair action; today the region stays
  `move-deferred`.
- `private.restore` drops a colliding hidden pair silently; `setup.finish` has no dedupe for pre-split backups;
  drive-root encrypted remap on relocation.
- Index and searched-set pruning (keep stopped folders' entries).
- Part 1 carry-over list still applies (`docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md`).
