# hardened-litellm

A pinned, hardened [LiteLLM](https://docs.litellm.ai) stack for a Raspberry Pi 5, with a daily updater that verifies each release before it installs it and goes back if it doesn't work. It follows the layout and update rules of `torproxy-hardened` and `pihole-hardened`. The image is LiteLLM's own, not a rebuild.

## Install

You need 64-bit Raspberry Pi OS (or Debian/Ubuntu), Docker with the compose plugin, and about 6 GB free disk; an SSD is better than an SD card for the database.

```sh
git clone https://github.com/benheise/hardened-litellm.git
cd hardened-litellm
sudo bash deploy/pi-updater/install.sh
```

The installer asks before each change outside its own files. It makes the secrets, asks for your provider keys, verifies the pinned release, starts it in `/opt/stacks/litellm`, and turns on the daily updater. `--help` lists the options, such as `--lan-ip`, `--notify URL`, `--soak-hours` and `--mode notify`.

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

- **Images:** pinned by digest. LiteLLM must be signed by its own release workflow, and the image must have been built as the release its tag names.
- **Containers:** both run as unprivileged users with a read-only filesystem, no capabilities, `no-new-privileges`, and memory, CPU, process and log limits.
- **Secrets:** in files that only the container's user can read. They don't appear in `docker inspect`, `compose.yaml` or `.env`.
- **Database:** on a network with no route out and no published port. Only LiteLLM can reach it.
- **LiteLLM:** models come from `config.yaml` only, prompts and answers are not stored, spend records are deleted after 90 days, telemetry and the public API browser are off.

## What an update does

The timer runs daily at about 06:15, after the Pi-hole and Tor proxy updates.

1. It looks for stable releases with a higher version number than the running one. It never moves to a lower one by itself.
2. It takes the newest that verifies and was signed at least 72 hours ago. LiteLLM releases several times a week, so a release that is too young is passed over for the one before it. If a release fails verification, the run stops and reports.
3. It checks that the running LiteLLM works, downloads the image and saves the database.
4. It switches, then checks that the new release runs, reaches the database and answers an authenticated request.
5. If that fails, it puts back the old release **and the saved database**, because a new release changes the database layout. The failed release is not tried again on this host.

A run cut short by a power loss is finished by the next one. Postgres is not updated automatically: Docker's official images have no signature this script could check, so it tells you when a newer build exists.

Set `NOTIFY_URL` (an ntfy topic, for example). Without it, failures only reach the journal.

## What this does not protect against

- **A poisoned release that is validly signed.** The malicious v1.107.0 of 2026-10-21 had a valid signature from the key used then. The 72-hour wait is the defence, and it only helps if someone notices in time. Use `MODE=notify` if you want to approve each release yourself.
- **LiteLLM itself.** It has to hold your provider keys and reach the internet, so a compromised LiteLLM can leak them. Use keys made for this Pi, with low limits.
- **Someone with root or Docker access on the Pi.** They can read everything.

## Raspberry Pi notes

- **Memory:** about 0.9 GB for LiteLLM and 60 MB for Postgres when idle, measured on amd64. The limits are 2 GB and 512 MB.
- **Memory limits can be off.** Raspberry Pi OS can boot with the kernel's memory controller disabled, and Docker then ignores the limits. The installer checks and tells you what to add to `/boot/firmware/cmdline.txt`.
- **16 KB memory pages:** the Pi 5's default kernel uses them, and some programs built for 4 KB pages don't start. All 308 native files checked in the arm64 v1.114.2 image are aligned for 16 KB, but it hasn't been started on one. If LiteLLM stops with "Unsupported system page size", add `kernel=kernel8.img` to `/boot/firmware/config.txt` and reboot.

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

On 2026-12-24, in an amd64 sandbox with Docker 29.10, using the real LiteLLM and Postgres images and LiteLLM's real signatures:

- a new install, storing a provider key, API authentication, budgets and network isolation (the admin page loads; signing in to it was not tried);
- an update from v1.114.2 to v1.115.0 that was killed halfway and finished by the next run;
- a v1.115.0 made to crash at start: the old release and database came back;
- `--rollback`, and Postgres 17.11 to 17.12.

`ci/test-updater.sh` covers these and the refusals (signature, age, disk, Postgres major version) against a stand-in for Docker.

**Not tested:** a real Pi or any arm64 machine; the systemd timer (checked with `systemd-analyze verify` only); a real provider request; notifications to a real endpoint; downloading from GHCR, which the sandbox blocks. The images came from LiteLLM's Docker Hub copy, which has the same digests. Signatures were checked with Sigstore's trust root from its GitHub repository, because its usual server was blocked too.
