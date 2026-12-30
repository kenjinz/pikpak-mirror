# Simpler app updates: design and plan

Approved by the owner on 2026-12-30.

**Why.** Settings, **App updates** lists every release with a **Save a copy** button. The owner doesn't need old
versions, listed or downloadable: only a check, and an install button when there is something newer.

**Goals**
- Settings shows the installed version, **Check for updates**, and one row with **Update** only when a newer release exists.
- The app downloads nothing except the newest installable release that is not a prerelease. Rust enforces it.
- "Save a copy" is gone from the page and from Rust.

**Unchanged.** The quiet daily check, the Home banner, waiting for a running sync, the SHA-256 check, and the replaced
version kept as `<name>.old.exe`.

**Approaches.** (1) Remove the list and its download code: chosen. (2) Only hide the old rows: smaller, but leaves
unused download code and a command that still accepts old versions.

**Plan**
1. Rust: `update_check` and `update_state` give `feed: { checkedAt, latest: { version, notesUrl } | null }`.
   `Updater::offered(version)` returns the asset only for `latest_upgrade`. Remove `update_save_copy`,
   `swap::is_reserved`, `Relation` and `relation`.
2. Page (`update.js`, `index.html`): one `#updFound` row replaces `#updList`. While an update runs, the row and the banner
   name that version, even if a check finds a newer one. Updates off: the row has no **Update** button.
3. README, HANDOFF and V39 in OPEN-REQUIREMENTS.
