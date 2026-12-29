# Changelog

What changed for people running these scripts. Newest first.

## v1.0.6 (Tue Dec 29, 2026)

Certificate renewal, the health check and the Docker firewall are locked down more tightly, renewal no longer looks failed on a machine with no `mail` command, and the Docker install says at once when a ZIP cannot be built.

### Changed (read this before you update)
- **Health check on port 8080 (Hardening script):** it now answers on this machine only, unless you choose to open it. If an outside monitor such as UptimeRobot reads `http://<your server>:8080/health`, answer **y** at the new question when you run the Hardening script again (or set `TAK_HEALTH_PUBLIC=yes`). With any other answer the script closes port 8080 in `ufw` and the monitor reports your server as down. The check now runs as the account `nobody`, not as root.
- **The certificate renewal script moved** from `/opt/tak/renew-letsencrypt.sh` to `/usr/local/sbin/takserver-renew-letsencrypt.sh`, where only root can change it. The timer keeps its name. To renew by hand: `sudo /usr/local/sbin/takserver-renew-letsencrypt.sh`. A server that is already installed moves when you run the patch below.
- **The 5.7 hardened Docker ZIP (`takserver-docker-hardened-5.7-*`) is refused** before anything is unpacked. Its database image comes from Iron Bank, which no longer allows the download, so the install always stopped at the first build. Use the standard 5.7 ZIP, or a 5.8 or later hardened ZIP.

### Fixed
- Certificate renewal set up by `patches/fix-caddy-renewal.sh` on a machine with no `mail` command: a good renewal ended with `command not found` and looked failed. It now ends normally and writes one line in `/var/log/takserver-cert-renewal.log`.
- Certificate renewal: the new keystore belongs to TAK Server's own account, with mode 600, from the start. Backups of the old renewal script go to `/var/backups/takserver-cert-renewal`, which only root can read.
- Hardening script: the mail password file is never readable by other users, the Gmail app password does not show while you type it, and mail with no encryption needs a typed `YES`. Log rotation for `/opt/tak/logs` runs as TAK Server's account.
- Docker install: the database password is no longer printed in the middle of the install log (it is shown once, in the summary at the end). When you start the installer with `sudo`, the certificate files belong to your own user.
- `docker/tak-docker-enable-enrollment.sh --verify-user`: the login is no longer visible in the machine's process list.

### Added
- `sudo ./docker/tak-docker-firewall.sh check 8089 8443 8446` shows which Docker ports other machines can reach, over IPv4 and IPv6. It changes nothing. The installer runs it at the end.
- The Docker firewall rules also cover IPv6 when Docker has its own IPv6 rules.
- `docker/tak-docker-update-db.sh` finds an old install that has the database port (5432) open on every network interface, and asks to close it. `--db-loopback` closes it without the question. `--keep-db-port` keeps it open, for a two-server setup.

### Installed before this version?
Run `git pull` first. Then do the steps that fit your install. Each one is safe to run again.

- **Certificate renewal (Caddy):** run the patch once. Your domain and alert emails are kept.
  ```
  sudo bash patches/fix-caddy-renewal.sh
  ```
  If you made your own systemd override with an `ExecStart=` line for `takserver-cert-renewal.service`, change the path there by hand.
- **Hardening:** run the Hardening script again to get the health check, mail and log changes. Read the note about port 8080 above first.
- **Docker firewall:** run `sudo ./docker/tak-docker-firewall.sh persist 8089 8443 8446`. Add any other port you opened on purpose.
- **Docker database port:** run `./docker/tak-docker-update-db.sh`. It asks before it stops TAK Server, which is down for about 2 to 5 minutes. If the database is already up to date, it changes nothing: add `--force --db-loopback` to close an open port 5432.

### Known limit
- Docker containers do not start by themselves after a reboot or a Docker restart (same as before). Start them with `docker start takserver-db-<VERSION> takserver-<VERSION>`.

## v1.0.5 (Mon Nov 30, 2026)

The Ubuntu install script no longer touches a TAK Server that is already installed, TAK Server is never left stopped by the certificate scripts, and the Docker install works again with an older TAK Server 5.8 ZIP.

