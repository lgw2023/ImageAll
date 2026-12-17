#!/usr/bin/env python3
"""On-demand migration check: metadata and default simctl discovery only.

Never boots devices, launches ImageAll, hashes archives, or repairs paths.
The local baseline contains machine-specific identities and stays outside Git.
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess

DEFAULT_BASELINE = Path('/Volumes/SSD1/ImageAll-Backups/StorageMigration/health-baseline.json')


def command(args):
    return subprocess.check_output(args, timeout=30, stderr=subprocess.PIPE)


def check(baseline, run=command):
    results = []

    def record(name, passed, detail):
        results.append(dict(check=name, passed=bool(passed), detail=detail))

    volume = Path(baseline['volume'])
    try:
        info = plistlib.loads(run(['/usr/sbin/diskutil', 'info', '-plist', str(volume)]))
        valid = (info.get('MountPoint') == str(volume)
                 and info.get('VolumeUUID') == baseline['volume_uuid']
                 and info.get('WritableVolume') is True)
        record('volume', valid, '挂载位置、卷 UUID 和可写状态匹配' if valid else '磁盘未挂载、身份不匹配或只读；停止后续设备查询')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        record('volume', False, f'无法确认磁盘，请连接原 SSD1 后重试：{type(error).__name__}')
        valid = False
    if not valid:
        return results

    for name, paths in baseline['links'].items():
        entry, target = Path(paths['entry']), Path(paths['target'])
        try:
            valid = (entry.is_symlink() and entry.resolve(strict=True) == target
                     and target.is_dir() and target.stat().st_dev == volume.stat().st_dev
                     and os.access(target, os.R_OK | os.W_OK | os.X_OK))
            record(name + '_link', valid, '链接、目标和访问权限正常' if valid else '链接或目标异常；请检查挂载及权限，不要创建替代目录')
        except (OSError, RuntimeError) as error:
            record(name + '_link', False, f'无法访问迁移目录：{type(error).__name__}')
    # Querying CoreSimulator against a broken default entry could initialize an
    # empty device set. Do not contact the service until both paths are sound.
    if not all(item['passed'] for item in results):
        return results

    try:
        helper = Path(baseline['app']) / 'Contents/Helpers/OpenMontage Helper.app/Contents/Resources'
        version = (helper / 'payload-version').read_text().strip()
        if not re.fullmatch(r'[a-f0-9]{64}', version):
            raise ValueError('invalid payload version')
        runtime = Path(baseline['links']['runtime']['target'])
        executable = runtime / version / 'python/bin/python3.12'
        valid = (executable.resolve(strict=True).is_relative_to(runtime)
                 and executable.is_file() and os.access(executable, os.X_OK))
        record('runtime_version', valid, '当前 Xcode App 对应运行时已安装且可执行；未执行或全量校验' if valid else '当前构建对应的运行时缺失或不可执行')
    except (OSError, ValueError, RuntimeError) as error:
        record('runtime_version', False, f'无法确认当前构建的运行时：{type(error).__name__}')

    try:
        data = json.loads(run(['/usr/bin/xcrun', 'simctl', 'list', 'devices', '--json']))
        devices = {device['udid']: device for group in data['devices'].values() for device in group}
        expected = set(baseline['device_ids'])
        missing = expected - devices.keys()
        unavailable = {key for key in expected & devices.keys() if not devices[key].get('isAvailable', False)}
        record('simulators', not missing and not unavailable,
               f'原设备 {len(expected)} 个；缺失 {len(missing)} 个，不可用 {len(unavailable)} 个；未启动或关闭设备')
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        record('simulators', False, f'默认设备集查询失败，请检查 Xcode 和 CoreSimulator 磁盘权限：{type(error).__name__}')
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', type=Path, default=DEFAULT_BASELINE)
    args = parser.parse_args()
    try:
        results = check(json.loads(args.baseline.read_text()))
    except (OSError, ValueError, KeyError, TypeError) as error:
        results = [dict(check='baseline', passed=False,
                        detail=f'无法读取本机迁移基线，请连接 SSD1 并检查基线文件：{type(error).__name__}')]
    passed = all(item['passed'] for item in results)
    print(json.dumps(dict(passed=passed, checks=results), ensure_ascii=False, indent=2))
    return 0 if passed else 1


if __name__ == '__main__':
    raise SystemExit(main())
