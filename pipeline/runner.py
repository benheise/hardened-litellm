"""One pipeline: plan, a person's yes, build, test in a lab VM, review, a person's yes.

LangGraph decides which step is next and saves the state after each one, so a
run goes on after a restart. OpenCode does the work inside the steps that need a
model. This file is the service; people and OpenCode talk to it through the
`pipeline` command and a Unix socket.

    python runner.py private        (systemd: pipeline@private.service)
"""
import json
import os
import queue
import re
import secrets
import shutil
import signal
import socketserver
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path
from typing import TypedDict

# No run data to LangChain's tracing service, whatever the environment says, and
# only plain data out of a checkpoint.
os.environ.update(LANGSMITH_TRACING="false", LANGCHAIN_TRACING_V2="false", LANGGRAPH_STRICT_MSGPACK="true")
from langgraph.checkpoint.sqlite import SqliteSaver  # noqa: E402
from langgraph.graph import END, START, StateGraph  # noqa: E402
from langgraph.types import Command, interrupt  # noqa: E402

HERE = Path(__file__).resolve().parent
NAME = sys.argv[1] if len(sys.argv) > 1 else ""
CONF = json.loads(Path(os.environ.get("PIPELINE_CONF", f"/etc/opencode-pipeline/{NAME}.json")).read_text())
KEY = Path(os.environ.get("CREDENTIALS_DIRECTORY", "/nonexistent")) / "litellm-key"
STATE = Path(os.environ["STATE_DIRECTORY"])
SOCKET = Path(os.environ["RUNTIME_DIRECTORY"]) / "sock"
RUNS = STATE / "runs"
LAB = STATE / "lab"
TEST_SCRIPT = ".pipeline-test.sh"
MAX_UPLOAD = 1 << 30
KEEP_DAYS = 30


class Paused(Exception):
    """The run can't go on by itself. `pipeline continue` repeats the step."""


class Stopped(Exception):
    """Someone stopped the run."""


# ------------------------------------------------------------------ a run's files
lock = threading.RLock()


class Run:
    """runs/ID: run.json (status and cost), repo/, and what each step produced."""

    def __init__(self, run_id):
        if not re.fullmatch(re.escape(NAME) + r"-[0-9a-f]{6}", run_id):
            raise ValueError(f"no such run: {run_id}")
        self.id, self.dir = run_id, RUNS / run_id
        self.repo = self.dir / "repo"
        if not (self.dir / "run.json").exists():
            raise ValueError(f"no such run: {run_id}")

    def get(self):
        with lock:
            return json.loads((self.dir / "run.json").read_text())

    def set(self, **changes):
        with lock:
            meta = {**self.get(), **changes}
            write(self.dir / "run.json", json.dumps(meta))
            return meta

    def log(self, text):
        with lock, open(self.dir / "log", "a") as f:
            f.write(time.strftime("%H:%M:%S ") + " ".join(text.split())[:300] + "\n")

    def text(self, name, default=""):
        p = self.dir / name
        return p.read_text(errors="replace") if p.exists() else default


def write(path, text):
    new = path.with_name(path.name + ".new")
    new.write_text(text)
    os.replace(new, path)


def tail(text, size):
    return text if len(text) <= size else f"[the first {len(text) - size} characters are left out]\n" + text[-size:]


# -------------------------------------------------------------------- processes
current = {"run": None, "proc": None}