### Changed (read this before you update)
- **The Ubuntu install script (`Ubuntu_22.04_TAK_Server_install.sh`) is for a new machine only.** On a machine that already has TAK Server (also half installed, left over in `/opt/tak`, or running in Docker) it now stops before it changes anything, and says what to do. Before, a second run deleted every certificate with no copy, and enrolled phones no longer matched the server.
  - To update TAK Server, do not run this script. Put the new `.deb` in a folder and run `sudo apt install ./takserver_<version>_all.deb`, then `sudo systemctl daemon-reload` and `sudo systemctl start takserver`. The update stops TAK Server and does not start it; it answers about 90 seconds after the start.
  - To start over on purpose: `sudo TAK_REINSTALL=yes ./Ubuntu_22.04_TAK_Server_install.sh`. The script first saves the certificates, settings and database in `/root/tak-backup-<date>`, with a `RESTORE.txt` that says how to put them back. Phones must enroll again.
  - An older TAK Server `.deb` over a newer server is refused. Two `.deb` files in the folder, no `.deb`, a busy port 8089, 8443 or 8446, or another PostgreSQL on the machine also stop the script before any change.

### Fixed
- Ubuntu install script: `CoreConfig.xml` gets one `certificateSigning` block, not one more on every run. The firewall step opens the port `sshd` really uses (before, only port 22), so a server with SSH on another port is no longer locked out.
- Ubuntu Caddy script: TAK Server is no longer left stopped if the script stops on an error (no DNS record yet, no certificate). It starts TAK Server again on the way out. It stops before it changes `CoreConfig.xml` if the keystore cannot be made, and saves your existing Caddyfile and `CoreConfig.xml` as `.backup-<date>` files first.
- Certificate renewal (the Caddy script, the Hardening script and `patches/fix-caddy-renewal.sh`): the new keystore is built beside the old one and swapped in only when it works. Before, the old keystore was deleted first, so a failed renewal could leave TAK Server with no keystore and port 8446 down, with a "renewed" mail. A failed renewal now keeps the old keystore and says so. Each run of `patches/fix-caddy-renewal.sh` keeps its own backup of your renewal job.
- Hardening script: the PostgreSQL guard dog now asks PostgreSQL itself (on Ubuntu the `postgresql` unit stays "active" when the database is stopped, so the old guard dog never saw it). A failed SSH port change puts SSH back to port 22 and carries on.
- Docker install: running it again after you removed the old containers no longer stops at the certificate step with a half-built server. The old `tak/` and `tak-db-data` folders are renamed to `tak.old-<date and time>` and `tak-db-data.old-<date and time>` and the install starts clean. Nothing is deleted: move the folders back to restore the old install.
- Docker install with an older TAK Server 5.8 ZIP (for example `takserver-docker-hardened-5.8-RELEASE-75.zip`): no longer stops with `Could not depsolve transaction`. If the first image build fails with that error, the installer builds once more from a copy of the Dockerfile with `microdnf update --nobest`. Your ZIP's own Dockerfile is not changed. The newest ZIP builds as before.
- `docker/tak-docker-fix-wal.sh` on an install that is already fixed says `WAL archiving is already set to /bin/true. Nothing to fix.`
- Guide: the backup, restore and check commands named a database `takserver`. TAK Server's database is `cot`. Fixed everywhere.

### Installed before this version?
- **Ubuntu `.deb` install:** run `git pull`. The install script changes only matter for a new machine. Nothing to run on a server that works.
- **Certificate renewal:** the renewal job on your server is the old one. Run `patches/fix-caddy-renewal.sh` again (the command is in the README) to replace it.
- **Hardening:** run the Hardening script again to get the PostgreSQL guard dog and the SSH and email changes.
- **Docker:** `git pull`. Nothing else to run (the fixes are in the installer).

## v1.0.4 (Thu Nov 19, 2026)

Docker installs of TAK Server 5.8 no longer fill the disk with database log files, the installer takes the TAK ZIP's path, and it warns about small machines.

