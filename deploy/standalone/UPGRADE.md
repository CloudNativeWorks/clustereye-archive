# Upgrade a ClusterEye server

For a server that was installed with ClusterEye's `install.sh`. One file, the
update package, upgrades the API and the UI (the web interface). The server
needs no internet access.

The upgrade backs up the database first. If the new version does not work, it
puts the previous version back by itself. Agents and the database software are
not upgraded.

There are two ways:

- [From the UI](#upgrade-from-the-ui): an administrator does everything in the
  browser. The server must be ready for this, which takes one upgrade over SSH.
- [Over SSH](#upgrade-over-ssh): on the server itself. You need it for that one
  upgrade, and you can use it for every other.

You can skip versions. For a normal upgrade, read the next section and the one for
the way you choose. The rest is for problems and background.

`1.6.82` and `1.6.91` in the commands are examples: use the versions in the name of
your file. If you are logged in as root, leave out `sudo`.

**No update package yet?** If <https://archive.clustereye.com/updates/> says that
none has been published, use [Upgrade with internet instead](#upgrade-with-internet-instead).

## Before you start

- **Plan an outage.** ClusterEye is down, and collects no monitoring data, from
  the message "The API is stopped now" until the upgrade ends. In the UI, that is
  from the step **Install** on. Agents reconnect by themselves. The new version
  may have to change the database, which can take up to 60 minutes if it is
  large. The backup is made before the outage.
- **Free disk space:** at least the size of the database plus 2 GB, on the disk
  of `/var/lib/clustereye-upgrade`. The script measures exactly and refuses if
  there is too little. To see the size of a database on this server:

  ```bash
  sudo -u postgres psql -d clustereye -Atc "SELECT pg_size_pretty(pg_database_size('clustereye'))"
  ```

- **nginx must run** and accept its configuration: `sudo nginx -t`.
- **Your own nginx changes:** the upgrade writes `clustereye.conf` and the two
  `.inc` files again. It keeps ports, listen addresses, certificate
  paths and the server names of ClusterEye's own site. It warns about each other
  server name and port in that file. Note any other change you made, and make it again afterwards.

## Upgrade from the UI

**Once, over SSH: make the server ready.** An upgrade needs root rights, which
ClusterEye itself does not have. So the server gets a small helper that runs only
for an upgrade. API 1.6.84 and later bring it:

- **New installation** with such a version: ready, nothing to do.
- **Older server:** upgrade it one last time [over SSH](#upgrade-over-ssh) or
  [with internet](#upgrade-with-internet-instead). The next upgrades can then
  start in the UI.

**1. Open the card.** Log in as an administrator and open **Settings → System
Status**. The card **ClusterEye version** shows the installed and the available
version. If it says that this server cannot be upgraded from here yet, make it ready
first, see above.

**2. Choose Update now.** Your browser downloads the package and sends it to the
server; the server itself needs no internet access. Keep the tab open until the
transfer has ended. If the browser has no internet access either, see
[below](#without-internet-in-the-browser).

**3. Confirm** in the dialog that opens after the transfer. It shows the versions and
whether a backup is possible. Enter your ClusterEye password, and the 2FA code if it
asks for one.

**4. Wait.** The card shows the steps Verify, Back up, Install and Check. ClusterEye
restarts on the way, so the page has no connection for some time. That is
expected. You can close the browser now; the upgrade goes on. The card also shows
it to other administrators.

**5. Read the result** on the card, see [the results](#the-results-in-the-ui). After
a successful upgrade, choose **Reload ClusterEye**.

Good to know:

- **No backup possible?** The dialog says why. Correct that, or tick **Continue
  without a backup; I have my own**.
- **Running work:** the upgrade does not start while Database Fleet or the Migrator
  works on something. The dialog names it. Wait until it has finished.
- **Your own proxy in front of ClusterEye** must let requests of 8 MiB through, or
  the transfer fails.
- **Check for new versions:** the browser of an administrator asks
  `archive.clustereye.com`, not the server. The switch on the card turns this off.

### Without internet in the browser

1. On a computer with internet, open <https://archive.clustereye.com/updates/>. It
   shows the newest package, its checksum and how to compare it. Download the file.
2. Take the file to a computer that can open your ClusterEye, for example on a USB
   stick. Do not unpack it.
3. On the card, choose **Upload package file** and select it. Go on with step 3 above.

The server checks the ClusterEye signature of every package by itself and refuses
a file that is damaged or was changed.

### The results in the UI

| Result | The server now | What to do |
|---|---|---|
| Upgrade complete | Runs the new version | Reload the page. A package cannot go back to an older version |
| The upgrade did not begin | Nothing was changed: it runs the same version as before | Read the reason on the card and correct it. Then start again; if the package is not on the card any more, upload it again |
| The upgrade failed and was undone | Runs the previous version again. The database is not set back; you normally need no restore | Read the reason and the log on the card. Correct it and start again, or send the log to ClusterEye support |
| The upgrade failed and could not be undone, or it is not known how the upgrade ended | ClusterEye may be down | See below |

**If ClusterEye does not come back**, or the card does not know how the upgrade ended:
wait some minutes first. After a power failure or a killed upgrade, the server
finishes it or puts the previous version back by itself. Then look at the server
over SSH:

```bash
sudo systemctl status clustereye-api
sudo journalctl -u clustereye-upgrade -n 200
```

Correct what you find there, for example a full disk. Then put the previous
version back. This starts no upgrade:

```bash
sudo bash /var/lib/clustereye-upgrade/package/upgrade.sh --recover
```

Exit code 3 means success here: the previous version runs again. 0 is success as
well: the new version works after all. If the file does not exist, no upgrade is
left to undo. After code 4, go on with step 3 of
[After exit code 4](#after-exit-code-4).

## Upgrade over SSH

**1. Download**, on a computer with internet. Open
<https://archive.clustereye.com/updates/>. The page shows the newest package, its
checksum (SHA-256) and what is new. Download the file. For scripts, `url` and
`sha256` are also in <https://archive.clustereye.com/updates/latest.json>.

**2. Compare the checksum** with the one on the page. If it differs, download again.

```bash
sha256sum clustereye-api1.6.82-ui1.6.91.ceupdate
```

On Windows use `certutil -hashfile <file> SHA256`, on a Mac `shasum -a 256 <file>`.

**3. Copy the file to the server**, for example with `scp` or a USB stick. Go
to the folder that contains it. Run `sha256sum` there too and compare again.

**4. Unpack it** into a new folder below `/root`, where no other user can
change the files. Do not use `/tmp` or the folder of an older package. If
`mkdir` says that the folder exists, choose another name.

```bash
sudo mkdir -m 0700 /root/ce-upgrade-1.6.82 && \
  sudo tar -xf clustereye-api1.6.82-ui1.6.91.ceupdate -C /root/ce-upgrade-1.6.82
```

**5. Start the upgrade.** It asks no questions. If `tmux` or `screen` is
installed, run it in there, so that a lost connection does not stop it.

```bash
sudo /root/ce-upgrade-1.6.82/upgrade.sh
```

**6. Check the result.** The last lines must say "Upgrade complete" and name
both versions. Then open ClusterEye in the browser and log in. You can also
print the exit code, directly after the upgrade; `0` is success:

```bash
echo $?
```

**7. Delete the folder** when everything works:

```bash
sudo rm -r /root/ce-upgrade-1.6.82
```

**The comparison in steps 2 and 3 is always necessary over SSH:** only it shows that you
have the file that ClusterEye published. The script's own checks find damaged or
mixed files. If it warns that "the ClusterEye signature was NOT checked",
because `gpg` is not installed, you can go on if you made the comparison.

## Exit codes

For an upgrade over SSH. What the UI shows is in
[The results in the UI](#the-results-in-the-ui).

| Code | Meaning | The server now | What to do |
|---|---|---|---|
| 0 | Done | Runs the new version | Nothing. A package cannot go back to an older version |
| 1 | Refused | Unchanged. If an earlier upgrade was cut off, that one was finished or undone first; the output says so | Read the last messages, see [Refusals](#refusals) |
| 2 | Only showed the versions (upgrade with internet) | Unchanged | Run it again with `--yes` |
| 3 | The upgrade failed | Runs the previous version again. If that did not work before either, the output says so | Read the reason after "The upgrade did not succeed". Correct it and run the same command again, or send the output to ClusterEye support |
| 4 | The upgrade failed, and so did going back | ClusterEye may be down | See the next section |

After code 3 the database is not set back. The previous version runs on it as
it is, and you normally need no restore.

## After exit code 4

1. Find the cause, for example a full disk or a port in use, and correct it:

   ```bash
   sudo systemctl status clustereye-api nginx
   sudo journalctl -u clustereye-api -n 100
   sudo nginx -t
   ```

   If the output says "nginx still runs with the new configuration", run
   `sudo systemctl restart nginx`.

   If it says "the API runs but does not answer", the script waited 30 minutes.
   The API may only need more time: watch its log, and go on when ClusterEye
   answers or the log shows an error. Step 2 starts the API again.

2. Put the previous version back. This starts no upgrade:

   ```bash
   sudo /root/ce-upgrade-1.6.82/upgrade.sh --recover
   ```

   After an upgrade from the UI, take the command in
   [The results in the UI](#the-results-in-the-ui) instead.

   Exit code 3 now means success: the previous version runs again. 0 is success
   as well: the new version works after all. With 4 neither runs. After an upgrade
   with a package, the server also tries this by itself whenever it starts.

3. Still code 4? If the API's log complains about damaged or missing data, see
   [Restore the database](#restore-the-database-by-hand). If not, send the
   output to ClusterEye support.

4. **Only if** the output says "The files of the previous version are all in
   place", you can also install a newer package over them. Remove this file,
   then run the upgrade command of the newer package:

   ```bash
   sudo rm /var/lib/clustereye-upgrade/in-progress
   ```

Do not delete `/var/lib/clustereye-upgrade/previous`. The files of the previous
version are in it.

## If the upgrade is interrupted

**Over SSH: run the same command again.** It does not matter where the upgrade stopped.

- **An upgrade from the UI** does not need the browser: it goes on when you close
  it. After a power failure, or when it was killed, the server finishes the upgrade
  or puts the previous version back by itself. Open the card again after some
  minutes.
- **Lost SSH session or Ctrl-C:** the script stops and, if it had begun to
  change the server, puts the previous version back. That goes on without your
  terminal. It can take some minutes, and with a large database up to 30 minutes,
  because the old version can be slow to start. If the next run says "Another upgrade is
  running", wait and try again. Ctrl-C does not stop it while it goes back.
- **Power failure during an upgrade with a package:** when the server starts
  again, it finishes the interrupted upgrade if the new version works; if not, it
  puts the previous version back. Give it some minutes, then look at `phase`, see
  below. An upgrade with internet is not repaired by itself, nor is the first
  upgrade that brings this function: then run the command again.
- **A killed script, started over SSH:** nothing is repaired until you run the command again, so do
  that soon. The script then finishes the interrupted upgrade if the new version
  works; if not, it puts the previous version back and starts the upgrade again.
- **You ran `install.sh` after that, and it failed:** run it again until it
  succeeds. Until then, `upgrade.sh` first finishes or undoes the interrupted
  upgrade, which can put the older version back.

To repair the server without a new attempt, run the command with `--recover` as
its only option. Exit code 0 then means that the upgrade was finished or that there was nothing to do,
3 that the previous version runs again.

To see how the last run ended, look at `phase`: `done`, `rolled_back` (previous
version) or `failed` (see `message`). Anything else means that it still runs or
was cut off. After a lost SSH session, `message` has the reason and `exit_code`
the code. After code 4, running it with `--recover` also prints the advice again.

```bash
cat /var/lib/clustereye-upgrade/status.json
```

## Refusals

Nothing was changed. Correct the cause and run the same command again. In the UI,
upload the package again and start it.

| Message | What to do |
|---|---|
| "The versions in this package are already installed" | Nothing, the server is up to date |
| "The package is older than this server" | Download the newest package |
| "Another upgrade is running" | Wait until it ends |
| "File is not part of this package" | Unpack into a new, empty folder |
| "Other users could replace this package" | Unpack below `/root`, as in step 4 |
| "The package is damaged or was changed" | Compare the checksum, copy the file again |
| "pg_dump was not found on this server" | Install the PostgreSQL client, same main version as the database server. If you cannot, make your own backup and use `--no-backup` |
| "is older than the database server" | Install the PostgreSQL client version that the message names |
| "Not enough free space on" | Free the space that the message names. You can move old backups to another place, except the one that the message names; delete nothing else in `/var/lib/clustereye-upgrade` |
| "The database on", then "could not be read" | Check that PostgreSQL runs, and the `DB_` values in `/etc/clustereye/secrets.env` |
| "nginx is not running" | `sudo systemctl start nginx` |
| "nginx does not accept its present configuration" | Correct what `sudo nginx -t` shows |
| "does not belong to root alone" | Other users could change the certificate or the package; the message says which. Check that the files are yours, then run the command that the script prints |
| "Going back automatically was tested only from" | Only a warning: your version is older than that. The script does not wait. Stop it with Ctrl-C before "The API is stopped now" and first make a snapshot of the server, or ask ClusterEye support |
| "is, or contains, a mount point" | Copy the files to the normal disk and unmount it, as the message says |

## Certificates have moved

Older versions kept the certificate in `/etc/clustereye/tls`. The first upgrade
copies it to these files and then removes the old folder:

- `/etc/nginx/clustereye/tls/server.crt` (certificate)
- `/etc/nginx/clustereye/tls/server.key` (private key)
- `/etc/nginx/clustereye/tls/server.pass` (only if the key has a passphrase)

**If you or a scheduled job renew the certificate, write to the new files from
now on**, then reload nginx:

```bash
sudo cp -a /etc/nginx/clustereye/tls /root/tls-2026-12-19
sudo install -m 0644 <new-certificate> /etc/nginx/clustereye/tls/server.crt
sudo install -m 0600 <new-key> /etc/nginx/clustereye/tls/server.key
sudo nginx -t && sudo systemctl reload nginx
```

`<new-certificate>` and `<new-key>` are your renewed files. Use the present date
in the name of the copy. If `nginx -t` shows an error, copy the two old files
back from it. Delete the copy afterwards; it contains the old private key.

If `server.crt` and `server.key` are links to files elsewhere, renew those files
instead: `install` would replace the links. If `clustereye.conf` names a
certificate in any other folder, it stays there and nothing changes.

## The database backup

- **Where:** in `/var/lib/clustereye-upgrade/backups`, readable only by root.
- **How many:** the newest two and, in addition, the first one of a series of
  attempts. A series ends with a successful upgrade, or when there was no new
  backup for 24 hours. Older ones are deleted when the next backup is complete.
  **If you try again after more than 24 hours, the script no longer protects the
  backup from before your first attempt.** Copy that backup to another place
  before you try again.
- **What it contains:** the ClusterEye database with settings, users, servers,
  alarms and audit records.
- **What it leaves out:** two large histories, of which only the empty tables
  are in the backup: the internal calculations of the anomaly detection, and
  the earlier missing-index findings for PostgreSQL.
- **What it does not contain at all:** metrics in InfluxDB and ClickHouse, the
  certificates, and `/etc/clustereye` with the key that decrypts stored
  passwords.
- **It is no disaster-recovery copy.** It is on the same server and is meant
  only to repair a failed upgrade. Keep your own regular backups.
- **Space:** at least 1 GB must stay free while it is made.

If you have just made a backup or a VM snapshot of your own, you can skip it:

```bash
sudo /root/ce-upgrade-1.6.82/upgrade.sh --no-backup
```

## Restore the database by hand

The script never restores the database by itself. Do it only if the data is
damaged, best together with ClusterEye support. If support says that only some
tables are damaged, they give you the commands for that.

**Everything stored after the backup is lost.** A few old query anomalies may be
missing or may appear again. The damaged database is kept, so the disk needs
room for a second one.

Open a root shell with `sudo -i` and keep it open for all steps. If a command
shows an error, do not go on; see the end of this section.

**1. Choose the backup.**

```bash
ls -l /var/lib/clustereye-upgrade/backups
```

`clustereye-20261219T203000Z-api1.6.81.dump` was made on 19 December 2026 at
20:30 UTC, when API 1.6.81 was installed. **Take the one from before the first
attempt that failed**; later ones can contain the damage. Only if ClusterEye then
ran for days without missing data, take the newest one from before the next
attempt. First copy it to another place that only you can read; it contains user data and
password hashes.

**2. Name the backup and the PostgreSQL tools.** `F` is the backup file. The
upgrade printed `BIN` when it made the backup. It is usually
`/usr/lib/postgresql/<version>/bin` on Debian and Ubuntu and
`/usr/pgsql-<version>/bin` or `/usr/bin` on Red Hat systems.

```bash
cd /
F=/var/lib/clustereye-upgrade/backups/<backup-file>
BIN=/usr/lib/postgresql/16/bin
```

If PostgreSQL on this server does not use port 5432, also run
`export PGPORT=<port>`.

**Only if the database is on another server:** also run this, and write
`nobody` instead of `postgres` after every `runuser -u` below. The commands then
ask for the password. `<administrator>` must be a superuser there.

```bash
export PGHOST=<server> PGPORT=5432 PGUSER=<administrator> HOME=/
```

**3. Compare the versions.** This prints the version of the database and that
of `pg_dump`. You need it in step 6.

```bash
runuser -u postgres -- "$BIN/pg_restore" --list < "$F" | grep 'Dumped'
```

**4. Stop the API.** Do not start it before step 7 has succeeded: without its
database it would create an empty one.

```bash
systemctl stop clustereye-api
```

**5. Create a new database.** The name after `-O` is `DB_USER` in
`/etc/clustereye/secrets.env`.

```bash
runuser -u postgres -- "$BIN/createdb" -T template0 -O clustereye clustereye_restore
```

**6. Load the backup.** If both main versions in step 3 are the same:

```bash
runuser -u postgres -- "$BIN/pg_restore" --exit-on-error -d clustereye_restore < "$F"
```

If `pg_dump` was newer than the database, use this command **instead**:

```bash
set -o pipefail; runuser -u postgres -- "$BIN/pg_restore" -f - < "$F" | sed '1,50{/^SET transaction_timeout = 0;$/d;}' | runuser -u postgres -- "$BIN/psql" -Xq -o /dev/null -v ON_ERROR_STOP=1 -d clustereye_restore
```

**7. Exchange the databases.** This does both or nothing.

```bash
runuser -u postgres -- "$BIN/psql" -Xq -d postgres -c 'ALTER DATABASE clustereye RENAME TO clustereye_damaged; ALTER DATABASE clustereye_restore RENAME TO clustereye'
```

If PostgreSQL says that other users access a database, this shows who. Close
those sessions, stop a monitoring agent that connects again, and repeat step 7.
If it says that `clustereye_damaged` already exists, from an earlier restore,
rename that one first, see below.

```bash
runuser -u postgres -- "$BIN/psql" -X -d postgres -c "SELECT datname, usename, application_name, client_addr FROM pg_stat_activity WHERE datname LIKE 'clustereye%'"
```

**8. Start ClusterEye.**

After exit code 4, or if the file `/var/lib/clustereye-upgrade/in-progress`
exists, run `upgrade.sh --recover` as in [After exit code 4](#after-exit-code-4).
It puts the previous version back and starts it; code 3 means success. Do not
start the API yourself: the new version could change the database again.

In all other cases, start it. (After exit code 0 that is the new version, which
may change the restored database again: ask ClusterEye support first.)

```bash
systemctl start clustereye-api
```

Then check `systemctl status clustereye-api` and log in to ClusterEye.

**Do not run the same upgrade again** before ClusterEye support has looked at
it. It would change the restored database in the same way.

**9. Delete the damaged database**, but only after some days without problems:

```bash
runuser -u postgres -- "$BIN/dropdb" clustereye_damaged
```

### If the restore does not work

**Step 5 or 6 failed:** ClusterEye's database is unchanged. Remove the
incomplete one, then begin again at step 5 or go to step 8.

```bash
runuser -u postgres -- "$BIN/dropdb" --if-exists clustereye_restore
```

**ClusterEye does not work with the restored database:** stop the API as in step
4, then exchange the databases back. Never delete `clustereye_damaged`.

```bash
runuser -u postgres -- "$BIN/psql" -Xq -d postgres -c 'ALTER DATABASE clustereye RENAME TO clustereye_restore; ALTER DATABASE clustereye_damaged RENAME TO clustereye'
```

Now everything is as before step 7, and the API is still stopped. Ask ClusterEye
support, or remove `clustereye_restore` as above and begin again at step 5 with
another backup. To use ClusterEye as it was, go to step 8.

**`clustereye_damaged` already exists:** give the older one another name.

```bash
runuser -u postgres -- "$BIN/psql" -Xq -d postgres -c 'ALTER DATABASE clustereye_damaged RENAME TO clustereye_damaged_old'
```

## Upgrade with internet instead

If the server may reach `https://archive.clustereye.com` for a while, it can
download the new version itself. **This makes no database backup**, so make your
own first. Or download the package on the server and follow the steps above,
which makes one.

Keep the access open until you see "Upgrade complete": after an interruption the
script is downloaded again. If the access is closed by then, an unpacked package
can finish or undo the upgrade as well, with `--recover`. Only "Upgrade complete"
means success here; if `curl` itself fails, the exit code can also be 0.

Show the newest and the installed versions, without any change (exit code 2):

```bash
curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | sudo bash -s --
```

Upgrade both to the newest. `--yes`, or the same versions again, installs
everything again even if it is up to date, with a short outage:

```bash
curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | sudo bash -s -- --yes
```

Or choose the versions. With only one of the two options, only that part is
upgraded. For the UI alone, the API must be running.

```bash
curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | sudo bash -s -- --api-version=1.6.82 --ui-version=1.6.91
```

After an upgrade to API 1.6.84 or later, the next one can start in the
[UI](#upgrade-from-the-ui).

Exit codes and going back are the same as with a package. `--recover` takes
the place of `--yes`. `--no-backup` is only for packages.

## Files that an upgrade can leave

`<time>` and `<number>` stand for the date and time.

| File or folder | What it is | What to do |
|---|---|---|
| `/var/lib/clustereye-upgrade/backups` | [Database backups](#the-database-backup) | Keep |
| `/var/lib/clustereye-upgrade/previous` | The version before the last upgrade | Keep |
| `/var/lib/clustereye-upgrade/package` | After exit code 4: the scripts that go back when the server starts | Keep. The next successful run deletes it |
| `/var/lib/clustereye-upgrade/logs` | The logs of the last five upgrades from the UI | Keep |
| `/etc/nginx/conf.d/clustereye.conf.bak.<number>` | nginx configuration before an upgrade | Take over your own changes, then delete |
| `/etc/nginx/conf.d/clustereye.conf.broken.<number>` | A new configuration that nginx did not accept | Send it to ClusterEye support, then delete |
| `/etc/nginx/conf.d/clustereye.conf.kept.<time>` | Your configuration, if you changed it after an upgrade was cut off and the script then went back | Take over your changes, then delete |
| `/var/lib/clustereye-upgrade/nginx-includes-<time>` | The two old `.inc` files from `/etc/clustereye`, which nginx no longer uses | If you had changed them, take over your changes. Then delete |
| `/etc/clustereye/tls-MOVED.txt` | A note that the certificate has moved | Change your renewal job, then delete |
| `/etc/clustereye/tls.old-<time>` | The old certificate folder, if it had other files than the new one. **Can contain private keys** | Copy what you need to a safe place, then delete |
| `/etc/nginx/clustereye/tls.discard-<time>` | Certificate files of a failed upgrade that were replaced by different ones. **Can contain private keys** | Check that the right certificate is in use, then delete |