def execute(run, args, *, cwd=None, env=None, stdin="", on_line=None, watch=None, ok=(0,), out=None):
    """Run a program until it ends, or until the run is stopped or `watch` objects.

    Returns its output. A status that is not in `ok` is a CalledProcessError."""
    if run and run.get()["stop"]:
        raise Stopped
    proc = subprocess.Popen(args, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    lines, last = [], [time.time()]

    def read():
        for raw in proc.stdout:
            last[0] = time.time()
            line = raw.decode(errors="replace")
            lines.append(line)
            if out:
                out.write(line)
                out.flush()
            if on_line:
                on_line(line)

    def feed():
        try:
            proc.stdin.write(stdin.encode())
            proc.stdin.close()
        except OSError:
            pass  # it ended without reading everything

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    threading.Thread(target=feed, daemon=True).start()
    with lock:
        current["proc"] = proc
    try:
        beat = time.time()
        while proc.poll() is None:
            if run and run.get()["stop"]:
                raise Stopped
            if watch and time.time() - beat > 15:
                beat = time.time()
                watch(last[0])
            time.sleep(0.2)
        reader.join(10)
    finally:
        with lock:
            current["proc"] = None
        try:
            os.killpg(proc.pid, signal.SIGKILL)  # and whatever it left running
        except ProcessLookupError:
            pass
        proc.wait()
    text = "".join(lines)
    if run and run.get()["stop"]:
        raise Stopped
    if proc.returncode not in ok:
        raise subprocess.CalledProcessError(proc.returncode, args[0], output=text)
    return text


GIT_ENV = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(STATE), "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0", "LANG": "C.UTF-8",
           **{f"GIT_{who}_{what}": value for who in ("AUTHOR", "COMMITTER") for what, value in (("NAME", "OpenCode pipeline"), ("EMAIL", "pipeline@localhost"))}}


