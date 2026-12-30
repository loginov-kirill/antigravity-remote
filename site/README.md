# Landing page

The public page for Antigravity Remote. Plain static HTML and CSS, no build step, no npm, no
external fonts or CDNs. It renders correctly with the network off.

```
site/
  index.html
  styles.css
  main.js        copy button and scroll reveal, nothing else
  assets/        app icon + iOS screenshots, copied from docs/assets/
```

## Preview it locally

Open the file directly:

```bash
open site/index.html
```

Relative paths are used everywhere, so `file://` works. If you want a real origin (handy for
checking the clipboard API, which some browsers block on `file://`):

```bash
python3 -m http.server 8080 --directory site
# then open http://127.0.0.1:8080
```

To check the phone layout, which is the primary one, open the page in Safari and use
Develop > Enter Responsive Design Mode, or load `http://<your-mac-lan-ip>:8080` on the phone itself
while the server above is running.

## Publish it with GitHub Pages

GitHub Pages can only serve the repository root or `docs/` when you publish from a branch, and
`docs/` here holds engineering documentation. So this page ships through the Pages Actions
workflow at `.github/workflows/pages.yml`, which uploads `site/` as the artifact.

1. In the repo on GitHub, open Settings > Pages and set Source to **GitHub Actions**. One time only.
2. Open the Actions tab, pick **Publish Landing Page**, and run it.

The workflow is `workflow_dispatch` only, so a copy edit landing on `main` does not publish itself.
Before uploading, it walks every local `src` and `href` in `index.html` and fails if any of them
points at a file that is not in `site/`.

The page lands on `https://loginov-kirill.github.io/antigravity-remote/`. For a custom domain, add a
`CNAME` file next to `index.html` containing the hostname, then point a `CNAME` DNS record at
`loginov-kirill.github.io`.

## House rules for edits

- Keep the copy honest. There is no App Store build, a free signing team expires an installed build
  after 7 days, and the rendezvous beacon does pass through a public `ntfy.sh` topic as ciphertext.
  All three are stated on the page on purpose.
- Plain keyboard ASCII in the copy. No em-dashes, no Unicode arrows, no curly quotes.
- Every image needs real alt text, and only real screenshots belong here. The captures under
  `screenshots/` at the repo root are not published: they are full-screen grabs of a live machine
  and carry private project and chat names.
- The palette comes from `AGYTheme` in
  `antigravity-watch/AntigravityRemote/iOSContentView.swift` plus the HUD status colors. If the app
  theme changes, update the custom properties at the top of `styles.css`.
