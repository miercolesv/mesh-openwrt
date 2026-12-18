"""Deterministic, synthetic shadow-policy traces with no network or radio access."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_observer import ROOT, sample, invoke

A, B, C = ['02:00:00:00:ab:0' + str(i) for i in range(3)]
MAC = '02:00:00:00:00:ff'
SCRIPT = ROOT / 'packages/mesh-controller/files/mesh-roam'


def frame(i, serving=A, signal=-78, gain=10, age=100, code=None, transfer=100):
    now = 100 + i * 5
    nodes = {}
    for j, (name, bssid) in enumerate(zip(['flint', 'hall', 'floor1'], [A, B, C])):
        reports = [dict(bssid=A, age=age, rcpi=66), dict(bssid=B, age=age, rcpi=66+gain*2)]
        obs = dict(capable=True, reports=reports, code=code, age=100 if code is not None else None,
                   state='IDLE')
        c = dict(mac=MAC, signal=signal, tx=transfer*i, rx=10, obs=obs)
        b = dict(bssid=bssid, freq=5180, busy=25, clients=[c] if serving == bssid else [])
        nodes[name] = dict(id=name, local=j == 0, parent='flint', up=True, ready=True,
                           seen=now, seq=now*1000, available=True, radios=[b])
    return dict(now=now, revision=1, nodes=nodes)


def replay(*frames):
    cmd = [os.getenv('UCODE', 'ucode')]
    if os.getenv('UCLIB'):
        cmd += ['-L', os.environ['UCLIB'] + '/*.so']
    r = subprocess.run(cmd + [SCRIPT, 'replay'], input=''.join(json.dumps(f)+'\n' for f in frames),
                       text=True, capture_output=True, timeout=5)
    assert r.returncode == 0, r.stderr
    return list(map(json.loads, r.stdout.splitlines()))


class Roam(unittest.TestCase):
    def test_gain_and_cooldown(self):
        rows = replay(*[frame(i) for i in range(3)], frame(3, B), frame(4), frame(5))
        self.assertEqual([x['clients'][0]['reason'] for x in rows[:3]], ['sampling']*2+['would suggest'])
        self.assertEqual(rows[2]['clients'][0]['gain'], 10)
        self.assertEqual(rows[3]['history'][-1]['kind'], 'suggested target authorized')
        self.assertEqual(rows[4]['history'][-1]['kind'], 'returned within 60s')
        self.assertEqual(rows[-1]['clients'][0]['reason'], 'move cooldown')

    def test_active_queues_one_request(self):
        with tempfile.TemporaryDirectory() as tmp:
            queue = Path(tmp) / 'steer'
            script = Path(tmp) / 'roam'
            script.write_text(SCRIPT.read_text().replace("let live = false, steering = 'shadow';",
                                                         "let live = true, steering = 'active';")
                              .replace('/var/run/mesh-sync/steer', str(queue)))
            cmd = [os.getenv('UCODE', 'ucode')]
            if os.getenv('UCLIB'):
                cmd += ['-L', os.environ['UCLIB'] + '/*.so']
            frames = [frame(i) for i in range(3)]
            r = subprocess.run(cmd + [script, 'replay'], input=''.join(json.dumps(f) + '\n' for f in frames),
                               text=True, capture_output=True, timeout=5)
            rows = list(map(json.loads, r.stdout.splitlines()))
            self.assertEqual(rows[-1]['mode'], 'active')
            self.assertEqual(rows[-1]['history'][-1]['kind'], 'transition requested')
            expected = {'at': 110, 'revision': 1, 'mac': MAC, 'src': A, 'dst': B, 'from': 'flint', 'to': 'hall'}
            self.assertEqual(json.loads(queue.read_text()), expected)
        # Shadow replay never writes the queue.
        self.assertEqual(replay(*frames)[-1]['mode'], 'shadow')

    def test_holds(self):
        for kwargs, expected in [
                (dict(signal=-65), 'stable'), (dict(gain=5), 'gain below 6 dB'),
                (dict(age=11000), 'need fresh paired reports'),
                (dict(transfer=5000000), 'busy transfer')]:
            row = replay(*[frame(i, **kwargs) for i in range(4)])[-1]
            self.assertEqual(row['clients'][0]['reason'], expected)
        for key in ['up', 'ready', 'maintenance', 'band', 'cycle']:
            f = frame(2)
            n = f['nodes']['hall']
            if key == 'band':
                n['radios'][0]['freq'] = 2412
            elif key == 'cycle':
                n['parent'] = 'hall'
            else:
                n[key] = key == 'maintenance'
            row = replay(frame(0), frame(1), f)[-1]
            self.assertEqual(row['clients'][0]['reason'], 'need fresh paired reports')

    def test_no_recount_and_profile_reset(self):
        f = frame(3)
        f['revision'] = 2
        rows = replay(frame(0), frame(0), frame(1), frame(2, age=5100), f)
        self.assertFalse(any(x['history'] for x in rows))
        self.assertEqual(rows[-1]['clients'][0]['reason'], 'sampling')

    def test_response_and_silence(self):
        rows = replay(frame(0), frame(1), frame(2), frame(3, code=7), frame(4))
        self.assertEqual(rows[-1]['clients'][0]['reason'], 'refusal backoff')
        self.assertIn('refused', rows[-1]['history'][-1]['kind'])
        rows = replay(*[frame(i, code=0 if i == 2 else None) for i in range(6)])
        self.assertIn('accepted without observed move', [h['kind'] for h in rows[-1]['history']])
        rows = replay(*[frame(i) for i in range(6)])
        self.assertEqual(rows[-1]['history'][-1]['kind'], 'no move observed')

    def test_lower_utilization_tie(self):
        frames = [frame(i) for i in range(3)]
        for f in frames:
            f['nodes']['floor1']['radios'][0]['busy'] = 10
            f['nodes']['flint']['radios'][0]['clients'][0]['obs']['reports'].append(
                dict(bssid=C, age=100, rcpi=86))
        self.assertEqual(replay(*frames)[-1]['clients'][0]['to'], 'floor1')

    def test_v2_contract(self):
        s = sample()
        s['v'] = 2
        b = s['data']['bss'][1]
        r = s['data']['roam'] = dict(available=True, radios=[
            dict(bssid=b['bssid'], encryption='psk2+ccmp')], stations=[])
        obs = frame(1)['nodes']['flint']['radios'][0]['clients'][0]['obs']
        r['stations'].append(dict(obs, mac=MAC, bssid=b['bssid']))
        self.assertEqual(invoke('mesh-controller', data=json.dumps(s)).returncode, 0)
        obs['reports'][0]['rcpi'] = 255
        self.assertEqual(invoke('mesh-controller', data=json.dumps(s)).returncode, 1)

    def test_agent_to_live_decision(self):
        from test_live import MOCKS, AGENT, WORKER, command, frame as padded
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for mod in ['fs.uc', 'nl80211.uc']:
                (d / mod).write_text((MOCKS / mod).read_text())
            (d / 'uci.uc').write_text("""return {cursor:()=>({
              get:(file, section, key)=>file==='meshsync'?['main']:'psk2'
            })};""")
            extra = """
        if (obj == 'network.wireless') return {radio1:{up:true,
            interfaces:[{section:'main',ifname:'phy1-ap0'},{section:'other',ifname:'phy0-ap0'}]}};
        if (obj == 'usteer' && method == 'local_info')
            return {serving:{bssid:'02:00:00:00:00:BB'}};
        if (obj == 'usteer' && method == 'remote_info')
            return {other:{bssid:'02:00:00:00:ab:01'}};
        if (obj == 'usteer' && method == 'connected_clients')
            return {serving:{'02:00:00:00:01:0C':{
                'bss-transition-management':true,'bss-transition-response':{age:0,'status-code':0},
                'roam-state-machine':{state:'ROAM_TRIGGER_IDLE'},
                measurements:[{node:'serving',age:100,rcpi:64},{node:'other',age:100,rcpi:84}]
            }}};
