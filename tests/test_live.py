"""Exercise the streaming pipeline with temporary paths and a scripted SSH peer."""
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest

from test_observer import FIX, MOCKS, ROOT, invoke

AGENT = ROOT / 'packages/mesh-agent/files/mesh-agent'
WORKER = ROOT / 'packages/mesh-controller/files/mesh-controller'
UI = ROOT / 'packages/luci-app-mesh/files'


def command(path, *args):
    cmd = [os.getenv('UCODE', 'ucode'), '-L', str(MOCKS / '*.uc')]
    if os.getenv('UCLIB'):
        cmd += ['-L', str(Path(os.environ['UCLIB']) / '*.so')]
    return [*cmd, str(path), *args]


def frame(event):
    line = json.dumps(event).encode()
    return line + b' ' * (4095 - len(line) % 4096) + b'\n'


def wait_for(predicate, proc):
    end = time.monotonic() + 5
    while time.monotonic() < end:
        if proc.poll() is not None:
            raise AssertionError(proc.stderr.read())
        if predicate():
            return
        time.sleep(.025)
    raise AssertionError('timed out waiting for worker')


class Live(unittest.TestCase):
    def test_bad_arguments(self):
        for args in [('watch', '../a', 'local'), ('watch', 'abc', 'host;echo')]:
            self.assertEqual(invoke('mesh-controller', *args).returncode, 2)

    def test_stream(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / 'agent'
            script.write_text(AGENT.read_text().replace('sleep(5000)', 'sleep(100)'))
            with subprocess.Popen(command(script, 'hall', 'stream'),
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    import select
                    records = []
                    for _ in range(2):
                        self.assertTrue(select.select([p.stdout], [], [], 3)[0])
                        block = p.stdout.read(4096)
                        self.assertEqual(len(block), 4096, p.stderr.read() if not block else '')
                        records.append(json.loads(block))
                    self.assertGreater(records[1]['seq'], records[0]['seq'])
                finally:
                    p.terminate()

    def test_reconnect(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            script, peer, cache = d / 'worker', d / 'peer', d / 'hall.json'
            script.write_text(WORKER.read_text().replace('/var/run/meshmon', tmp)
                              .replace('/usr/bin/dbclient', str(peer)))
            events = list(map(json.loads, FIX.read_text().splitlines()))
            (d / 'one').write_bytes(frame(events[1]) + frame(events[0]) + frame(events[4]))
            (d / 'two').write_bytes(frame(events[4]) + frame(dict(events[4], seq=11000)))
            peer.write_text("""#!/bin/sh
echo "$@" >> log
if [ -f once ]; then
    cat two
    sleep 10
else
    touch once
    cat one
fi
""")
            peer.chmod(0o700)
            cmd = command(script, 'watch', 'hall', 'ap.lan')
            # Only the agent needs mock fs. The worker uses real files and pipes.
            del cmd[1:3]
            with subprocess.Popen(cmd, cwd=d, stderr=subprocess.PIPE, start_new_session=True) as p:
                try:
                    wait_for(lambda: cache.exists() and len(json.loads(cache.read_text())['history']) == 2, p)
                    s = json.loads(cache.read_text())
                    self.assertEqual(s['radios'][1]['busy_pct'], 31)
                    self.assertNotIn('Lab A', cache.read_text())
                    wait_for(lambda: len(json.loads(cache.read_text())['history']) == 1, p)
                    self.assertIsNone(json.loads(cache.read_text())['radios'][1]['busy_pct'])
                    self.assertEqual((d / 'log').read_text().count('root@ap.lan /usr/bin/mesh-agent hall stream'), 2)
                    self.assertFalse((d / 'flint.json').exists())
                finally:
                    if p.poll() is None:
                        os.killpg(p.pid, signal.SIGTERM)
            self.check_rpc(d, s)

    def check_rpc(self, d, sample):
        rpc = d / 'rpc'
        code = (UI / 'meshmon').read_text().replace('/var/run/meshmon', str(d))
        rpc.write_text(code.replace('return { meshmon:', 'let api = { meshmon:') +
                       '\nprint(sprintf("%J", api.meshmon.status.call({})));')
        (d / 'uci.uc').write_text("""return { cursor: () => ({
            foreach: (file, kind, cb) => cb({'.name':'hall',host:'ap.lan',port:'wan'})
        }) };""")
        cmd = command(rpc)
        cmd[2] = str(d / '*.uc')
        for age, expected in [(0, 'partial'), (30, 'stale'), (None, 'waiting')]:
            cache = d / 'hall.json'
            if age is None:
                cache.unlink()
            else:
                cache.write_text(json.dumps(dict(sample, seen=sample['seen']-age)))
            status = json.loads(subprocess.check_output(cmd))['nodes'][0]
            self.assertEqual(status['state'], expected)
            self.assertNotIn('host', status)
            self.assertEqual('clients' in status, age == 0)

    def test_radio_groups_and_rates(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            script = d / 'worker'
            # Run a single session using the same validation, reducer and publisher.
            code = WORKER.read_text().replace('/var/run/meshmon', tmp)
            script.write_text(code.split("let command = '/usr/bin/mesh-agent")[0]
                              + 'consume(fs.stdin);\n')
            events = list(map(json.loads, FIX.read_text().splitlines()))[::4]
            for e in events:
                radios = e['data']['bss']
                base = radios[1]
                station = base['clients'][0]
                station.update(signal_dbm=-75, rx_kbps=120090000)
                radios.append(dict(base, dev='phy1-ap1', bssid='02:00:00:00:00:cc',
                                   clients=[dict(station, signal_dbm=-74, rx_kbps=None)]))
                radios.append(dict(base, dev='phy2-ap0', phy='phy2',
                                   bssid='02:00:00:00:00:dd', clients=[]))
            cmd = command(script, 'watch', 'hall', 'local')
            del cmd[1:3]
            subprocess.run(cmd, input=b''.join(map(frame, events)), check=True, timeout=3)
            cache = json.loads((d / 'hall.json').read_text())
            self.assertEqual(len(cache['radios']), 3)
            radio = cache['radios'][1]
            self.assertEqual(radio['devices'], ['phy1-ap0', 'phy1-ap1'])
            self.assertEqual(radio['associated'], 2)
            self.assertEqual(radio['busy_pct'], 31)
            self.assertEqual(cache['weak'], 1)
            self.assertEqual(cache['clients'][0]['tx_kbps'], 720600)
            self.assertEqual(cache['clients'][0]['rx_kbps'], 1200900)
            self.assertIsNone(cache['clients'][1]['rx_kbps'])

    def test_sync_reasons(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / 'reasons'
            source = (UI / 'meshmon').read_text().split('function uplink(')[0]
            script.write_text(source + "print(sprintf('%J', reasons(json(ARGV[0]))));")
            given = [dict(section='wifinet3', why='radio-down'), dict(section='bad name', why='x'),
                     dict(section='wifinet2', why='Upper'), 'text', dict(section=5, why='radio-down')]
            out = json.loads(subprocess.check_output(command(script, json.dumps(given))))
            self.assertEqual(out, [dict(section='wifinet3', why='radio-down')])
            self.assertIsNone(json.loads(subprocess.check_output(command(script, '"x"'))))

    def test_backhaul(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            script = d / 'rpc'
            source = (UI / 'meshmon').read_text().split('function status()')[0]
            script.write_text(source + """
let n = json(ARGV[0]);
uplink(n, {min_mbps:ARGV[1]});
print(sprintf('%J', n));
""")
            def status(speed, port='wan', minimum='1000', other=False):
                n = dict(parent='flint', port=port, board='cudy,m3000-v2-yt8821-ubootmod',
                         links=[dict(dev='eth0', carrier=True, speed_mbps=speed),
                                dict(dev='eth1', carrier=other, speed_mbps=1000 if other else None)])
                return json.loads(subprocess.check_output(command(script, json.dumps(n), minimum)))
            slow = status(100)
            self.assertTrue(slow['inferred'])
            self.assertEqual(slow['port'], 'eth0')
            self.assertEqual(slow['uplink'], 'slow')
            self.assertEqual(status(2500)['uplink'], 'ok')
            self.assertEqual(status(1000)['uplink'], 'ok')
            self.assertEqual(status(1000, minimum='2500')['uplink'], 'slow')
            self.assertEqual(status(None)['uplink'], 'unknown')
            self.assertEqual(status(100, other=True)['uplink'], 'unmapped')
            self.assertEqual(status(2500, port='eth1')['uplink'], 'down')

    def test_point_release_rates_and_dhcp_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            script = d / 'worker'
            code = WORKER.read_text().replace('/var/run/meshmon', tmp)
            script.write_text(code.split("let command = '/usr/bin/mesh-agent")[0] + 'consume(fs.stdin);\n')
            events = list(map(json.loads, FIX.read_text().splitlines()))[::4]
            for e in events:
                e['data']['release'] = '25.12.7'
            cmd = command(script, 'watch', 'hall', 'local')
            del cmd[1:3]
            subprocess.run(cmd, input=b''.join(map(frame, events)), check=True, timeout=3)
            cache = json.loads((d / 'hall.json').read_text())
            self.assertEqual(cache['clients'][0]['tx_kbps'], 720600)
            leases = d / 'dhcp.leases'
            leases.write_text(f"1700000000 {cache['clients'][0]['mac']} 192.168.1.50 pixel-phone *\n")
            rpc_script = d / 'rpc'
            (d / 'uci.uc').write_text(f"""return {{ cursor: () => ({{
                foreach: function(file, kind, cb) {{
                    if (kind == 'node') cb({{ '.name':'hall', host:'local', label:'Hall' }});
                    if (kind == 'client') cb({{ mac:'{cache['clients'][0]['mac']}', steer:'0', prefer:'hall' }});
                }}
            }}) }};""")
            rpc_script.write_text((UI / 'meshmon').read_text()
                                  .replace('/var/run/meshmon/', str(d) + '/')
                                  .replace('/tmp/dhcp.leases', str(leases))
                                  .replace('return { meshmon:', 'let api = { meshmon:') +
                                  "\nprint(sprintf('%J', api.meshmon.status.call()));")
            args = command(rpc_script)
            args[2] = str(d / '*.uc')
            out = json.loads(subprocess.check_output(args))
            cli = out['nodes'][0]['clients'][0]
            self.assertEqual((cli['name'], cli['ip'], cli['steer'], cli['prefer']),
                             ('pixel-phone', '192.168.1.50', False, 'hall'))
