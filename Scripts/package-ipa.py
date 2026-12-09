"""Package an unsigned device .app without using signing identities or profiles."""
from pathlib import Path
import hashlib, json, plistlib, struct, subprocess, zipfile

root = Path(__file__).resolve().parent.parent
app = root / 'Build/Device/Build/Products/Release-iphoneos/DVProbe.app'
info = plistlib.loads((app/'Info.plist').read_bytes())
binary = app / info['CFBundleExecutable']
magic, cpu = struct.unpack('<II', binary.read_bytes()[:8])
assert magic == 0xFEEDFACF and cpu == 0x0100000C, 'Expected arm64 Mach-O device binary'
assert info['CFBundleIdentifier'] == 'org.fengh7097.DVProbe'
assert info['CFBundleSupportedPlatforms'] == ['iPhoneOS']
assert not (app/'embedded.mobileprovision').exists(), 'Unexpected provisioning profile'
assert not (app/'_CodeSignature').exists(), 'Unexpected code signature directory'
signed = subprocess.run(['codesign','--verify',str(app)], capture_output=True)
assert signed.returncode != 0, 'Expected an unsigned application'
out = root/'Artifacts/DVProbe-unsigned.ipa'
with zipfile.ZipFile(out,'w',zipfile.ZIP_DEFLATED,compresslevel=6) as archive:
    for file in sorted(app.rglob('*')):
        if file.is_file(): archive.write(file,Path('Payload/DVProbe.app')/file.relative_to(app))
meta = {
    'commit': subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),
    'bundle_id':info['CFBundleIdentifier'],'minimum_ios':info['MinimumOSVersion'],
    'version':info['CFBundleShortVersionString'],'build':info['CFBundleVersion'],
    'platform':'iPhoneOS','architecture':'arm64','signed':False,
    'ipa_size':out.stat().st_size,'sha256':hashlib.sha256(out.read_bytes()).hexdigest(),
    'device_dolby_validation':'未验证；用户签名安装后在 iPhone 自行验收',
}
(root/'Artifacts/build-metadata.json').write_text(json.dumps(meta,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(meta,ensure_ascii=False,indent=2))
