from pathlib import Path
import json, re, subprocess, time

root=Path(__file__).resolve().parent.parent
def run(*args):
    return subprocess.check_output(['xcrun','simctl',*args],text=True).strip()
devices=json.loads(run('list','devices','available','--json'))['devices']
options=[d for runtime,items in devices.items() if 'iOS' in runtime for d in items
         if 'iPhone' in d['name'] and d['isAvailable']]
assert options,'No available iPhone simulator runtime'
device=options[0]
if device['state']!='Booted': run('boot',device['udid'])
run('bootstatus',device['udid'],'-b')
app=root/'Build/Simulator/Build/Products/Debug-iphonesimulator/DVProbe.app'
run('install',device['udid'],str(app))
container=Path(run('get_app_container',device['udid'],'org.fengh7097.DVProbe','data'))
report=container/'Documents/dvprobe-runtime-check.json'
report.unlink(missing_ok=True)
probe_report=container/'Documents/dvprobe-probe-check.json'
probe_report.unlink(missing_ok=True)
log_report=container/'Documents/dvprobe-log-check.json'
log_report.unlink(missing_ok=True)
launch=run('launch',device['udid'],'org.fengh7097.DVProbe','--keychain-smoke-check','--probe-smoke-check','--session-log-smoke-check')
match=re.search(r': (\d+)$',launch)
assert match,'Launch did not return a process ID'
pid=int(match.group(1))
time.sleep(4)
processes=run('spawn',device['udid'],'launchctl','list')
alive=any(len(parts)==3 and parts[0]==str(pid) and 'org.fengh7097.DVProbe' in parts[2]
          for line in processes.splitlines() if (parts:=line.split(None,2)))
assert alive,'Launched app process exited before smoke check'
for _ in range(20):
    if report.exists():break
    time.sleep(1)
assert report.exists(),'App did not return its Keychain runtime check'
runtime=json.loads(report.read_text())
(root/'Artifacts/simulator-keychain.json').write_text(json.dumps(runtime,ensure_ascii=False,indent=2),encoding='utf-8')
assert runtime.get('keychain')=='passed',f'Keychain runtime check failed: {runtime}'
assert probe_report.exists(),'Native probe support did not return its runtime check'
probe_runtime=json.loads(probe_report.read_text())
(root/'Artifacts/simulator-probe.json').write_text(json.dumps(probe_runtime,ensure_ascii=False,indent=2),encoding='utf-8')
assert probe_runtime.get('probe_support')=='passed',f'Probe support runtime check failed: {probe_runtime}'
assert log_report.exists(),'Playback log did not return its runtime check'
log_runtime=json.loads(log_report.read_text())
(root/'Artifacts/simulator-session-log.json').write_text(json.dumps(log_runtime,ensure_ascii=False,indent=2),encoding='utf-8')
assert log_runtime.get('session_log')=='passed',f'Playback log runtime check failed: {log_runtime}'
run('io',device['udid'],'screenshot',str(root/'Artifacts/simulator-smoke.png'))
result={'simulator':device['name'],'launch':launch,'pid':pid,'alive_after_seconds':4,
        'keychain':runtime['keychain'],
        'probe_support':probe_runtime['probe_support'],
        'session_log':log_runtime['session_log'],
        'checks':'安装、启动、同一进程存活、Keychain 写读更新删除；不登录账号、不冒充真机硬解或杜比验证'}
(root/'Artifacts/simulator-smoke.json').write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(result,ensure_ascii=False,indent=2))