def git(run, *args):
    # Without hooks: the repository's contents come from a model.
    return execute(run, ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", *args], cwd=run.repo, env=GIT_ENV)


# --------------------------------------------------------------- steps by OpenCode
def litellm_down():
    """Why LiteLLM can't be used right now, or nothing."""
    try:
        urllib.request.urlopen(CONF["litellm"] + "/health/liveliness", timeout=10).read()
        return ""
    except OSError as e:
        return str(e)


def opencode_config(role):
    """OpenCode's whole configuration for one step: the models of this pipeline
    and only the tools the step needs. No shell, no web, nothing outside the
    repository, and no question to a person, who isn't there."""
    allow = ["read", "glob", "grep"] + (["edit"] if role == "build" else [])
    permissions = [{"action": "*", "resource": "*", "effect": "deny"}]
    permissions += [{"action": a, "resource": "*", "effect": "allow"} for a in allow]
    permissions += [{"action": a, "resource": "*", "effect": "deny"} for a in ("external_directory",)]
    provider = json.loads(json.dumps(CONF["provider"]))
    for p in provider.values():
        for m in p["models"].values():
            m["limit"]["output"] = min(m["limit"]["output"], CONF["max_output"])
        p["options"].update(baseURL=CONF["litellm"] + "/v1", apiKey="{file:%s}" % KEY, chunkTimeout=300000)
    effort = (CONF.get("effort") or {}).get(role)
    if effort:
        name, model = CONF[role].split("/", 1)
        provider[name]["models"][model].setdefault("options", {})["reasoningEffort"] = effort
    small = {"model": CONF["build"]}  # titles and summaries
    return {
        "update": "disable", "share": "disabled", "model": CONF[role], "enabled_providers": list(provider), "provider": provider,
        "permissions": permissions,
        "agents": {"step": {"mode": "primary", "model": CONF[role], "system": (HERE / "prompts" / f"{role}.md").read_text(), "permissions": permissions},
                   "title": small, "summary": small, "compaction": small},
    }


def ask(run, role, prompt):
    """Let OpenCode do one step. Returns the model's last message."""
    meta = run.get()
    if meta["cost"] >= meta["limit"]:
        raise Paused(f"the run has used its {meta['limit']:g} USD. Continuing allows another {CONF['limit_usd']:g} USD")
    why = litellm_down()
    if why:
        raise Paused(f"LiteLLM can't be reached: {why}")
    home = run.dir / "opencode"  # a home of its own: no settings, sessions or keys from elsewhere
    home.mkdir(exist_ok=True)
    config = home / "opencode.json"
    write(config, json.dumps(opencode_config(role)))
    env = {"PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"), "HOME": str(home), "LANG": "C.UTF-8", "OPENCODE_CONFIG": str(config),
           "OPENCODE_DISABLE_PROJECT_CONFIG": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_CLAUDE_CODE": "1", "OPENCODE_DISABLE_AUTOUPDATE": "1"}
    answer, errors, missed = [], [], [0]
    run.log(f"{role}: {CONF[role]} starts")

    def on_line(line):
        try:
            event = json.loads(line)
            part = event.get("part") or {}
        except (ValueError, AttributeError):
            if line.strip():
                errors.append(line.strip())
            return
        kind = event.get("type")
        if kind == "step_start":
            answer.clear()  # the answer is the text after the last tool call
        elif kind == "text":
            answer.append(part.get("text", ""))
        elif kind == "step_finish":
            cost, meta = float(part.get("cost") or 0), run.get()
            costs = meta["costs"]
            costs[role] = round(costs.get(role, 0) + cost, 6)
            run.set(cost=round(meta["cost"] + cost, 6), costs=costs)
        elif kind == "tool_use":
            state = part.get("state") or {}
            target = (state.get("input") or {})
            run.log(f"{role}: {part.get('tool')} {target.get('filePath') or target.get('path') or target.get('pattern') or ''} {state.get('status') if state.get('status') != 'completed' else ''}")
        elif kind == "error":
            errors.append(json.dumps(event.get("error") or event)[:1000])

    def watch(_last):
        meta = run.get()
        if meta["cost"] >= meta["limit"]:
            raise Paused(f"the run has used its {meta['limit']:g} USD. Continuing allows another {CONF['limit_usd']:g} USD")
        missed[0] = missed[0] + 1 if litellm_down() else 0
        if missed[0] >= 4:
            raise Paused("LiteLLM stopped answering")

    command = [os.environ.get("OPENCODE", "opencode"), "run", "--standalone", "--format", "json", "--agent", "step", "--model", CONF[role], "--title", f"{run.id} {role}"]
    try:
        execute(run, command, cwd=run.repo, env=env, stdin=prompt, on_line=on_line, watch=watch)
    except subprocess.CalledProcessError as e:
        raise Paused(f"OpenCode failed in the step '{role}': {tail(' '.join(errors) or e.output, 800)}") from None
    text = "\n".join(answer).strip()
    if errors and not text:
        raise Paused(f"the model failed in the step '{role}': {tail(' '.join(errors), 800)}")
    if not text:
        raise Paused(f"the model gave no answer in the step '{role}'")
    run.log(f"{role}: done, {run.get()['cost']:.2f} USD so far")
    return text


# --------------------------------------------------------------------- the lab VM
def lab(run, *args, ok=(0,), **more):
    env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": str(STATE), "LANG": "C.UTF-8"}
    return execute(run, [os.environ.get("LAB", "lab"), *args], env=env, ok=ok, **more)


def set_vms(run, vms):
    """Make the lab have exactly these VMs of this pipeline. The list and its
    OpenTofu state are this pipeline's own, so no other VM can be in them."""
    write(LAB / "vms.auto.tfvars.json", json.dumps({"vms": vms}))
    lab(run, "plan")
    lab(run, "apply")


def remove_vms(run=None):
    """Delete this pipeline's VM, if there is one. Repeat-safe."""
    f = LAB / "vms.auto.tfvars.json"
    if CONF["tests"] == "lab" and f.exists() and json.loads(f.read_text())["vms"]:
        # Not as part of the run: a stopped run has to clean up too.
        try:
            set_vms(None, {})
        except subprocess.CalledProcessError as e:
            if run:
                run.log(f"the test VM could not be deleted: {tail(e.output, 200)}")
            # Keep it on the list, so that it is tried again.
            write(f, json.dumps({"vms": {"leftover": {"address": CONF["addresses"][0]}}}))


def place():
    """What the planner and the builder have to know about the test VM."""
    if CONF["tests"] != "lab":
        return "There is no VM for tests at the moment, so nobody will run the test script before a person looks at the result. Write it all the same."
    try:
        internet = Path(os.environ.get("LAB_INTERNET", "/etc/opencode-lab/internet")).read_text().strip() == "on"
    except OSError:
        internet = False
    if internet:
        return "The test VM has internet access, so the test script can install packages."
    return ("The test VM has NO internet access: the test script can't download anything. It has what Ubuntu Server comes with, such as bash, "
            "Python 3 with its standard library, and git. If real tests need more, say so in your answer, so that the person can turn the internet on.")


def free_address(run):
    used = {int(m) for m in re.findall(r"^(\d+)\t", lab(run, "list"), re.M)}
    for address in range(CONF["addresses"][0], CONF["addresses"][1] + 1):
        if CONF["first_id"] + address not in used:
            return address
    raise Paused("the lab has no free address for a test VM")


def test_in_lab(run):
    """Run the test script in a new VM. Returns (passed, output)."""
    name = "pipe-" + run.id
    log = run.dir / "tests"
    try:
        remove_vms(run)
        run.log("test: making a lab VM")
        set_vms(run, {name: {"address": free_address(run)}})
        for _ in range(60):
            try:
                lab(run, "ssh", name, "cloud-init status --wait >/dev/null; true")
                break
            except subprocess.CalledProcessError:
                time.sleep(5)
        else:
            raise Paused("the test VM does not answer")
        archive = run.dir / "work.tar"
        git(run, "archive", "--format=tar", "-o", str(archive), "HEAD")
        lab(run, "copy", str(archive), f"{name}:work.tar")
        mark = "pipeline-" + secrets.token_hex(8)
        minutes = int(CONF["test_minutes"])
        run.log("test: running the test script")
        with open(log, "w") as out:
            text = lab(run, "ssh", name, f"mkdir work && tar -xf work.tar -C work && cd work && timeout -k 30 {minutes}m bash {TEST_SCRIPT} </dev/null 2>&1; code=$?; echo; echo {mark} $code", ok=range(256), out=out)
        found = re.search(mark + r" (\d+)\s*$", text)
        if not found:
            raise Paused("the connection to the test VM was lost")
        code, text = int(found[1]), text[:found.start()].rstrip()
        if code == 124:
            text += f"\nStopped after {minutes} minutes."
        write(log, text + f"\n\nExit status: {code}\n")
        return code == 0, log.read_text()
    except subprocess.CalledProcessError as e:
        raise Paused(f"the lab failed: {tail(e.output or str(e), 800)}") from None
    finally:
        remove_vms(run)


# ---------------------------------------------------------------------- the graph
class State(TypedDict, total=False):
    run: str
    base: str        # the commit it started from
    head: str        # the newest build
    brief: str       # the scout's notes for the planner
    plan: str
    plans: int
    feedback: str    # for the next plan or build
    builds: int      # since a person last said something
    passed: bool | None  # None: not tested
    review: str
    verdict: str
    results: int
    decision: str


def task_text(run):
    return f"<task>\n{run.text('task')}\n</task>"


def scout(s):
    """A cheap model reads the repository first, so that the dear one reads less."""
    run = Run(s["run"])
    text = ask(run, "scout", task_text(run)) if CONF.get("scout") else ""
    write(run.dir / "brief", text)
    return {"brief": text}


def plan(s):
    run = Run(s["run"])
    git(run, "reset", "-q", "--hard", s["head"])
    prompt = f"{task_text(run)}\n\n{place()}"
    if s.get("brief"):
        prompt += f"\n\nNotes from a smaller model that read the repository. They can be wrong; open a file where it matters:\n<notes>\n{s['brief']}\n</notes>"
    if s.get("feedback"):
        prompt += f"\n\nYour earlier plan:\n<plan>\n{s['plan']}\n</plan>\n\nThe person who asked for it wants this changed:\n<change>\n{s['feedback']}\n</change>\n\nAnswer with the whole new plan."
    text = ask(run, "plan", prompt)
    write(run.dir / "plan", text)
    return {"plan": text, "plans": s.get("plans", 0) + 1, "feedback": ""}


def person(kind, number):
    """Wait for a person. A step of its own, because LangGraph repeats the whole
    step when the answer comes."""
    return interrupt({"step": f"{kind}{number}"})


def approve_plan(s):
    a = person("plan", s["plans"])
    return {"decision": a["decision"], "feedback": a.get("text", ""), "builds": 0}


def build(s):
    run = Run(s["run"])
    git(run, "reset", "-q", "--hard", s["head"])  # what a cut-off attempt left
    git(run, "clean", "-q", "-ffdx")
    number = s.get("builds", 0) + 1
    prompt = f"{task_text(run)}\n\n{place()}\n\nThe approved plan:\n<plan>\n{s['plan']}\n</plan>"
    if s["head"] != s["base"]:
        prompt += "\n\nThe repository already has your work so far."
    if s.get("feedback"):
        prompt += f"\n\nWhat has to be fixed now:\n{s['feedback']}"
    text = ask(run, "build", prompt)
    write(run.dir / "build", text)
    git(run, "add", "-A")
    git(run, "commit", "-q", "--allow-empty", "-m", f"Build {number}")
    return {"head": git(run, "rev-parse", "HEAD").strip(), "builds": number, "feedback": "", "passed": None, "review": "", "verdict": ""}


def test(s):
    run = Run(s["run"])
    if CONF["tests"] != "lab":
        write(run.dir / "tests", "Not tested: this pipeline has no lab.\n")
        return {"passed": None}
    if not (run.repo / TEST_SCRIPT).is_file() or (run.repo / TEST_SCRIPT).is_symlink():
        write(run.dir / "tests", f"There is no {TEST_SCRIPT}.\n")
        return {"passed": False, "feedback": f"You did not write {TEST_SCRIPT}."}
    passed, text = test_in_lab(run)
    run.log("test: " + ("passed" if passed else "failed"))
    return {"passed": passed, "feedback": "" if passed else f"The test script failed. The end of its output:\n<output>\n{tail(text, 20000)}\n</output>"}


def review(s):
    run = Run(s["run"])
    diff = git(run, "diff", "--no-ext-diff", "--no-textconv", s["base"], s["head"])
    write(run.dir / "diff", diff)
    if len(diff) > 300000:
        diff = git(run, "diff", "--no-ext-diff", "--no-textconv", "--stat", s["base"], s["head"]) + "\nThe change is too long to show. Read these files in the repository."
    tests = "The tests passed." if s["passed"] else "The change was NOT tested, because this pipeline has no lab. Read the test script with more care."
    text = ask(run, "review", f"{task_text(run)}\n\n<plan>\n{s['plan']}\n</plan>\n\n<change>\n{diff}\n</change>\n\n{tests} The end of the test output:\n<output>\n{tail(run.text('tests'), 20000)}\n</output>")
    write(run.dir / "review", text)
    found = re.findall(r"^\W*VERDICT:\W*(PASS|FIX)\b", text, re.M)
    # Only a clear pass is one.
    verdict = "pass" if found and set(found) == {"PASS"} else "fix"
    run.log(f"review: {verdict}")
    return {"review": text, "verdict": verdict, "feedback": "" if verdict == "pass" else f"A reviewer found this. Fix what is marked BLOCKING:\n<review>\n{text}\n</review>", "results": s.get("results", 0) + 1}


def stuck(s):
    a = person("stuck", s.get("results", 0) + 1)
    return {"decision": a["decision"], "feedback": s["feedback"] + ("\n\nThe person in charge adds:\n" + a["text"] if a.get("text") else ""), "builds": 0}


def approve_result(s):
    a = person("result", s["results"])
    return {"decision": a["decision"], "feedback": "The person in charge wants this changed:\n" + a["text"] if a.get("text") else "", "builds": 0}


def finish(s):
    """One commit on top of where it started, without the test script."""
    run = Run(s["run"])
    git(run, "reset", "-q", "--hard", s["head"])
    git(run, "clean", "-q", "-ffdx")
    had = subprocess.run(["git", "cat-file", "-e", f"{s['base']}:{TEST_SCRIPT}"], cwd=run.repo, env=GIT_ENV, capture_output=True).returncode == 0
    git(run, "reset", "-q", "--soft", s["base"])
    if had:
        git(run, "checkout", "-q", s["base"], "--", TEST_SCRIPT)
    else:
        git(run, "rm", "-q", "-f", "--ignore-unmatch", "--", TEST_SCRIPT)
    title = (run.text("task").strip().splitlines() or ["Pipeline"])[0][:70]
    git(run, "commit", "-q", "--allow-empty", "-m", title, "-m", f"Made by the {NAME} pipeline, run {run.id}.")
    git(run, "branch", "-f", f"pipeline/{run.id}", "HEAD")
    write(run.dir / "diff", git(run, "diff", "--no-ext-diff", "--no-textconv", s["base"], "HEAD"))
    return {"head": git(run, "rev-parse", "HEAD").strip()}


def after_failure(s):
    return "build" if s["builds"] < CONF["attempts"] else "stuck"


def graph(saver):
    g = StateGraph(State)
    for step in (scout, plan, approve_plan, build, test, review, stuck, approve_result, finish):
        g.add_node(step.__name__, step)
    g.add_edge(START, "scout")
    g.add_edge("scout", "plan")
    g.add_edge("plan", "approve_plan")
    g.add_conditional_edges("approve_plan", lambda s: "build" if s["decision"] == "approve" else "plan", ["build", "plan"])
    g.add_edge("build", "test")
    g.add_conditional_edges("test", lambda s: after_failure(s) if s["passed"] is False else "review", ["review", "build", "stuck"])
    g.add_conditional_edges("review", lambda s: "approve_result" if s["verdict"] == "pass" else after_failure(s), ["approve_result", "build", "stuck"])
    g.add_edge("stuck", "build")
    g.add_conditional_edges("approve_result", lambda s: "finish" if s["decision"] == "approve" else "build", ["finish", "build"])
    g.add_edge("finish", END)
    return g.compile(checkpointer=saver)


# ------------------------------------------------------------------------ worker
jobs = queue.Queue()


def work():
    """Does one run at a time, because the VM is small."""
    db = sqlite3.connect(STATE / "checkpoints.db", check_same_thread=False)
    app = graph(SqliteSaver(db))
    clean_up(app)
    while True:
        run = Run(jobs.get())
        config = {"configurable": {"thread_id": run.id}, "recursion_limit": 1000}
        meta = run.get()
        if meta["status"] != "queued":
            continue
        current["run"] = run.id
        try:
            run.set(status="running", step="", reason="")
            now = app.get_state(config)
            waiting = [i.value["step"] for i in now.interrupts]
            answer = meta["answer"]
            if answer and answer["step"] in waiting:
                todo = Command(resume=answer)
            elif waiting:
                todo = None  # the answer was for an earlier step, which is done
            else:
                todo = None if now.values else {"run": run.id, "base": meta["base"], "head": meta["base"]}
            if not waiting or todo is not None:
                app.invoke(todo, config)
                waiting = [i.value["step"] for i in app.get_state(config).interrupts]
            if waiting:
                run.set(status="waiting", step=waiting[0], answer=None)
                run.log(f"waiting for a person: {waiting[0]}")
            else:
                run.set(status="done", step="", answer=None)
                run.log("done")
        except Stopped:
            run.set(status="stopped", step="", answer=None)
            run.log("stopped")
        except Paused as e:
            run.set(status="paused", reason=str(e))
            run.log(f"paused: {e}")
        except Exception as e:  # a fault of this program must not end the service
            detail = tail(getattr(e, "output", "") or "", 500)
            run.set(status="paused", reason=f"{type(e).__name__}: {e} {detail}".strip())
            run.log(f"paused: {type(e).__name__}: {e} {detail}")
            print(f"{run.id}: {type(e).__name__}: {e} {detail}", file=sys.stderr, flush=True)
        finally:
            current["run"] = None


def clean_up(app):
    """At the start: go on with what was running, and delete what is old."""
    try:
        remove_vms()
    except Exception as e:
        print(f"old test VM: {e}", file=sys.stderr, flush=True)
    for d in sorted(RUNS.iterdir()):
        try:
            run = Run(d.name)
            meta = run.get()
        except ValueError:
            shutil.rmtree(d, ignore_errors=True)  # cut off while it was made
            continue
        if meta["status"] in ("done", "stopped") and time.time() - (d / "run.json").stat().st_mtime > KEEP_DAYS * 86400:
            app.checkpointer.delete_thread(run.id)
            shutil.rmtree(d)
        elif meta["status"] in ("running", "queued"):
            run.set(status="stopped" if meta["stop"] else "queued")
            jobs.put(run.id)


# ------------------------------------------------------------------- the commands
def start(req, body):
    task = req["task"].strip()
    if not task:
        raise ValueError("say what to do")
    run_id = f"{NAME}-{secrets.token_hex(3)}"
    d = RUNS / run_id
    d.mkdir(mode=0o700)
    try:
        (d / "task").write_text(task + "\n")
        with open(d / "in.bundle", "wb") as f:
            shutil.copyfileobj(body, f)
        subprocess.run(["git", "-c", "transfer.fsckObjects=true", "clone", "-q", "--no-checkout", str(d / "in.bundle"), str(d / "repo")], env=GIT_ENV, check=True, capture_output=True, text=True)
        def g(*a): return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *a], cwd=d / "repo", env=GIT_ENV, check=True, capture_output=True, text=True).stdout.strip()
        base = req["head"]
        if not re.fullmatch(r"[0-9a-f]{40,64}", base):
            raise ValueError("no commit to start from")
        g("checkout", "-q", "-B", "work", base)
        g("remote", "remove", "origin")
        (d / "in.bundle").unlink()
    except subprocess.CalledProcessError as e:
        shutil.rmtree(d)
        raise ValueError(f"the repository could not be read: {e.stderr.strip()}") from None
    except BaseException:
        shutil.rmtree(d)
        raise
    write(d / "run.json", json.dumps({"id": run_id, "status": "queued", "step": "", "reason": "", "base": base, "cost": 0, "costs": {}, "limit": CONF["limit_usd"], "stop": False, "answer": None, "created": time.time()}))
    jobs.put(run_id)
    return Run(run_id)


