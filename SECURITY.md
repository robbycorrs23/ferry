# Ferry security notes

Ferry has root-level access to servers, so it's built to add as little new attack surface as
possible on top of the Mac's own `ssh`. This page explains what it does and what to keep in mind.

## Logins

- **All connections go through macOS's `/usr/bin/ssh`.** Ferry doesn't implement SSH or crypto itself.
  Keys, ssh-agent, known_hosts and `~/.ssh/config` all work as they do in Terminal.
- **Server identity is always checked.** The first time you connect, Ferry shows the server's
  fingerprint and *Cancel* is the default button. If a server's key changes, ssh refuses to connect.
  If your ssh config turns checking off (`StrictHostKeyChecking no` or `UserKnownHostsFile /dev/null`),
  Ferry turns it back on for its own connections.
- **Nothing is forwarded to servers.** Ferry always disables agent forwarding, X11 and port forwards,
  even if `~/.ssh/config` enables them, so a compromised server can't borrow your keys.
- **Passwords** are stored only in your login Keychain, as "this device only, when unlocked"
  items: never synced to iCloud or moved to another Mac. The main app reads them and answers ssh
  directly. It only answers a request that has a one-time code for that connection and comes from
  Ferry's helper started by `/usr/bin/ssh` started by Ferry. Other programs can't use Ferry to read
  your saved passwords. A saved password is tried once; if it's wrong you're asked.
- **Shared connections close on quit.** Ferry reuses one ssh login per server while it's running.
  Those connections live in a private folder (`~/Library/Caches/Ferry/cm`, mode 700) and are all
  closed when Ferry quits; if Ferry crashes they expire within 2 minutes.

## Amazon S3

- **Secret keys** for S3 connections are stored in the login Keychain like passwords. With an AWS CLI
  profile Ferry reads `~/.aws` itself (or asks `aws configure export-credentials`, for SSO and roles)
  and keeps temporary credentials only in memory.
- **Every request is signed** (AWS Signature Version 4) and sent over HTTPS only.
- **Object keys that can't be files are hidden.** Keys containing `..`, empty segments (`a//b`) or
  control characters aren't listed, so a download can't write outside its folder.
- **Ferry never creates, deletes or renames buckets**, only objects inside them.
- **Exported server lists never include access keys**; whoever imports an S3 entry uses their own
  AWS profile.

## Files

- **Downloads can't escape their folder.** Names a server sends with `/`, `..` or control characters
  are ignored, and downloads never write through an existing symlink.
- **Uploads don't follow links out of the folder.** A symlink inside a folder you upload that points
  elsewhere (for example to `~/.ssh/id_ed25519`) is skipped, in transfers and in Sync.
- **Downloaded files are marked as coming from the internet**, like browser downloads, so macOS asks
  before running a downloaded app or script (Settings → Transfers).
- **Double-click never runs code.** If your "open with" setting is *Default app*, Ferry refuses to
  open `.command`, `.app`, scripts, installers and similar files from a server.
- **Local copies are temporary.** Files opened for editing or Quick Look (which can include
  `wp-config.php` and other secrets) are kept in a private cache folder and deleted when Ferry quits
  or launches. Ferry warns you if you quit with files still open for editing.
- **Edits don't overwrite other people's changes.** If a file changed on the server after you opened
  it, Ferry asks before uploading your version.
- **Sync is cautious by default.** It never overwrites a newer file or deletes anything unless you
  tick those options, shows every action first, asks again before deleting, and skips deletes if any
  copy failed.

## Updates

- Updates are only fetched over HTTPS and only if newer than the installed version.
- The download must match the SHA-256 in the feed **and** pass a code-signature check. When Ferry is
  signed with a Developer ID, an update must be signed by the *same Apple developer team*; an update
  signed by anyone else is refused even if the update server is compromised.
- Ad-hoc (unsigned) builds can only check that the signature is intact, which is weaker. Release
  builds for coworkers should be Developer ID signed and notarized (see README).

## Sharing server lists

Exported lists contain names, hosts, usernames, ports, key *paths* and start folders, never
passwords or keys. Imported entries are checked and anything that could inject ssh options
(e.g. a host starting with `-`) is skipped.

## Activity log

Ferry keeps a plain-text activity log in `~/Library/Logs/Ferry` (folder mode 700, files 600), one
file per day, deleted after 14 days by default (Settings → Activity log). It records actions and
results: server names and hosts, file paths, transfer states and error messages. It never records
passwords, passphrases, keys or file contents; for ssh prompts it notes only the kind of prompt and
whether it was answered. Paths can still reveal what you worked on, so glance over an excerpt before
pasting it somewhere public.

## Not covered

- Malware already running as your user can read `~/.ssh` keys and use your session regardless of
  Ferry; keep keys passphrase-protected (macOS can store the passphrase in Keychain).
- Ferry trusts the servers' own file permissions; it doesn't change ownership or modes on upload.
- Searching inside files runs `grep` on the server over ssh with your account's permissions.

## Reporting

Found a security problem? Please report it privately through GitHub (Security → Report a vulnerability) rather than opening a public issue.
