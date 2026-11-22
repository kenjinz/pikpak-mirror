# Mirror tree, Part 1 (engine): decisions and carry-over

Part 1 built on branch `mirror-tree`, commits b4c5119..4117368, 1069 tests passing. Not merged to `main`
(merge only after Part 3, see gates below).

## Decisions made during the build (controller rulings)

- R2: a region's excludes are sorted OrdinalIgnoreCase (stable filter hash on any machine culture).
- R3: `New-PurgeArgs` / `New-PruneArgs` still split remote paths on a plain `:`; prune never sees an override
  path; purge of encrypted places must use `Split-RemoteSpec` (Part 4).
- R4: `New-BisyncArgs` skips `--backup-dir2` when `HoldRemote` is `$null` (encrypted regions).
- R5: an encrypted folder at a drive root (`D:\`) is refused by the validator; `Get-SyncFolders` gives it
  `PlaceError` (run issue `place-invalid`) instead of throwing.
- R6: conversions ("Make normal"/"Remove encryption") refuse to purge an encrypted old copy for now.
- R7: a case-only rename on disk of a folder between two set-up folders moves the inner folder's place; the
  old encrypted directory stays until Part 2's reconcile handles case renames.
- R8: region excludes carry `Encrypted`; filter building fails closed (`crypt-names-failed`) when an encrypted
  name is missing; the run skips that region and leaves its state untouched.
- R9: the folder identity now hashes the full PikPak place, so every seeded folder does one merge resync after
  migration; Part 3 should suppress the "mapping changed" toast for folders it moved.
- R10: bisync names its listing file `<path1>..<path2>`; plain regions with local paths over ~108 characters
  exceed Windows' 255-character file-name limit and fail loudly every run (no data loss). Encrypted regions
  are not longer (rclone names them `<local>..private_<leaf>`). Today's live folders are well under the limit.
- R11: plain regions also exclude any directory holding the *encrypted* `.pikpak-encrypted.json` name
  (PikPak side); the name is cached in state (`EncryptedMarkerName`); missing and uncached with encrypted
  folders configured → fail closed.
- R12: a folder's marker omits `lastPath` when an encrypted folder is above it.
- R13: the "delete any plain copy of newly encrypted folders" toast counts only encrypted exclusions.

## Gates before merging to main (Part 3)

- R6 must be resolved: conversions and removal must stop the folder (spec rule) or move the old encrypted copy
  out of the parent's place; otherwise the stale copy sits in PikPak (R11 keeps it off the PC).
- The readable folder-list backup stores pair `Local` paths, which reveals the real name of an encrypted
  folder above a nested plain folder (same class as R12). Fix in Part 2 or 3.
- `Write-GuiEntryMarker` (GuiActions.ps1) still writes `lastPath` for a plain folder inside an encrypted one
  until the next run rewrites the marker (Part 2 rewrites ID files).

## Carry to Part 2 (IDs and reconcile)

- ID-file names a plain region can recognise on the PikPak side without the key (or reuse the cached name).
- No PC paths in any readable file under an encrypted ancestor.
- Reconcile covers case renames (R7).

## Carry to Part 4 (app)

- GUI/Convert handle `PlaceError` / `$null` `RemotePath`.
- `Get-BisyncSessionName` does not match rclone's name for encrypted regions (`<local>..private_<leaf>`), so
  `Clear-FolderSyncState` misses their listings.
- `-Resync` / conversion of a non-region folder (stopped, or nested in a folder of the same kind) silently does
  nothing or refuses vaguely.
- No negative caching of a failed `cryptdecode`: each GUI refresh retries rclone.
- On-disk spelling lookups can stall on an offline network drive.
- Validator bound on `Priority` (≤ 0 sorts among encrypted top-levels).
- An unparseable path in both lists is reported twice.
- A budget pause hides the migration issue until the pause ends.
- A gated run (old layout) records `Result = 'ok'` and writes run info to the live state.
- `EnsureIds` at app start reads PikPak markers at the new places on the old layout.
- A folder name with a leading space fails the encrypted-name batch (fails closed).
- R10 warning in the add box / validator (compute the real listing-name length).

## Test polish left as is

Same path in both lists resolves to the first; `Stopped`/`Paused` truthiness; `--` not asserted for
cryptdecode; exit-127 message; Run tests derive places from `Get-SyncFolders` (Tree tests pin literals); the
`Update-FolderFilterFile` region lookup is kept only for tests; the TreeIntegration 8.3 skip uses a length
heuristic; minor duplication in Tree.ps1 (403 lines).
