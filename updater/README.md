# Kit updater

`rae-update` installs the RAE Connect program on a kit. It replaces `Update.sh`, `StagedUpdate.sh` and
`DevUpdate.sh`, which bricked kits on weak links (the M200119 incident, November 2026): they ran with no
lock, unzipped a download they never checked over the live program, and recorded the update as done
whatever happened. A failed checksum fetch alone was enough to start a full download.

This is phase 1 of the update plan ("Updating the Update", 2026-11-16): the same `connect.zip` and
`connect.zip.sha256` from the same feeds, installed safely. The script's header says what one run does.

## On a kit

| Path | What it is |
|------|------------|
| `/usr/local/sbin/rae-update` | The updater (copied by the playbook) |
| `/RAEConnect/update` | Starts it. Root's crontab runs this every 5 minutes, a line from the kit image |
| `/RAEConnect/update.log` | Its log, one line per run. Rotated at 1 MB by `/etc/logrotate.d/rae-connect` |
| `/etc/systemd/system/RAEConnect.service.d/rae-update.conf` | Points `ExecStart` at `/RAEConnect/current/RAEConnectServer.dll` |
| `/RAEConnect/current` | Link to the release the service runs |
| `/RAEConnect/releases/<sha256>/` | Complete, checked releases: the installed one and the one before |
| `/RAEConnect/cache/<sha256>.zip` | Their zips, used to repair a release whose files changed |
| `/RAEConnect/partial/<sha256>/` | A download in progress; the next run resumes it |
| `/RAEConnect/state/` | `installed`, `previous`, `bad` (one sha256 per line), `lock` |

The program's data (`name.txt`, `Backup/`, `errors.txt`, `version.txt`...) stays in its working folder, `/`.
The old install's files in `/RAEConnect` itself are not touched: until the first release passes its
health check, the service runs them as before, and they are the fallback if that release fails.

## Day to day

- **Channel**: `devBranchEnabled.txt`, else `stageBranchEnabled.txt`, else production, read from the
  program's working folder on every run. A change takes effect within 5 minutes; Ansible no longer has to
  run for it.
- **Health check**: after a switch, the new process must rewrite `version.txt` within 2 minutes (the program
  does so at startup) and then run a minute without systemd restarting it. It does not depend on the cloud.
- **A release that fails** is switched back and its sha256 goes in `state/bad`, so it is not tried again.
  Publish a new build to try again, or delete its line from `state/bad` to retry the same one.
- **The service is started** whenever a run finds it stopped or failed. To keep the program stopped, comment
  out the `/RAEConnect/update` line in root's crontab as well.
- **Back to the old install by hand**: `rm /etc/systemd/system/RAEConnect.service.d/rae-update.conf`,
  `systemctl daemon-reload`, `systemctl restart RAEConnect`.

## Tests

```bash
bash tests/updater/run-tests.sh            # every scenario, about 2 minutes
bash tests/updater/run-tests.sh rollback   # the scenarios whose name contains "rollback"
```

Each scenario builds a pretend kit in a scratch folder under `/tmp`: an old install, a local feed with Range
support (`feed.py`) and `fake-systemctl` running `fake-dotnet`. They need bash, python3, wget, unzip, flock
and setsid, and run as any user on Linux. The GitHub workflow runs them and shellcheck on every push.

## Not covered yet

- The dashboard still uses `DashboardUpdate.sh`, which has the same defects. It runs from its install folder
  (`WorkingDirectory=/ConnectDashboard`), so it needs its own look before it moves to releases.
- Phase 2 of the plan: a signed per-file manifest, so a typical update is about 46 KB instead of 8.5 MB, and
  the feed can no longer be spoofed over plain HTTP.
- A systemd timer in place of the image's cron line.
