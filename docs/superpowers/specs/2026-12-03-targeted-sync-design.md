# Targeted sync design

## Goal

Give users an immediate two-way sync for a folder they select and automatically prioritize regions changed on the PC. Keep full two-way checks for changes made directly in PikPak. The target is fewer region comparisons when a small part of a large library changes.

## Approaches

- **Sync this folder.** The selected folder identifies its existing sync region. This covers edits made on either side when the user knows where to look. The user supplies the location.
- **Detect PC changes.** Read the Windows NTFS USN change journal and queue the affected regions. This covers changes made by Explorer, other Windows apps, or while the sync app is closed. It depends on a readable, continuous journal. Both approaches use the same targeted sync path.
- **Check every cloud region in batches.** This would distribute the remote listing cost over time and require a policy for how long cloud-only changes can wait. The first version will use the existing full-check entry points for this coverage.

## Behavior

1. Add **Sync this folder** to the Home folder menu. Resolve a child to its active owning region, including separate encrypted regions where applicable. Show the actual scope when a child belongs to a larger region. Respect paused and stopped folders.
2. Use the existing two-way engine and its normal comparison mode for targeted runs. Keep region boundaries, filters, folder ID and move checks, transfer limits, deletion protection, and repair behavior. A targeted request may require checking both regions involved in a move. Show the affected scope or why the move is deferred.
3. Capture local changes by volume and save both the journal position and pending region work durably. A move can affect its old and new regions. Retain pending work through errors, interruptions, transfer limits, and changes that arrive during a run. Let a successful full sync satisfy work it covered.
4. Run a read-only inventory of local paths, sizes, and modification times under the installed Windows user account, independently of the visible app. Compare each inventory with its previous baseline to find regions that need sync. A readable NTFS journal can later help prioritize which regions to inventory. If the baseline is missing or a region cannot be inventoried reliably, recheck it or show that its coverage comes from the next full sync.
5. Keep **Sync Now** and the scheduled full-check cadence for cloud-only changes. A scheduled or manual targeted request checks PikPak for the selected regions as part of the same two-way comparison. A folder last checked at an earlier time can still have a newer cloud edit.

## Acceptance criteria

- With 100 independent active regions and PC edits in three, a healthy incremental pass requests comparisons for those three plus any regions required to complete a move. Measure the directory reconciliation cost separately from region comparisons.
- A manual request for a known PikPak-only change checks the selected region immediately when the sync engine is available. An unrelated PikPak-only change is discovered by the next full check.
- Edits in a nested child resolve to the existing owning region. Standard and encrypted regions follow their current boundaries and protection rules.
- Rename and move coverage includes old and new locations. Restart, interruption, journal discontinuity, and transfer-limit cases preserve pending work or require a conservative recheck. Document that the existing comparison can miss edits that preserve the attributes it checks.
- Verification uses local fixtures. Any live PikPak validation is a separate owner-authorized check.
