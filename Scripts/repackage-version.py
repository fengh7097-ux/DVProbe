"""Correct version metadata in an unsigned IPA; preserve every other entry byte-for-byte."""
import argparse, hashlib, json, plistlib, zipfile
from copy import copy
from pathlib import Path

parser=argparse.ArgumentParser()
parser.add_argument('source',type=Path)
parser.add_argument('destination',type=Path)
parser.add_argument('--version',required=True)
parser.add_argument('--build',required=True)
args=parser.parse_args()
assert args.source.resolve()!=args.destination.resolve(),'Use a distinct output file'
assert not args.destination.exists(),'Refusing to overwrite an existing output'
base='Payload/DVProbe.app/'
info_path=base+'Info.plist'
with zipfile.ZipFile(args.source) as old:
    assert old.testzip() is None
    names=old.namelist()
    assert all(n.startswith(base) and '..' not in Path(n).parts for n in names)
    assert not any('_CodeSignature' in n or n.endswith('embedded.mobileprovision') for n in names),'Unsigned inputs only'
    original=plistlib.loads(old.read(info_path))
    assert original['CFBundleIdentifier']=='org.fengh7097.DVProbe'
    updated={**original,'CFBundleShortVersionString':args.version,'CFBundleVersion':args.build}
    args.destination.parent.mkdir(parents=True,exist_ok=True)
    with zipfile.ZipFile(args.destination,'w') as new:
        for entry in old.infolist():
            data=plistlib.dumps(updated,fmt=plistlib.FMT_BINARY,sort_keys=False) if entry.filename==info_path else old.read(entry.filename)
            new.writestr(copy(entry),data)
    with zipfile.ZipFile(args.destination) as new:
        assert new.testzip() is None and new.namelist()==names
        assert plistlib.loads(new.read(info_path))==updated
        assert all(old.read(n)==new.read(n) for n in names if n!=info_path)
        executable=new.read(base+original['CFBundleExecutable'])
        print(json.dumps({'version':args.version,'build':args.build,
            'compiled_ipa_sha256':hashlib.sha256(args.source.read_bytes()).hexdigest(),
            'sha256':hashlib.sha256(args.destination.read_bytes()).hexdigest(),
            'executable_sha256':hashlib.sha256(executable).hexdigest(),
            'all_non_plist_entries_identical':True,'ipa_size':args.destination.stat().st_size},indent=2))