def decide(run, req):
    meta = run.get()
    if meta["status"] == "paused":
        raise ValueError(f"{run.id} is paused, not waiting for an answer. See: pipeline continue {run.id}")
    if meta["status"] != "waiting":
        raise ValueError(f"{run.id} is not waiting for an answer (it is {meta['status']})")
    step = req.get("step") or meta["step"]
    if step != meta["step"]:
        raise ValueError(f"{run.id} is waiting at {meta['step']}, not {step}. Look at it first: pipeline show {run.id}")
    if req["decision"] == "approve" and step.startswith("stuck"):
        raise ValueError("there is nothing to approve: the work has open problems. Use change, continue or stop")
    run.set(status="queued", answer={"step": step, "decision": req["decision"], "text": req.get("text", "")})
    jobs.put(run.id)


def handle(req, body):
    """One request: returns (answer, file to send or None)."""
    do = req["do"]
    if do == "start":
        return view(start(req, body)), None
    if do == "list":
        found = []
        for d in RUNS.iterdir():
            try:
                found.append(view(Run(d.name)))
            except ValueError:
                pass
        return {"runs": sorted(found, key=lambda r: r["created"])}, None
    with lock:
        run = Run(req["id"])
        meta = run.get()
        if do == "approve":
            if not req.get("step"):
                raise ValueError("say which step you approve")
            decide(run, {**req, "decision": "approve"})
        elif do == "change":
            if not req.get("text", "").strip():
                raise ValueError("say what to change")
            decide(run, {**req, "decision": "change"})
        elif do == "continue":
            if meta["status"] == "waiting" and meta["step"].startswith("stuck"):
                decide(run, {"decision": "change"})
            elif meta["status"] == "paused":
                limit = meta["limit"] + CONF["limit_usd"] if meta["cost"] >= meta["limit"] else meta["limit"]
                run.set(status="queued", reason="", limit=limit)
                jobs.put(run.id)
            else:
                raise ValueError(f"{run.id} is not paused (it is {meta['status']})")
        elif do == "stop":
            if meta["status"] in ("done", "stopped"):
                raise ValueError(f"{run.id} has ended already")
            run.set(stop=True, **({} if meta["status"] == "running" else {"status": "stopped", "step": "", "reason": ""}))
        elif do == "fetch":
            if meta["status"] != "done":
                raise ValueError(f"{run.id} is not done yet")
        elif do not in ("status", "show"):
            raise ValueError("unknown command")
    if do == "fetch":
        out = run.dir / "out.bundle"
        subprocess.run(["git", "bundle", "create", "-q", str(out), f"pipeline/{run.id}", f"^{meta['base']}"], cwd=run.repo, env=GIT_ENV, check=True, capture_output=True)
        return view(run), out
    answer = view(run)
    if do == "show":
        parts = [req["part"]] if req.get("part") else ["task", "brief", "plan", "build", "tests", "review", "diff", "log"]
        if not set(parts) <= {"task", "brief", "plan", "build", "tests", "review", "diff", "log"}:
            raise ValueError("there is task, brief, plan, build, tests, review, diff and log")
        answer["parts"] = {p: run.text(p) for p in parts}
    return answer, None


