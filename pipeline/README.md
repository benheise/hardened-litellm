# Coding pipelines

Two slash commands for the OpenCode in the [Proxmox lab's VM](../proxmox/README.md). Each takes a task through a fixed series of steps, every step with the model that suits it, and stops twice for your yes.

- **`/pipeline-private`**: every model on Tinfoil. For code and plans that nobody else should see.
- **`/pipeline-everyday`**: GLM-5.3 and DeepSeek on DeepInfra. About a quarter of the price.

```mermaid
flowchart TD
    you(["You: /pipeline-private Build X"]) --> scout
    scout["Read the code<br/><b>DeepSeek V4.1 Flash</b><br/>private only"] --> plan
    plan["Plan<br/><b>Kimi K3.1 Pro</b> · everyday: GLM-5.3<br/>most of the private cost"] --> yes1
    yes1{{"Your yes to the plan"}} -- "change it" --> plan
    yes1 -- yes --> build
    build["Build<br/><b>DeepSeek V4.1 Flash</b>"] --> test
    test["Test in a new lab VM<br/>a script, no model"] -- passed --> review
    test -- "failed" --> build
    review["Review<br/><b>GLM-5.3</b>"] -- "blocking problems" --> build
    review -- pass --> yes2
    yes2{{"Your yes to the result"}} -- "change it" --> build
    yes2 -- yes --> branch(["A new Git branch"])
    build -. "after 3 builds" .-> stuck{{"Asks you"}}
    stuck -. "advice, or try again" .-> build
```

LangGraph keeps the order and saves the state after each step. It is ordinary code ([runner.py](runner.py)), so no model can skip a step or count a failed test as passed. OpenCode does the work inside a step. LiteLLM supplies the models and holds the keys.

## Install

You need the OpenCode VM, connected to LiteLLM. Then:

```sh
# On the Pi: adds GLM-5.3 to the models and keys
cd hardened-litellm && git pull && sudo bash deploy/pi-updater/install.sh --opencode
# In the OpenCode VM
cd hardened-litellm && git pull && sudo bash pipeline/setup.sh
```

The second one asks for a LiteLLM key for each pipeline (on the Pi: `sudo cat /opt/stacks/litellm/secrets/opencode/LITELLM_KEY_PRIVATE`, and `LITELLM_KEY`). Enter leaves a pipeline out. It restarts OpenCode at the end.

## Use

In OpenCode, open a folder with a Git repository and type:

> /pipeline-private Add a --json option to the scanner, with tests

It shows you the plan, and later the result with the test output and the review. Answer in your own words: yes, or what should be different. OpenCode then asks you to confirm the command that passes on your yes. **Choose to allow it once, not always**: "always" would let later runs go ahead without you.

At the end, the work is one commit on a new branch, `pipeline/private-1a2b3c`. Your own branch and files are not touched. Changes that you have not committed are not part of a run.

You can close OpenCode in the meantime. To come back to a run, type the command with its ID: `/pipeline-private private-1a2b3c`. Everything works by hand too, in the VM:

| | |
|---|---|
| `sudo -u opencode pipeline list` | all runs, with what each step cost |
| `pipeline show ID`, `pipeline show ID diff` | where it stands; one part of it: `task`, `brief`, `plan`, `build`, `tests`, `review`, `diff` or `log` |
| `pipeline continue ID` | go on after a pause, for instance when LiteLLM was away or the run reached its limit |
| `pipeline stop ID` | end it |
| `journalctl -u pipeline@private` | the service's log |

Runs are deleted 30 days after they end. Each pipeline does one run at a time; others wait.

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
- Kimi and GLM think at `high` instead of their own default, `max`, and write at most 32,768 tokens an answer.
- A run pauses at 8 USD (everyday: 2) and asks. This is counted after each model answer, so it can go slightly over. LiteLLM's budgets for the keys still apply.

For routine private work, let GLM plan too, which saves the most (about $0.40 in the table above):

```sh
sudo sed -i 's#"plan": "pi-private/kimi-private"#"plan": "pi-private/glm-private"#' /etc/opencode-pipeline/private.json
sudo systemctl restart pipeline@private
```

## Settings

`/etc/opencode-pipeline/private.json` and `everyday.json`. After a change: `sudo systemctl restart pipeline@private`; a run in progress repeats its current step. `setup.sh` keeps your changes.

| | |
|---|---|
| `scout`, `plan`, `build`, `review` | the model of each step, one of those under `provider` in the same file. `scout` can be `null`. |
| `effort` | how much a step's model thinks: `low`, `high` or `max` |
| `max_output` | the most tokens for one answer |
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
| **The network** | These users reach LiteLLM and the lab. Not the internet, and nothing else at home. |
| **The steps' tools** | Planner and reviewer can read the repository. The builder can also change files in it. None can run a command, open a web page, or read files elsewhere. What they write runs only in the test VM. |
| **Your repository** | A run works on a copy and gives back a branch. |
| **Tracing** | LangSmith, which would send run data to LangChain's servers, is off and out of reach. |

### What it does not protect against

- **Your yes reaches the pipeline through OpenCode.** OpenCode asks you to confirm, and its model is told not to approve by itself, but another program of the user `opencode` could send a yes too. So look at the branch before you merge it: that is the step that counts.
- **The command's text goes to the OpenCode you talk to first.** `/pipeline-private` puts that session on DeepSeek at Tinfoil, and it stays there unless you choose another model. Type it in a new session. To rule a mistake out, connect this VM with `LITELLM_KEY_PRIVATE` ([how](../proxmox/README.md#updates)); the everyday pipeline still works, with its own key.
- **Code under test runs in the lab VM**, which can reach other lab VMs, and the internet if you turned it on. A private project's code could leave that way.
- **A passed test and a good review are not proof.** The builder writes the test script, and both it and the reviewer are models that can be wrong or misled by text in a file.

## Updates and undo

After a `git pull`, run `setup.sh` again. LangGraph and what it needs are pinned by hash in `requirements.txt`. To take it out again, with its runs: `sudo bash pipeline/setup.sh --remove`.

## Tested

On 2027-01-01, with OpenCode 2.7.0 and LangGraph 1.3.6, and stand-ins for the models and the lab:

- whole runs: changed plans, failed tests, bad reviews, a broken lab, spending limits, a stopped step, a crash of the service, a model that the key doesn't open, LiteLLM away;
- `setup.sh` in an Ubuntu 26.04 system with systemd: `/pipeline-private` typed in OpenCode up to the finished branch, the firewall, who can read which key, a second setup, and `--remove`.

Not tested: real answers from Kimi, GLM and DeepSeek, real costs, a real Proxmox server, and OpenCode's phone apps.
