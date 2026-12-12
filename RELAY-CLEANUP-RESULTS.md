# C: cleanup — results relay (from craxy-rapid-boots session, 2026-12-11)

The user asked me to relay this to you. Full audit log: `E:\.TEMP\aiOpencode\cleanup-audit-2026-12-11.log`.
Net effect: C: free space 10.20 GB -> 18.26 GB.

## Round 2 (user-authorized, "keep latest only")

- `Roaming\OpenChamber\Crashpad\reports`: kept newest dump `93d67d76-f438-49bf-9075-96df75757705.dmp` (0.95 MB, 2026-12-11 10:47); deleted older 1697.96 MB dump.
- `.omniroute\db_backups`: kept newest `db_2026-12-11T05-58-17-042Z_pre-write.sqlite` (494.2 MB); deleted 2 older backups (884.3 MB).
- `.omniroute\call_logs`: deleted all but newest entry at selection time (10,002 files, 2178 MB). Omniroute writer is live, so new logs continue accumulating there by design.
- hermes caches: MOVED (not deleted) to `E:\.TEMP\aiHermesCaches\cache\pnpm` (24,130 files, 378.2 MB) and `E:\.TEMP\aiHermesCaches\cache\uv` (11,125 files, 312.8 MB). hermes itself, `hermes-agent`, and `workspace-mcp` (Gmail/Drive MCPs using `hermes\bin\uv.exe`) remain running and intact.

## Prior rounds (also completed)

Removed after evidence verification (locked files always skipped, live installs preserved): npm staging orphan `.cline-baGaM1gy`, WSL crash dumps, OpenChamber updater duplicates (pending == installed v2.9.1), Explorer icon/thumb caches, npm cache clean, Brave caches (~990 MB incl. CacheStorage), Spotify Browser caches, pnpm store prune, hash-confirmed duplicate files, Office lock files. Quarantined (byte-verified, restorable) to `E:\.TEMP\aiOpencode\quarantine\`: `php-8.5.13`, profile-root scratch `node_modules` (+ lockfiles), `cit.dll` copy.

No action needed from you; informational relay only. Verified post-hoc: all protected paths intact, live apps running.
