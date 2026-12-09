from pathlib import Path
import json, subprocess, time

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
launch=run('launch',device['udid'],'org.fengh7097.DVProbe')
time.sleep(4)
processes=run('spawn',device['udid'],'launchctl','list')
assert 'org.fengh7097.DVProbe' in processes,'App exited before smoke check'
run('io',device['udid'],'screenshot',str(root/'Artifacts/simulator-smoke.png'))
result={'simulator':device['name'],'launch':launch,'alive_after_seconds':4,
        'checks':'安装、启动、进程存活；不登录账号、不冒充真机硬解或杜比验证'}
(root/'Artifacts/simulator-smoke.json').write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(result,ensure_ascii=False,indent=2))
