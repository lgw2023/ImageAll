#!/usr/bin/env python3
"""Check actual helper storage errors through Launch Services using synthetic fixtures.

Does not unmount a disk, touch the installed runtime or launch a production App host.
"""
import argparse
import json
from pathlib import Path
import subprocess
import time
from urllib.parse import quote, urlencode
import uuid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', required=True, type=Path)
    parser.add_argument('--evidence', required=True, type=Path)
    args = parser.parse_args()
    helper = args.app.resolve() / 'Contents/Helpers/OpenMontage Helper.app'
    resources = helper / 'Contents/Resources'
    version = (resources / 'payload-version').read_text().strip()
    integrity = json.loads((resources / 'runtime-integrity.json').read_text())
    gate = args.evidence / ('storage-errors-' + uuid.uuid4().hex)
    gate.mkdir(parents=True)
    results = []

    def launch(name, runtime, expected):
        task = gate / (name + '-task')
        task.mkdir()
        token = str(uuid.uuid4())
        request = dict(token=token, runtime=str(runtime), localOnly='true', servicesEnabled='false')
        (task / 'launcher-request.json').write_text(json.dumps(request))
        url = 'imageall-openmontage://start?' + urlencode(dict(taskRoot=str(task), runtime=str(runtime), token=token), quote_via=quote)
        subprocess.run(['/usr/bin/open', '-a', str(helper), url], check=True, timeout=30)
        deadline = time.monotonic() + 30
        report = task / 'launcher-result.json'
        while not report.exists() and time.monotonic() < deadline:
            time.sleep(.1)
        result = json.loads(report.read_text())
        assert result['token'] == token and result['success'] is False, result
        assert expected in result['message'], result
        assert not (task / 'executor').exists(), 'Failure must not start a worker'
        results.append(dict(case=name, passed=True, message=result['message']))

    missing = gate / 'absent-volume/runtime'
    link = gate / 'runtime-link'
    link.symlink_to(missing)
    launch('missing-volume', link, '磁盘未连接')
    assert link.is_symlink() and not missing.exists()

    denied = gate / 'denied'
    denied.mkdir()
    denied_link = gate / 'denied-link'
    denied_link.symlink_to(denied)
    denied.chmod(0)
    try:
        launch('permission', denied_link, '权限')
    finally:
        denied.chmod(0o700)
    assert denied_link.is_symlink() and not list(denied.iterdir())

    damaged = gate / 'damaged-runtime'
    for relative in integrity:
        path = Path(relative)
        assert not path.is_absolute() and '..' not in path.parts
        file = damaged / version / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(b'synthetic damaged payload')
    launch('integrity', damaged, '校验失败')
    (gate / 'acceptance.json').write_text(json.dumps(dict(passed=True, checks=results), ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(dict(passed=True, evidence=str(gate), checks=results), ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