### Fixed
- Docker install of TAK Server 5.8: PostgreSQL now recycles its write-ahead log (WAL). TAK's database config copied each WAL file into a folder that does not exist, so every copy failed and PostgreSQL kept every file instead of staying near 1 GB, and the disk of a busy server filled up over time. New installs are fixed by the installer. Nothing was ever archived, so nothing is lost.

### Added
- Docker install: you can pass the path of the TAK Server Docker ZIP (`./docker/tak-docker-install.sh /path/to/takserver-docker-<version>.zip`). The ZIP can be anywhere. With no path, it works as before. A missing file, or a file that is not a `takserver-docker-*.zip`, stops the script before any step. Thanks @tranzmatt.
- Docker install: warns when the machine has under 8 GB of RAM. It only warns and keeps going. Thanks @tranzmatt.
- Guide: Raspberry Pi 5 / ARM64 notes, contributed by @tranzmatt from his own Pi 5. We have not tested them.

### Installed with v1.0.3 or older (Docker)?
Get the new scripts (`git pull`), then run `./docker/tak-docker-fix-wal.sh` once on the machine that runs TAK Server. `--check` only looks. It does not restart TAK Server, takes about a minute, and is safe to run again. Measured on a test server that had grown to 2.2 GB of WAL: back to about 850 MB at once.

## v1.0.3 (Tue Nov 17, 2026)

TAK Server's private keys are now readable only by TAK Server's own account, the Docker installer runs without a terminal, and a refused ATAK address says why.

### Changed (read this before you update)
- Key files are locked down. On an Ubuntu server a normal login can no longer read `admin.p12` directly, so copying it off with a normal login now fails. As root it works as before. With a normal login: `sudo cp /opt/tak/certs/files/admin.p12 ~/ && sudo chown $USER ~/admin.p12`, then copy it from your home folder.

### Fixed
- Ubuntu and Docker installs: the keystores (admin, user, server, the CA signing keystores) and the CA keys are no longer readable by every user on the machine. Ubuntu: owner `tak`, mode 600. Docker: group 0, mode 640. Truststores stay readable, because they go to phones.
- Docker install runs with no terminal (cloud-init, Ansible, ssh with no tty). `TAK_INTERFACE` picks the network interface, `TAK_DOCKER_ZIP` picks the ZIP.
- Docker install: a refused ATAK address now says why. Before, it asked again with no message.
- `tak-docker-enable-enrollment.sh --verify-user`: if TAK Server answers HTTP 401 (wrong user name or password), enrollment now stays on and the script says to check the name and password. Before, it undid the change, although enrollment was fine.

### Added
- Docker installs: `docker/tak-docker-stop.sh` stops TAK Server, shuts PostgreSQL down cleanly, then stops the database container. A plain `docker stop` kills PostgreSQL, so the next start runs crash recovery and logs "database system was not properly shut down". Use the script before you stop or reboot the machine.

### Installed with v1.0.2 or older?
Get the new scripts (`git pull`), then lock the key files once. Neither way restarts TAK Server.

- Ubuntu: run `Ubuntu_22.04_TAK_Server_Hardening.sh` from the new copy, or the one-line command in DEPLOYMENT-GUIDE.md, "Certificate file permissions".
- Docker: `sudo ./docker/tak-docker-enable-enrollment.sh` (safe to run again).

### Known limit
- Docker containers do not start by themselves after a reboot (same as before). Start them with `docker start takserver-db-<VERSION> takserver-<VERSION>`.

## v1.0.2 (Mon Nov 16, 2026)

ATAK users can sign in to a Docker install with a username and password on port 8446, and the Docker install works again with TAK Server 5.8, on Rocky/RHEL 9 and as a normal user.

