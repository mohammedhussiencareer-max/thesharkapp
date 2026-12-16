# The Shark desktop

Windows shell around `apps/web`. Same UI, same Supabase project. There is no second frontend.

## Run

From the repo root, with Rust stable (rustfmt and clippy), the WebView2 runtime, and pnpm:

```bash
pnpm install
pnpm desktop:dev
```

`desktop:dev` starts the web app's Vite server at `http://127.0.0.1:5173` and opens it in the window. Sign-in uses the Supabase URL baked into that dev server (`apps/web/.env.development`, local API at `http://127.0.0.1:55421`).

```bash
pnpm desktop:check
pnpm desktop:build
```

`desktop:check` is `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and `cargo test` in `src-tauri`. `desktop:build` runs the web app's production `build` script, then `tauri build`.

## Installer

The NSIS installer is written to:

`apps/desktop/src-tauri/target/release/bundle/nsis/`

It installs for the current user only (no administrator prompt). Installer languages are Arabic and English. There is no code signing and no auto-updater.

Windows SmartScreen will warn that the publisher is unknown. Choose **More info → Run anyway**.

## Supabase

The installed app is a client of Supabase, the same way the browser app is. It does not keep its own database.

`app.security.csp` in `src-tauri/tauri.conf.json` is the release policy: `connect-src` allows `'self'` and the hosted project `https://pltkoohfodvvmymlsycz.supabase.co`. `app.security.devCsp` allows the local API `http://127.0.0.1:55421` for `desktop:dev`. The release build reads `apps/web/.env.production` (hosted URL + publishable key, both public). The installer freezes the URL and the CSP at build time.

Release `style-src` is `'self'` only. Tailwind is compiled into a stylesheet file. The dev policy allows `'unsafe-inline'` styles and scripts because the Vite dev server injects Tailwind in a `<style>` tag and an inline React refresh preamble. Neither policy allows `'unsafe-eval'`.

Devtools are available in debug builds. Release builds do not enable the `devtools` crate feature, so the inspector stays off.

Reloading the window on `/login` or `/` works with the web app's `BrowserRouter`. Tauri's asset protocol serves `index.html` when the path is not a file, and the address stays on that path.

## Sales update (the update button)

The sales and counts pages have a button that reads the POS sales on this PC and saves them to Supabase. The button works only inside this desktop app. In a browser the pages show a sentence and the last update time.

How it works:

1. The web page asks the owner's session for a token (it refreshes the session first when under ten minutes remain) and calls the Rust command `start_sync` with a mode (`period` or `period-full`, an enum) plus the publishable key and the token.
2. Rust starts the bundled Node program (`node.exe` next to the app, installed as the Tauri `externalBin` `binaries/node`) on the bundled file `pos-sync/pos-sync.mjs` (a Tauri resource). It uses no shell and no console window. The two credentials go to the program on one JSON line on stdin, not as arguments or environment variables. Rust keeps stdin open. If the app closes, stdin closes and the program stops.
3. The program reads the POS Firestore read-only with the `gcloud` login of this PC, and writes to Supabase as the signed-in owner. It does not run accounting; the web page starts accounting after a good result.
4. The program prints one JSON object per line: `progress`, `result` or `error` (a code from a fixed list). Rust forwards only these known events to the page as the `pos-sync-event` event. stderr is ignored. Only one program runs at a time. A program that ends with no result or error shows as an error.

What the PC needs: `gcloud` on the PATH, signed in with an account that can read the POS Firestore. The program uses only the `gcloud` configuration named `theshark`, so that it never takes another Google account of the PC. On a new PC: `gcloud config configurations create theshark --no-activate`, then `gcloud auth login --configuration=theshark`. The installer does not include `gcloud`.

Permissions: `capabilities/default.json` gives the window only `allow-start-sync`, `allow-sync-status`, event listen and unlisten. The CSP is unchanged: Tauri's IPC needs no `connect-src` entry.

The Supabase address is fixed into the program at build time: the hosted project for the release build, `http://127.0.0.1:55421` for dev. The program refuses a service-role or secret key.

### Build pieces

`pnpm --filter desktop prepare:dev` and `prepare:release` (run by `tauri dev` and `tauri build`) check that the Node major version matches the repo (`engines.node`), build the program with Vite (`pnpm --filter pos-sync build:desktop`), and copy this PC's `node.exe` to `src-tauri/binaries/node-<target triple>.exe`. That folder is ignored by git.

### Try it in dev

```bash
pnpm db:reset            # local Supabase, then sign in as a local owner
pnpm desktop:dev
```

The dev build talks to the local API. It still reads the real POS with your `gcloud` login, so use the fake POS build below for a harmless trial. To use another local port, build with `POS_SYNC_DEV_ORIGIN=http://127.0.0.1:<port>` (only a loopback address is accepted, and only in dev and e2e builds). See `apps/pos-sync/README.md` for the fake-POS e2e build; it is never part of the release bundle (a test proves that).
