# OpenCode VM for a Proxmox lab

Puts [OpenCode](https://opencode.ai) in a small VM of its own on a Proxmox VE server, where you reach it from a phone, tablet or computer, and lets it create, change and delete test VMs ("lab VMs") there. It can't touch your other VMs, and the lab VMs can't reach your home network.

```
iPhone, iPad, computer ──HTTPS, Tailscale──> OpenCode VM
                                              │
   OpenCode ──> LiteLLM on the Pi ──> your models
      │  └────> lab0, a closed network ──> lab VMs
      └─ "lab" ─> lab-broker, holds the token ──> Proxmox API: lab VMs only
```

## Install

You need Proxmox VE 9 on x86_64 with room for 2 cores, 4 GB of memory and 32 GB of disk (more for the lab VMs), a free address in your home network, and a public SSH key (`ssh-keygen -t ed25519` on your computer makes one). For the models, [LiteLLM on your network](../README.md#opencode) with `install.sh --lan --opencode`; it can also be added later.

In a root shell on the Proxmox server:

```sh
apt update && apt install -y git jq nftables
git clone https://github.com/benheise/hardened-litellm && cd hardened-litellm
bash proxmox/install.sh --dry-run    # asks for what it needs, shows what it would do, changes nothing
bash proxmox/install.sh
```

It asks for the address, your public key, and LiteLLM's address and key, shows what it will make, and waits for your yes. Nothing that exists is changed. It does reload the server's network settings once, to add the lab's network (in a cluster, those of every node), and it stops beforehand if other network changes are waiting.

**Which LiteLLM key?** With `LITELLM_KEY_PRIVATE`, LiteLLM refuses every model but the private ones, whatever OpenCode does. Take that one if the tools you test are sensitive.

### Connect your devices

Log in to the VM and run the guided step for [Tailscale](https://tailscale.com):

```sh
ssh labadmin@192.168.1.50
sudo opencode-tailscale
```

It installs Tailscale, gives you a link to log in with (a free account is enough), turns on HTTPS, and ends with a link and QR code that work once and for five minutes. Scan it with OpenCode's iPhone or iPad app, or open the link in a browser. The device needs the Tailscale app, with the same account. From then on, `https://opencode.<your tailnet>.ts.net` works at home and away, encrypted, and only for devices in your tailnet. For each further device: `sudo opencode-pair`.

Tailscale's certificate puts that name, and nothing else, in a public list. Machines and people that you share your tailnet with can open the address too, and then still need the pairing.

Other ways, if you don't want Tailscale:

- **From a computer with SSH:** `ssh -L 4096:127.0.0.1:4096 labadmin@192.168.1.50`, and in the VM `sudo opencode-pair http://localhost:4096`.
- **Plain HTTP at home:** `bash proxmox/install.sh --http-at-home`, or later in the VM `sudo bash new/proxmox/vm/setup.sh --http-at-home yes` (`no` undoes it). OpenCode asks for its password, but anyone who can listen in on your network sees that and your work.

Don't forward a port on your router, and don't use `opencode pair --remote`, which goes through a public relay: whoever gets in can run commands.

### Try it with one lab VM

Before you hand it to OpenCode, in the OpenCode VM:

```sh
sudo -iu opencode
echo '{"vms": {"try1": {"address": 10}}}' > ~/lab/vms.auto.tfvars.json
lab plan && lab apply
lab list
lab ssh try1 uptime        # after a minute or so
lab snapshot try1 clean && lab rollback try1 clean
for a in 192.168.1.1/80 9.9.9.9/443; do lab ssh try1 "timeout 5 bash -c '</dev/tcp/$a' && echo REACHED || echo blocked"; done   # your router, the internet: both have to say blocked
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
| `sudo -iu opencode lab cleanup 7` | take lab VMs that are 7 days old or older out of the list, and show what would be deleted; `lab apply` then deletes them. `lab list` shows each VM's age |
| `sudo lab-firewall internet on` | let lab VMs reach the internet, for instance to install packages. They can't by default; `off` undoes it. It stays on until you turn it off |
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
| **Who holds the token** | OpenCode doesn't. It gives its list of VMs to `lab-broker`, which runs as another Linux user, checks the list and runs OpenTofu with files that only root can change: at most 10 VMs, 8 cores, 16 GB of memory and 100 GB of disk each. It applies only a plan that was shown before, and only if nothing changed since. |
| **The Proxmox token** | The limit behind that, kept by Proxmox itself. It can create VMs in the pool `opencode-lab`, on one storage, by cloning the allowed templates, and change, start, stop, snapshot and delete VMs in that pool. Proxmox refuses everything else: other VMs, the OpenCode VM, the templates, the server, backups, permissions. |
| **The network of lab VMs** | The token may not choose it. Proxmox runs a card without a bridge through the server's own network, past any separation, so the privilege to change cards (`VM.Config.Network`) is left out, and clones keep their template's card on `lab0`. |
| **The way out of the lab** | `lab0` has no physical card, and firewall rules on the server (`opencode-lab-guard.service`) keep it from reaching the server. Only the OpenCode VM is connected to both sides, and its firewall passes nothing on, or public addresses only when you turn the internet on. |
| **The OpenCode VM's network** | It reaches LiteLLM, DNS and Proxmox's API at home, and nothing else. This holds twice: in the VM's own firewall, and in rules on the Proxmox server that only look at this VM's traffic, so they also hold if someone becomes root in it. One gap is left open then, for Tailscale's direct connections: UDP from port 41641 to ports above 1023 of home devices, but not of your router or the server. In your tailnet, the VM answers and opens no connections itself. |
| **OpenCode's user** | No sudo. Its commands reach LiteLLM, the lab and the internet, and not Proxmox's API or anything else at home. It can't change its rules in `/etc/opencode`, the firewall, or its own program. |
| **Asking first** | OpenCode asks before `lab apply`, a rollback, and any command that isn't on a short list. Good against mistakes. Don't count on it against a model that was talked into something: it is OpenCode checking itself. |

What is downloaded is checked against a hash in `versions.env` (Ubuntu, OpenTofu), in `lab/.terraform.lock.hcl` (the Proxmox provider), or against npm's signature (OpenCode). Tailscale comes from its own signed package source, whose key is fetched over HTTPS.

### What it does not protect against

- **OpenCode can read its LiteLLM key**, and it has internet access. A model that is misled, for example by a web page, could send the key and your work out. The key has LiteLLM's budget, and works only for someone who reaches LiteLLM.
- **It can delete or change any lab VM of its own**, if it gets past the asking. To cut it off at once, on the Proxmox server: `pveum user token remove opencode@pve lab`.
- **It can fill the storage**: 10 VMs of 100 GB each are allowed, and snapshots come on top. Proxmox has no quota for a pool. If your important VMs are on the same storage, keep an eye on it, or give the lab its own with `--storage`, which is better anyway.
- **Lab VMs on the internet use your address.** Scan and attack only what is yours, and turn the internet on only while a test needs it. OpenCode itself is online all the time, and could pass on what it gets from a lab VM.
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

This keeps your settings and lab. With `--litellm http://192.168.1.2:4000` it also asks for a LiteLLM key, to connect LiteLLM or change the key. If LiteLLM's address is new, let the VM reach it first, on the Proxmox server: `bash proxmox/install.sh --allow-litellm http://192.168.1.2:4000`.

Tailscale: its updates come with Ubuntu's.

### More users

Another program in this VM can have lab VMs too, as a Linux user of its own: `sudo usermod -aG lab NAME`, and add the name to `/etc/opencode-lab/agents` and run `sudo lab-firewall`, so that it is held to the same network limits as OpenCode. It uses the same `lab` command with its own `~/lab/vms.auto.tfvars.json`. Each user can change only its own VMs, though VMs of all users can reach each other; the limit of 10 is for all together.

### Backups

The OpenCode VM belongs in your Proxmox backups: it holds the record of the lab VMs (`/var/lib/opencode-lab`). Without that, OpenCode no longer knows the VMs it made, and you would delete them in the web page. Restore it under the same number (900), because the server's firewall rules are for that number. On another Proxmox server they don't exist.

If you restart or reload the server's own `nftables` by hand, run `systemctl restart opencode-lab-guard` after it.

## Undo

Delete the lab VMs first, then on the Proxmox server:

```sh
bash proxmox/install.sh --remove
```

It finds what the installer made, lists what it will delete, and waits until you type `delete`. Delete the VM in [Tailscale](https://login.tailscale.com/admin/machines) too.

## Tested

Not on a real Proxmox server yet. What was tested, on 2027-01-01:

- **The token's limits**, with the permission code of Proxmox VE 9.3 itself: every call that OpenTofu and `lab` make is allowed, and 27 that must not be are refused, such as changing another VM, attaching its disk, or adding a network card. `ci/test-proxmox.sh` repeats this on GitHub with each change.
- **The installer's commands**, against Proxmox 9.3's own definitions of their parameters, with a stand-in that answers them: a full run, a second run, refusals, and `--remove`.
- **The OpenCode VM**, in an emulated machine with the same Ubuntu image: setup, setup again, a restart, pairing link, plain HTTP on and off, two users asking for VMs, an update, and an update that fails and goes back. After one restart, OpenCode crashed in its JavaScript engine and hung, perhaps because of the emulation; the check each minute was added for that, and brought it back.
- **The networks**: a second VM in the lab reached public addresses, and neither the OpenCode VM's services nor anything in the home network. OpenCode's user reached LiteLLM and no other port at home, and could read neither the token nor the record of the VMs. Only the token's user reached Proxmox's API. The server's rules for `lab0` and for the OpenCode VM were tried in network namespaces: the VM was held to its few addresses, and other guests were not affected.
- **Asking first**, with OpenCode 2.7.0 and a stand-in for the model: `lab list` ran, `lab apply` and commands hidden behind an allowed one had to be approved.

**Not tested:** a real Proxmox server, so also no real clone, snapshot or network reload; the iPhone and iPad app; Tailscale (`opencode-tailscale` ran only with a stand-in); a real model; templates other than Ubuntu; a cluster.
