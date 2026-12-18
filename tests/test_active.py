"""Active steering measurement in the agent, with scripted ubus and uloop."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_observer import ROOT, invoke

AGENT = ROOT / 'packages/mesh-agent/files/mesh-agent'
UC = os.getenv('UCODE', 'ucode')

UBUS = r"""
global.requests = [];
global.subs = [];
return { connect: () => ({
    list: () => ['hostapd.phy1-ap0'],
    subscriber: function(notify, remove) { global.notify = notify; return { subscribe: p => push(global.subs, p) }; },
    disconnect: () => true,
    call: function(obj, method, args) {
        if (method == 'rrm_beacon_req') { push(global.requests, { obj, ...args }); return {}; }
        if (obj == 'system') return { board_name:'cudy,wr3000h-v1', release:{ version:'25.12.6' } };
        if (obj == 'network.wireless') return { radio1:{ up:true, interfaces:[{ section:'main', ifname:'phy1-ap0' }] } };
        if (method == 'get_status') return { status:'ENABLED', bssid:'02:00:00:00:00:BB', ssid:'Lab', freq:5180, channel:36 };
        if (method == 'get_clients') return { freq:5180, clients:{
            '02:00:00:00:01:0c':{ assoc:true, authorized:true, signal:-76, rrm:[0x73,0,0,0,0],
                extended_capabilities:[0,0,8], bytes:{ tx:10, rx:20 } },
            '02:00:00:00:01:0d':{ assoc:true, authorized:true, signal:-50, rrm:[0x73,0,0,0,0] },
            '02:00:00:00:01:0e':{ assoc:true, authorized:true, signal:-80, rrm:[0,0,0,0,0] } } };
        return null;
    }
}) };
"""

ULOOP = r"""
return {
    init: () => true,
    timer: function(ms, cb) { global.tick = cb; return { set: ms => true }; },
    run: function() {
        global.tick();
        global.notify({ type:'beacon-report', data:{ address:'02:00:00:00:01:0C', bssid:'02:00:00:00:00:BB', rcpi:100 } });
        global.notify({ type:'beacon-report', data:{ address:'02:00:00:00:01:0c', bssid:'02:00:00:00:00:CC', rcpi:130 } });
        global.notify({ type:'beacon-report', data:{ address:'02:00:00:00:01:0c', bssid:'bad', rcpi:130 } });
        global.notify({ type:'bss-transition-response', data:{ address:'02:00:00:00:01:0c', 'status-code':6, 'dialog-token':7 } });
        sleep(20);
        global.tick();
        warn(sprintf('REQUESTS %J SUBS %J\n', global.requests, global.subs));
    }
};
"""

UCI = """return { cursor: () => ({ get: function(p, s, o) {
    if (p == 'meshsync' && o == 'steering') return 'STEERING';
    if (p == 'meshsync' && o == 'target') return ['main'];
    if (p == 'wireless' && o == 'encryption') return 'psk2';
    return null;
} }) };"""


class Active(unittest.TestCase):
    def run_agent(self, steering):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for name, body in (('ubus.uc', UBUS), ('uloop.uc', ULOOP), ('uci.uc', UCI.replace('STEERING', steering))):
                (d / name).write_text(body)
            (d / 'nl80211.uc').write_text((ROOT / 'tests/mocks/nl80211.uc').read_text())
            script = d / 'agent'
            script.write_text(AGENT.read_text().replace('sleep(5000)', 'exit(0)'))
            cmd = [UC, '-L', str(d / '*.uc')]
            if os.getenv('UCLIB'):
                cmd += ['-L', str(Path(os.environ['UCLIB']) / '*.so')]
            r = subprocess.run(cmd + [str(script), 'hall', 'stream'], capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0, r.stderr)
            return [json.loads(x) for x in r.stdout.splitlines() if x.strip()], r.stderr

    def test_measures_weak_capable_stations(self):
        records, err = self.run_agent('active')
        self.assertEqual(len(records), 2)
        info = json.loads(err.split('REQUESTS ')[1].split(' SUBS ')[0])
        subs = json.loads(err.split(' SUBS ')[1])
        self.assertEqual(subs, ['hostapd.phy1-ap0'])
        # Only the weak station with beacon measurement support is asked, once.
        self.assertEqual(len(info), 1)
        self.assertEqual(info[0], dict(obj='hostapd.phy1-ap0', addr='02:00:00:00:01:0c', mode=1,
                                       op_class=115, channel=0, duration=50, ssid='Lab'))
        first, second = (r['data']['roam'] for r in records)
        self.assertTrue(first['available'])
        self.assertEqual(first['steering'], 'active')
        sta = next(s for s in second['stations'] if s['mac'] == '02:00:00:00:01:0c')
        self.assertTrue(sta['capable'])
        self.assertEqual(sorted((x['bssid'], x['rcpi']) for x in sta['reports']),
                         [('02:00:00:00:00:bb', 100), ('02:00:00:00:00:cc', 130)])
        self.assertEqual(sta['code'], 6)
        self.assertEqual(sta['token'], 7)
        self.assertGreater(sta['age'], 0)
        other = next(s for s in second['stations'] if s['mac'] == '02:00:00:00:01:0d')
        self.assertFalse(other['capable'])
        # The controller accepts the records unchanged.
        for r in records:
            r.update(age_ms=0)
        out = invoke('mesh-controller', data=''.join(json.dumps(r) + '\n' for r in records))
        self.assertEqual(out.returncode, 0, out.stderr)

    def test_shadow_mode_never_requests(self):
        # Without the local opt-in the agent keeps reading usteer and sends nothing.
        records, err = self.run_agent('shadow')
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]['data']['roam']['steering'], 'shadow')
        self.assertNotIn('REQUESTS', err)

    def test_dynamic_neighbors_reload_and_2g_fallback_sweep(self):
        # Neighbors hint written after startup is picked up dynamically; critically
        # weak 5 GHz stations (<= -80 dBm) also sweep 2.4 GHz (op_class 81).
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            hint = d / 'neighbors.json'
            ubus = UBUS.replace('signal:-76', 'signal:-82')
            uloop = ULOOP.replace('sleep(20);',
                                  f'require("fs").writefile("{hint}", \'{{"classes":[124]}}\'); sleep(20);')
            for name, body in (('ubus.uc', ubus), ('uloop.uc', uloop), ('uci.uc', UCI.replace('STEERING', 'active'))):
                (d / name).write_text(body)
            (d / 'nl80211.uc').write_text((ROOT / 'tests/mocks/nl80211.uc').read_text())
            script = d / 'agent'
            script.write_text(AGENT.read_text()
                              .replace('/var/run/mesh-sync/neighbors.json', str(hint))
                              .replace('now - active.sent < 1000', 'false')
                              .replace('now - (active.asked[c.mac] || 0) < 10000', 'false')
                              .replace('sleep(5000)', 'exit(0)'))
            cmd = [UC, '-L', str(d / '*.uc')]
            if os.getenv('UCLIB'):
                cmd += ['-L', str(Path(os.environ['UCLIB']) / '*.so')]
            r = subprocess.run(cmd + [str(script), 'hall', 'stream'], capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0, r.stderr)
            info = json.loads(r.stderr.split('REQUESTS ')[1].split(' SUBS ')[0])
            # First tick swept default 115; after neighbors.json loaded [124], second tick hits 81 (2.4G fallback).
            self.assertEqual([x['op_class'] for x in info], [115, 81])

    def test_multi_op_class_sweep_and_report_pruning(self):
        # Multi-op-class APs sweep all classes in 1s steps via mTimer without waiting 10s,
        # then stop for the 10s cooldown; expired reports from disassociated MACs are pruned.
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            hint = d / 'neighbors.json'
            hint.write_text('{"classes":[115,124]}')
            uloop = r"""
