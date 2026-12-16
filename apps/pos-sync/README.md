# pos-sync

Reads the POS Firestore (read-only) and saves sales to Supabase. Two entries:

- `src/cli.ts`: the command line program (local Supabase only, service-role key, loopback guard). It is unchanged.
- `src/desktop-main.ts`: the program that the desktop app starts for the update button. It writes as the signed-in owner.

## Desktop program

Input: one JSON line on stdin with exactly `mode` (`period` or `period-full`), `publishableKey` and `accessToken`. Unknown fields or values are refused. The Supabase origin is not input: it is fixed when the bundle is built. Requests carry the publishable key as `apikey` and the owner token as `Authorization`. A service-role or secret key is refused before any request. Only the seven period calls can be made.

Output: one JSON object per line on stdout.

- `{"type":"progress", ...}` step and counts only
- `{"type":"result", ...}` counts and whether the run is complete
- `{"type":"error","code":"..."}` with a code from: `sync_running`, `run_lost`, `gcloud_missing`, `gcloud_login`, `pos_refused`, `session_invalid`, `network`, `other`

No ids, names, descriptions, tokens, urls or raw error texts are printed. If stdin closes before the end, the program stops. It does not run accounting.

The POS access token comes from `gcloud` on the same PC, as in the command line program. The PC needs `gcloud` with a login that can read the POS in the configuration named `theshark` (see `apps/desktop/README.md`).

## Build

```bash
pnpm --filter pos-sync build:desktop       # release: hosted Supabase origin -> dist/desktop/pos-sync.mjs
pnpm --filter pos-sync build:desktop:dev   # dev: http://127.0.0.1:55421
pnpm --filter pos-sync build:e2e           # fake POS, for trials only -> dist/e2e/pos-sync-e2e.mjs
```

`POS_SYNC_DEV_ORIGIN` sets another loopback origin for the dev and e2e builds. It is ignored for the release build. The e2e build uses a built-in synthetic POS and a fake POS token and never contacts gcloud or the real POS. `src/desktop-bundle.test.ts` builds the release bundle and checks that it holds the hosted origin and no fake-POS code, no local address and no test code.

## Try it by hand (local database only)

1. Start the local Supabase of the worktree and run `pnpm db:reset`.
2. Create a local owner and get its token.
3. Build with `POS_SYNC_DEV_ORIGIN` set to the local API and `build:e2e`.
4. Start the bundle with the Node you ship, and write the input line to its stdin. Read the output lines.
