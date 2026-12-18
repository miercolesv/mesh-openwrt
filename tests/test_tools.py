"""Workstation helpers: trace pseudonymization and installer guards."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIX = ROOT / 'tests/fixtures/home.jsonl'
MAC = re.compile(r'[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}')


def tool(name, *args, data=None, ok=True):
    r = subprocess.run([sys.executable, str(ROOT / 'tools' / name), *map(str, args)],
                       input=data, capture_output=True, text=True, timeout=20)
    assert (r.returncode == 0) == ok, r.stderr
    return r.stdout


class Sanitize(unittest.TestCase):
    def test_fixture(self):
        raw = FIX.read_text()
        out = tool('sanitize.py', data=raw)
        originals = {m.lower() for m in MAC.findall(raw)}
        self.assertTrue(originals)
        found = {m.lower() for m in MAC.findall(out)}
        self.assertFalse(originals & found)
        self.assertTrue(all(int(m[:2], 16) & 3 == 2 for m in found))
        for line in raw.splitlines():
            for b in json.loads(line)['data']['bss']:
                if b['ssid']:
                    self.assertNotIn(json.dumps(b['ssid']), out)
        self.assertEqual(len(out.splitlines()), len(raw.splitlines()))
        self.assertIn('"ssid":"ssid-', out)

    def test_stable_with_key_and_secrets_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            key = Path(tmp) / 'key'
            doc = json.dumps(dict(mac='02:00:00:00:01:0C', pair='02:00:00:00:01:0c/02:00:00:00:00:aa',
                                  key='secret-pass', boot_id='00000000-0000-4000-8000-000000000001',
                                  nested=[dict(password='p', ssid='Home')]))
            a = json.loads(tool('sanitize.py', '--key-file', key, data=doc))
            b = json.loads(tool('sanitize.py', '--key-file', key, data=doc))
            self.assertEqual(a, b)
            self.assertEqual(oct(key.stat().st_mode & 0o777), '0o600')
            self.assertEqual(a['pair'].split('/')[0], a['mac'])
            self.assertNotIn('key', a)
            self.assertEqual(a['nested'], [dict(ssid=a['nested'][0]['ssid'])])
            self.assertNotEqual(a['boot_id'], '00000000-0000-4000-8000-000000000001')
            c = json.loads(tool('sanitize.py', data=doc))
            self.assertNotEqual(c['mac'], a['mac'])
            self.assertNotIn('secret-pass', json.dumps(c))

    def test_refuses_text(self):
        tool('sanitize.py', data='{"a":1}\nnot json 02:00:00:00:00:01\n', ok=False)

    def test_btm_telemetry_preserved_and_pii_pseudonymized(self):
        doc = dict(
            code='0123456789abcdef0123456789abcdef',
            token='review-secret-uuid',
            host='192.168.1.25',
            local_check=dict(host='local'),
            hints=['10.0.0.42', 'fe80::1'],
            packages=[dict(name='mesh-agent', version='0.9.0-r1')],
            clients=[dict(mac='aa:bb:cc:dd:ee:ff', name='Alice-Phone', ip='192.168.1.99',
                          hostname='alice.lan', code=6, token=7, age=500)],
            note='peer at 10.20.30.40',
        )
        out = json.loads(tool('sanitize.py', data=json.dumps(doc)))
        self.assertNotIn('code', out)
        self.assertNotIn('token', out)
        self.assertNotEqual(out['host'], '192.168.1.25')
        self.assertEqual(out['local_check']['host'], 'local')
        self.assertNotIn('10.0.0.42', out['hints'])
        self.assertNotIn('fe80::1', out['hints'])
        self.assertEqual(out['packages'][0]['name'], 'mesh-agent')
        cli = out['clients'][0]
        self.assertEqual(cli['code'], 6)
        self.assertEqual(cli['token'], 7)
        self.assertNotEqual(cli['name'], 'Alice-Phone')
        self.assertNotEqual(cli['ip'], '192.168.1.99')
        self.assertNotEqual(cli['hostname'], 'alice.lan')
        self.assertNotIn('10.20.30.40', out['note'])

    def test_install_node_guards(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for pkg in ('mesh-agent', 'mesh-sync', 'luci-app-mesh-ap'):
                (d / f'{pkg}-0.9.0-r1.apk').write_text('dummy')
            env = dict(os.environ, APK_DIR=str(d))
            # Missing SHA256SUMS fails closed by default.
            r = subprocess.run(['sh', str(ROOT / 'tools/install-node.sh'), '192.0.2.2'],
                               env=env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('SHA256SUMS', r.stderr)
            # Shell metacharacters in VERSION are rejected.
            env['VERSION'] = '0.9.0-r1;id'
            r2 = subprocess.run(['sh', str(ROOT / 'tools/install-node.sh'), '--allow-unverified', '192.0.2.2'],
                                env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(r2.returncode, 2)
            self.assertIn('invalid package version', r2.stderr)


if __name__ == '__main__':
    unittest.main()