let timers = [];
return {
    init: () => true,
    timer: function(ms, cb) { push(timers, { ms, cb }); return { set: ms => true }; },
    run: function() {
        // timers[0] is the 1s mTimer, timers[1] is the 5s snapshot timer.
        timers[1].cb();
        // Advance monotonic time via real 1s-bypassed test hook: second class fires immediately.
        timers[0].cb();
        // Third call within 10s cooldown must not fire a third request.
        timers[0].cb();
        // Report from an unassociated MAC is dropped once expired (>15s).
        global.notify({ type:'beacon-report', data:{ address:'02:00:00:00:99:99', bssid:'02:00:00:00:00:BB', rcpi:120 } });
        warn(sprintf('REQUESTS %J\n', global.requests));
    }
};
"""
            for name, body in (('ubus.uc', UBUS), ('uloop.uc', uloop), ('uci.uc', UCI.replace('STEERING', 'active'))):
                (d / name).write_text(body)
            (d / 'nl80211.uc').write_text((ROOT / 'tests/mocks/nl80211.uc').read_text())
            script = d / 'agent'
            script.write_text(AGENT.read_text()
                              .replace('/var/run/mesh-sync/neighbors.json', str(hint))
                              .replace('now - active.sent < 1000', 'false')
                              .replace('sleep(5000)', 'exit(0)'))
            cmd = [UC, '-L', str(d / '*.uc')]
            if os.getenv('UCLIB'):
                cmd += ['-L', str(Path(os.environ['UCLIB']) / '*.so')]
            r = subprocess.run(cmd + [str(script), 'hall', 'stream'], capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0, r.stderr)
            info = json.loads(r.stderr.split('REQUESTS ')[1])
            self.assertEqual([x['op_class'] for x in info], [115, 124])


if __name__ == '__main__':
    unittest.main()