def view(run):
    meta = run.get()
    log = run.text("log").splitlines()
    return {k: meta[k] for k in ("id", "status", "step", "reason", "cost", "costs", "limit", "created")} | {
        "task": run.text("task").strip(), "last": log[-1] if log else "", "models": {r: CONF[r] for r in ("scout", "plan", "build", "review") if CONF.get(r)}, "tests": CONF["tests"]}


class Limited:
    """The upload that follows a request."""

    def __init__(self, f, size):
        self.f, self.left = f, size

    def read(self, n=65536):
        data = self.f.read(min(n if n and n > 0 else 65536, self.left))
        if not data and self.left:
            raise ValueError("the upload was cut off")
        self.left -= len(data)
        return data


class Handler(socketserver.StreamRequestHandler):
    """A line of JSON in, then as many bytes as its "size" says. The same back."""

    def handle(self):
        try:
            req = json.loads(self.rfile.readline(1 << 20))
            size = int(req.get("size", 0))
            if not 0 <= size <= MAX_UPLOAD:
                raise ValueError("the repository is larger than 1 GB")
            answer, file = handle(req, Limited(self.rfile, size))
        except (ValueError, KeyError, TypeError) as e:
            answer, file = {"error": str(e)}, None
        except Exception as e:
            print(f"request: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
            answer, file = {"error": f"the service failed: {type(e).__name__}"}, None
        try:
            if file:
                answer["size"] = file.stat().st_size
            self.wfile.write(json.dumps(answer).encode() + b"\n")
            if file:
                with open(file, "rb") as f:
                    shutil.copyfileobj(f, self.wfile)
                file.unlink()
        except OSError:
            pass  # the other side is gone


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def main():
    os.umask(0o077)
    RUNS.mkdir(exist_ok=True)
    # A restart is not the end of a run: leave everything as it stands.
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    SOCKET.unlink(missing_ok=True)
    server = Server(str(SOCKET), Handler)
    os.chmod(SOCKET, 0o660)
    threading.Thread(target=worker, daemon=True).start()
    print(f"{NAME}: " + ", ".join(f"{r} {CONF[r]}" for r in ("plan", "build", "review")) + f", tests {CONF['tests']}", flush=True)
    server.serve_forever()


def worker():
    try:
        work()
    except BaseException as e:
        print(f"the worker ended: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
        os._exit(1)  # systemd starts it again


if __name__ == "__main__":
    main()
