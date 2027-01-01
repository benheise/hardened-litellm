# Coding pipelines

Two slash commands for the OpenCode in the [Proxmox lab's VM](../proxmox/README.md). Each takes a task through a fixed series of steps, every step with the model that suits it, and stops twice for your yes.

- **`/pipeline-private`**: every model on Tinfoil. For code and plans that nobody else should see.
- **`/pipeline-everyday`**: GLM-5.3 and DeepSeek on DeepInfra. About a quarter of the price.

```mermaid
flowchart TD
    you(["You: /pipeline-private Build X"]) --> scout
    scout["Read the code<br/><b>DeepSeek V4.1 Flash</b><br/>private only · about 3% of the cost"] --> plan
    plan["Plan<br/><b>Kimi K3.1 Pro</b> · everyday: GLM-5.3<br/><b>largest cost: about 40% of a private run</b>"] --> yes1
    yes1{{"Your yes to the plan"}} -- "change it" --> plan
    yes1 -- yes --> build
    build["Build<br/><b>DeepSeek V4.1 Flash</b><br/>about 20%"] --> test
    test["Test in a new lab VM<br/>a script, no model, no cost"] -- passed --> review
    test -- "failed" --> build
    review["Review<br/><b>GLM-5.3</b><br/>second largest: about 35%"] -- "blocking problems" --> build
    review -- pass --> yes2
    yes2{{"Your yes to the result"}} -- "change it" --> build
    yes2 -- yes --> branch(["A new Git branch"])
    test -. "third build failed too" .-> stuck{{"Asks you"}}
    review -. "third build has problems too" .-> stuck
    stuck -. "advice, or try again" .-> build
```

LangGraph keeps the order and saves the state after each step. It is ordinary code ([runner.py](runner.py)), so no model can skip a step or count a failed test as passed. OpenCode does the work inside a step. LiteLLM supplies the models and holds the keys.

## Install

You need the [OpenCode VM](../proxmox/README.md), connected to LiteLLM.

1. On the Pi, in your copy of this repository. This adds GLM-5.3 to the models and keys:

   ```sh
   git pull && sudo bash deploy/pi-updater/install.sh --opencode
   ```

2. Still on the Pi, show the two keys that step 3 asks for:

   ```sh
   sudo cat /opt/stacks/litellm/secrets/opencode/LITELLM_KEY_PRIVATE; echo
   sudo cat /opt/stacks/litellm/secrets/opencode/LITELLM_KEY; echo
   ```

3. In the OpenCode VM (`ssh labadmin@192.168.1.50`, with your VM's address):

   ```sh
   git clone https://github.com/benheise/hardened-litellm && cd hardened-litellm   # there already: git pull
   sudo bash pipeline/setup.sh
   ```

   Enter instead of a key leaves that pipeline out. It restarts OpenCode at the end. If it says that the VM's lab is too old, run `sudo bash proxmox/vm/setup.sh` first.

## Get a project in and out

A pipeline works on a Git repository in the VM, in a folder of its own such as `/home/opencode/scanner`. Not in `/home/opencode/lab`, which is the list of lab VMs. For a public one, in the VM: `sudo -iu opencode git clone https://github.com/you/scanner`.

A private one can come over SSH, so that no GitHub login has to be in the VM. On your computer, in the project:

```sh
git bundle create /tmp/in.bundle --all && scp /tmp/in.bundle labadmin@192.168.1.50:/tmp/
ssh -t labadmin@192.168.1.50 'sudo chown opencode /tmp/in.bundle && sudo -iu opencode git clone /tmp/in.bundle scanner; sudo rm /tmp/in.bundle'
```

And a finished branch back, here `pipeline/private-1a2b3c`:

```sh
ssh -t labadmin@192.168.1.50 'sudo -iu opencode git -C scanner bundle create /tmp/out.bundle pipeline/private-1a2b3c && sudo chown labadmin /tmp/out.bundle'
scp labadmin@192.168.1.50:/tmp/out.bundle /tmp/ && ssh labadmin@192.168.1.50 rm /tmp/out.bundle
git fetch /tmp/out.bundle pipeline/private-1a2b3c:pipeline/private-1a2b3c
```

## Use

In OpenCode, open a folder with a Git repository and type:

> /pipeline-private Add a --json option to the scanner, with tests

It shows you the plan, and later the result with the test output and the review. Answer in your own words: yes, or what should be different. OpenCode then asks you to confirm the command that passes on your yes. **Choose to allow it once, not always**: "always" would let later runs go ahead without you.

At the end, the work is one commit on a new branch, `pipeline/private-1a2b3c`. Your own branch and files are not touched. Changes that you have not committed are not part of a run.

You can close OpenCode in the meantime. To come back to a run, type the command with its ID: `/pipeline-private private-1a2b3c`. Everything works by hand too. In the VM, become OpenCode's user with `sudo -iu opencode`, and for `approve` and `fetch` go to the repository's folder first:

| | |
|---|---|
| `pipeline list` | all runs, with what each step cost |
| `pipeline show ID`, `pipeline show ID diff` | where it stands; one part of it: `task`, `brief`, `plan`, `build`, `files`, `tests`, `review`, `diff` or `log` |
| `pipeline continue ID` | go on after a pause, for instance when LiteLLM was away or the run reached its limit |
| `pipeline stop ID` | end it |
| `sudo journalctl -u pipeline@private` | the service's log, as `labadmin` |

Runs are deleted about 30 days after they end; the branches in your repository stay. Each pipeline does one run at a time; others wait.

## Tests and the internet

The builder writes a test script, and a new lab VM runs it on a copy of the code. Lab VMs have no internet unless you turn it on (`sudo lab-firewall internet on`), and then the script can't install packages. The planner knows which it is and says so when it matters.

## Cost

Roughly, for a typical task with one repeat; yours can differ by several times. `pipeline list` shows the real numbers for each step.

| Step | Private | | Everyday | |
|---|---|---|---|---|
| Read the code | DeepSeek | $0.05 | | |
| **Plan** | **Kimi K3.1 Pro** | **$0.71** | GLM-5.3 | $0.20 |
| Build, twice | DeepSeek | $0.36 | DeepSeek | $0.07 |
| Test | no model | | no model | |
| Review, twice | GLM-5.3 | $0.60 | GLM-5.3 | $0.20 |
| **Total** | | **about $1.70** | | **about $0.45** |

These are estimates from the prices of 2027-01-01 and assumed amounts of text, not measurements. Most of it assumes that the providers' caches work; without them, a run costs several times as much.

What keeps the private one down:

- DeepSeek reads the repository first and writes notes, so Kimi reads less. Kimi's output is the dearest thing in a run.
- GLM-5.3 reviews instead of Kimi. It costs less than half, and the planner doesn't judge its own plan.
- The reviewer gets the plan, the change and the test output, not the builder's whole session.
- Kimi and GLM think at `high` instead of their own default, `max`. One piece of an answer has at most 32,768 tokens. OpenCode asks for up to two more pieces when that is not enough, so the worst case for one Kimi answer is about $2.
- A run pauses at 8 USD (everyday: 2) and asks. This is counted after each model answer, so it can go slightly over.

LiteLLM's budgets come on top: 20 USD in 30 days for each key, enough for about 11 private runs at this estimate, and 25 USD for everything together. OpenCode's own sessions use the same keys. To raise the first: `install.sh --opencode --opencode-budget 40`. Better see a few real runs first.

For routine private work, let GLM plan too, which saves the most (about $0.40 in the table above). The price is that GLM then reviews a build of its own plan, so read the plan more closely:

```sh
sudo sed -i 's#"plan": "pi-private/kimi-private"#"plan": "pi-private/glm-private"#' /etc/opencode-pipeline/private.json
sudo systemctl restart pipeline@private
```

## Settings

`/etc/opencode-pipeline/private.json` and `everyday.json`. After a change: `sudo systemctl restart pipeline@private`; a run in progress repeats its current step. `setup.sh` keeps your changes.

| | |
|---|---|
| `scout`, `plan`, `build`, `review` | the model of each step, one of those under `provider` in the same file. `scout` can be `null`. |
| `effort` | how much a step's model thinks: `low`, `high` or `max`. DeepSeek also takes `none` and `xhigh` |
| `max_output` | the most tokens for one piece of an answer |
| `attempts` | builds before it asks you |
| `limit_usd` | what a run may spend before it asks you |
| `tests` | `lab`, or `off` to skip them |
| `test_minutes` | how long a test script may run |

With `LITELLM_KEY`, the everyday pipeline can also use `pi-anthropic/...` and `pi-openai/...`.

## What keeps it in its place

| | |
|---|---|
| **The private key** | LiteLLM refuses every model but the private ones for it. `setup.sh` doesn't accept a key that opens more. There is no other provider to fall back to: if Tinfoil is down, the run pauses. |
| **A user and a service for each** | `pipeline-private` and `pipeline-everyday` each hold only their own key. The OpenCode you talk to can't read these keys or the runs' files. |
| **The network** | These users reach LiteLLM and the lab. Not the internet, not DNS, and nothing else at home. |
| **The steps' tools** | Planner and reviewer can read the repository. The builder can also change files in it. None can run a command, open a web page, or read files elsewhere. What they write runs only in the test VM. |
| **Your repository** | A run works on a copy and gives back a branch. |
| **Tracing** | LangSmith, which would send run data to LangChain's servers, is off and out of reach. |

### What it does not protect against

- **Your yes reaches the pipeline through OpenCode.** OpenCode asks you to confirm, and its model is told not to approve by itself, but another program of the user `opencode` could send a yes too. So look at the branch before you merge it: that is the step that counts.
- **The command's text goes to the OpenCode you talk to first.** `/pipeline-private` puts that session on DeepSeek at Tinfoil, and it stays there unless you choose another model. Type it in a new session. To rule a mistake out, connect this VM with `LITELLM_KEY_PRIVATE` ([how](../proxmox/README.md#updates)); the everyday pipeline still works, with its own key.
- **Code under test runs in the lab VM**, which can reach other lab VMs, and the internet if you turned it on. A private project's code could leave that way. Another lab VM that runs something hostile could also pose as the test VM. So don't test malware in the lab while a pipeline runs.
- **The OpenCode you talk to can read the runs' plans, changes and reviews**, through the `pipeline` command. That is how it shows them to you.
- **A passed test and a good review are not proof.** The builder writes the test script, and both it and the reviewer are models that can be wrong or misled by text in a file.

## Updates and undo

After a `git pull`, run `setup.sh` again. LangGraph and what it needs are pinned by hash in `requirements.txt`. If LiteLLM gets another address, run `setup.sh` again too: the firewall holds the old one. To take it out again, with its runs: `sudo bash pipeline/setup.sh --remove`.

## Tested

On 2027-01-01, with OpenCode 2.7.0 and LangGraph 1.3.6, and stand-ins for the models and the lab:

- whole runs: changed plans, failed tests, bad reviews, a broken lab, spending limits, answers that are cut off or empty, a stopped step, a crash of the service, a model that the key doesn't open, LiteLLM away;
- attacks from a model or a repository: shell commands, files outside the copy, Git settings that run programs, links, nested repositories;
- `setup.sh` in an Ubuntu 26.04 system with systemd: `/pipeline-private` typed in OpenCode up to the finished branch, the firewall, who can read which key, a second setup, and `--remove`.

Not tested: real answers from Kimi, GLM and DeepSeek, real costs, a real Proxmox server, and OpenCode's phone apps.