"""
            ubus = (MOCKS / 'ubus.uc').read_text().replace("if (obj == 'system'", extra+"if (obj == 'system'")
            (d / 'ubus.uc').write_text(ubus)
            agent = d / 'agent'
            agent.write_text(AGENT.read_text().replace('sleep(5000)', 'break'))
            args = command(agent, 'flint', 'stream')
            args[2] = str(d / '*.uc')
            e = json.loads(subprocess.check_output(args))
            self.assertEqual(e['v'], 2)
            self.assertEqual(len(e['data']['roam']['radios']), 1)
            station = e['data']['roam']['stations'][0]
            self.assertIsNone(station['code'])
            self.assertEqual(station['reports'][1]['bssid'], B)
            worker = d / 'worker'
            code = WORKER.read_text().replace('/var/run/meshmon', tmp).replace(
                '/etc/mesh-sync/desired.json', str(d / 'desired'))
            worker.write_text(code.split("let command = '/usr/bin/mesh-agent")[0]+'consume(fs.stdin);')
            (d / 'desired').write_text(json.dumps(dict(revision=1, profile=dict(ssid='Lab A',encryption='psk2'))))
            args = command(worker, 'watch', 'flint', 'local')
            del args[1:3]
            frames = []
            for i in range(3):
                e['seq'] = (100+i*5)*1000
                e['data']['bss'][1]['clients'][0]['signal_dbm'] = -80
                subprocess.run(args, input=padded(e), check=True)
                cache = json.loads((d / 'flint.json').read_text())
                self.assertNotIn('Lab A', json.dumps(cache))
                f = frame(i)
                f['nodes']['flint'].update(cache['roam'])
                frames.append(f)
            self.assertEqual(replay(*frames)[-1]['clients'][0]['reason'], 'would suggest')

    def test_strict_freshness_and_ambiguity(self):
        f = frame(2)
        f['now'] += 11
        rows = replay(frame(0), frame(1), frame(2), f)
        self.assertEqual(rows[-1]['clients'][0]['reason'], 'reports expired')
        f = frame(2)
        f['nodes']['hall']['radios'][0]['clients'] = f['nodes']['flint']['radios'][0]['clients']
        rows = replay(frame(0), frame(1), f, frame(3))
        self.assertFalse(rows[-2]['clients'])
        self.assertEqual(rows[-1]['clients'][0]['reason'], 'sampling')

    def test_load_and_capability(self):
        frames = [frame(i, signal=-60) for i in range(4)]
        for f in frames:
            f['nodes']['flint']['radios'][0]['busy'] = 85
        self.assertEqual(replay(*frames)[-1]['clients'][0]['reason'], 'would suggest')
        frames[-1]['nodes']['flint']['radios'][0]['clients'][0]['obs']['capable'] = False
        self.assertEqual(replay(*frames)[-1]['clients'][0]['reason'], 'BTM unavailable')
        frames[-1]['nodes']['flint']['radios'][0]['busy'] = None
        self.assertEqual(replay(*frames)[-1]['clients'][0]['reason'], 'stable')

    def test_live_reader_and_m3000(self):
        from test_live import command
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / 'sync').mkdir()
            script = d / 'roam'
            script.write_text(SCRIPT.read_text().replace('/var/run/meshmon/', tmp+'/')
                              .replace('/var/run/mesh-sync/', tmp+'/sync/')
                              .replace('/etc/mesh-sync/', tmp+'/')
                              .replace('clock(true)[0]', '100'))
            (d / 'uci.uc').write_text("""return {cursor:()=>({
                get:()=>null,
                foreach:function(file, kind, cb) {
                    cb({'.name':'flint',host:'local'});
                    cb({'.name':'hall',host:'hall.lan',sync:'1',port:'wan',parent:'flint'});
                }
            })};""")
            (d / 'desired.json').write_text('{"revision":1}')
            for name in ['hall','flint']:
                (d / 'sync' / (name+'.json')).write_text('{"revision":1,"state":"verified","at":95}')
                s = dict(board='cudy,m3000-v2-yt8821-ubootmod', seen=98,
                         links=[dict(dev='eth0', carrier=True, speed_mbps=100)],
                         roam=dict(revision=1, seq=1234, available=True, radios=[]))
                (d / (name+'.json')).write_text(json.dumps(s))
            args = command(script, 'sample')
            args[2] = str(d / '*.uc')

            def read():
                return replay(json.loads(subprocess.check_output(args)))[0]

            self.assertEqual(read()['excluded'], [])
            s['links'][0]['carrier'] = False
            (d / 'hall.json').write_text(json.dumps(s))
            self.assertEqual(read()['excluded'], ['hall'])
            s['links'][0]['carrier'] = True
            s['seen'] = 85
            (d / 'hall.json').write_text(json.dumps(s))
            self.assertEqual(read()['excluded'], ['hall'])
            (d / 'desired.json').write_text('{"revision":2}')
            self.assertEqual(set(read()['excluded']), {'flint','hall'})

    def test_exact_dialog_replay(self):
        start = frame(0)
        start['events'] = [dict(kind='request', token=7, source=A, target=B, mac=MAC)]
        move = frame(1, B)
        move['now'] = 103
        ack = frame(1, B)
        ack['events'] = [dict(kind='response', token=7, source=A, code=0, mac=MAC)]
        outcomes = replay(start, move, ack)[-1]['history']
        self.assertEqual([x['kind'] for x in outcomes][-2:], ['trace target authorized', 'trace accepted'])
        ack['events'][0]['token'] = 8
        self.assertEqual(replay(start, ack, frame(2, B))[-1]['history'][-1]['kind'], 'trace no response')

    def test_sticky_freeze_and_unfreeze(self):
        # Repeated failures with |dRSSI| < 3 dB freeze a sticky client for 300 s;
        # moving (|dRSSI| >= 3 dB) unfreezes immediately.
        frames = [frame(0, signal=-78), frame(1, signal=-78), frame(2, signal=-78),
                  frame(3, signal=-78, code=6)]
        # Jump past backoff (60s -> now=180), fail a 2nd time at -79, then 3rd time at -78 -> frozen.
        f4 = frame(20, signal=-79, code=6)
        f4['now'] = 200
        f4['nodes']['flint']['seen'] = 200
        f4['nodes']['flint']['seq'] = 200000
        f5 = frame(50, signal=-78, code=6)
        f5['now'] = 360
        f5['nodes']['flint']['seen'] = 360
        f5['nodes']['flint']['seq'] = 360000
        # Advance past 240s backoff (to 610, still inside 300s freeze from 360 -> 660).
        f6 = frame(90, signal=-78)
        f6['now'] = 610
        f6['nodes']['flint']['seen'] = 610
        f6['nodes']['flint']['seq'] = 610000
        f7 = frame(91, signal=-82)  # |dRSSI| = 4 >= 3 -> unfreezes!
        f7['now'] = 615
        f7['nodes']['flint']['seen'] = 615
        f7['nodes']['flint']['seq'] = 615000
        rows = replay(*frames, f4, f5, f6, f7)
        self.assertEqual(rows[-2]['clients'][0]['reason'], 'sticky client freeze')
        self.assertNotEqual(rows[-1]['clients'][0]['reason'], 'sticky client freeze')

    def test_adaptive_thresholds_and_clean_roam(self):
        # Ping-pong return within 60 s tightens thresh & min_gain; staying >= 60 s relaxes them.
        rows = replay(frame(0), frame(1), frame(2), frame(3, B), frame(4, A))
        c = rows[-1]['clients'][0]
        self.assertEqual(c['thresh'], -71)
        self.assertEqual(c['min_gain'], 7)
        # Clean roam that stays >= 60 s relaxes thresholds.
        f0, f1, f2, f3 = frame(0), frame(1), frame(2), frame(3, B)
        stay = []
        for dt in (20, 40, 65):
            fx = frame(16, B, signal=-60)
            fx['now'] = f3['now'] + dt
            for n in fx['nodes'].values():
                n['seen'] = fx['now']
                n['seq'] = fx['now'] * 1000
            stay.append(fx)
        rows2 = replay(f0, f1, f2, f3, *stay)
        c2 = rows2[-1]['clients'][0]
        self.assertEqual(c2['thresh'], -69)
        self.assertEqual(c2['min_gain'], 5)

    def test_uplink_speed_and_multi_candidate(self):
        # Slow 100 Mbps uplink requires +6 dB extra gain vs 1000+ Mbps AP.
        frames = [frame(i, gain=10) for i in range(3)]
        for f in frames:
            f['nodes']['flint']['speed'] = 10000
            f['nodes']['hall']['speed'] = 100
        row = replay(*frames)[-1]['clients'][0]
        self.assertEqual(row['reason'], 'gain below 12 dB')
        # Multi-candidate BTM queues up to 3 ranked targets in active mode.
        with tempfile.TemporaryDirectory() as tmp:
            queue = Path(tmp) / 'steer'
            script = Path(tmp) / 'roam'
            script.write_text(SCRIPT.read_text().replace("let live = false, steering = 'shadow';",
                                                         "let live = true, steering = 'active';")
                              .replace('/var/run/mesh-sync/steer', str(queue)))
            cmd = [os.getenv('UCODE', 'ucode')]
            if os.getenv('UCLIB'):
                cmd += ['-L', os.environ['UCLIB'] + '/*.so']
            multi = [frame(i, gain=10) for i in range(3)]
            for f in multi:
                f['nodes']['flint']['radios'][0]['clients'][0]['obs']['reports'].append(
                    dict(bssid=C, age=100, rcpi=84))
            subprocess.run(cmd + [script, 'replay'], input=''.join(json.dumps(f) + '\n' for f in multi),
                           text=True, capture_output=True, check=True, timeout=5)
            q = json.loads(queue.read_text())
            self.assertEqual(q['candidates'], [dict(dst=B, to='hall'), dict(dst=C, to='floor1')])

    def test_emergency_2g_fallback_and_critical_transfer(self):
        # At <= -80 dBm on 5 GHz with no 5 GHz candidate, a strong 2.4 GHz target
        # (RCPI >= 80, gain >= minGain+4) triggers emergency fallback even during busy transfer.
        frames = [frame(i, signal=-82, gain=12, transfer=5000000) for i in range(3)]
        for f in frames:
            f['nodes']['hall']['radios'][0]['freq'] = 2412
            f['nodes']['flint']['radios'][0]['clients'][0]['obs']['reports'] = [
                dict(bssid=A, age=100, rcpi=60), dict(bssid=B, age=100, rcpi=86)]
        row = replay(*frames)[-1]['clients'][0]
        self.assertEqual(row['reason'], 'would suggest')
        self.assertTrue(row['fallback'])
        self.assertEqual(row['to'], 'hall')

    def test_profiles_and_client_rules(self):
        # Sensitive profile triggers after 2 samples at -69 dBm with 5 dB gain.
        frames = [dict(frame(i, signal=-69, gain=5), profile='sensitive') for i in range(2)]
        self.assertEqual(replay(*frames)[-1]['clients'][0]['reason'], 'would suggest')
        # Per-client steering exclusion and preferred AP.
        dis = dict(frame(0), rules={MAC: dict(steer=False, prefer=None)})
        self.assertEqual(replay(dis)[-1]['clients'][0]['reason'], 'steering disabled')
        hold = dict(frame(0, signal=-78), rules={MAC: dict(steer=True, prefer='flint')})
        self.assertEqual(replay(hold)[-1]['clients'][0]['reason'], 'preferred AP')
        pull = [dict(frame(i, signal=-62, gain=2), rules={MAC: dict(steer=True, prefer='hall')}) for i in range(3)]
        for f in pull:
            f['nodes']['flint']['radios'][0]['clients'][0]['obs']['reports'] = [
                dict(bssid=A, age=100, rcpi=80), dict(bssid=B, age=100, rcpi=84)]
        self.assertEqual(replay(*pull)[-1]['clients'][0]['reason'], 'would suggest')
        self.assertEqual(replay(*pull)[-1]['clients'][0]['to'], 'hall')

    def test_live_token_correlation_and_response_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            queue = Path(tmp) / 'steer'
            script = Path(tmp) / 'roam'
            script.write_text(SCRIPT.read_text().replace("let live = false, steering = 'shadow';",
                                                         "let live = true, steering = 'active';")
                              .replace('/var/run/mesh-sync/steer', str(queue)))
            cmd = [os.getenv('UCODE', 'ucode')]
            if os.getenv('UCLIB'):
                cmd += ['-L', os.environ['UCLIB'] + '/*.so']
            frames = [frame(i) for i in range(3)]
            f3 = frame(3)
            f3['steers'] = [dict(at=111, mac=MAC, from_='flint', to='hall', state='submitted', token=42, revision=1)]
            f3['steers'][0]['from'] = f3['steers'][0].pop('from_')
            f4 = frame(4)
            f4['now'] = 117
            f4['nodes']['flint']['seen'] = 117
            f4['nodes']['flint']['seq'] = 117000
            f5 = frame(5)
            f5['now'] = 122
            f5['nodes']['flint']['seen'] = 122
            f5['nodes']['flint']['seq'] = 122000
            r = subprocess.run(cmd + [script, 'replay'],
                               input=''.join(json.dumps(f) + '\n' for f in [*frames, f3, f4, f5]),
                               text=True, capture_output=True, check=True, timeout=5)
            rows = list(map(json.loads, r.stdout.splitlines()))
            kinds = [h['kind'] for h in rows[-1]['history']]
            self.assertIn('BTM no response', kinds)
            self.assertIn('no move observed', kinds)
            self.assertEqual(rows[-1]['clients'][0]['reason'], 'refusal backoff')

    def test_accepted_without_move_single_penalty_and_busy_queue(self):
        with tempfile.TemporaryDirectory() as tmp:
            queue = Path(tmp) / 'steer'
            script = Path(tmp) / 'roam'
            script.write_text(SCRIPT.read_text().replace("let live = false, steering = 'shadow';",
                                                         "let live = true, steering = 'active';")
                              .replace('/var/run/mesh-sync/steer', str(queue)))
            cmd = [os.getenv('UCODE', 'ucode')]
            if os.getenv('UCLIB'):
                cmd += ['-L', os.environ['UCLIB'] + '/*.so']
            # 1) Active steer accepted (code=0) without move must penalize only once (not both
            #    'no move observed' and 'accepted without observed move').
            frames = [frame(i) for i in range(3)]
            f3 = frame(3, code=0)  # accepted at t=115 (obs.age=100 -> accepted=115)
            f4 = frame(4)
            f4['now'] = 123
            f4['nodes']['flint']['seen'] = 123
            f4['nodes']['flint']['seq'] = 123000
            f5 = frame(5)
            f5['now'] = 127
            f5['nodes']['flint']['seen'] = 127
            f5['nodes']['flint']['seq'] = 127000
            r = subprocess.run(cmd + [script, 'replay'],
                               input=''.join(json.dumps(f) + '\n' for f in [*frames, f3, f4, f5]),
                               text=True, capture_output=True, check=True, timeout=5)
            rows = list(map(json.loads, r.stdout.splitlines()))
            kinds = [h['kind'] for h in rows[-1]['history']]
            self.assertIn('BTM accepted', kinds)
            self.assertIn('accepted without observed move', kinds)
            self.assertNotIn('no move observed', kinds)
            # Single penalty: normal thresh -70 -> -71, min_gain 6 -> 7 (not -72 / 8).
            c = rows[-1]['clients'][0]
            self.assertEqual((c['thresh'], c['min_gain']), (-71, 7))

            # 2) Busy steer slot must not record a phantom pending steer or failure penalty.
            queue.write_text(json.dumps(dict(at=110, mac='02:00:00:00:99:99')))
            f_later = frame(4)
            f_later['now'] = 123
            f_later['nodes']['flint']['seen'] = 123
            f_later['nodes']['flint']['seq'] = 123000
            r2 = subprocess.run(cmd + [script, 'replay'],
                                input=''.join(json.dumps(f) + '\n' for f in [*frames, f_later]),
                                text=True, capture_output=True, check=True, timeout=5)
            rows2 = list(map(json.loads, r2.stdout.splitlines()))
            kinds2 = [h['kind'] for h in rows2[-1]['history']]
            self.assertNotIn('transition requested', kinds2)
            self.assertNotIn('no move observed', kinds2)
            self.assertEqual((rows2[-1]['clients'][0]['thresh'], rows2[-1]['clients'][0]['min_gain']), (-70, 6))

