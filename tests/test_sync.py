"""Integration with real ucode-mod-uci and isolated wireless files.

Only remote transport, clock delays and netifd/hostapd are simulated.
"""
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

SRC = Path(__file__).resolve().parents[1] / 'packages/mesh-sync/files/main.uc'
UC = [os.getenv('UCODE', 'ucode')]
if os.getenv('UCLIB'):
    UC += ['-L', os.environ['UCLIB'] + '/*.so']

WIRELESS = """config wifi-device 'radio0'
 option channel '11'
config wifi-iface 'main'
 option mode 'ap'
 option network 'lan'
 option device 'radio0'
 option ssid 'Baseline'
 option encryption 'psk2'
 option key 'baseline-key'
config wifi-iface 'guest'
 option mode 'ap'
 option network 'guest'
 option device 'radio0'
 option ssid 'Guest'
 option encryption 'psk2'
 option key 'guest-key'
"""


def has_uci():
    return subprocess.run(UC + ['-e', 'require("uci");'], capture_output=True).returncode == 0


@unittest.skipUnless(has_uci(), 'requires OpenWrt ucode-mod-uci')
class Sync(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        for node in ('flint', 'hall', 'floor1'):
            d = self.base / node
            d.mkdir()
            for sub in ('data', 'run', 'delta'):
                (d / sub).mkdir()
            (d / 'wireless').write_text(WIRELESS)
            (d / 'meshsync').write_text(f"""config sync 'local'
 option id '{node}'
 list target 'main'
 option controller '{int(node == "flint")}'
 option canary 'hall'
""")
            (d / 'meshmon').write_text(''.join(
                f"config node '{n}'\n option host '{n}'\n option sync '1'\n"
                for n in ('hall', 'floor1')))
            (d / 'ubus.uc').write_text("""
return { connect: () => ({ call: function(obj, method, args) {
    if (method == 'status') return { radio0:{ up:true,
        interfaces:[{section:'main', ifname:'phy0-ap0'}] } };
    let ssid = require('uci').cursor('DIR', 'DIR/delta').get('wireless','main','ssid');
    return { status:'ENABLED', bssid:'02:00:00:00:00:01', ssid };
} }) };
""".replace('DIR', str(d)))
            code = (SRC.read_text().replace('/etc/mesh-sync/', str(d) + '/data/')
                    .replace('/var/run/mesh-sync/', str(d) + '/run/')
                    .replace('/etc/config/wireless', str(d / 'wireless'))
                    .replace("uci.cursor()", f"uci.cursor('{d}', '{d}/delta')")
                    .replace("'/usr/bin/mesh-sync receive'", f"'{d}/exec receive'")
                    .replace('/usr/bin/dbclient', str(self.base / 'transport'))
                    .replace('/bin/ubus call network reload >/dev/null', f'echo reload >> {d}/reloads')
                    .replace('sleep(4000)', 'sleep(1)'))
            (d / 'test.uc').write_text(code)
            args = [UC[0], '-L', str(d / '*.uc'), *UC[1:], str(d / 'test.uc')]
            (d / 'exec').write_text('#!/bin/sh\nexec ' + shlex.join(args) + ' "$@"\n')
            (d / 'exec').chmod(0o700)
            self.call('guard', node=node)
        peer = self.base / 'transport'
        peer.write_text("""#!/bin/sh
for arg in "$@"; do
 case "$arg" in root@*) d="$(dirname "$0")/${arg#root@}" ;; esac
done
[ ! -f "$d/offline" ] || exit 1
exec "$d/exec" receive
""")
        peer.chmod(0o700)
        self.call('init', 'main')
        self.draft = self.base / 'flint/data/draft.json'
        self.new = dict(ssid="Home's 5G", encryption='sae-mixed', key='new-pass $!?')
        self.draft.write_text(json.dumps(self.new))

    def call(self, *args, node='flint', msg=None, ok=True):
        result = subprocess.run([self.base / node / 'exec', *args], text=True,
                                input=json.dumps(msg), capture_output=True, timeout=10)
        output = result.stdout + result.stderr
        self.assertNotIn('new-pass', output)
        self.assertNotIn('baseline-key', output)
        self.assertEqual(result.returncode == 0, ok, output)
        return output

    def test_rollout_and_reconnect(self):
        off = self.base / 'floor1/offline'
        off.touch()
        self.call('preview')
        self.assertIn('offline', self.call('publish', ok=False))
        self.assertEqual((self.base / 'floor1/wireless').read_text(), WIRELESS)
        off.unlink()
        self.call('reconcile')
        self.call('reconcile')
        for node in ('flint', 'hall', 'floor1'):
            d = self.base / node
            self.assertEqual((d / 'reloads').read_text().count('reload'), 1)
            self.assertIn('guest-key', (d / 'wireless').read_text())
            self.assertIn('new-pass', (d / 'wireless').read_text())
        self.call('rollback')
        for node in ('flint', 'hall', 'floor1'):
            self.assertIn('baseline-key', (self.base / node / 'wireless').read_text())

    def test_canary_and_preview(self):
        self.call('publish', ok=False)
        self.call('preview')
        off = self.base / 'hall/offline'
        off.touch()
        self.call('publish', ok=False)
        self.assertEqual((self.base / 'flint/wireless').read_text(), WIRELESS)
        self.assertEqual((self.base / 'floor1/wireless').read_text(), WIRELESS)
        off.unlink()
        self.call('reconcile')

    def already_current(self, node, mock_change):
        """Give a node the published values and a radio that is not serving."""
        d = self.base / node
        d.joinpath('wireless').write_text(WIRELESS.replace("'Baseline'", "'Next'", 1)
                                          .replace("'baseline-key'", "'next-pass-1'", 1))
        mock = d / 'ubus.uc'
        mock.write_text(mock.read_text().replace(*mock_change))
        self.draft.write_text(json.dumps(dict(ssid='Next', encryption='psk2', key='next-pass-1')))

    def test_inactive_peer_does_not_block(self):
        # The field case: an AP whose settings already match has one radio down.
        self.already_current('floor1', ('up:true', 'up:false'))
        self.call('preview')
        out = self.call('publish', ok=False)
        self.assertIn('floor1 inactive main:radio-down', out)
        self.assertIn('flint verified', out)
        self.assertIn('next-pass-1', (self.base / 'flint/wireless').read_text())
        self.assertFalse((self.base / 'floor1/reloads').exists())
        saved = json.loads((self.base / 'flint/run/floor1.json').read_text())
        self.assertEqual(saved['missing'], [dict(section='main', why='radio-down')])
        status = self.call('status')
        self.assertIn('flint verified', status)
        self.assertIn('floor1 inactive main:radio-down', status)
        summary = self.rpc('summary')
        floor1 = next(n for n in summary['nodes'] if n['id'] == 'floor1')
        self.assertEqual(floor1['missing'], ['main: radio-down'])

    def test_inactive_canary_still_blocks(self):
        self.already_current('hall', ("status:'ENABLED'", "status:'DFS'"))
        self.call('preview')
        out = self.call('publish', ok=False)
        self.assertIn('hall inactive main:hostapd-dfs', out)
        self.assertIn('floor1 queued', out)
        self.assertIn('flint queued', out)
        self.assertEqual((self.base / 'flint/wireless').read_text(), WIRELESS)

    def section(self, node, name='main'):
        """Options of one wifi-iface section as a dict."""
        text = (self.base / node / 'wireless').read_text()
        body = text.split(f"config wifi-iface '{name}'")[1].split('config ')[0]
        return dict(line.split(None, 2)[1:] for line in body.strip().splitlines())

    def test_roaming_profile(self):
        self.assertIn('draft-saved', self.call('roaming', 'on'))
        draft = json.loads(self.draft.read_text())
        self.assertEqual(draft['ieee80211r'], '1')
        self.assertRegex(draft['mobility_domain'], '^[0-9a-f]{4}$')
        self.call('preview')
        self.call('publish')
        for node in ('flint', 'hall', 'floor1'):
            main = self.section(node)
            for k, v in dict(ieee80211r="'1'", ieee80211k="'1'", bss_transition="'1'",
                             ft_over_ds="'0'", ft_psk_generate_local="'1'").items():
                self.assertEqual(main[k], v, node)
            self.assertEqual(main['mobility_domain'], f"'{draft['mobility_domain']}'")
            self.assertNotIn('ieee80211r', self.section(node, 'guest'))
            self.assertIn('ieee80211r', self.call('list', node=node))
        # Rollback restores credentials and keeps roaming on everywhere.
        self.call('rollback')
        self.assertIn('baseline-key', (self.base / 'hall/wireless').read_text())
        self.assertEqual(self.section('hall')['ieee80211r'], "'1'")
        # Turning roaming off writes explicit values; set edits single keys.
        self.call('roaming', 'off')
        self.call('preview')
        self.call('publish')
        self.assertEqual(self.section('floor1')['ieee80211r'], "'0'")
        self.assertIn('mobility-domain-required', self.call('roaming', 'set', 'ieee80211r=1', ok=False))
        self.assertIn('invalid-roaming', self.call('roaming', 'set', 'channel=1', ok=False))
        self.call('roaming', 'set', 'ieee80211r=1', 'mobility_domain=BEEF')
        self.assertEqual(json.loads(self.draft.read_text())['mobility_domain'], 'beef')

    def test_roaming_needs_new_receivers(self):
        # A 0.6 receiver only accepts v1. Roaming keys travel as v2 and must
        # fail visibly there rather than verify a profile it cannot apply.
        script = self.base / 'floor1/test.uc'
        script.write_text(script.read_text().replace('(q?.v === 1 || q?.v === 2)', 'q?.v === 1'))
        self.call('roaming', 'on')
        self.call('preview', ok=False)
        self.call('roaming', 'unmanaged')
        self.call('preview')
        out = self.call('publish')
        self.assertIn('floor1 verified', out)
        self.assertNotIn('ieee80211r', (self.base / 'floor1/wireless').read_text())

    def test_roaming_rollback_on_timeout_deletes_options(self):
        profile = dict(self.new, ieee80211r='1', mobility_domain='abcd', ieee80211k='1')
        self.assertEqual(self.request(v=2, profile=profile)['state'], 'applied')
        self.assertIn('mobility_domain', (self.base / 'hall/wireless').read_text())
        path = self.base / 'hall/data/agent.json'
        data = json.loads(path.read_text())
        data['pending']['until'] = 0
        path.write_text(json.dumps(data))
        self.call('guard', node='hall')
        self.assertEqual((self.base / 'hall/wireless').read_text(), WIRELESS)

    def test_ui_roaming(self):
        preview = self.web('preview', 0, ssid='Baseline', encryption='psk2', key='',
                           roaming='on', mobility_domain='a1b2')
        self.assertEqual(preview['state'], 'review')
        self.assertTrue(preview['roaming_changed'])
        self.assertFalse(preview['key_changed'])
        self.assertEqual(self.web('publish', 0, token=preview['token'])['state'], 'verified')
        summary = self.rpc('summary')
        self.assertEqual(summary['roaming']['mobility_domain'], 'a1b2')
        self.assertEqual(summary['history'][-1]['roaming'], '1')
        self.assertEqual(self.section('flint')['mobility_domain'], "'a1b2'")
        self.assertEqual(self.web('preview', 1, ssid='Baseline', encryption='psk2', key='',
                                  roaming='sideways')['state'], 'invalid-roaming')

    def request(self, **kw):
        q = dict(v=1, op='apply', profile=self.new, epoch='a'*36, revision=1, node='hall')
        q.update(kw)
        return json.loads(self.call('receive', node='hall', msg=q))

    def test_timeout_and_reboot(self):
        for rev in (1, 2):
            self.assertEqual(self.request(revision=rev)['state'], 'applied')
            path = self.base / 'hall/data/agent.json'
            data = json.loads(path.read_text())
            if rev == 1:
                data['pending']['until'] = 0
            else:
                data['pending']['boot'] = 'another-boot'
            path.write_text(json.dumps(data))
            self.call('guard', node='hall')
            self.assertEqual((self.base / 'hall/wireless').read_text(), WIRELESS)
            self.assertEqual(self.request(revision=rev)['state'], 'rolled-back')

    def test_no_confirmation(self):
        (self.base / 'hall/ubus.uc').write_text('return {connect:()=>({call:()=>({})})};')
        self.call('preview')
        self.assertIn('starting', self.call('publish', ok=False))
        self.assertEqual((self.base / 'floor1/wireless').read_text(), WIRELESS)
        self.call('abort', node='hall')
        self.assertEqual((self.base / 'hall/wireless').read_text(), WIRELESS)

    def test_reject_invalid(self):
        for change in (dict(ssid='x'*33), dict(key='short'), dict(encryption='none')):
            self.assertNotEqual(self.request(profile=dict(self.new, **change))['state'], 'applied')
        self.assertEqual(self.request(node='floor1')['state'], 'invalid-request')
        self.assertEqual((self.base / 'hall/wireless').read_text(), WIRELESS)

    def test_watchdog_and_revision_guards(self):
        (self.base / 'hall/run/guard').unlink()
        self.assertEqual(self.request()['state'], 'watchdog-required')
        self.call('guard', node='hall')
        applied = self.request(revision=2)
        self.assertEqual(applied['state'], 'applied')
        self.assertEqual(self.request(op='confirm', revision=2, token='bad')['state'], 'invalid-confirm')
        self.assertEqual(self.request(op='confirm', revision=2, token=applied['token'])['state'], 'verified')
        self.assertEqual(self.request()['state'], 'older-revision')
        self.assertEqual(self.request(revision=2, epoch='b'*36)['state'], 'epoch-conflict')
        self.assertEqual(self.request(revision=2, profile=dict(self.new, ssid='Other'))['state'],
                         'revision-conflict')
        path = self.base / 'hall/wireless'
        path.write_text(path.read_text().replace('new-pass', 'localkey'))
        self.assertEqual(self.request(revision=2)['state'], 'local-drift')

    def test_newest_only_and_multiple_targets(self):
        d = self.base / 'floor1'
        (d / 'offline').touch()
        (d / 'wireless').write_text(WIRELESS + WIRELESS.split("config wifi-iface 'guest'")[0]
                                     .split(" option channel '11'\n")[1].replace("'main'", "'second'"))
        with (d / 'meshsync').open('a') as f:
            f.write(" list target 'second'\n")
        mock = d / 'ubus.uc'
        mock.write_text(mock.read_text().replace("ifname:'phy0-ap0'}]",
                                                 "ifname:'phy0-ap0'},{section:'second',ifname:'phy1-ap0'}]"))
        self.call('preview')
        self.call('publish', ok=False)
        self.call('preview')
        self.draft.write_text(json.dumps(dict(self.new, key='later-key')))
        self.assertIn('preview-required', self.call('publish', ok=False))
        self.call('preview')
        self.call('publish', ok=False)
        (d / 'offline').unlink()
        (self.base / 'hall/offline').touch()
        self.call('reconcile', ok=False)
        self.assertEqual((d / 'wireless').read_text().count('later-key'), 2)
        self.assertEqual((d / 'reloads').read_text().count('reload'), 1)

    def test_edit_and_list(self):
        result = subprocess.run([self.base / 'flint/exec', 'save-draft'], text=True,
                                input='Example\n\n\n', capture_output=True, check=True)
        self.assertNotIn('new-pass', result.stdout)
        self.assertEqual(json.loads(self.draft.read_text()), dict(self.new, ssid='Example'))
        self.assertIn('Baseline', self.call('list'))
        self.assertEqual((self.base / 'flint/wireless').read_text(), WIRELESS)

    def test_explicit_ccmp_baseline(self):
        # The controller and every receiver must preserve the explicit cipher.
        flint = self.base / 'flint'
        self.draft.unlink()
        (flint / 'data/desired.json').unlink()
        (flint / 'wireless').write_text(WIRELESS.replace("'psk2'", "'psk2+ccmp'", 1))
        self.call('init', 'main')
        self.assertEqual(json.loads(self.draft.read_text())['encryption'], 'psk2+ccmp')
        self.call('preview')
        self.call('publish')
        self.assertFalse((flint / 'reloads').exists())
        for node in ('hall', 'floor1', 'flint'):
            config = (self.base / node / 'wireless').read_text()
            self.assertEqual(config.count("'psk2+ccmp'"), 1)
            self.assertEqual(config.count("'psk2'"), 1)
            self.assertIn('guest-key', config)
        self.draft.write_text(json.dumps(self.new))
        self.call('preview')
        self.call('publish')
        self.call('rollback')
        self.assertIn("'psk2+ccmp'", (flint / 'wireless').read_text())

    def rpc(self, method, **args):
        d = self.base / 'flint'
        code = (SRC.parents[2] / 'luci-app-mesh/files/meshsync').read_text()
        script = d / 'rpc.uc'
        script.write_text(code.replace("require('ubus').connect()", "({call:()=>({'192.0.2.55':{},'not-ip':{},'256.1.1.1':{}})})")
                          .replace('/var/run/mesh-sync/', str(d)+'/run/')
                          .replace('/etc/mesh-sync/', str(d)+'/data/')
                          .replace('uci.cursor()', f"uci.cursor('{d}', '{d}/delta')")
                          .replace('return { meshsync:', 'let api = { meshsync:') +
                          '\nprint(sprintf("%J", api.meshsync[ARGV[0]].call({args:json(fs.stdin.read(4096))})));')
        raw = subprocess.check_output(UC + [script, method], input=json.dumps(args), text=True)
        for key in ['baseline-key', 'new-pass', 'guest-key']:
            self.assertNotIn(key, raw)
        return json.loads(raw)

    def web(self, action, revision, **args):
        data = json.dumps(dict(revision=revision, **args))
        queued = self.rpc('submit', action=action, payload=data)
        self.assertIn('id', queued)
        self.assertEqual(self.rpc('submit', action=action, payload=data)['error'], 'busy')
        self.assertEqual(self.rpc('result', id=queued['id'])['state'], 'running')
        self.call('web')
        return self.rpc('result', id=queued['id'])

    def test_discovery_window(self):
        self.assertEqual(self.web('discover',0)['state'],'searching')
        d = self.base/'flint/run'
        w = json.loads((d/'window').read_text())
        self.assertGreater(self.rpc('summary')['discovery']['seconds'],0)
        self.assertEqual(self.rpc('summary')['discovery']['hints'],['192.0.2.55'])
        offer = dict(session='abcd',host='192.0.2.5',id='attic')
        (d/'offers').write_text(json.dumps(dict(token=w['token'],items=[
            dict(offer,key='private-field',proof='ignored',seen=w['until']-180),
            dict(offer,id='gone',seen=w['until']-240)])))
        self.assertEqual(self.rpc('summary')['discovery']['offers'],[offer])
        self.assertEqual(self.web('close',0)['state'],'closed')
        self.assertEqual(self.rpc('summary')['discovery']['offers'],[])
        self.assertEqual(self.web('discover',0)['state'],'searching')
        self.assertEqual(self.rpc('summary')['discovery']['offers'],[])

    def test_ui_rollout(self):
        self.assertEqual(self.rpc('summary')['revision'], 0)
        self.assertEqual(self.web('publish', 0, token='bad')['state'], 'preview-required')
        preview = self.web('preview', 0, **self.new)
        self.assertEqual(preview['state'], 'review')
        self.assertTrue(preview['key_changed'])
        self.assertEqual(len(preview['checks']), 3)
        self.assertEqual((self.base / 'flint/wireless').read_text(), WIRELESS)
        self.assertEqual(self.web('publish', 0, token=preview['token'])['state'], 'verified')
        self.assertEqual(self.web('publish', 0, token=preview['token'])['state'], 'revision-changed')
        self.assertEqual(self.web('preview', 1, ssid='Next', encryption='psk2+ccmp', key='')['key_changed'], False)
        self.assertEqual(self.web('rollback', 1)['state'], 'verified')
        summary = self.rpc('summary')
        self.assertEqual([x['action'] for x in summary['history']], ['baseline','publish','rollback'])
        self.assertEqual(summary['ssid'], 'Baseline')
        self.assertEqual(summary['previous']['ssid'], self.new['ssid'])

    def test_first_ap_from_luci(self):
        # A controller just set up from LuCI: revision 0, no canary, no APs.
        d = self.base / 'flint'
        script = d / 'test.uc'
        script.write_text(script.read_text().replace('/etc/init.d/meshmon reload', 'true'))
        conf = d / 'meshsync'
        conf.write_text(conf.read_text().replace(" option canary 'hall'\n", ''))
        (d / 'meshmon').write_text("config node 'flint'\n option host 'local'\n")
        self.assertEqual(self.web('preview', 0, ssid='X', encryption='psk2', key='')['state'], 'add-first-ap')
        self.assertEqual(self.web('discover', 0)['state'], 'searching')
        data = dict(id='floor1', host='floor1', label='First floor', parent='flint', port='wan')
        r = self.web('probe', 0, **data)
        self.assertEqual(r['state'], 'review')
        self.assertEqual(self.web('enroll', 0, token=r['token'])['state'], 'verified')
        self.assertIn("option canary 'floor1'", conf.read_text())
        desired = json.loads((d / 'data/desired.json').read_text())
        self.assertEqual(desired['revision'], 1)
        self.assertEqual(desired['history'][-1]['action'], 'publish')
        self.assertEqual(json.loads((self.base / 'floor1/data/agent.json').read_text())['revision'], 1)
        # Baseline settings already matched, so nothing reloaded anywhere.
        self.assertFalse((self.base / 'floor1/reloads').exists())
        self.assertFalse((d / 'reloads').exists())
        self.assertIn('floor1 verified', self.call('status'))
        # Removing the only AP clears the canary; the next AP takes its place.
        self.assertEqual(self.web('remove', 1, id='flint')['state'], 'invalid-node')
        self.assertEqual(self.web('remove', 1, id='floor1')['state'], 'removed')
        self.assertNotIn('floor1', (d / 'meshmon').read_text())
        self.assertNotIn('canary', conf.read_text())
        self.assertEqual(self.web('preview', 1, ssid='X', encryption='psk2', key='')['state'], 'add-first-ap')
        r = self.web('probe', 1, **dict(data, id='hall', host='hall', label='Hall'))
        self.assertEqual(r['state'], 'review')
        self.assertEqual(self.web('enroll', 1, token=r['token'])['state'], 'verified')
        self.assertIn("option canary 'hall'", conf.read_text())

    def test_remove_canary_promotes_remaining_ap_and_edit_rpcs(self):
        d = self.base / 'flint'
        script = d / 'test.uc'
        script.write_text(script.read_text().replace('/etc/init.d/meshmon reload', 'true'))
        self.call('preview')
        self.call('publish')
        # Removing the canary (hall) while floor1 is enrolled auto-promotes floor1.
        with (d / 'meshmon').open('a') as f:
            f.write("config node 'flint'\n option host 'local'\n")
        r = self.web('remove', 1, id='hall')
        self.assertEqual((r['state'], r['canary']), ('removed', 'floor1'))
        self.assertIn("option canary 'floor1'", (d / 'meshsync').read_text())
        # Verify new meshsync rpcd admin methods (edit_node, client_rule, set_roam, reconnect).
        code = (SRC.parents[2] / 'luci-app-mesh/files/meshsync').read_text()
        rpc_uc = d / 'admin_rpc.uc'
        rpc_uc.write_text(code.replace("require('ubus').connect()", "({call:()=>({})})")
                          .replace('/var/run/mesh-sync/', str(d) + '/run/')
                          .replace('/var/run/meshmon/', str(d) + '/run/')
                          .replace('/etc/mesh-sync/', str(d) + '/data/')
                          .replace('/etc/init.d/meshmon reload', 'true')
                          .replace('/etc/init.d/meshmon restart', 'true')
                          .replace('uci.cursor()', f"uci.cursor('{d}', '{d}/delta')")
                          .replace('return { meshsync:', 'let api = { meshsync:') +
                          '\nprint(sprintf("%J", api.meshsync[ARGV[0]].call({args:json(ARGV[1])})));')
        call_rpc = lambda m, **a: json.loads(subprocess.check_output(UC + [rpc_uc, m, json.dumps(a)], text=True))
        self.assertEqual(call_rpc('edit_node', id='floor1', label='Upstairs', parent='flint', port='eth0',
                                  min_mbps='2500', roam_disabled=True, canary=False)['state'], 'saved')
        self.assertEqual(call_rpc('edit_node', id='floor1', parent='floor1')['error'], 'invalid-parent')
        self.assertEqual(call_rpc('client_rule', mac='02:00:00:00:01:0c', name='Living TV',
                                  steer=False, prefer='flint')['state'], 'saved')
        self.assertEqual(call_rpc('set_roam', profile='sensitive'), dict(state='saved', profile='sensitive'))
        self.assertEqual(call_rpc('set_roam', profile='bogus')['error'], 'invalid-profile')
        self.assertEqual(call_rpc('reconnect'), dict(state='restarted'))
        summary = call_rpc('summary')
        self.assertEqual(summary['roam_profile'], 'sensitive')
        fl = next(x for x in summary['nodes'] if x['id'] == 'floor1')
        self.assertEqual((fl['label'], fl['port'], fl['min_mbps'], fl['roam_disabled']),
                         ('Upstairs', 'eth0', 2500, True))
        self.assertIn("option name 'Living TV'", (d / 'meshmon').read_text())
        self.assertIn("option steer '0'", (d / 'meshmon').read_text())

    def test_setup_controller_from_luci(self):
        d = self.base / 'flint'
        for f in ('desired.json', 'draft.json'):
            (d / 'data' / f).unlink()
        conf = d / 'meshsync'
        conf.write_text(conf.read_text().replace(" option controller '1'\n", '').replace(" option canary 'hall'\n", ''))
        (d / 'meshmon').unlink()
        keygen = self.base / 'dropbearkey'
        keygen.write_text('#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -f ] && echo key > "$2"; shift; done\n')
        keygen.chmod(0o700)
        code = (SRC.parents[2] / 'luci-app-mesh/files/meshsync').read_text()
        script = d / 'setup.uc'
        script.write_text(code.replace("require('ubus').connect()", "({call:()=>({})})")
                          .replace('/var/run/mesh-sync/', str(d) + '/run/')
                          .replace('/etc/mesh-sync/', str(d) + '/data/')
                          .replace("'/etc/config/meshmon'", f"'{d}/meshmon'")
                          .replace('/etc/meshmon.key', str(d / 'meshmon.key'))
                          .replace('/usr/bin/dropbearkey', str(keygen))
                          .replace('/usr/bin/mesh-sync init', str(d / 'exec') + ' init')
                          .replace("'/etc/init.d/meshmon enable; /etc/init.d/meshmon restart; /etc/init.d/meshsync enable; /etc/init.d/meshsync restart'", "'true'")
                          .replace('uci.cursor()', f"uci.cursor('{d}', '{d}/delta')")
                          .replace('return { meshsync:', 'let api = { meshsync:') +
                          '\nprint(sprintf("%J", api.meshsync[ARGV[0]].call({args:{}})));')
        call = lambda m: json.loads(subprocess.check_output(UC + [script, m], text=True))
        before = call('summary')
        self.assertEqual(before['error'], 'controller-only')
        self.assertEqual((before['setup']['id'], before['setup']['targets']), ('flint', ['main']))
        self.assertEqual(call('setup'), dict(state='initialized'))
        self.assertIn("option controller '1'", conf.read_text())
        self.assertIn("option host 'local'", (d / 'meshmon').read_text())
        self.assertTrue((d / 'meshmon.key').exists() and (d / 'data/key').exists())
        self.assertEqual(json.loads((d / 'data/desired.json').read_text())['revision'], 0)
        self.assertEqual(call('summary')['revision'], 0)
        self.assertEqual(call('setup')['error'], 'already-initialized')

    def test_ui_enroll(self):
        d = self.base / 'flint'
        script = d / 'test.uc'
        script.write_text(script.read_text().replace('/etc/init.d/meshmon reload', 'true'))
        path = d / 'meshmon'
        path.write_text(path.read_text().split("config node 'floor1'")[0] +
                        "config node 'flint'\n option host 'local'\n")
        self.call('preview')
        self.call('publish')
        data = dict(id='floor1', host='floor1', label='New AP', parent='flint', port='wan')
        invalid = dict(data, host='other;echo')
        self.assertEqual(self.web('probe', 1, **invalid)['state'], 'invalid-host')
        r = self.web('probe', 1, **data)
        self.assertEqual(r['state'], 'review')
        self.assertNotIn('floor1', path.read_text())
        self.assertEqual(self.web('enroll', 1, token=r['token'])['state'], 'verified')
        self.assertIn('floor1', path.read_text())
        self.assertEqual(self.web('probe', 1, **data)['state'], 'node-conflict')
        self.assertIn('new-pass', (self.base / 'floor1/wireless').read_text())

    def test_ui_blocks_stale_review(self):
        self.assertEqual(self.rpc('submit', action='shell', payload='{}')['error'], 'invalid-input')
        p = self.web('preview', 0, **self.new)
        q = self.web('preview', 0, **self.new)
        self.assertEqual(self.web('publish', 0, token=p['token'])['state'], 'preview-required')
        (self.base / 'hall/offline').touch()
        self.assertEqual(self.web('publish', 0, token=q['token'])['state'], 'targets-changed')
        self.assertEqual(self.rpc('summary')['revision'], 0)

    def trial_setup(self):
        self.call('preview')
        self.call('publish')
        self.ids = ['02:00:00:00:00:11', '02:00:00:00:00:aa', '02:00:00:00:00:bb']
        self.pair = ['hall', 'floor1', *self.ids]
        self.sent = self.base / 'sent'
        for node, source in [('hall', True), ('floor1', False)]:
            d = self.base / node
            path = d / 'wireless'
            path.write_text(path.read_text().replace("config wifi-iface 'guest'",
                " option bss_transition '1'\n option rrm_neighbor_report '1'\nconfig wifi-iface 'guest'"))
            mock = """const fs=require('fs');
let source = SOURCE, bssid='BSSID', mac='CLIENT';
return {connect:()=>({
    error:()=>null,
    list:()=>fs.stat('DIR/compete') ? ['hostapd','usteer'] : ['hostapd'],
    call:function(obj, method, args) {
        if (obj=='service') return {network:{instances:{}}};
        if (obj=='network.wireless') return {radio0:{up:true,
            interfaces:[{section:'main', ifname:'phy0-ap0'}]}};
        if (method=='get_status') return {status:'ENABLED', bssid, channel:36,
            freq:5180, ssid:"Home's 5G"};
        if (method=='get_clients') {
            let clients={};
            if (source != !!fs.stat('SENT'))
                clients[mac]={authorized:true,assoc:true,extended_capabilities:[0,0,8]};
            return {freq:5180,clients};
        }
        if (method=='rrm_nr_get_own')
            return {value:[bssid,"Home's 5G",fs.stat('DIR/badnr') ? '0200000000bb00000000732409' :
                replace(bssid,/:/g,'')+'00000000732409']};
        if (method=='rrm_nr_set') {
            fs.writefile('DIR/nr', sprintf('%J',args));
            return null;
        }
        if (method=='bss_transition_request') {
            fs.writefile('SENT',sprintf('%J',args));
            return null;
        }
        die('unexpected call');
    }
})};"""
            (d / 'ubus.uc').write_text(mock.replace('SOURCE', str(source).lower())
                .replace('BSSID', self.ids[1 if source else 2]).replace('CLIENT', self.ids[0])
                .replace('DIR', str(d)).replace('SENT', str(self.sent)))

    def test_trial_one_voluntary_request(self):
        self.trial_setup()
        self.assertIn('ready', self.call('trial-check', *self.pair))
        self.assertIn('approval-required', self.call('trial-run', *self.pair, ok=False))
        self.assertFalse(self.sent.exists())
        for node in self.pair[:2]:
            self.call('trial-arm', *self.ids, node=node)
        self.assertIn('target-authorized', self.call('trial-run', *self.pair))
        msg = json.loads(self.sent.read_text())
        self.assertFalse(msg['disassociation_imminent'])
        self.assertFalse(msg['abridged'])
        self.assertEqual(msg['disassociation_timer'], 0)
        self.assertEqual(msg['addr'], self.ids[0])
        self.assertEqual(len(msg['neighbors']), 1)
        self.sent.unlink()
        self.call('trial-run', *self.pair, ok=False)
        self.assertFalse(self.sent.exists())

    def test_trial_conflict_and_expiry(self):
        self.trial_setup()
        for node in self.pair[:2]:
            self.call('trial-arm', *self.ids, node=node)
        conflict = self.base / 'hall/compete'
        conflict.touch()
        self.assertIn('competing-steering', self.call('trial-run', *self.pair, ok=False))
        conflict.unlink()
        permit = self.base / 'floor1/run/trial-permit'
        permit.write_text(json.dumps(dict(json.loads(permit.read_text()), until=0)))
        self.assertIn('approval-required', self.call('trial-run', *self.pair, ok=False))
        self.call('trial-cancel', node='hall')
        self.assertFalse(self.sent.exists())
        self.assertFalse((self.base / 'hall/run/trial-permit').exists())

    def test_trial_ineligible_client_and_target(self):
        self.trial_setup()
        src = self.base / 'hall/ubus.uc'
        src.write_text(src.read_text().replace('[0,0,8]', '[0,0,0]'))
        self.assertIn('btm-unavailable', self.call('trial-check', *self.pair, ok=False))
        self.assertIn('invalid-pair', self.call('trial-run', 'hall', 'hall', *self.ids, ok=False))
        self.assertFalse(self.sent.exists())

    def test_trial_rejects_bad_report_and_repeated_run(self):
        self.trial_setup()
        self.assertIn(self.ids[1], self.call('trial-radios', node='hall'))
        for node in self.pair[:2]:
            self.call('trial-arm', *self.ids, node=node)
        (self.base / 'floor1/badnr').touch()
        target = self.base / 'floor1/ubus.uc'
        original = target.read_text()
        target.write_text(original.replace('0200000000bb', '0200000000cc'))
        self.assertIn('bad-neighbor-report', self.call('trial-run', *self.pair, ok=False))
        self.assertFalse(self.sent.exists())
        target.write_text(original)
        (self.base / 'floor1/badnr').unlink()
        self.call('trial-run', *self.pair)
        self.sent.unlink()
        for node in self.pair[:2]:
            self.call('trial-arm', *self.ids, node=node)
        self.assertIn('trial-cooldown', self.call('trial-run', *self.pair, ok=False))
        self.assertFalse(self.sent.exists())


class Steering(Sync):
    """Active mode: queued transitions and 802.11k neighbour lists."""

    def setUp(self):
        super().setUp()
        self.trial_setup()
        for node in ('flint', 'hall', 'floor1'):
            with (self.base / node / 'meshsync').open('a') as f:
                f.write(" option steering 'active'\n")

    def queue(self, at=None, **kw):
        import time
        q = {'at': int(time.monotonic()) if at is None else at, 'revision': 1, 'mac': self.ids[0],
             'src': self.ids[1], 'dst': self.ids[2], 'from': 'hall', 'to': 'floor1'}
        q.update(kw)
        (self.base / 'flint/run/steer').write_text(json.dumps(q))

    def test_one_voluntary_transition(self):
        self.queue()
        self.assertIn('submitted', self.call('steer'))
        msg = json.loads(self.sent.read_text())
        self.assertEqual((msg['addr'], msg['disassociation_imminent'], msg['disassociation_timer']),
                         (self.ids[0], False, 0))
        self.assertEqual(msg['neighbors'], ['0200000000bb00000000732409'])
        self.assertFalse((self.base / 'flint/run/steer').exists())
        log = json.loads((self.base / 'flint/run/steer-log').read_text())['items']
        self.assertEqual((log[-1]['state'], log[-1]['from'], log[-1]['to']), ('submitted', 'hall', 'floor1'))
        # The source AP enforces its own per-station cooldown.
        self.sent.unlink()
        self.queue()
        self.assertIn('source-station-cooldown', self.call('steer'))
        self.assertFalse(self.sent.exists())

    def test_refusals(self):
        import fcntl
        self.queue(at=0)
        self.assertIn('stale-request', self.call('steer', ok=False))
        log = json.loads((self.base / 'flint/run/steer-log').read_text())['items']
        self.assertEqual(log[-1]['state'], 'stale-request')
        self.call('steer')  # empty queue is idle
        # Holding controller.lock (e.g. slow reconcile) must not block steer.
        with open(self.base / 'flint/run/controller.lock', 'a') as lk:
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.queue()
            self.assertIn('submitted', self.call('steer'))
        (self.base / ('hall/run/steer-' + self.ids[0].replace(':', ''))).unlink()
        (self.base / 'hall/run/steer-last').unlink()
        self.sent.unlink()
        path = self.base / 'floor1/meshsync'
        path.write_text(path.read_text().replace(" option steering 'active'\n", ''))
        self.queue()
        self.assertIn('target-steering-not-enabled', self.call('steer'))
        path.write_text(path.read_text() + " option steering 'active'\n")
        (self.base / 'hall/compete').touch()
        self.queue()
        self.assertIn('source-competing-steering', self.call('steer'))
        self.queue(revision=7)
        self.assertIn('stale-request', self.call('steer', ok=False))
        self.assertFalse(self.sent.exists())

    def test_neighbor_lists(self):
        self.call('reconcile')
        hall = json.loads((self.base / 'hall/nr').read_text())['list']
        floor1 = json.loads((self.base / 'floor1/nr').read_text())['list']
        self.assertEqual([x[0] for x in hall], [self.ids[2]])
        self.assertEqual([x[0] for x in floor1], [self.ids[1]])
        self.assertEqual(hall[0][2], '0200000000bb00000000732409')
        hint = json.loads((self.base / 'hall/run/neighbors.json').read_text())
        self.assertEqual(hint['classes'], [115])
        # Unchanged lists are not resent within two minutes.
        (self.base / 'hall/nr').unlink()
        self.call('reconcile')
        self.assertFalse((self.base / 'hall/nr').exists())

    def test_multi_candidate_and_2g_fallback(self):
        # Multi-candidate request prepares multiple targets and passes their reports.
        self.queue(candidates=[dict(dst=self.ids[2], to='floor1'), dict(dst=self.ids[2], to='floor1')])
        self.assertIn('submitted', self.call('steer'))
        msg = json.loads(self.sent.read_text())
        self.assertEqual(len(msg['neighbors']), 2)
        # Emergency 5 GHz -> 2.4 GHz fallback is accepted only with fallback=True.
        self.sent.unlink()
        (self.base / ('hall/run/steer-' + self.ids[0].replace(':', ''))).unlink()
        (self.base / 'hall/run/steer-last').unlink()
        ubus = (self.base / 'floor1/ubus.uc')
        ubus.write_text(ubus.read_text().replace('freq:5180', 'freq:2412'))
        self.queue()
        self.assertIn('source-band-mismatch', self.call('steer'))
        self.queue(fallback=True)
        self.assertIn('submitted', self.call('steer'))


# Steering reuses the Sync fixtures but not its tests.
for _name in dir(Sync):
    if _name.startswith('test_') and _name not in Steering.__dict__:
        setattr(Steering, _name, None)


class RadioControl(Sync):
    """Centralized per-AP channel and bandwidth (htmode) control."""

    def setUp(self):
        super().setUp()
        self.trial_setup()
        for node in ('flint', 'hall', 'floor1'):
            with (self.base / node / 'meshsync').open('a') as f:
                f.write(" option steering 'active'\n")
            w = self.base / node / 'wireless'
            text = w.read_text()
            if "option band '5g'" not in text:
                w.write_text(text.replace("config wifi-device 'radio0'\n",
                    "config wifi-device 'radio0'\n\toption band '5g'\n\toption channel '36'\n\toption htmode 'HE80'\n\toption country 'PA'\n"))
            ub = self.base / node / 'ubus.uc'
            ub.write_text(ub.read_text().replace(
                "if (obj=='network.wireless') return {radio0:{up:true,\n            interfaces:[{section:'main', ifname:'phy0-ap0'}]}}; ",
                "").replace(
                "if (obj=='network.wireless') return {radio0:{up:true,\n            interfaces:[{section:'main', ifname:'phy0-ap0'}]}}; ",
                ""))
            # Add dynamic status hooks for dfs and retry_setup_failed markers.
            code = ub.read_text()
            code = code.replace(
                "if (obj=='network.wireless') return {radio0:{up:true,\n            interfaces:[{section:'main', ifname:'phy0-ap0'}]}}; ",
                "")
            d = str(self.base / node)
            code = code.replace(
                "if (obj=='network.wireless') return {radio0:{up:true,\n            interfaces:[{section:'main', ifname:'phy0-ap0'}]}};",
                f"if (obj=='network.wireless') return {{radio0:{{up:!fs.stat('{d}/failradio'),"
                f"retry_setup_failed:!!fs.stat('{d}/failradio'),"
                f"interfaces:[{{section:'main', ifname:'phy0-ap0'}}]}}}};"
            ).replace(
                "if (method=='get_status') return {status:'ENABLED', bssid, channel:36,\n            freq:5180, ssid:\"Home's 5G\"};",
                f"if (method=='get_status') return {{status:fs.stat('{d}/dfsradio') ? 'DFS' : 'ENABLED', bssid, channel:36,\n            freq:5180, ssid:\"Home's 5G\"}};"
            )
            ub.write_text(code)

    def test_list_and_validation(self):
        out = json.loads(self.call('radios'))
        self.assertEqual(out['state'], 'radios')
        self.assertEqual(out['nodes']['hall']['radios'][0]['htmode'], 'HE80')
        self.assertEqual(out['nodes']['hall']['radios'][0]['country'], 'PA')
        self.assertIsNone(out['nodes']['hall']['radios'][0]['txpower'])
        self.assertTrue((self.base / 'flint/run/radios-hall.json').exists())
        # Channel 149 + HE160 and channel 165 + HE80 must be rejected before editing wireless.
        res1 = json.loads(self.call('radio-set', 'hall', 'radio0', '149', 'HE160'))
        self.assertEqual(res1['state'], 'invalid-channel-width')
        res2 = json.loads(self.call('radio-set', 'hall', 'radio0', '165', 'HE80'))
        self.assertEqual(res2['state'], 'invalid-channel-width')
        # Invalid txpower and country values are rejected before editing wireless.
        self.assertIn('invalid-txpower', self.call('radio-set', 'hall', 'radio0', '36', 'HE80', '31', ok=False))
        self.assertIn('invalid-txpower', self.call('radio-set', 'hall', 'radio0', '36', 'HE80', 'abc', ok=False))
        self.assertIn('invalid-country', self.call('radio-set', 'hall', 'radio0', '36', 'HE80', 'auto', 'USA', ok=False))
        self.assertIn('invalid-country', self.call('radio-set', 'hall', 'radio0', '36', 'HE80', 'auto', 'us', ok=False))
        self.assertIn('invalid-country', self.call('radio-set', 'hall', 'radio0', '36', 'HE80', 'auto', '12', ok=False))
        self.assertIn("option channel '36'", (self.base / 'hall/wireless').read_text())

    def test_txpower_and_country_control(self):
        # Set TX power only (keep country PA).
        r1 = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE80', '17'))
        self.assertEqual((r1['state'], r1['txpower'], r1['country']), ('applied', 17, 'PA'))
        w = (self.base / 'hall/wireless').read_text()
        self.assertIn("option txpower '17'", w)
        self.assertIn("option country 'PA'", w)
        cached = json.loads((self.base / 'flint/run/radios-hall.json').read_text())
        self.assertEqual(cached['radios'][0]['txpower'], 17)
        # Repeating exact same channel/htmode/txpower/country is unchanged.
        same = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE80', '17', 'PA'))
        self.assertEqual(same['state'], 'unchanged')
        # Keep txpower via '-' while changing country to US.
        r2 = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE80', '-', 'US'))
        self.assertEqual((r2['state'], r2['txpower'], r2['country']), ('applied', 17, 'US'))
        w = (self.base / 'hall/wireless').read_text()
        self.assertIn("option txpower '17'", w)
        self.assertIn("option country 'US'", w)
        # Reset txpower and country to auto (deletes both UCI options).
        r3 = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE80', 'auto', 'auto'))
        self.assertEqual((r3['state'], r3['txpower'], r3['country']), ('applied', None, None))
        w = (self.base / 'hall/wireless').read_text()
        self.assertNotIn('option txpower', w)
        self.assertNotIn('option country', w)
        # World domain '00' is accepted.
        r4 = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE80', '20', '00'))
        self.assertEqual((r4['state'], r4['txpower'], r4['country']), ('applied', 20, '00'))
        self.assertIn("option country '00'", (self.base / 'hall/wireless').read_text())
        # Rollback restores previous txpower and country when radio setup fails.
        (self.base / 'hall/failradio').touch()
        rb = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE80', '10', 'DE'))
        self.assertEqual(rb['state'], 'rolled-back')
        w = (self.base / 'hall/wireless').read_text()
        self.assertIn("option txpower '20'", w)
        self.assertIn("option country '00'", w)
        (self.base / 'hall/failradio').unlink()

    def test_apply_dfs_and_rollback(self):
        # Valid change applies and updates cache.
        res = json.loads(self.call('radio-set', 'hall', 'radio0', '149', 'HE80'))
        self.assertEqual(res['state'], 'applied')
        self.assertIn("option channel '149'", (self.base / 'hall/wireless').read_text())
        self.assertIn("option htmode 'HE80'", (self.base / 'hall/wireless').read_text())
        cached = json.loads((self.base / 'flint/run/radios-hall.json').read_text())
        self.assertEqual(cached['radios'][0]['channel'], '149')
        # Repeating same config is unchanged.
        same = json.loads(self.call('radio-set', 'hall', 'radio0', '149', 'HE80'))
        self.assertEqual(same['state'], 'unchanged')
        # DFS channel entering DFS CAC state is kept (not rolled back).
        (self.base / 'hall/dfsradio').touch()
        dfs = json.loads(self.call('radio-set', 'hall', 'radio0', '100', 'HE80'))
        self.assertEqual(dfs['state'], 'dfs-cac')
        self.assertIn("option channel '100'", (self.base / 'hall/wireless').read_text())
        (self.base / 'hall/dfsradio').unlink()
        # Failed radio start triggers automatic rollback to ch 100.
        (self.base / 'hall/failradio').touch()
        rb = json.loads(self.call('radio-set', 'hall', 'radio0', '36', 'HE160'))
        self.assertEqual(rb['state'], 'rolled-back')
        self.assertEqual(rb['why'], 'setup-failed')
        self.assertIn("option channel '100'", (self.base / 'hall/wireless').read_text())
        self.assertIn("option htmode 'HE80'", (self.base / 'hall/wireless').read_text())

    def test_web_queue_radio(self):
        import time
        q = {'id': 'r1', 'action': 'radio-list', 'data': {'id': 'hall'}, 'at': int(time.monotonic())}
        (self.base / 'flint/run/queue').write_text(json.dumps(q))
        self.call('web')
        rep = json.loads((self.base / 'flint/run/reply').read_text())
        self.assertEqual(rep['result']['state'], 'radios')
        self.assertEqual(rep['result']['id'], 'hall')
        q2 = {'id': 'r2', 'action': 'radio-set',
              'data': {'id': 'hall', 'radio': 'radio0', 'channel': '44', 'htmode': 'HE80', 'txpower': '15', 'country': 'IE'},
              'at': int(time.monotonic())}
        (self.base / 'flint/run/queue').write_text(json.dumps(q2))
        self.call('web')
        rep2 = json.loads((self.base / 'flint/run/reply').read_text())
        self.assertEqual(rep2['result']['state'], 'applied')
        self.assertEqual((rep2['result']['txpower'], rep2['result']['country']), (15, 'IE'))
        w = (self.base / 'hall/wireless').read_text()
        self.assertIn("option channel '44'", w)
        self.assertIn("option txpower '15'", w)
        self.assertIn("option country 'IE'", w)

    def test_stale_stage_delta_and_concurrent_lanes(self):
        # Orphaned UCI delta from an earlier failed stage must not leak into the next radio-set.
        delta_dir = self.base / 'hall/run/stage/delta'
        delta_dir.mkdir(parents=True, exist_ok=True)
        (delta_dir / 'wireless').write_text("wireless.radio0.channel='165'\nwireless.main.ssid='Leaked'\n")
        res = json.loads(self.call('radio-set', 'hall', 'radio0', '44', 'HE80'))
        self.assertEqual(res['state'], 'applied')
        wireless = (self.base / 'hall/wireless').read_text()
        self.assertIn("option channel '44'", wireless)
        self.assertNotIn('Leaked', wireless)
        self.assertFalse((delta_dir / 'wireless').exists())

        # Concurrent sync + radio jobs enqueue in separate lanes without clobbering,
        # duplicate same-lane job returns busy, and both per-job replies are preserved.
        s1 = self.rpc('submit', action='discover', payload=json.dumps(dict(revision=1)))
        self.assertIn('id', s1)
        self.assertEqual(self.rpc('submit', action='discover', payload=json.dumps(dict(revision=1)))['error'], 'busy')
        r1 = self.rpc('submit', action='radio-list', payload=json.dumps(dict(id='hall')))
        self.assertIn('id', r1)
        self.assertEqual(self.rpc('submit', action='radio-list', payload=json.dumps(dict(id='hall')))['error'], 'busy')
        self.call('web')
        self.call('web')
        self.assertEqual(self.rpc('result', id=s1['id'])['state'], 'searching')
        r1_res = self.rpc('result', id=r1['id'])
        self.assertEqual(r1_res['state'], 'radios')
        self.assertEqual(r1_res['id'], 'hall')


for _name in dir(Sync):
    if _name.startswith('test_') and _name not in RadioControl.__dict__:
        setattr(RadioControl, _name, None)
