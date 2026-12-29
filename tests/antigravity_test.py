"""Offline contract tests. Never execute a real model, access an account, or send project files."""
import importlib.util, json, os, pathlib, subprocess, tempfile, unittest, uuid
from unittest.mock import patch
P=pathlib.Path(__file__).resolve().parents[1]/"skills/orka/scripts/workers/agy.py"
spec=importlib.util.spec_from_file_location("orka_agy",P);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
class Adapter(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory(); self.addCleanup(self.t.cleanup)
        self.root=pathlib.Path(self.t.name).resolve(); self.wt=self.root/"linked";self.wt.mkdir()
        self.a=self.root/".orka"/"runs"/"t01"/"attempt-1"; self.a.mkdir(parents=True)
        self.cid=str(uuid.uuid4()); self.prompt="Only compute a sum in this chat."
        (self.a/"prompt.md").write_text(self.prompt,encoding="utf8")
        self.state={"card":"t01","cli":"agy","transport":"desktop","conversation":self.cid,"effort":"","model":"","as_user":False}
        self.pending()
        self.server=self.root/"language_server.exe";self.server.touch()
    def pending(self):
        (self.a/"pending").write_text(json.dumps(self.state),encoding="utf8")
    def run_cli(self,result,rc=0,err=b"",**env):
        env={"ORKA_WT":str(self.wt),"ORKA_OUT":str(self.a),"ORKA_PROMPT":str(self.a/"prompt.md"),**env}
        with patch.dict(os.environ,env,clear=True),patch.object(m.shutil,"which",return_value="/vendor/agy"),patch.object(m.subprocess,"run",return_value=subprocess.CompletedProcess([],rc,result,err)) as proc:
            m.cli(); return proc.call_args
    def result(self,**ed):
        obj={"status":"SUCCESS","response":"From agent","conversation_id":self.cid,"usage":{"input_tokens":3,"output_tokens":4},**ed}
        return (json.dumps({"event":"result","result":obj})+"\n").encode()
    def delivery(self,code=0,**kw):
        with patch.object(m.subprocess,"run",return_value=subprocess.CompletedProcess([],code,b"",b"")) as proc:
            m.desktop_send(str(self.a),kw.get("cid",self.cid),str(self.server));return proc.call_args
    def test_cli_final_status_and_stream(self):
        call=self.run_cli(self.result(),ORKA_MODEL="verified-model",ORKA_EFFORT="medium")
        args=call.args[0];self.assertNotIn(self.prompt,args);self.assertEqual(json.loads(call.kwargs["input"])["message"]["content"],self.prompt)
        self.assertIn("--sandbox",args);self.assertNotIn("--dangerously-skip-permissions",args);self.assertIn("--effort",args)
        self.assertIn("--no-server",args)
        settings=json.loads(args[args.index("--settings")+1]);self.assertEqual(settings["toolPermission"],"request-review")
        self.assertFalse(settings["allowNonWorkspaceAccess"])
        self.assertNotIn("--conversation",args);self.assertEqual((self.a/"report.txt").read_text().strip(),"From agent")
    def test_cli_pinned_plan(self):
        args=self.run_cli(self.result(),ORKA_AGY_CONVERSATION=self.cid).args[0];self.assertIn(self.cid,args);self.assertIn("plan",args);self.assertNotIn("--continue",args)
        self.assertEqual(json.loads(args[args.index("--settings")+1])["toolPermission"],"strict")
        self.assertNotIn("--disable-slash-commands",args)
        self.assertFalse((self.a/"usage.json").exists());self.assertTrue((self.a/"agy-usage-cumulative.json").exists())
    def test_cli_new_read_only(self):
        args=self.run_cli(self.result(),ORKA_AGY_READ_ONLY="1").args[0]
        self.assertEqual(json.loads(args[args.index("--settings")+1])["toolPermission"],"strict")
        self.assertIn("plan",args);self.assertNotIn("--conversation",args);self.assertNotIn("--disable-slash-commands",args)
    def test_cli_wrong_conversation(self):
        with self.assertRaises(ValueError):self.run_cli(self.result(),ORKA_AGY_CONVERSATION=str(uuid.uuid4()))
        self.assertFalse((self.a/"report.txt").exists())
    def test_cli_error(self):
        with self.assertRaises(ValueError):self.run_cli(self.result(status="ERROR"))
    def test_soft_block(self):
        with self.assertRaises(ValueError):self.run_cli(self.result(),err=b"Tool denied: no approval")
    def test_cli_nonzero(self):
        with self.assertRaises(ValueError):self.run_cli(self.result(),rc=2)
    def test_cli_no_response(self):
        with self.assertRaises(ValueError):self.run_cli(self.result(response=""))
    def test_cli_multiple_results(self):
        with self.assertRaises(ValueError):self.run_cli(self.result()+self.result())
    def test_cli_effort_or_model_not_arbitrary_args(self):
        for env in ({"ORKA_EFFORT":"ultra"},{"ORKA_MODEL":"--other-flag"}):
            with self.assertRaises(ValueError):self.run_cli(self.result(),**env)
    def test_desktop_acceptance_not_result(self):
        call=self.delivery();args=call.args[0];self.assertIn("send-message",args);self.assertIn(self.cid,args);self.assertNotIn("--as-user",args)
        self.assertFalse((self.a/"report.txt").exists());self.assertTrue((self.a/"agy-delivery.json").exists())
        m.observe(self.a,self.cid,"Observed from the exact chat");self.assertTrue((self.a/"agy-observed.json").exists())
    def test_verify_prevents_mismatched_or_modified_report(self):
        self.delivery();m.observe(self.a,self.cid,"Observed real answer");m.verify_observed(self.a)
        (self.a/"report.txt").write_text("changed after observation")
        with self.assertRaises(ValueError):m.verify_observed(self.a)
    def test_no_redelivery(self):
        self.delivery()
        with self.assertRaises(FileExistsError):self.delivery()
    def test_uncertain_delivery_no_repeat(self):
        with patch.object(m.subprocess,"run",side_effect=subprocess.TimeoutExpired("test",1)):
            with self.assertRaises(subprocess.TimeoutExpired):m.desktop_send(self.a,self.cid,str(self.server))
        self.assertFalse((self.a/"agy-delivery.json").exists())
        with self.assertRaises(FileExistsError):self.delivery()
    def test_misbound_project(self):
        with self.assertRaises(ValueError):self.delivery(cid=str(uuid.uuid4()))
    def test_no_receipt_no_observed_response(self):
        with self.assertRaises(ValueError):m.observe(self.a,self.cid,"fake")
    def test_drift_rejected(self):
        self.delivery();(self.a/"prompt.md").write_text("different card")
        with self.assertRaises(ValueError):m.observe(self.a,self.cid,"reply")
    def test_desktop_cannot_supply_effort(self):
        self.state["effort"]="low";self.pending()
        with self.assertRaises(ValueError):self.delivery()
    def test_colour_model_not_guessed_or_silently_changed(self):
        self.state.update(model="confirmed-id");self.pending()
        with self.assertRaises(ValueError):self.delivery()
        self.state["as_user"]=True;self.pending();a=self.delivery().args[0]
        self.assertIn("--as-user",a);self.assertIn("--model=confirmed-id",a)
    def test_wrong_pending_kind(self):
        self.state["cli"]="subagent";self.pending()
        with self.assertRaises(ValueError):self.delivery()
if __name__=="__main__":unittest.main()
