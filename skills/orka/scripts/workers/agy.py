"""Google Antigravity worker for Orka (Python >=3.9, no third-party packages)."""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

EFFORTS = {"none", "low", "medium", "high", "xhigh", "max"}
LIMIT = 250_000

def fail(reason):
    raise ValueError(reason)

def cuid(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", value):
        fail("A canonical, explicitly selected conversation UUID is required")
    return value

def slug(value):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,119}", value):
        fail("Invalid model identifier; use the exact ID from the vendor")
    return value

def read_text(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > LIMIT:
        fail("Missing, linked, or oversized input")
    return path.read_text(encoding="utf-8")

def emit_new(path, obj):
    with path.open("x", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False)
        f.write("\n")

def report_new(out, text):
    if not isinstance(text, str) or not text.strip():
        fail("No verified agent response")
    with (out/"report.txt").open("x", encoding="utf-8") as f:
        f.write(text.rstrip()+"\n")

def stream_result(raw, requested=None):
    result=None
    for line in raw.splitlines():
        if not line.strip(): continue
        msg=json.loads(line)
        if msg.get("event")=="result":
            if result is not None: fail("Multiple results for a single card")
            result=msg.get("result")
    if not isinstance(result,dict) or result.get("status")!="SUCCESS" or not isinstance(result.get("response"),str) or not result["response"].strip():
        fail("No successful final result; inspect the CLI status (no automatic retry)")
    actual=cuid(result.get("conversation_id"))
    if requested and actual != requested: fail("Response belongs to a different conversation")
    return result

def cli():
    wt=Path(os.environ["ORKA_WT"]).resolve(strict=True)
    prompt=read_text(Path(os.environ["ORKA_PROMPT"]))
    out=Path(os.environ["ORKA_OUT"]).resolve(strict=True)
    if not wt.is_dir() or not out.is_dir() or not prompt.strip(): fail("Invalid Orka attempt")
    binpath=shutil.which("agy.exe" if os.name=="nt" else "agy")
    if not binpath: fail("The official Antigravity CLI agy is not installed or not on PATH")
    # Use argv for all options. Stream the task on stdin, not in the process list.
    args=[binpath,"--no-server","--input-format","stream-json","--output-format","stream-json","--sandbox"]
    target=os.environ.get("ORKA_AGY_CONVERSATION","")
    read_only=bool(target) or os.environ.get("ORKA_AGY_READ_ONLY")=="1"
    # On a resumed or explicitly read-only chat require strict tool reviews. In a new write chat ask review for tools;
    # no global settings are modified and headless denials do not count as success.
    settings={"toolPermission":"strict" if read_only else "request-review",
              "allowNonWorkspaceAccess":False,"agentMode":"plan" if read_only else "",
              "enableTerminalSandbox":True}
    args+=["--settings",json.dumps(settings,separators=(",",":"))]
    if target:
        args+=["--conversation",cuid(target)]
    if read_only:
        args+=["--mode","plan"]
    else:
        args+=["--disable-slash-commands"]
    model=os.environ.get("ORKA_MODEL",""); effort=os.environ.get("ORKA_EFFORT","")
    if model: args+=["--model",slug(model)]
    if effort:
        if effort not in EFFORTS: fail("Unsupported Antigravity effort")
        args+=["--effort",effort]
    packet=json.dumps({"event":"user","message":{"content":prompt}},ensure_ascii=False)+"\n"
    proc=subprocess.run(args,cwd=wt,input=packet.encode(),stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    if proc.returncode: fail("Antigravity CLI failed; no fallback or retry (exit "+str(proc.returncode)+")")
    # Approved-tool denials may be soft (zero exit). Keep the diagnostic private and fail closed.
    diag=proc.stderr.decode("utf-8","replace").lower()
    if any(word in diag for word in ("denied", "not allowed", "requires approval", "blocked by", "permission required", "permission review", "requires permission", "approval required")):
        fail("Antigravity reported a denied action; no completed report")
    r=stream_result(proc.stdout.decode("utf-8"),target or None)
    usage=r.get("usage")
    if isinstance(usage,dict):
        fields={"input":"input_tokens","cached":"cache_read_tokens","output":"output_tokens",
                "thinking":"thinking_tokens","total":"total_tokens"}
        counts={dst:usage[src] for dst,src in fields.items() if type(usage.get(src)) is int and usage[src]>=0}
        if counts:
            # Vendor counters are cumulative across a resumed conversation. Do not
            # mislabel them as per-card tokens in the orchestrator's cost totals.
            emit_new(out/("agy-usage-cumulative.json" if target else "usage.json"),counts)
    emit_new(out/"agy-conversation.json",{"conversation_id":r["conversation_id"]})
    report_new(out,r["response"])

def desktop_attempt(attempt):
    # This command is invoked by an operator-approved, one-shot App sidecar (not a registry/daemon).
    a=Path(attempt)
    if not a.is_absolute() or a!=a.resolve(strict=True) or a.is_symlink() or not re.fullmatch(r"attempt-[1-9][0-9]*",a.name) or a.parent.parent.name!="runs" or a.parent.parent.parent.name!=".orka":
        fail("Select an exact canonical .orka/runs/<card>/attempt-N directory")
    state=json.loads(read_text(a/"pending"))
    if state.get("cli")!="agy" or state.get("transport")!="desktop" or state.get("card")!=a.parent.name:
        fail("Not an open Antigravity desktop attempt")
    cid=cuid(state.get("conversation"))
    return a,state,cid

def desktop_send(attempt,expected,helper=None):
    a,s,cid=desktop_attempt(attempt)
    if cid!=cuid(expected): fail("Operator-selected conversation does not match project routing")
    prompt=read_text(a/"prompt.md")
    if not prompt.strip() or len(prompt.encode())>20000: fail("Desktop handoff prompt is empty or too long")
    # The caller passes only an operator-pinned *absolute* official helper, never project settings
    # or shell syntax. Windows .bat/.cmd launchers are excluded because they reparse card text.
    if helper is None:
        if os.name=="nt": fail("Pass the absolute, verified vendor language_server.exe on Windows")
        binary=shutil.which("agentapi")
        if not binary: fail("Run inside an authorized Antigravity App sidecar")
        argv=[binary]
    else:
        h=Path(helper)
        if not h.is_absolute() or h.name.lower() not in {"language_server.exe","language_server"} or not h.is_file():
            fail("Expected the installed official language_server executable")
        argv=[str(h),"agentapi"]
    # A receipt acknowledges delivery only, never execution. Do not replay an ambiguous attempt.
    digest=hashlib.sha256(prompt.encode()).hexdigest()
    claim={"conversation_id":cid,"request_id":str(uuid.uuid4()),"prompt_sha256":digest}
    if s.get("effort"): fail("Desktop agentapi does not expose a separate effort flag")
    model=s.get("model","")
    if not isinstance(model,str): fail("Invalid desktop model")
    if model and s.get("as_user") is not True: fail("Explicit asUser consent is required for a desktop model override")
    opts=["--as-user","--model="+slug(model)] if model else []
    emit_new(a/"agy-claim.json",claim)
    guard="Orka supervised read-only handoff. Do not execute commands, edit files, or commit. Report in this conversation only.\n"
    p=subprocess.run(argv+["send-message",*opts,cid,guard+prompt],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=45)
    if p.returncode: fail("Antigravity App rejected delivery; inspect its local event and do not resend blindly")
    emit_new(a/"agy-delivery.json",{**claim,"state":"accepted-not-finished"})
    print("Delivered to the selected conversation; still pending until the real response is checked.")

def observe(attempt,expected,response):
    a,s,cid=desktop_attempt(attempt)
    if cid!=cuid(expected): fail("Response is for a different conversation")
    claim=json.loads(read_text(a/"agy-claim.json")); d=json.loads(read_text(a/"agy-delivery.json"))
    if d!={**claim,"state":"accepted-not-finished"} or d.get("conversation_id")!=cid or d.get("prompt_sha256")!=hashlib.sha256(read_text(a/"prompt.md").encode()).hexdigest():
        fail("Missing or mismatched delivery receipt")
    response=response.strip()
    if not response or len(response.encode())>LIMIT: fail("Empty or oversized observed response")
    report_new(a,response)
    emit_new(a/"agy-observed.json",{"conversation_id":cid,"request_id":d["request_id"],"report_sha256":hashlib.sha256((a/"report.txt").read_bytes()).hexdigest()})
    print("Observed response saved; independently verify it, then run orka finish.")

def verify_observed(attempt):
    a,s,cid=desktop_attempt(attempt)
    claim=json.loads(read_text(a/"agy-claim.json")); delivery=json.loads(read_text(a/"agy-delivery.json"))
    obs=json.loads(read_text(a/"agy-observed.json")); report=read_text(a/"report.txt")
    if (not report.strip() or claim.get("conversation_id")!=cid or
        delivery!={**claim,"state":"accepted-not-finished"} or
        claim.get("prompt_sha256")!=hashlib.sha256(read_text(a/"prompt.md").encode()).hexdigest() or
        obs!={"conversation_id":cid,"request_id":delivery.get("request_id"),"report_sha256":hashlib.sha256((a/"report.txt").read_bytes()).hexdigest()}):
        fail("The observed report or original delivery evidence changed")

def main():
    p=argparse.ArgumentParser(); sp=p.add_subparsers(dest="op",required=True)
    sp.add_parser("cli");sp.add_parser("verify-observed").add_argument("attempt")
    for op in ("desktop-send","record-observed"):
        q=sp.add_parser(op);q.add_argument("attempt");q.add_argument("--conversation",required=True)
        if op=="desktop-send": q.add_argument("--language-server")
    a=p.parse_args()
    if a.op=="cli":cli()
    elif a.op=="verify-observed":verify_observed(a.attempt)
    elif a.op=="desktop-send":desktop_send(a.attempt,a.conversation,a.language_server)
    else: observe(a.attempt,a.conversation,sys.stdin.read(LIMIT+1))
if __name__=="__main__":
    try: main()
    except (ValueError,KeyError,OSError,subprocess.TimeoutExpired) as e:
        # No raw provider stdout/stderr, authorization headers, or transcript in diagnostics.
        print("orka agy:",e if not isinstance(e,subprocess.TimeoutExpired) else "timed out; do not auto-retry",file=sys.stderr)
        sys.exit(2)
