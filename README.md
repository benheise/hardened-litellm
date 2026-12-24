# hardened-litellm

A hardened [LiteLLM](https://docs.litellm.ai) image and stack for a Raspberry Pi 5 (arm64) and amd64, with a daily updater that verifies each release before it installs it and goes back if it doesn't work. It follows the layout and update rules of `torproxy-hardened` and `pihole-hardened`.

## The image

LiteLLM's own image is already built on Chainguard's Wolfi and runs as a non-root user. This one starts from it, removes what a gateway doesn't need, and copies the rest into an empty image:

| | LiteLLM's image | This image |
|---|---|---|
| Shell, busybox, package manager | yes | none |
| nginx, PgBouncer, the LiteAdmin Slack agent | yes | none |
| Wolfi packages | 58 | 43 |
| Python packages | 263 | 206 |
| Size, unpacked / compressed (amd64) | 3.8 GB / 843 MB | 2.0 GB / 462 MB |
| Known vulnerabilities (Trivy, 2026-12-24) | @@A | @@B |
| Application files | writable by the process | owned by root |

Python and Node.js stay, because LiteLLM and its database migrations run on them. So "no shell" makes an attacker's work harder; it doesn't stop one who can run Python.

It is not built from source: the code is what LiteLLM released, apart from two small changes to its database client (`image/patch.py`). Removed with their packages: Datadog and Pyroscope profiling, cost export that needs polars, the granian and gunicorn servers, and Hugging Face's transfer accelerator. The image runs the full proxy only, not LiteLLM's other components.

GitHub Actions checks daily. It builds when a stable LiteLLM release that is at least 72 hours old verifies, and at least weekly to take newer Wolfi packages. Both platforms are tested in the full stack on native machines and scanned, then the image is signed (keyless cosign) with an SBOM attached. A build with a critical, fixable vulnerability is not published. Versions look like `v1.114.2-h7`: LiteLLM's version, then the build number.

## Install

You need 64-bit Raspberry Pi OS (or Debian/Ubuntu), Docker with the compose plugin, and about 5 GB free disk; an SSD is better than an SD card for the database.

```sh
git clone https://github.com/benheise/hardened-litellm.git
cd hardened-litellm
sudo bash deploy/pi-updater/install.sh
```

The installer asks before each change outside its own files. It makes the secrets, asks for your provider keys, verifies the newest release, starts it in `/opt/stacks/litellm`, and turns on the daily updater. `--help` lists the options, such as `--lan-ip`, `--notify URL`, `--soak-hours` and `--mode notify`.

Afterwards, copy the files in `/opt/stacks/litellm/secrets` to your password manager. Database backups don't contain them, and without `LITELLM_SALT_KEY` credentials stored in the database can't be read.

## Use

- **Admin page:** `http://127.0.0.1:4000/ui` on the Pi, user `admin`, password = the master key (`sudo cat /opt/stacks/litellm/secrets/litellm/LITELLM_MASTER_KEY`). From another computer, run `ssh -L 4000:127.0.0.1:4000 you@your-pi` and open the same address there.
- **A key for each app:** create virtual keys on the admin page, each with its own budget and model list. Never give an app the master key.
- **Apps:** set the OpenAI-style base URL to `http://127.0.0.1:4000/v1` and use the virtual key. Models are named `provider/model`, for example `anthropic/claude-haiku-5-5`.

| To | Run |
|---|---|
| See what runs and whether it works | `sudo litellm-update.sh --status` |
| Check for an update without installing it | `sudo litellm-update.sh --dry-run` |
| Update now, if one is due | `sudo litellm-update.sh` |
| Install an urgent fix without waiting | `sudo MIN_RELEASE_AGE_HOURS=0 litellm-update.sh` |
| Go back to the release before the last update | `sudo litellm-update.sh --rollback` |
| Save the database now | `sudo litellm-update.sh --backup` |
| Install a newer Postgres 17 build | `sudo litellm-update.sh --update-postgres` |
| Add or change a provider key | `sudo bash deploy/pi-updater/install.sh --set-key OPENAI_API_KEY` |
| Change models or budgets | `sudoedit /opt/stacks/litellm/config.yaml`, then `cd /opt/stacks/litellm && sudo docker compose restart litellm` |
| Update the installed scripts | `git pull && sudo bash deploy/pi-updater/install.sh` |
| Change updater settings | `sudoedit /etc/litellm-updater.env` |
| See the results of the daily run | `journalctl -u litellm-update.service -n 50` |
| Turn automatic updates off | `sudo systemctl disable --now litellm-update.timer` |

### Provider keys

Each key is one file in `secrets/litellm/`, named after its variable. For a provider other than Anthropic, OpenAI and Gemini, store its key with `--set-key` and add an entry to `config.yaml`.

### Budgets

The whole gateway stops at 25 US dollars per 30 days (`max_budget` in `config.yaml`). A budget stops requests only after the spend is recorded, so it can be passed slightly, and **a model that LiteLLM has no price for counts as free**. LiteLLM downloads its current price list when it starts; restart it after a provider brings out a new model. Set a spending limit at each provider too: that is the one that holds if LiteLLM itself is compromised.

### Reaching it

Only the Pi itself can connect by default. `--lan-ip 192.168.1.2` (the Pi's address) at install time also opens it to your LAN; on an existing stack, set `LITELLM_LAN_IP` in `.env` and uncomment the line in `compose.yaml`. That is plain HTTP, and Docker's published ports bypass ufw. Don't forward the port on your router. Containers on the same Pi can join the `litellm` network and use `http://litellm:4000` instead.

## What is hardened

- **Images:** pinned by digest. The build accepts LiteLLM's image, and the Pi accepts this one, only with a signature from the right release workflow and when it was built as the release its tag names.
- **Containers:** both run as unprivileged users with a read-only filesystem, no capabilities, `no-new-privileges`, and memory, CPU, process and log limits.
- **Secrets:** in files that only the container's user can read. They don't appear in `docker inspect`, `compose.yaml` or `.env`.
- **Database:** on a network with no route out and no published port. Only LiteLLM can reach it.
- **LiteLLM:** models come from `config.yaml` only, prompts and answers are not stored, spend records are deleted after 90 days, telemetry and the public API browser are off.

## What an update does

The timer runs daily at about 06:15, after the Pi-hole and Tor proxy updates.

1. It looks for releases with a higher version number than the running one. It never moves to a lower one by itself.
2. It takes the newest that verifies and was signed at least 24 hours ago. The build has already waited 72 hours after LiteLLM's release. One that is too young is passed over for the one before it. If a release fails verification, the run stops and reports.
3. It checks that the running LiteLLM works, downloads the image and saves the database.
4. It switches, then checks that the new release runs, reaches the database and answers an authenticated request.
5. If that fails, it puts back the old release **and the saved database**, because a new release changes the database layout. The failed release is not tried again on this host.

A run cut short by a power loss is finished by the next one. Postgres is not updated automatically: Docker's official images have no signature this script could check, so it tells you when a newer build exists.

Set `NOTIFY_URL` (an ntfy topic, for example). Without it, failures only reach the journal.

## What this does not protect against

- **A poisoned release that is validly signed.** The malicious v1.107.0 of 2026-10-21 had a valid signature from the key used then. The waiting time (72 hours before a build, 24 before an update) is the defence, and it only helps if someone notices in time. Use `MODE=notify` if you want to approve each release yourself.
- **This repository.** The Pi installs what `build.yml` on `main` signs. Anyone who can push to `main` can publish an image, so protect the branch and your GitHub account.
- **LiteLLM itself.** It has to hold your provider keys and reach the internet, so a compromised LiteLLM can leak them. Use keys made for this Pi, with low limits.
- **Someone with root or Docker access on the Pi.** They can read everything.

## Raspberry Pi notes

- **Memory:** about 0.9 GB for LiteLLM and 60 MB for Postgres when idle, measured on amd64. The limits are 2 GB and 512 MB.
- **Memory limits can be off.** Raspberry Pi OS can boot with the kernel's memory controller disabled, and Docker then ignores the limits. The installer checks and tells you what to add to `/boot/firmware/cmdline.txt`.
- **16 KB memory pages:** the Pi 5's default kernel uses them, and some programs built for 4 KB pages don't start. The 308 native files checked in LiteLLM's arm64 v1.114.2 image are aligned for 16 KB, but it hasn't been started on one. If LiteLLM stops with "Unsupported system page size", add `kernel=kernel8.img` to `/boot/firmware/config.txt` and reboot.

## Moving from the first version

The first version of this setup ran LiteLLM's own image. To keep its database and keys, in `/opt/stacks/litellm/compose.yaml`:

1. delete the `entrypoint:` line and the `./start.sh:` line;
2. change the `image:` line of `litellm` to `ghcr.io/benheise/hardened-litellm@sha256:...`, with the digest that `scripts/verify-image.sh ghcr.io/benheise/hardened-litellm:<newest tag>` prints;
3. delete `/etc/litellm-updater.env`, run `sudo docker compose up -d` in that folder, then the installer.

## Restoring by hand

Backups are in `/var/lib/litellm-updater/backups` (the newest 7). They are on the same disk as the database, so copy them elsewhere now and then.

```sh
cd /opt/stacks/litellm
sudo docker compose stop litellm
sudo docker exec litellm-db dropdb -U litellm --force litellm
sudo docker exec litellm-db createdb -U litellm litellm
sudo cat /var/lib/litellm-updater/backups/FILE.dump | sudo docker exec -i litellm-db pg_restore -U litellm -d litellm --exit-on-error
sudo docker compose up -d
```

A dump belongs to the release that made it (the file name starts with it) or a newer one.

## Tested

Every build runs `ci/smoke-test.sh` on amd64 and arm64 machines: a new database, authentication, virtual keys, a budget that runs out, requests in the OpenAI and Anthropic formats (with a stand-in answer), admin sign-in, no secrets in `docker inspect` or the logs, and no shell in the image. `ci/test-updater.sh` covers updates, refusals, rollbacks and interrupted runs against a stand-in for Docker.

Before the image was rebuilt, the installer and updater were also run with LiteLLM's own images in an amd64 sandbox: an update killed halfway, a release made to crash at start, `--rollback`, and Postgres 17.11 to 17.12.

**Not tested:** a real Pi; the systemd timer (checked with `systemd-analyze verify` only); a real provider request; notifications to a real endpoint.
