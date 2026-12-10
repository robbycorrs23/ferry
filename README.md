# Ferry

A free, fast, dual-pane SFTP app for macOS, built for Didit.

- **Dual pane**: your Mac on one side, a server on the other (or any combination).
- **Your servers, instantly**: every host in `~/.ssh/config` shows up automatically. Add more with
  ⌘N, paste a whole list with ⌥⌘N, or type `user@host` in Quick Connect (⌘K).
- **Double-click to edit**: remote files open in VS Code (or any editor you choose in Settings) and
  upload back every time you save. Ferry warns you if someone else changed the file on the server.
- **Transfers**: drag between panes (or from Finder), or select and press ⇧⌘C. Clear progress bars
  with speed and time left. Pause or resume everything with one click (⇧⌘P). Paused or failed
  transfers continue where they stopped.
- **Server to server**: with a different server in each pane, copies go through your Mac automatically.
- **Drag to Finder**: drag rows from a server onto Finder or the Desktop to download them.
- **Compare** (⇧⌘K): tags every file as NEW, NEWER, OLDER or DIFFERS compared with the other pane.
  Click *Select N* in the footer, then ⇧⌘C to copy just those across.
- **Sync Folders** (⇧⌘S): compares both folders including all subfolders and shows a preview where
  you can tick or untick every action before anything happens. One way or both ways (newest wins).
  By default it never overwrites a newer file and never deletes anything; both are opt-in.
  Skip patterns such as `.git, node_modules, *.log`. Ferry keeps modification dates when copying so
  comparisons stay accurate (Settings → Transfers).
- **Find** (⌘F): search the current folder and everything inside it by name (`config`, `*.php`), or
  search *inside* files on a server (runs `grep` over ssh; needs a login with shell access).
  Double-click a result to jump to it.
- **Quick Look**: press Space on a file (on your Mac or a server) to preview it, like in Finder.
- **Pinned folders**: right-click a folder (or the ⋯ menu) → *Pin to Sidebar* for one-click access to
  e.g. `/var/www/site` on a server. Ferry also reopens whatever both panes showed when you quit.
- **Amazon S3**: + → Add Server → *Amazon S3*. Sign in with an access key (secret kept in Keychain) or an
  AWS CLI profile from `~/.aws`. Leave Bucket empty to browse every bucket the keys can see. Works with
  S3-compatible storage (Cloudflare R2, DigitalOcean Spaces, Wasabi…) via *Endpoint*. Quick Connect also takes
  `s3://bucket/folder` (uses your default AWS profile). Uploads, downloads, editing, Quick Look, Compare
  (by size, since S3 dates are upload times), Sync and server-to-S3 copies all work; Terminal, permissions
  and searching inside files don't apply to S3.
- **Activity log**: everything Ferry does (connections, drops, transfers, errors) is written to
  `~/Library/Logs/Ferry`, one file per day, kept 14 days by default (Settings → Activity log).
  Help → *Copy Recent Activity* copies the latest entries to send along with a problem report.
- Uses your Mac's own `ssh`, so keys, ssh-agent, Tailscale names and ProxyJump just work.
  Password servers prompt once and can save the password in Keychain.

See [SECURITY.md](SECURITY.md) for how Ferry protects logins, passwords and files.

## Install (coworkers)

1. Download `Ferry-x.y.z.zip` from the [latest release](https://github.com/robbycorrs23/ferry/releases/latest), unzip it, and drag **Ferry.app** to Applications.
2. Open it. macOS asks once whether to open an app downloaded from the internet; click **Open**.
   Ferry is signed with a Developer ID and notarized by Apple, so there's nothing else to do.
3. From then on Ferry updates itself: it checks for new versions at launch and asks before installing.

To share a list of servers, use the **+** menu at the bottom of the sidebar → *Export Server List*.
Coworkers use *Import Server List*. Passwords are never exported.

## Keyboard shortcuts

| | |
|---|---|
| ⌘K | Quick connect |
| ⌘N / ⌥⌘N | Add server / add several |
| ⇧⌘C | Copy selection to the other pane |
| ⇧⌘K | Compare panes |
| ⌘F | Find |
| Space / ⌘Y | Quick Look |
| ⇧⌘S | Sync folders |
| ⇧⌘P | Pause / resume all transfers |
| ⌘T | Show / hide transfers |
| ⌃Tab | Switch active pane |
| ⌘R | Refresh |
| ⌘[ ⌘] ⌘↑ | Back, forward, enclosing folder |
| ⇧⌘G | Go to folder |
| ⇧⌘N | New folder |
| Return / ⌘↓ | Open |
| ⌘⌫ | Delete |

## Build

Requires Xcode 16+ (Swift 6 toolchain).

```
swift test                 # SFTP and S3 client tests (local sftp-server and an in-memory S3, no network)
swift build && FERRY_SELFTEST=1 .build/debug/Ferry   # end-to-end test of the app itself
./scripts/build-app.sh     # -> dist/Ferry.app and dist/Ferry-<version>.zip (universal)
```

Releases are published on GitHub, and every installed Ferry (0.5.1 and later) checks
[the latest release](https://github.com/robbycorrs23/ferry/releases/latest) and offers the update
by itself. Release builds are signed with the Developer ID certificate in your keychain (one-time
setup: `CERT_EMAIL=you@example.com ./scripts/create-developer-id.sh`) and notarized with an App
Store Connect API key (`ASC_KEY_ID` and `ASC_ISSUER_ID` in the git-ignored `scripts/asc.local`).

```
# bump VERSION, write RELEASE_NOTES, commit and push, then:
./scripts/release.sh       # build, notarize, publish, and verify the update feed
```

## How updates work

`UPDATE_URL` (built into the app) points at the latest GitHub release's `latest.json`. Installed copies
check it at launch every few hours (or via *Ferry → Check for Updates…*), download the zip it names,
verify its SHA-256 **and** that it's signed by the same Apple developer team, then replace themselves
and relaunch. Turn it off in Settings → Updates.

## Layout

- `Sources/FerryCore`: SFTP v3 client over `ssh -s sftp` (pipelined transfers, resume), ssh config parser, Keychain.
- `Sources/Ferry`: SwiftUI app (panes, sidebar, transfer queue, edit-and-upload, askpass dialog).
