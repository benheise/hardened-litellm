# hardened-litellm

Hardened [LiteLLM](https://docs.litellm.ai) and [Open WebUI](https://docs.openwebui.com) images and a stack that runs them on a Raspberry Pi 5 (arm64) or amd64, with a daily updater that verifies each release before it installs it and goes back if it doesn't work. LiteLLM is the gateway to the model providers; Open WebUI is the chat page in front of it, and optional. A small proxy lets LiteLLM connect to your providers and nowhere else. [OpenCode](#opencode) on your computer can use it for coding, with an everyday and a private model. It follows the layout and update rules of `torproxy-hardened` and `pihole-hardened`.

## The LiteLLM image

LiteLLM's own image is already built on Chainguard's Wolfi and runs as a non-root user. This one starts from it, removes what a gateway doesn't need, and copies the rest into an empty image:

| | LiteLLM's image | This image |
|---|---|---|
| Shell, busybox, package manager | yes | none |
| nginx, PgBouncer, the LiteAdmin Slack agent | yes | none |
| Wolfi packages | 58 | 43 |
| Python packages | 263 | 206 |
| Size, unpacked / compressed (amd64) | 3.8 GB / 843 MB | 2.0 GB / 462 MB |
| Known vulnerabilities (Trivy, 2026-12-24) | 8 high, 12 medium | none |
| Application files | writable by the process | owned by root |

Python and Node.js stay, because LiteLLM and its database migrations run on them. So "no shell" makes an attacker's work harder; it doesn't stop one who can run Python.

It is not built from source: the code is what LiteLLM released, apart from two small changes to its database client (`image/patch.py`). Removed with their packages: Datadog and Pyroscope profiling, cost export that needs polars, the granian and gunicorn servers, and Hugging Face's transfer accelerator. The image runs the full proxy only, not LiteLLM's other components.

GitHub Actions checks daily. It builds when a stable LiteLLM release that is at least 72 hours old verifies, and at least weekly to take newer Wolfi packages. Both platforms are tested in the full stack on native machines and scanned, then the image is signed (keyless cosign) with an SBOM attached. A build with a critical, fixable vulnerability is not published. Versions look like `v1.114.2-h7`: LiteLLM's version, then the build number.

## The Open WebUI image

An unofficial build, not made or endorsed by Open WebUI Inc. Open WebUI's own image runs as root on Debian with a shell, pip and curl, and it isn't signed, so there is nothing to verify it against. This one is built from the source of a release instead, named by its commit, with every npm and Python package checked against the hashes in Open WebUI's lock files. The result goes into an empty image with only the Wolfi (Chainguard) packages it needs, the same base as LiteLLM's, whose signature is verified first: no shell, no package manager, no root.

| Known vulnerabilities (Trivy, 2026-12-24) | High | Medium |
|---|---|---|
| Open WebUI's slim image | 81 | 169 |
| This image | 2 | 2 |

All four are in two Python packages, cryptography and Pillow, whose versions Open WebUI pins, so its next releases have to move them.

For v0.14.3, all 5,100 files of the web page and all of the server's code came out identical to those in Open WebUI's own image.

It is the *slim* variant, which fits a Pi: about 250 MB of memory when idle, and a 220 MB download. It leaves out what runs on the machine itself: local embedding and speech models, readers for PDF and Word files, and document search. Text files can be attached and go to the model whole.

Its version looks like `v0.14.3-h3`, and its git tag has `webui-` in front. It is built, tested, scanned and signed by its own workflow under the same rules as LiteLLM's: 72 hours after a release at the earliest, and at least weekly. If a release tag that was built here before is moved to another commit, nothing is built.

Open WebUI has its [own licence](https://github.com/open-webui/open-webui/blob/main/LICENSE): its name and logo must stay unless at most 50 people use it. They are unchanged here, and the licence files are in the image.

## The egress proxy

LiteLLM holds your provider keys, so a break-in or a bad release could send them anywhere. Here it has no route out, neither to the internet nor to your network or the Pi itself. Its only way is this proxy, which connects to the hosts in `egress-allow.txt` and refuses the rest. The proxy also publishes port 4000 for it.

- It decrypts nothing, but it reads the name in each TLS handshake. That has to be the listed host too. Otherwise the proxy could be used to reach other sites that share an address with it, which many do at Cloudflare or Fastly.
- It is one Go program (`egress/main.go`, about 300 lines) that uses only Go's standard library. The image holds that one file, 10 MB, and uses about 3 MB of memory.
- It is written for this repository instead of using Squid, because checking the handshake with Squid takes a special build and its certificate machinery, and Squid is much more code to keep patched.

Its git tags look like `egress-v1.0.0-h2`. Its own workflow builds it with Chainguard's Go, whose signature is verified first, and rebuilds it weekly.

## The Tinfoil proxy

[Tinfoil](https://tinfoil.sh) runs open models inside secure hardware that its operators can't look into. Its own [proxy](https://github.com/tinfoilsh/tinfoil-proxy) (Apache-2.0) checks, before it sends anything, that the server is such hardware and runs a release that Tinfoil has published in a public log, and encrypts to that server only. It is optional, and runs next to LiteLLM once there is a Tinfoil key.

The image holds that one Go program, a health check and the CA certificates, and uses about 10 MB of memory. Tinfoil's release is built from source with Chainguard's Go. Go checks the source and everything it uses against its public checksum log, and the build stops if the release's tag on GitHub names other code. It follows the same rules as the others: 72 hours after a release at the earliest, tested, scanned, signed, rebuilt weekly. Its git tags look like `tinfoil-v0.4.1-h1`.

## Install

You need 64-bit Raspberry Pi OS (or Debian/Ubuntu), Docker with the compose plugin, and about 5 GB free disk; an SSD is better than an SD card for the database.

```sh
git clone https://github.com/benheise/hardened-litellm.git
cd hardened-litellm
sudo bash deploy/pi-updater/install.sh
```

The installer asks before each change outside its own files. It makes the secrets, asks for your provider keys, verifies the newest releases, starts them in `/opt/stacks/litellm`, and turns on the daily updater. `--no-webui` leaves Open WebUI out, and `--webui` adds it later. LiteLLM can be used from your whole network unless you say no or give `--local-only` ([Reaching it](#reaching-it)). `--help` lists the other options, such as `--webui-lan-ip`, `--webui-budget`, `--lan-ip`, `--notify URL`, `--soak-hours` and `--mode notify`.

Afterwards, copy the files in `/opt/stacks/litellm/secrets` to your password manager. Database backups don't contain them, and without `LITELLM_SALT_KEY` credentials stored in the database can't be read.

## Use

- **Chat page:** `http://127.0.0.1:3000` on the Pi, user `admin@localhost`, first password in `/opt/stacks/litellm/secrets/webui/WEBUI_ADMIN_PASSWORD`. Change it after signing in. Nobody can sign up; add people under Settings > Users.
- **Admin page:** `http://192.168.1.2:4000/ui` with your Pi's address, or `http://127.0.0.1:4000/ui` on the Pi, user `admin`, password = the master key (`sudo cat /opt/stacks/litellm/secrets/litellm/LITELLM_MASTER_KEY`). The master key opens everything, so sign in through an SSH tunnel ([Reaching it](#reaching-it)) if others use your network.
- **A key for each app:** create virtual keys on the admin page, each with its own budget and model list. Never give an app the master key.
- **Apps:** set the OpenAI-style base URL to `http://192.168.1.2:4000/v1`, with your Pi's address (on the Pi itself also `http://127.0.0.1:4000/v1`), and use the virtual key. Models are named `provider/model`, for example `anthropic/claude-haiku-5-5`.

| To | Run |
|---|---|
| See what runs and whether it works | `sudo litellm-update.sh --status` |
| Check for an update without installing it | `sudo litellm-update.sh --dry-run` |
| Update now, if one is due | `sudo litellm-update.sh` |
| Install an urgent fix without waiting | `sudo MIN_RELEASE_AGE_HOURS=0 litellm-update.sh` |
| Go back to the release before the last update | `sudo litellm-update.sh --rollback` |
| The same for Open WebUI only | `sudo litellm-update.sh --webui --rollback` |
| Save the data of both now | `sudo litellm-update.sh --backup` |
| Install a newer Postgres 17 build | `sudo litellm-update.sh --update-postgres` |
| Add or change a provider key | `sudo bash deploy/pi-updater/install.sh --set-key OPENAI_API_KEY` |
| Change models or budgets | `sudoedit /opt/stacks/litellm/config.yaml`, then `cd /opt/stacks/litellm && sudo docker compose restart litellm` |
| Update the installed scripts | `git pull && sudo bash deploy/pi-updater/install.sh` |
| Open LiteLLM to your network, or after the Pi's address changed | `sudo bash deploy/pi-updater/install.sh --lan` |
| Close it to your network | `sudo bash deploy/pi-updater/install.sh --local-only` |
| Change updater settings | `sudoedit /etc/litellm-updater.env` |
| See the results of the daily run | `journalctl -u litellm-update.service -n 50` |
| Turn automatic updates off | `sudo systemctl disable --now litellm-update.timer` |

### OpenCode

OpenCode on your computer, as the Desktop app or in the terminal, sends everything to LiteLLM on the Pi, which holds the provider keys:

| In OpenCode | Model | Goes to | USD per million tokens: in / cached / out |
|---|---|---|---|
| `pi-everyday/deepseek-everyday` (default) | DeepSeek V4.1 Flash 1214 | DeepInfra | 0.098 / 0.003 / 0.294 |
| `pi-everyday/glm-everyday` | GLM-5.3 | DeepInfra | 0.563 / 0.125 / 2.50 |
| `pi-private/deepseek-private` | the same model | Tinfoil | 0.60 / 0.01 / 1.45 |
| `pi-private/kimi-private` | Kimi K3.1 Pro | Tinfoil | 4 / 0.40 / 20 |
| `pi-private/glm-private` | GLM-5.3 | Tinfoil | 1.80 / 0.45 / 5.75 |
| `pi-anthropic/...` | Claude Opus 5.6, Sonnet 5.6, Haiku 5.5 | Anthropic | its list price |
| `pi-openai/...` | GPT-6.3 Astra, GPT-6.2 Sol | OpenAI | its list price |

DeepInfra and Tinfoil prices are from 2027-01-01 and stand in `config.yaml`; correct them there when they change, because budgets count with them. DeepInfra's price for GLM-5.3 is a discount; its list price is 0.90 / 0.20 / 4.00. Only providers that you store a key for show up.

**1. On the Pi.** For a new or an existing stack:

```sh
git pull && sudo bash deploy/pi-updater/install.sh --opencode
```

It asks for the provider keys (Enter skips one), adds the models and hosts, restarts LiteLLM, and sends each provider one short request. If LiteLLM doesn't work with the new settings, the old ones are put back. It makes up to two LiteLLM keys in `/opt/stacks/litellm/secrets/opencode`, which can do nothing but ask models:

- `LITELLM_KEY`: every model in the table.
- `LITELLM_KEY_PRIVATE`: the private models only. It is there when Tinfoil runs.

Each may spend 20 US dollars per 30 days; `--opencode-budget 40` changes that. The gateway's own limit of 25 dollars counts for both together (see [Budgets](#budgets)).

After adding a provider later with `--set-key` (`DEEPINFRA_API_KEY`, `TINFOIL_API_KEY`, `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`), run `--opencode` again.

**2. Choose how your computer reaches the Pi.**

- **Your network**, the default: `http://192.168.1.2:4000` with your Pi's address, which the installer shows at the end. It is not encrypted: on the way to the Pi, others on your network could read your code, prompts to the private models included, and the key.
- **SSH tunnel**, encrypted. Keep this running while you work: `ssh -N -L 4000:127.0.0.1:4000 you@your-pi`. The address is then `http://127.0.0.1:4000`.
- **Tailscale**, encrypted, always on, and works away from home. With Tailscale on both, run `sudo tailscale serve --bg 4000` on the Pi. It prints the address, such as `https://your-pi.your-tailnet.ts.net`. Every device in your tailnet can then reach LiteLLM's sign-in page, unless your access rules say otherwise.

**3. On your computer.** In a copy of this repository:

```sh
# macOS, Linux
bash deploy/opencode/setup.sh http://192.168.1.2:4000
# Windows
powershell -ExecutionPolicy Bypass -File deploy\opencode\setup.ps1 -Url http://192.168.1.2:4000
```

Use the address from step 2; without one, it takes the SSH tunnel's. It asks for one of the two keys (`sudo cat` it on the Pi), checks it, and writes `litellm-key` and `opencode.json` in `~/.config/opencode`. Settings that were there are saved and kept, but OpenCode's other providers are turned off, so that code can't go to one by mistake; `--keep-providers` leaves them on. Then quit OpenCode and start it again. If macOS asks whether OpenCode may find devices on your local network, allow it.

**For sensitive work, use the private key.** Choosing a private model is not enough by itself: if you switch models in the middle of a session, the new one gets everything said so far, and OpenCode 1 can send text of a session to the default model to think of a name. With `LITELLM_KEY_PRIVATE`, LiteLLM refuses every other model, whatever OpenCode does. Run the setup script again to change keys.

What "private" means here, and what it doesn't:

- A private model never falls back to another provider. When Tinfoil is down, the request fails. The installer refuses a `config.yaml` with a fallback that would change that; keep it so when you edit the file.
- The Pi still sees the prompts. Neither the egress proxy nor DeepInfra does. Tinfoil could only by publishing a release that reads them, which everyone could see in its log.
- DeepInfra can read what you send to the everyday model. It says that it neither stores nor trains on it.
- Anthropic and OpenAI handle prompts under their API terms.
- To use OpenCode from a phone, tablet or browser, and to let it run test VMs on a Proxmox server, see [OpenCode VM for a Proxmox lab](proxmox/README.md).
- OpenCode's own web tools, plugins and MCP servers connect from your computer, not through the Pi. A repository can also bring its own OpenCode settings, with other providers; for code you don't trust, start OpenCode with `OPENCODE_DISABLE_PROJECT_CONFIG=1`.

### Coding pipelines

[pipeline/](pipeline/README.md) adds `/pipeline-private` and `/pipeline-everyday` to the OpenCode in a Proxmox lab's VM: plan, your yes, build, test in a lab VM, review, your yes, each step with the model that suits it.

### Open WebUI's settings

They are in `compose.yaml`, not in the browser: **a change on the admin settings pages is gone after the next restart**, including the one an update does. That keeps someone who gets into an admin session from loosening them for good. Accounts, chats, prompts and workspace models are data and stay. To keep browser changes instead, set `ENABLE_PERSISTENT_CONFIG: "true"`.

Off by default, each with its line in `compose.yaml`: Tools and Functions (Python code that runs in the container), code execution, and internet access. Web search needs internet access; the comment at the `webui` network says how to allow it.

The model list shows every model LiteLLM knows for the providers in `config.yaml`, which is over 300. To shorten it, replace a wildcard such as `anthropic/*` in `config.yaml` with the models you use, or limit the key `open-webui` to them on LiteLLM's admin page.

### Allowed hosts

`/opt/stacks/litellm/egress-allow.txt` lists where LiteLLM may connect: Anthropic, OpenAI, Gemini, DeepInfra, Tinfoil (`*.tinfoil.sh`), and GitHub's file server for the price list. Remove the providers you don't use. After a change:

```sh
cd /opt/stacks/litellm && sudo docker compose restart egress
```

`sudo docker logs litellm-egress` shows each refused connection as `denied`. A model server at home needs an entry such as `http://192.168.1.50:11434`.

### Keys in prompts

LiteLLM replaces keys that slip into a prompt, for example in a pasted log, with `[ANTHROPIC_API_KEY_REDACTED]` or the like before the request leaves the Pi. It knows the formats of Anthropic, OpenAI, Gemini, GitHub (`ghp_` and `ghs_` tokens), AWS access key IDs and Slack. It doesn't recognise other keys, passwords or AWS secret keys. The list is under `guardrails` in `config.yaml`.

### Provider keys

Each key is one file in `secrets/litellm/`, named after its variable. For a provider other than Anthropic, OpenAI, Gemini, DeepInfra and Tinfoil, store its key with `--set-key`, add an entry to `config.yaml`, and add its address to `egress-allow.txt`.

### Budgets

The whole gateway stops at 25 US dollars per 30 days (`max_budget` in `config.yaml`). A budget stops requests only after the spend is recorded, so it can be passed slightly, and **a model that LiteLLM has no price for counts as free**. LiteLLM downloads its current price list when it starts; restart it after a provider brings out a new model. Open WebUI's key has its own limit of 10 US dollars per 30 days, which you can change on LiteLLM's admin page. Set a spending limit at each provider too: that is the one that holds if LiteLLM itself is compromised.

### Reaching it

**LiteLLM** answers on your network, at the Pi's own address and port 4000, and on the Pi itself. That is the default for a new stack. An existing one stays as it is until you run:

```sh
git pull && sudo bash deploy/pi-updater/install.sh --lan
```

`--lan-ip 192.168.1.2` picks another address of the Pi, and `--local-only` goes back to the Pi only. If LiteLLM doesn't work afterwards, the old setting is put back.

- **Every request still needs a key**, but every device on your network can reach the sign-in page, guest and smart home devices included. Docker's published ports bypass ufw, so a ufw rule doesn't keep them out.
- **It is plain HTTP.** Keys, prompts and the admin password cross your network unencrypted. For sensitive work, and for signing in as admin, use an SSH tunnel (`ssh -N -L 4000:127.0.0.1:4000 you@your-pi`, then `http://127.0.0.1:4000`) or a VPN such as Tailscale.
- **Give the Pi a fixed address** in your router (often called a DHCP reservation). If the address changes, your devices can't reach LiteLLM until you run `--lan` again.
- **Don't forward the port** on your router.

The installer also sets `net.ipv4.ip_nonlocal_bind` in `/etc/sysctl.d/90-litellm-lan.conf`, so that LiteLLM starts when the Pi boots before the router has given it its address.

**The chat page** is for the Pi only, unless you give `--webui-lan-ip 192.168.1.2` when it is installed. On an existing stack, set `WEBUI_LAN_IP` and `WEBUI_ORIGINS` in `.env` and uncomment the line in `compose.yaml`. This is plain HTTP too. For HTTPS, put a proxy or Tailscale in front, add its address to `WEBUI_ORIGINS`, and set the two variables that `compose.yaml` names.

Containers on the same Pi can join the `litellm` network and use `http://litellm:4000` instead.

## What is hardened

- **Images:** pinned by digest. The build accepts LiteLLM's image, and the Pi accepts the ones from here, only with a signature from the right release workflow and when it was built as the release its tag names.
- **Containers:** all run as unprivileged users with a read-only filesystem, no capabilities, `no-new-privileges`, and memory, CPU, process and log limits.
- **Secrets:** in files that only the container's user can read. They don't appear in `docker inspect`, `compose.yaml` or `.env`.
- **LiteLLM's network:** no route out except the egress proxy, to the hosts you list. It can't resolve other names either. With Docker older than 28 it can still reach services on the Pi itself; the installer warns about that.
- **Database:** on a network with no route out and no published port. Only LiteLLM can reach it.
- **Open WebUI:** it reaches LiteLLM and nothing else: not the database, and not the internet. It has a LiteLLM key that can only make model requests, within its own budget, never the master key or a provider key. Its pages can't load anything from other sites, so an answer can't carry your chat away in the address of an image. Who did what is in `docker logs open-webui`, without contents.
- **LiteLLM:** models come from `config.yaml` only, prompts and answers are not stored, spend records are deleted after 90 days, telemetry and the public API browser are off.

## What an update does

The timer runs daily at about 06:15, after the Pi-hole and Tor proxy updates.

It does the egress proxy, LiteLLM, the Tinfoil proxy and Open WebUI, as far as you run them, each by the steps below. If one fails, the others are still updated.

1. It looks for releases with a higher version number than the running one. It never moves to a lower one by itself.
2. It takes the newest that verifies and was signed at least 24 hours ago. The build has already waited 72 hours after upstream's release. One that is too young is passed over for the one before it. If a release fails verification, the run stops and reports.
3. It checks that the running release works, downloads the image and saves the data: LiteLLM's database, or Open WebUI's accounts, chats and uploads.
4. It switches, then checks that the new release runs, reaches its database and answers an authenticated request; for Open WebUI, that LiteLLM accepts its key; for the proxy, that it passes requests on to LiteLLM and refuses a host that isn't listed; for the Tinfoil proxy, that it has a verified connection.
5. If that fails, it puts back the old release **and the saved data**, because a new release changes the database layout. The failed release is not tried again on this host.

A run cut short by a power loss is finished by the next one. Postgres is not updated automatically: Docker's official images have no signature this script could check, so it tells you when a newer build exists.

Set `NOTIFY_URL` (an ntfy topic, for example). Without it, failures only reach the journal.

## What this does not protect against

- **A poisoned release that is validly signed.** The malicious v1.107.0 of 2026-10-21 had a valid signature from the key used then. The waiting time (72 hours before a build, 24 before an update) is the defence, and it only helps if someone notices in time. Use `MODE=notify` if you want to approve each release yourself.
- **This repository.** The Pi installs what `build.yml`, `webui.yml`, `egress.yml` and `tinfoil.yml` on `main` sign. Anyone who can push to `main` can publish an image, so protect the branch and your GitHub account.
- **A compromised LiteLLM, completely.** It has to hold your provider keys and reach the providers. The proxy keeps it from sending the keys to just any server, but not from misusing them there, or from sending data to an attacker's own account at an allowed provider. Use keys made for this Pi, with low limits.
- **The Tinfoil proxy, completely.** It shares LiteLLM's list of allowed hosts, and sees private prompts before they are encrypted. LiteLLM finds it by the name `tinfoil`, so don't connect containers that you don't trust to the stack's networks.
- **Open WebUI's source.** It is taken as published. Neither its tags nor its images are signed, so the waiting time and the review by its other users are all there is.
- **Your own network, from Open WebUI.** Its answers from the internet are blocked, but it can still open connections to services on the Pi itself, such as Pi-hole's admin page.
- **Someone with root or Docker access on the Pi.** They can read everything.

## Raspberry Pi notes

- **Memory:** about 0.9 GB for LiteLLM, 250 MB for Open WebUI, 60 MB for Postgres and 3 MB for the proxy when idle, measured on amd64. The limits are 2 GB, 1 GB, 512 MB and 64 MB.
- **Memory limits can be off.** Raspberry Pi OS can boot with the kernel's memory controller disabled, and Docker then ignores the limits. The installer checks and tells you what to add to `/boot/firmware/cmdline.txt`.
- **16 KB memory pages:** the Pi 5's default kernel uses them, and some programs built for 4 KB pages don't start. The 308 native files checked in LiteLLM's arm64 v1.114.2 image are aligned for 16 KB, but it hasn't been started on one. If LiteLLM stops with "Unsupported system page size", add `kernel=kernel8.img` to `/boot/firmware/config.txt` and reboot.

## Adding the egress proxy to an existing stack

```sh
git pull && sudo bash deploy/pi-updater/install.sh --egress
```

This replaces `compose.yaml` with the current one, keeping the releases, your LAN addresses, `.env` and all data, and adds the key filter to `config.yaml`. LiteLLM and Open WebUI are down for a minute or two. If they don't work afterwards, the old setup is put back. The old files stay in `/opt/stacks/litellm/before-egress`. If other stacks use the network `litellm`, stop them first. That network has no way out any more, so a container there that needs the internet needs a network of its own as well.

## Moving from the first version

The first version of this setup ran LiteLLM's own image. The installer recognises it and moves it, after asking:

```sh
git pull && sudo bash deploy/pi-updater/install.sh
```

Your keys, budgets, database and `config.yaml` stay. It saves the database first, and if LiteLLM doesn't work afterwards, it puts back the old setup and the saved database. LiteLLM is down for a few minutes. Your own changes to `compose.yaml` are lost, except the LAN address; the old files stay in `/opt/stacks/litellm/before-egress`. Add `--webui` to get Open WebUI in the same run.

## Removing the first version

```sh
sudo bash deploy/pi-updater/remove.sh --dry-run
sudo bash deploy/pi-updater/remove.sh
```

The first line only shows what would go. If the first version still runs, the script removes all of it, after saving the database, keys and settings in `/root/litellm-removed-...`. If the stack was moved to the hardened image already, it removes only what the first version left behind. `--all` removes the hardened stack too. Other stacks, Docker and cosign stay.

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

Open WebUI's backups are in `/var/lib/litellm-updater/webui/backups`:

```sh
cd /opt/stacks/litellm
sudo docker compose stop open-webui
sudo cat /var/lib/litellm-updater/webui/backups/FILE.tar.gz | sudo docker compose run --rm -T --no-deps --entrypoint python open-webui /app/data.py restore
sudo docker compose up -d
```

## Tested

Every LiteLLM build runs `ci/smoke-test.sh` on amd64 and arm64 machines: a new database, authentication, virtual keys, a budget that runs out, requests in the OpenAI and Anthropic formats (with a stand-in answer), keys in prompts replaced, no way out but the proxy and only to listed hosts, admin sign-in, no secrets in `docker inspect` or the logs, and no shell in the image. `ci/test-updater.sh` covers updates, refusals, rollbacks and interrupted runs against a stand-in for Docker.

Every Open WebUI build runs `ci/smoke-test-webui.sh` on both, with a stand-in for LiteLLM: sign-in, no sign-up, a chat, no way to the internet or the database, no secrets in `docker inspect` or the logs, backup and restore, and no shell in the image.

Every build of the proxy runs the tests in `egress/main_test.go` and `ci/smoke-test-egress.sh` on both: the listed providers answer through it, and other hosts, and other names behind a listed host, are refused.

In an amd64 sandbox, `install.sh --egress` was run on a stack without Open WebUI, with a stand-in for the signature check: an upgrade that kept the database, a failed one that went back, an update of the proxy, and a broken proxy release that was rolled back. A new install was run the same way.

The whole stack was also installed with `install.sh` in an amd64 sandbox, with an earlier Open WebUI image that had the same application on a Debian base, from a private registry and with a stand-in for the signature check: a chat in a real browser through LiteLLM, an update of Open WebUI, and a release made to damage its data and hang, which was rolled back with the data intact.

Before the LiteLLM image was rebuilt, the installer and updater were also run with LiteLLM's own images in an amd64 sandbox: an update killed halfway, a release made to crash at start, `--rollback`, and Postgres 17.11 to 17.12.

`ci/test-install.sh` runs the installer itself with the published images and their real signatures on amd64 and arm64 machines, after each change to it and weekly: a new stack, a move from the first version, a move that fails and goes back, and the updater as its systemd service. It also opens LiteLLM to the network and closes it again, and tries to reach it from a second network device each time.

For OpenCode, the same script adds the models to an existing stack with made-up provider keys, which the providers have to refuse, stops a run halfway, and checks that a fallback for a private model is refused. `ci/smoke-test.sh` checks with a stand-in that private prompts reach only the Tinfoil proxy and fail without it. `ci/smoke-test-tinfoil.sh` has the real proxy verify a real Tinfoil server through the egress proxy. `ci/test-opencode.sh` runs the setup scripts on Linux, macOS and Windows. In an amd64 sandbox, OpenCode 1.19.6 and 2.7.0 in the terminal were each run through LiteLLM with stand-ins for all four providers; words from a private session, its title included, reached only the Tinfoil stand-in.

**Not tested:** a real Pi; a real answer from a provider; the OpenCode Desktop app itself, which reads the same settings file; Tailscale; notifications to a real endpoint. The signatures of the published images are checked by the workflow that publishes them, with the same script that runs on the Pi.
