import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from check_migration import check


class MigrationCheckTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.baseline = dict(volume=str(self.root), volume_uuid='synthetic-volume',
                             links={}, app=str(self.root / 'app'), device_ids=['synthetic-device'])
        for name in ('runtime', 'simulators'):
            target = self.root / name
            target.mkdir()
            entry = self.root / (name + '-link')
            entry.symlink_to(target)
            self.baseline['links'][name] = dict(entry=str(entry), target=str(target))
        resources = Path(self.baseline['app']) / 'Contents/Helpers/OpenMontage Helper.app/Contents/Resources'
        resources.mkdir(parents=True)
        (resources / 'payload-version').write_text('a' * 64)
        executable = self.root / 'runtime' / ('a' * 64) / 'python/bin/python3.12'
        executable.parent.mkdir(parents=True)
        executable.write_text('synthetic executable, never run')
        executable.chmod(0o700)
        self.calls = []

    def run_command(self, args):
        self.calls.append(args)
        if args[0].endswith('diskutil'):
            return plistlib.dumps(dict(MountPoint=str(self.root), VolumeUUID='synthetic-volume', WritableVolume=True))
        return json.dumps(dict(devices={'synthetic': [dict(udid='synthetic-device', isAvailable=True)]})).encode()

    def test_healthy_metadata_and_default_device_discovery(self):
        self.assertTrue(all(item['passed'] for item in check(self.baseline, self.run_command)))
        self.assertEqual(self.calls[-1], ['/usr/bin/xcrun', 'simctl', 'list', 'devices', '--json'])

    def test_wrong_volume_does_not_query_devices(self):
        self.baseline['volume_uuid'] = 'different-disk'
        self.assertFalse(check(self.baseline, self.run_command)[0]['passed'])
        self.assertEqual(len(self.calls), 1)

    def test_broken_link_is_preserved_without_query_or_fallback(self):
        entry = Path(self.baseline['links']['runtime']['entry'])
        entry.unlink()
        absent = self.root / 'absent'
        entry.symlink_to(absent)
        self.assertFalse(all(item['passed'] for item in check(self.baseline, self.run_command)))
        self.assertTrue(entry.is_symlink())
        self.assertFalse(absent.exists())
        self.assertEqual(len(self.calls), 1)

    def test_missing_original_device_is_reported(self):
        self.baseline['device_ids'].append('missing-device')
        result = check(self.baseline, self.run_command)
        self.assertFalse(result[-1]['passed'])
        self.assertIn('缺失 1 个', result[-1]['detail'])


if __name__ == '__main__':
    unittest.main()
