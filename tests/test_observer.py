"""Replay synthetic input through the actual ucode entrypoints."""
import copy
import json
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIX = ROOT / 'tests/fixtures/home.jsonl'
MOCKS = ROOT / 'tests/mocks'


def invoke(name, *args, data='', mocks=False):
    cmd = [os.getenv('UCODE', 'ucode')]
    if mocks:
        cmd += ['-L', str(MOCKS / '*.uc')]
    if os.getenv('UCLIB'):
        cmd += ['-L', str(Path(os.environ['UCLIB']) / '*.so')]
    cmd += [str(ROOT / 'packages' / name / 'files' / name), *args]
    return subprocess.run(cmd, input=data, text=True, capture_output=True, timeout=10)


def sample():
    return json.loads(FIX.read_text().splitlines()[0])


def change(e, **fields):
    out = copy.deepcopy(e)
    out.update(fields)
    return out


class Observer(unittest.TestCase):
    def replay(self, *events, status=0):
        data = ''.join(json.dumps(e) + '\n' for e in events)
        run = invoke('mesh-controller', data=data)
        self.assertEqual(run.returncode, status, run.stderr)
        return [json.loads(line) for line in run.stdout.splitlines()]

    def test_collection(self):
        r = invoke('mesh-agent', 'hall', mocks=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn('PRIVATE', r.stdout)
        event = json.loads(r.stdout)
        event.update(seq=1000, age_ms=0)
        self.assertEqual(event, sample())
        self.assertEqual(event['data']['bss'][1]['clients'][0]['signal_dbm'], -65)
        self.assertEqual(len(self.replay(event)), 1)

    def test_bad_node(self):
        self.assertEqual(invoke('mesh-agent', '../x', mocks=True).returncode, 2)

    def test_home(self):
        result = self.replay(*map(json.loads, FIX.read_text().splitlines()))
        self.assertEqual(len(result), 8)
        self.assertEqual([x['radios'][1]['busy_pct'] for x in result],
                         [None]*4 + [31.0, 25.0, 45.0, 12.0])
        self.assertIsNone(result[0]['radios'][0]['associated'])
        self.assertEqual(result[0]['radios'][1]['associated'], 1)
        self.assertIsNone(result[0]['links'][0]['speed_mbps'])

    def test_order_and_boot(self):
        a = sample()
        b = change(a, seq=2000)
        c = change(a, seq=2, boot_id='00000000-0000-4000-8000-000000000099')
        rows = self.replay(a, a, b, a, c, b)
        self.assertEqual([x['state'] for x in rows],
                         ['accepted','duplicate','accepted','out-of-order','accepted','retired-boot'])
        self.assertIsNone(rows[4]['radios'][1]['busy_pct'])

    def test_boot_eviction_past_32_reboots(self):
        base = sample()
        events = [change(base, seq=1000, boot_id=f'00000000-0000-4000-8000-{i:012d}') for i in range(36)]
        # Replaying a recent retired boot is still rejected; the 36th boot is accepted.
        events.append(change(base, seq=2000, boot_id=f'00000000-0000-4000-8000-{34:012d}'))
        rows = self.replay(*events)
        self.assertEqual([x['state'] for x in rows[:36]], ['accepted'] * 36)
        self.assertEqual(rows[36]['state'], 'retired-boot')

    def test_survey_boundaries(self):
        a = sample()
        for patch in [dict(active_ms=0, busy_ms=0), dict(active_ms=1001,busy_ms=321),
                      dict(active_ms=2000,busy_ms=1), dict(active_ms=2000,busy_ms=2001),
                      dict(active_ms=1000,busy_ms=310)]:
            b = change(a, seq=2000)
            b['data']['bss'][1]['survey'].update(patch)
            self.assertIsNone(self.replay(a,b)[1]['radios'][1]['busy_pct'])
        b = change(a, seq=2000)
        b['data']['bss'][1]['survey'].update(active_ms=2000,busy_ms=500)
        switched = change(b)
        switched['data']['bss'][1].update(frequency_mhz=5200,channel=40)
        for event in [switched, change(b,age_ms=5001), change(b,seq=32000)]:
            self.assertIsNone(self.replay(a,event)[1]['radios'][1]['busy_pct'])

    def test_invalid_fields_do_not_update_state(self):
        a = sample()
        bad = [change(a,v=2), change(a,seq=-1), change(a,boot_id=''), change(a,age_ms='3'),
               change(a,node_id=None),change(a,credential='PRIVATE'),change(a,data={})]
        for field, value in [('frequency_mhz',5.18),('bssid','bad'),('channel',0)]:
            item = change(a)
            item['data']['bss'][1][field] = value
            bad.append(item)
        self.assertEqual([x['state'] for x in self.replay(*bad,a,status=1)], ['accepted'])

    def test_stream_and_size_limit(self):
        for raw in ['', 'x', 'PRIVATE' * 38000, '{broken}', json.dumps(sample())+'garbage']:
            r = invoke('mesh-controller', data=raw)
            self.assertEqual(r.returncode, 1)
            self.assertNotIn('PRIVATE',r.stderr)
        r = invoke('mesh-controller', data='x'*262145+'\n'+json.dumps(sample()))
        self.assertEqual(r.returncode, 1)
        self.assertEqual(json.loads(r.stdout)['state'], 'accepted')


if __name__ == '__main__':
    unittest.main()
