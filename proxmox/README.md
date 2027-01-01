# OpenCode VM for a Proxmox lab

Puts [OpenCode](https://opencode.ai) in a small VM of its own on a Proxmox VE server, where you reach it from a phone, tablet or computer, and lets it create, change and delete test VMs ("lab VMs") there. It can't touch your other VMs, and the lab VMs can't reach your home network.

```
iPhone, iPad, computer ──> OpenCode VM ──> Proxmox API: lab VMs only
                            │   │
                            │   └──> LiteLLM on the Pi ──> your models
                            └──> lab0, a closed network ──> lab VMs
```

## Install

You need Proxmox VE 9 on x86_64 with room for 2 cores, 4 GB of memory and 32 GB of disk (more for the lab VMs), a free address in your home network, and a public SSH key (`ssh-keygen -t ed25519` on your computer makes one). For the models, [LiteLLM on your network](../README.md#opencode) with `install.sh --lan --opencode`; it can also be added later.

In a root shell on the Proxmox server:

```sh
apt install -y git jq nftables
git clone https://github.com/benheise/hardened-litellm && cd hardened-litellm
bash proxmox/install.sh --dry-run    # asks for what it needs, shows what it would do, changes nothing
bash proxmox/install.sh
```

It asks for the address, your public key, and LiteLLM's address and key, shows what it will make, and waits for your yes. Nothing that exists is changed. It does reload the server's network settings once, to add the lab's network (in a cluster, those of every node), and it stops beforehand if other network changes are waiting.

**Which LiteLLM key?** With `LITELLM_KEY_PRIVATE`, LiteLLM refuses every model but the private ones, whatever OpenCode does. Take that one if the tools you test are sensitive.

Then connect your devices. Log in to the VM and show a link and QR code, which work once and for five minutes:

```sh
ssh labadmin@192.168.1.50
sudo opencode-pair
```

Scan it with OpenCode's iPhone or iPad app, or open the link in a browser. Run it again for each device.

**Away from home:** install [Tailscale](https://tailscale.com/docs/install/linux) in the VM, and run `sudo tailscale serve --bg 4096` there. That gives OpenCode an HTTPS address that only your own devices can open; pair with `sudo opencode-pair https://opencode.your-tailnet.ts.net`. Don't forward a port on your router, and don't use `opencode pair --remote`, which goes through a public relay: whoever gets in can run commands. At home, without Tailscale, the connection is plain HTTP with a password.

### Try it with one lab VM

Before you hand it to OpenCode, in the OpenCode VM:

```sh
sudo -iu opencode
echo '{"vms": {"try1": {"address": 10}}}' > ~/lab/vms.auto.tfvars.json
lab plan && lab apply
lab ssh try1 uptime        # after a minute or so
lab snapshot try1 clean && lab rollback try1 clean
lab ssh try1 'timeout 5 bash -c "</dev/tcp/192.168.1.1/80" && echo REACHED || echo blocked'   # your router: has to say blocked
echo '{"vms": {}}' > ~/lab/vms.auto.tfvars.json
lab plan && lab apply      # deletes it
```

## Use

Open the folder `/home/opencode/lab` in OpenCode and ask for what you want:

> Make two Ubuntu VMs, one as a web server and one as a client. Take a snapshot of both, then install the tool from … on the client and test it against the server.

OpenCode writes the VMs down in a file, shows what would change, and asks you before it applies that. It logs in to lab VMs without asking. The folder is a Git repository in the VM, so every change can be looked up; push it somewhere if you want a copy.

By hand, in the OpenCode VM:

| | |
|---|---|
| `sudo -iu opencode lab list` | the lab VMs; `lab help` lists the other commands |
| `sudo lab-firewall internet off` | cut lab VMs off from the internet, for instance to test something hostile; `on` undoes it. OpenCode itself stays online, and could still pass data on |
| `ssh -J labadmin@192.168.1.50 lab@10.77.0.10` | from your computer straight into a lab VM |
| `journalctl -u opencode` | OpenCode's log |
| `sudo opencode-update` | look for a newer OpenCode now |

### Other systems than Ubuntu

Prepare a VM in Proxmox's web page (Kali, Debian, Windows), give it one network card on `lab0`, turn it into a template, and allow it:

```sh
bash proxmox/install.sh --allow-template 9100
```

It checks first that the template has no card on another network. Then tell OpenCode the number, the system and the user name. For addresses and SSH keys to be set by themselves, the template needs cloud-init (Windows: cloudbase-init), a cloud-init drive at `ide2` and its disk at `scsi0`.

## What keeps it in its place

| | |
|---|---|
| **The Proxmox token** | The limit that counts. It can create VMs in the pool `opencode-lab`, on one storage, by cloning the allowed templates, and change, start, stop, snapshot and delete VMs in that pool. Proxmox refuses everything else: other VMs, the OpenCode VM, the templates, the server, backups, permissions. |
| **The network of lab VMs** | The token may not choose it. Proxmox runs a card without a bridge through the server's own network, past any separation, so the privilege to change cards (`VM.Config.Network`) is left out, and clones keep their template's card on `lab0`. |
| **The way out of the lab** | `lab0` has no physical card, and firewall rules on the server (`opencode-lab-guard.service`) keep it from reaching the server. Only the OpenCode VM is connected to both sides, and its firewall passes lab VMs on to public addresses only. |
| **OpenCode's user** | No sudo. Its commands reach Proxmox's API, LiteLLM, the lab and the internet, and nothing else at home. It can't change its rules in `/etc/opencode`, the firewall, or its own program. |
| **Asking first** | OpenCode asks before `lab apply`, a rollback, and any command that isn't on a short list. Good against mistakes. Don't count on it against a model that was talked into something: it is OpenCode checking itself. |

What is downloaded is checked against a hash in `versions.env` (Ubuntu, OpenTofu), in `lab/.terraform.lock.hcl` (the Proxmox provider), or against npm's signature (OpenCode).

### What it does not protect against

- **OpenCode can read its own secrets**, the Proxmox token and the LiteLLM key, and it has internet access. A model that is misled, for example by a web page, could send them out. The token only works for someone who reaches your Proxmox server, and only for the lab; the key has LiteLLM's budget. To cut it off at once, on the Proxmox server: `pveum user token remove opencode@pve lab`.
- **It can fill the storage.** Proxmox has no quota for a pool. `lab/main.tf` stops at 10 VMs of 100 GB each, but that is a guard against mistakes. If your important VMs are on the same storage, keep an eye on it, or give the lab its own with `--storage`, which is better anyway: on a shared one, the token could also delete leftover disks of VMs that no longer exist.
- **Lab VMs on the internet use your address.** Scan and attack only what is yours, and turn the internet off when a test doesn't need it.
- **An escape from a VM** through a flaw in KVM reaches the server. For live malware, use a machine that holds nothing else.
- Lab VMs can reach each other freely.
- During setup, the token and the LiteLLM key cross your home network once, to a VM whose SSH key is new and can't be checked. Do it on a network you trust.

## Updates

OpenCode: every night around 04:45, the newest 2.x release that is at least 72 hours old and signed by npm. If it doesn't start, the old version comes back with its data. A session that is running then is cut short. A check each minute restarts OpenCode if it hangs. For a message to your phone, put `NOTIFY_URL=https://ntfy.sh/your-topic` in `/etc/opencode-lab/update.env`.

Ubuntu in the OpenCode VM: security updates by themselves. It doesn't restart by itself, so restart it now and then. Lab VMs are yours to update or throw away.

OpenTofu and these scripts, in the OpenCode VM:

```sh
git clone https://github.com/benheise/hardened-litellm && cd hardened-litellm   # later: git pull
sudo bash proxmox/vm/setup.sh
```

This keeps your settings and lab. If you changed `main.tf` in the lab, yours stays, and you are told. With `--litellm http://192.168.1.2:4000` it also asks for a LiteLLM key, to connect LiteLLM or change the key.

The OpenCode VM belongs in your Proxmox backups: it holds the list of lab VMs (`~/lab/terraform.tfstate`). Without that, OpenCode no longer knows the VMs it made, and you would delete them in the web page.

## Undo

Delete the lab VMs first, then on the Proxmox server:

```sh
bash proxmox/install.sh --remove
```

It finds what the installer made, lists what it will delete, and waits until you type `delete`.

## Tested

Not on a real Proxmox server yet. What was tested, on 2027-01-01:

- **The token's limits**, with the permission code of Proxmox VE 9.3 itself: every call that OpenTofu and `lab` make is allowed, and 27 that must not be are refused, such as changing another VM, attaching its disk, or adding a network card. `ci/test-proxmox.sh` repeats this on GitHub with each change.
- **The installer's commands**, against Proxmox 9.3's own definitions of their parameters, with a stand-in that answers them: a full run, a second run, refusals, and `--remove`.
- **The OpenCode VM**, in an emulated machine with the same Ubuntu image: setup, setup again, a restart, pairing link, an update, and an update that fails and goes back. After one restart, OpenCode crashed in its JavaScript engine and hung, perhaps because of the emulation; the check each minute was added for that, and brought it back.
- **The networks**: a second VM in the lab reached public addresses, and neither the OpenCode VM's services nor anything in the home network. OpenCode's user reached LiteLLM and Proxmox's API and no other port at home. The server's rules for `lab0` were tried in network namespaces.
- **Asking first**, with OpenCode 2.7.0 and a stand-in for the model: `lab list` ran, `lab apply` and commands hidden behind an allowed one had to be approved.

**Not tested:** a real Proxmox server, so also no real clone, snapshot or network reload; the iPhone and iPad app; Tailscale; a real model; templates other than Ubuntu; a cluster.
