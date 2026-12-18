"""The per-node LuCI backend: choosing sections, pairing, steering, surveys."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / 'packages/luci-app-mesh-ap/files/meshnode'
UC = [os.getenv('UCODE', 'ucode')]
if os.getenv('UCLIB'):
    UC += ['-L', os.environ['UCLIB'] + '/*.so']

WIRELESS = """config wifi-device 'radio0'
 option band '2g'
config wifi-device 'radio1'
 option band '5g'
config wifi-iface 'wifinet2'
 option device 'radio0'
 option mode 'ap'
 option ssid 'Home'
 option encryption 'psk2'
 option key 'secret-key'
config wifi-iface 'wifinet3'
 option device 'radio1'
 option mode 'ap'
 option ssid 'Home'
 option encryption 'sae-mixed'
 option key 'secret-key'
config wifi-iface 'wifinet4'
 option device 'radio0'
 option mode 'ap'
 option ssid 'Recovery'
 option hidden '1'
 option encryption 'psk2'
 option key 'recovery-key'
config wifi-iface 'guest'
 option device 'radio0'
 option mode 'ap'
 option ssid 'Guest'
 option encryption 'none'
"""


def has_uci():
    return subprocess.run(UC + ['-e', 'require("uci");'], capture_output=True).returncode == 0


@unittest.skipUnless(has_uci(), 'requires OpenWrt ucode-mod-uci')
class Node(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        d = self.d = Path(tmp.name)
        for sub in ('delta', 'data', 'run', 'radio', 'bin'):
            (d / sub).mkdir()
        (d / 'wireless').write_text(WIRELESS)
        stub = lambda name, body: ((d / 'bin' / name).write_text('#!/bin/sh\n' + body), (d / 'bin' / name).chmod(0o700))
        stub('mesh-sync', f'echo "$@" >> {d}/calls\n'
                          'case "$1" in pair) echo "One-time code: 0123456789abcdef0123456789abcdef"; sleep 30 ;;\n'
                          ' steering) [ "$2" = active ] && { echo "802.11k/v are off on wifinet2." >&2; exit 1; }; echo "Shadow mode." ;; esac\n')
        stub('mesh-radio', f'case "$1" in list) echo "phy1-ap0     phy1 5180 MHz width 80 centre 5210" ;;\n'
                           f' survey) echo "$@" >> {d}/calls ;; esac\n')
        stub('mesh-diag', 'echo \'{"sync":{"targets":[{"section":"wifinet3","problem":"radio-down"},'
                          '{"section":"wifinet2","problem":null}]},"radios":[],"services":{"usteer":{"running":1}},"warnings":[]}\'\n')
        stub('initd', f'echo "init $@" >> {d}/calls\n')
        code = (SRC.read_text().replace('/var/run/mesh-sync/', f'{d}/run/')
                .replace('/var/run/mesh-radio/', f'{d}/radio/')
                .replace('/etc/mesh-sync/', f'{d}/data/')
                .replace("'/etc/config/meshsync'", f"'{d}/meshsync'")
                .replace('/usr/bin/mesh-sync', f'{d}/bin/mesh-sync')
                .replace('/usr/sbin/mesh-radio', f'{d}/bin/mesh-radio')
                .replace('/usr/sbin/mesh-diag', f'{d}/bin/mesh-diag')
                .replace('/etc/init.d/meshsync', f'{d}/bin/initd')
                .replace('/etc/dropbear/authorized_keys', f'{d}/authorized_keys')
                .replace('uci.cursor()', f"uci.cursor('{d}', '{d}/delta')")
                .replace('return { meshnode:', 'let api = { meshnode:'))
        (d / 'rpc.uc').write_text(code + '\nprint(sprintf("%J", api.meshnode[ARGV[0]].call({args:json(ARGV[1])})));')

    def rpc(self, method, **args):
        out = subprocess.check_output(UC + [self.d / 'rpc.uc', method, json.dumps(args)], text=True)
        self.assertNotIn('secret-key', out)
        self.assertNotIn('recovery-key', out)
        return json.loads(out)

    def test_choose_sections(self):
        s = self.rpc('status')
        self.assertIsNone(s['node']['id'])
        rows = {x['section']: x for x in s['sections']}
        self.assertIsNone(rows['wifinet2']['problem'])
        self.assertIn('hidden', rows['wifinet4']['problem'])
        self.assertIn('WPA', rows['guest']['problem'])
        self.assertEqual(rows['wifinet3']['band'], '5g')
        self.assertEqual(self.rpc('configure', id='bad id', targets=['wifinet2'])['error'], 'invalid-id')
        self.assertEqual(self.rpc('configure', id='hall', targets=[])['error'], 'choose-targets')
        self.assertEqual(self.rpc('configure', id='hall', targets=['wifinet4'])['error'], 'target-not-eligible')
        self.assertEqual(self.rpc('configure', id='hall', targets=['nope'])['error'], 'invalid-target')
        self.assertEqual(self.rpc('configure', id='hall', targets=['wifinet2', 'wifinet3'])['state'], 'saved')
        conf = (self.d / 'meshsync').read_text()
        self.assertIn("option id 'hall'", conf)
        self.assertIn("list target 'wifinet2'", conf)
        self.assertIn('init restart', (self.d / 'calls').read_text())
        s = self.rpc('status')
        rows = {x['section']: x for x in s['sections']}
        self.assertEqual((rows['wifinet2']['state'], rows['wifinet3']['state']), ('serving', 'radio-down'))
        self.assertEqual(s['interfaces'], [dict(dev='phy1-ap0', frequency_mhz=5180, width=80)])

    def test_locked_after_enrollment_and_pending(self):
        self.rpc('configure', id='hall', targets=['wifinet2'])
        agent = self.d / 'data/agent.json'
        agent.write_text(json.dumps(dict(epoch='e', revision=1)))
        self.assertEqual(self.rpc('configure', id='attic', targets=['wifinet2'])['error'], 'id-locked-after-enrollment')
        self.assertEqual(self.rpc('configure', id='hall', targets=['wifinet3'])['state'], 'saved')
        agent.write_text(json.dumps(dict(epoch='e', revision=1, pending=dict(revision=2))))
        self.assertEqual(self.rpc('configure', id='hall', targets=['wifinet2'])['error'], 'change-pending')

    def test_pairing(self):
        self.assertEqual(self.rpc('pair', action='start')['error'], 'configure-first')
        self.rpc('configure', id='hall', targets=['wifinet2'])
        self.assertEqual(self.rpc('pair', action='start')['state'], 'started')
        for _ in range(50):
            p = self.rpc('status')['pair']
            if p['code']:
                break
            time.sleep(0.1)
        self.assertEqual(p['code'], '0123456789abcdef0123456789abcdef')
        self.assertTrue(p['running'])
        self.assertEqual(self.rpc('pair', action='start')['error'], 'already-pairing')
        self.rpc('pair', action='cancel')
        for _ in range(50):
            p = self.rpc('status')['pair']
            if not p['running']:
                break
            time.sleep(0.1)
        self.assertFalse(p['running'])
        self.assertIsNone(p['code'])

    def test_steering_and_survey(self):
        r = self.rpc('steering', mode='active')
        self.assertEqual(r['error'], 'steering-refused')
        self.assertIn('802.11k/v are off', r['message'])
        self.assertEqual(self.rpc('steering', mode='shadow')['state'], 'shadow')
        self.assertEqual(self.rpc('steering', mode='rm -rf')['error'], 'invalid-mode')
        self.assertEqual(self.rpc('survey', dev='phy9-ap0')['error'], 'invalid-interface')
        self.assertEqual(self.rpc('survey', dev='phy1-ap0;id')['error'], 'invalid-interface')
        self.assertEqual(self.rpc('survey', dev='phy1-ap0')['state'], 'started')
        for _ in range(50):
            if 'survey phy1-ap0 --yes' in (self.d / 'calls').read_text():
                break
            time.sleep(0.1)
        self.assertIn('survey phy1-ap0 --yes', (self.d / 'calls').read_text())

    def test_leave(self):
        self.rpc('configure', id='hall', targets=['wifinet2'])
        keys = self.d / 'authorized_keys'
        keys.write_text('ssh-ed25519 AAAAadmin me@laptop\n'
                        'command="/usr/bin/mesh-agent hall stream",no-port-forwarding,no-pty ssh-ed25519 AAAAmon\n'
                        'command="/usr/bin/mesh-sync receive",no-port-forwarding,no-pty ssh-ed25519 AAAAsync\n')
        (self.d / 'data/agent.json').write_text(json.dumps(dict(epoch='e', revision=3)))
        self.assertEqual(self.rpc('leave'), dict(state='left', keys_removed=2))
        self.assertEqual(keys.read_text().strip(), 'ssh-ed25519 AAAAadmin me@laptop')
        self.assertEqual(oct(keys.stat().st_mode & 0o777), '0o600')
        self.assertFalse((self.d / 'data/agent.json').exists())
        s = self.rpc('status')
        self.assertEqual((s['node']['id'], s['sync']['enrolled']), ('hall', False))
        # Paired keys without agent.json still report paired=True so Leave mesh works.
        keys.write_text('command="/usr/bin/mesh-sync receive",no-pty ssh-ed25519 AAAAsync\n')
        self.assertTrue(self.rpc('status')['sync']['paired'])
        self.assertEqual(self.rpc('leave'), dict(state='left', keys_removed=1))
        self.assertFalse(self.rpc('status')['sync']['paired'])
        # Survey error in survey.log is surfaced when no survey is running.
        (self.d / 'radio/survey.log').write_text('scan refused: Device or resource busy\n')
        self.assertEqual(self.rpc('status')['survey_error'], 'scan refused: Device or resource busy')
        (self.d / 'data/agent.json').write_text(json.dumps(dict(epoch='e', revision=3, pending=dict(revision=4))))
        self.assertEqual(self.rpc('leave')['error'], 'change-pending')

    def test_controller_cannot_pair(self):
        (self.d / 'meshsync').write_text("config sync 'local'\n option id 'flint'\n option controller '1'\n list target 'wifinet2'\n")
        self.assertEqual(self.rpc('pair', action='start')['error'], 'controller-cannot-pair')
        self.assertTrue(self.rpc('status')['node']['controller'])


if __name__ == '__main__':
    unittest.main()