### Fixed
- Docker install of TAK Server 5.8: the database image builds again. TAK's image moved to RHEL 10.3, which the PostgreSQL repo does not list yet; the installer now points it at the RHEL 10 folder.
- Docker install sets up certificate enrollment, so ATAK sign-in on 8446 works (before: HTTP 500).
- Docker install asks for the address or name your ATAK users type and puts it in the server certificate. Before, the certificate named only `takserver` and ATAK refused every real address. `TAK_SERVER_NAMES` skips the question.
- Docker install works for a normal user: `sudo` is used for the ownership changes, `certs/files` keeps group 0 so the 5.8 container can make certificates, and the health check no longer lists a file the image does not have (containers show `(healthy)`). The bundle named inside the chosen ZIP is used. Thanks @tranzmatt.
- Docker install on stock Rocky 9 / RHEL 9 installs Docker CE from Docker's repo instead of the `podman-docker` stand-in, which has no `docker.service`.
- Docker install builds the database image with `--pull --no-cache`, so it always gets the newest PostgreSQL build.
- Ubuntu install: the PostgreSQL and Caddy signing keys and the Caddy repo list are retried up to 5 times and checked. If they still fail, the script stops with a clear message instead of a later `NO_PUBKEY` error.
- `git pull` no longer stops with "Your local changes would be overwritten" after you ran `chmod +x` on the Ubuntu scripts: they are now stored as executable.

### Installed with v1.0.1 or older (Docker)?
Running the installer again stops at the existing database container and changes nothing. Get the new scripts (`git pull`), then run, on the machine that runs TAK Server:

```
sudo ./docker/tak-docker-enable-enrollment.sh --server-name <address your ATAK users type>
```

It turns on ATAK sign-in on 8446, makes a server certificate with the names you give (same CA, so phones keep working), lets `makeCert.sh` inside the container make certificates, and fixes `(unhealthy)` containers. The old files are kept. Leave out `--server-name` to keep your server certificate as it is.

To move the database to the newest PostgreSQL build (keeps your data, takes a backup first, puts the old one back if a check fails):

```
./docker/tak-docker-update-db.sh
```

Details for both are in DEPLOYMENT-GUIDE.md.

### Known limit
- The Docker installer needs someone at the keyboard (it asks questions). A version that can run unattended is planned for v1.0.3.

## v1.0.1 (Wed Nov 11, 2026)

A Docker install of TAK Server no longer leaves extra TAK ports open to the internet. Only the three ports clients use stay open: 8089, 8443 and 8446.

### Fixed
- Docker install: 8444, 9000 and 9001 (federation) are published on this machine only, unless you turn federation on (`FEDERATION_PORTS=true` in the script, or `TAK_FED_BIND=0.0.0.0` with Compose). Docker skips the normal firewall, so the installer also adds its own rules (the `tak-docker-firewall` service). They block outside connections to any published port you did not list, and they come back after a reboot or a Docker restart.
- Docker install: the firewall step also works when you start the installer the way the README says (`./docker/tak-docker-install.sh`). Before, it printed "Could not install the firewall rules" and carried on.
- The install summary lists the open ports.

### Installed with v1.0.0?
Running the installer again stops at the existing database container and changes nothing. To close the ports, get the new scripts (`git pull`), then run this from the installer folder:

```
sudo ./docker/tak-docker-firewall.sh persist 8089 8443 8446
```

Clients keep connecting. If you use federation, add `8444 9000 9001` to that list.

### Docs
- Security problems: please email takwerx@gmail.com instead of opening a public issue (see `SECURITY.md`).
- DEPLOYMENT-GUIDE.md has a port table and how to check which ports an install opens.

## v1.0.0 (Mon Nov 2, 2026)

First tagged release. It also includes the Docker fixes already on main: the TAK database is no longer reachable from outside the box, and 5.6/5.7 bundles build their database image again.

### Fixed
- Docker install of TAK Server 5.8 now works start to finish on a fresh Ubuntu box. The 5.8 hardened containers can now write their logs, config and database, the database starts with its data in place, and the TAK Server health check can log in.
- Docker install of TAK Server 5.8: if the bundle's image build fails because of an outdated base image, the installer retries once with a newer one.
- Docker install installs `docker-buildx`, which TAK Server 5.8 images need to build. Older 5.6/5.7 bundles only get a warning if it's missing.

### Docs
- README and Quick Start now match what's in the repo: Ubuntu 22.04 and Docker. Rocky/RHEL scripts aren't included yet.
