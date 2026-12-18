'use strict';
// All durable state and transport files are created under umask 077 by mesh-sync.
const fs = require('fs'), uci = require('uci');
const root = '/etc/mesh-sync/', run = '/var/run/mesh-sync/';
const wireless = '/etc/config/wireless';
let cmd = ARGV[0], job = null;
const cfg = uci.cursor().get_all('meshsync', 'local');
const boot = trim(fs.readfile('/proc/sys/kernel/random/boot_id') || '');
const idRE = /^[a-zA-Z0-9][a-zA-Z0-9_]{0,31}$/;
const fields = ['ssid', 'encryption', 'key'];
// Optional fast-roaming options shared through the profile. A key that is
// absent from the profile stays under each AP's own control.
const ROAM = {
    ieee80211r:/^[01]$/, mobility_domain:/^[0-9a-f]{4}$/, ft_over_ds:/^[01]$/,
    ft_psk_generate_local:/^[01]$/, ieee80211k:/^[01]$/, bss_transition:/^[01]$/
};
const roamKeys = ['ieee80211r', 'mobility_domain', 'ft_over_ds', 'ft_psk_generate_local',
    'ieee80211k', 'bss_transition'];
let reason = 'internal-error', lock;
function ensure(ok, why) {
    if (!ok) { reason = why; die(why); }
}
function now() { return clock(true)[0]; }
function uuid() { return trim(fs.readfile('/proc/sys/kernel/random/uuid')); }
function encode(x) { return sprintf('%J', x); }
function read(path) {
    if (!fs.stat(path)) return null;
    let data = json(fs.readfile(path));
    ensure(type(data) == 'object', 'invalid-state');
    return data;
}
function write(path, data) {
    ensure(fs.writefile(path + '.new', data) == length(data) &&
        fs.chmod(path + '.new', 0600) && fs.rename(path + '.new', path), 'write-failed');
}
function save(path, data) { write(path, encode(data)); }
function acquire(name) {
    lock = fs.open(run + name + '.lock', 'a');
    ensure(lock && lock.lock('xn'), 'busy');
}
function valid(s, re) {
    return type(s) == 'string' && !match(s, /[\r\n]/) && match(s, re);
}
// Wire and draft profiles may carry roaming keys. Profiles read from a UCI
// section never do, so initializing cannot spread one AP's options silently.
function profile(p, roaming) {
    ensure(type(p?.ssid) == 'string' && length(p.ssid) >= 1 && length(p.ssid) <= 32 &&
        !match(p.ssid, /[[:cntrl:]]/) && index(p.ssid, chr(0)) < 0, 'invalid-ssid');
    ensure(p.encryption === 'psk2' || p.encryption === 'psk2+ccmp' ||
        p.encryption === 'sae' ||
        p.encryption === 'sae-mixed', 'unsupported-security');
    ensure(valid(p.key, /^[ -~]{8,63}$/) && index(p.key, chr(0)) < 0, 'invalid-passphrase');
    let out = { ssid:p.ssid, encryption:p.encryption, key:p.key };
    if (roaming)
        for (let k in roamKeys)
            if (p[k] != null) {
                ensure(valid(p[k], ROAM[k]), 'invalid-roaming');
                out[k] = p[k];
            }
    ensure(out.ieee80211r !== '1' || out.mobility_domain, 'mobility-domain-required');
    return out;
}
function managed(p) { return filter(keys(p), k => index(fields, k) >= 0 || ROAM[k]); }
function roams(p) { return length(managed(p)) > length(fields); }
// Compare only the keys the profile manages. Unset UCI options read as null.
function equal(s, p) {
    for (let k in managed(p)) if ((s[k] ?? null) !== (p[k] ?? null)) return false;
    return true;
}
function snapshot(s, p) {
    let out = {};
    for (let k in managed(p)) out[k] = s[k] ?? null;
    return out;
}
function iface(c, name) {
    ensure(valid(name, /^[a-zA-Z0-9_]+$/), 'invalid-section');
    let s = c.get_all('wireless', name);
    ensure(s && !s['.anonymous'] && s['.type'] == 'wifi-iface' && s.mode == 'ap' &&
        s.disabled != '1' && s.device && !s.key1 && !s.sae_password &&
        !s.wpa_psk_file && !s.wpa_psk, 'unsupported-interface');
    return s;
}
function clean(c) {
    ensure(!length(keys(c.changes('wireless') || {})), 'uncommitted-wireless');
}
function inspect(p) {
    let c = uci.cursor(), old = {}, changed = [];
    clean(c);
    ensure(type(cfg.target) == 'array' && length(cfg.target), 'no-targets');
    for (let name in cfg.target) {
        let s = iface(c, name);
        ensure(!exists(old, name), 'duplicate-target');
        profile(s, false);
        old[name] = snapshot(s, p);
        if (!equal(old[name], p)) push(changed, name);
    }
    return { old, changed };
}

// Edit an isolated copy with libuci. Never commit unrelated pending deltas.
function stage(values, before) {
    let dir = run + 'stage';
    fs.mkdir(dir, 0700);
    fs.mkdir(dir + '/delta', 0700);
    write(dir + '/wireless', before);
    let c = uci.cursor(dir, dir + '/delta', dir + '/empty');
    for (let name, p in values) {
        let s = iface(c, name);
        for (let k in managed(p)) {
            if (p[k] == null) {
                if (s[k] != null) ensure(c.delete('wireless', name, k), 'stage-failed');
            } else if (s[k] !== p[k]) ensure(c.set('wireless', name, k, p[k]), 'stage-failed');
        }
    }
    ensure(c.commit('wireless'), 'stage-failed');
    let check = uci.cursor(dir, dir + '/delta', dir + '/empty');
    for (let name, p in values) ensure(equal(iface(check, name), p), 'verify-stage');
    let next = fs.readfile(dir + '/wireless');
    ensure(length(next) > 0, 'empty-stage');
    return next;
}
function reload() {
    ensure(system('/bin/ubus call network reload >/dev/null', 10000) == 0, 'reload-failed');
}
// Explain each managed section that is not serving the requested SSID.
// Reasons are fixed tokens and never contain SSIDs or credentials.
function missing(p) {
    let bus = require('ubus').connect(), out = [];
    let radios = bus.call('network.wireless', 'status', {}) || {};
    for (let name in cfg.target) {
        let why = 'not-configured';
        for (let dev, r in radios) {
            for (let net in (r?.interfaces || [])) {
                if (net.section !== name || why === null) continue;
                if (r.disabled) why = 'radio-disabled';
                else if (!r.up) why = 'radio-down';
                else if (r.pending) why = 'radio-pending';
                else if (!net.ifname) why = 'no-interface';
                else {
                    let b = bus.call('hostapd.' + net.ifname, 'get_status', {});
                    if (type(b?.status) != 'string') why = 'no-hostapd';
                    else if (b.status !== 'ENABLED')
                        why = substr('hostapd-' + lc(replace(b.status, /[^A-Za-z0-9]+/g, '-')), 0, 32);
                    else if (!b.bssid) why = 'no-bssid';
                    else if (b.ssid !== p.ssid) why = 'ssid-mismatch';
                    else why = null;
                }
            }
        }
        if (why !== null) push(out, { section:name, why });
    }
    return out;
}
function active(p) { return !length(missing(p)); }
const stateFile = root + 'agent.json';
function restore(s) {
    let t = s.pending, current = fs.readfile(wireless);
    ensure(current, 'read-wireless');
    if (current !== t.before) {
        if (current === t.after) write(wireless, t.before);
        else {
            // Preserve independent edits made during the confirmation window.
            let restored = stage(t.old, current);
            ensure(current === fs.readfile(wireless), 'concurrent-edit');
            write(wireless, restored);
        }
    }
    if (t.boot === boot) reload();
    s.failed = t.revision;
    delete s.pending;
    save(stateFile, s);
    return { state:'rolled-back' };
}
// M5 isolated trial. Only local root can authorize one exact station and pair.
// No procd job or LuCI action issues a trial. Never alter steering services.
const permit = run + 'trial-permit';
function address(s) {
    return valid(s, /^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$/) && s != '00:00:00:00:00:00';
}
function trialKeys(mac, src, dst) {
    ensure(address(mac) && address(src) && address(dst) && src !== dst &&
        mac !== src && mac !== dst, 'invalid-addresses');
    return { mac, src, dst };
}
function exclusive(bus) {
    let objects = bus.list(), services = bus.call('service','list',{});
    ensure(type(objects) == 'array' && length(objects) && type(services) == 'object' &&
        length(keys(services)), 'ownership-unknown');
    for (let name in objects)
        ensure(!match(lc(name), /^(usteer|dawn)(\.|$)/), 'competing-steering');
    for (let name, s in services)
        if (match(lc(name), /^(usteer|dawn)$/))
            for (let key, proc in (s.instances || {}))
                ensure(proc.running === false, 'competing-steering');
}
function reportOK(hex, dst, channel) {
    return valid(hex, /^[0-9a-fA-F]+$/) && length(hex) >= 26 && length(hex) <= 510 && length(hex) % 2 == 0 &&
        lc(substr(hex, 0, 12)) === replace(dst, /:/g, '') &&
        lc(substr(hex, 22, 2)) === sprintf('%02x', channel);
}
function trialRadio(bus, q, profile) {
    let selected, attached = [], wanted = q.source ? q.src : q.dst;
    let c = uci.cursor(), radios = bus.call('network.wireless', 'status', {});
    for (let dev, r in radios) {
        if (!r.up || r.pending) continue;
        for (let net in (r.interfaces || [])) {
            if (index(cfg.target, net.section) < 0 || !net.ifname) continue;
            let obj = 'hostapd.' + net.ifname;
            let b = bus.call(obj, 'get_status', {});
            if (b?.status != 'ENABLED' || b.ssid !== profile.ssid) continue;
            let list = bus.call(obj, 'get_clients', {});
            ensure(type(list?.clients) == 'object' && list.freq === b.freq, 'client-state-unknown');
            let sta = list.clients[q.mac];
            if (sta?.assoc) push(attached, lc(b.bssid));
            if (lc(b.bssid) !== wanted) continue;
            ensure(!selected && b.channel > 0 && b.freq >= 2400 && b.freq < 5925, 'ambiguous-radio');
            let section = iface(c, net.section);
            ensure(section.hidden != '1' && section.disabled != '1', 'excluded-interface');
            selected = { obj, sta, channel:b.channel, band:b.freq < 3000 ? 2 : 5, section };
        }
    }
    ensure(selected, 'radio-not-found');
    selected.attached = attached;
    return selected;
}
function trialAgent(q, s) {
    let keys = trialKeys(q.mac, q.src, q.dst);
    ensure(type(q.source) == 'bool' && s.revision === q.revision && s.epoch === q.epoch &&
        !s.pending && !s.failed, 'unverified-revision');
    ensure(!length(inspect(s.profile).changed), 'local-drift');
    let bus = require('ubus').connect();
    ensure(bus, 'no-ubus');
    let r = trialRadio(bus, q, s.profile);
    if (q.phase === 'observe')
        return { state:'observed', authorized:!!(r.sta?.assoc && r.sta.authorized),
            attached:length(r.attached) };
    exclusive(bus);
    if (q.source) {
        ensure(length(r.attached) == 1 && r.sta?.assoc && r.sta.authorized, 'not-associated');
        ensure(r.section.bss_transition == '1' &&
            (r.sta.extended_capabilities?.[2] & 8), 'btm-unavailable');
    } else {
        ensure(!length(r.attached), 'already-associated');
        ensure(r.section.rrm_neighbor_report == '1', 'neighbor-report-unavailable');
    }
    if (q.phase === 'check') return { state:'ready', band:r.band, channel:r.channel };
    let arm = read(permit);
    ensure(arm && arm.boot === boot && arm.until > now() && arm.revision === s.revision &&
        encode(arm.keys) === encode(keys), 'local-approval-required');
    if (q.phase === 'armed') return { state:'ready', band:r.band, channel:r.channel };
    ensure(r.band === q.band && r.channel === q.channel, 'radio-changed');
    if (!q.source && q.phase === 'prepare') {
        let v = bus.call(r.obj, 'rrm_nr_get_own', {})?.value;
        ensure(v && lc(v[0]) === q.dst && v[1] === s.profile.ssid &&
            reportOK(v[2], q.dst, r.channel), 'bad-neighbor-report');
        ensure(fs.unlink(permit), 'approval-consumed');
        return { state:'prepared', report:v[2] };
    }
    ensure(q.source && q.phase === 'send' && type(q.targetChannel) == 'int' &&
        reportOK(q.report, q.dst, q.targetChannel), 'invalid-trial');
    let last = read(run + 'trial-last');
    ensure(!last || last.boot !== boot || now() - last.at >= 300, 'trial-cooldown');
    exclusive(bus);
    ensure(arm.until > now() && fs.unlink(permit), 'approval-consumed');
    // Consume first. Lost replies must never cause a second transmission.
    let token = 1 + now() % 255;
    save(run + 'trial-last', { boot, at:now() });
    bus.call(r.obj, 'bss_transition_request', { addr:q.mac, dialog_token:token,
        neighbors:[q.report], disassociation_imminent:false, disassociation_timer:0,
        abridged:false, validity_period:50, mbo_reason:0, cell_pref:0, reassoc_delay:0 });
    ensure(!bus.error(), 'request-error');
    return { state:'submitted', token };
}

// Active steering on this AP. Requires the local opt-in
// meshsync.local.steering=active, a verified revision, no other steering
// daemon, and 802.11k/v on the managed interfaces. One voluntary BSS
// transition request per station at a time, never a kick.
function managedBss(bus, profile, wanted) {
    let c = uci.cursor(), out = null, attached = [];
    let radios = bus.call('network.wireless', 'status', {}) || {};
    for (let dev, r in radios) {
        if (!r?.up || r.pending) continue;
        for (let net in (r.interfaces || [])) {
            if (index(cfg.target, net.section) < 0 || !net.ifname) continue;
            let obj = 'hostapd.' + net.ifname, b = bus.call(obj, 'get_status', {});
            if (b?.status != 'ENABLED' || b.ssid !== profile.ssid) continue;
            push(attached, { obj, bssid:lc(b.bssid), channel:b.channel, freq:b.freq });
            if (lc(b.bssid) !== wanted) continue;
            ensure(!out && b.channel > 0, 'ambiguous-radio');
            let section = iface(c, net.section);
            ensure(section.hidden != '1', 'excluded-interface');
            out = { obj, section, channel:b.channel, freq:b.freq };
        }
    }
    ensure(out, 'radio-not-found');
    out.all = attached;
    return out;
}
function steerAgent(q, s) {
    ensure(cfg.steering === 'active', 'steering-not-enabled');
    ensure(s.revision === q.revision && s.epoch === q.epoch && !s.pending && !s.failed, 'unverified-revision');
    ensure(address(q.mac) && address(q.src) && address(q.dst) && q.src !== q.dst, 'invalid-addresses');
    let bus = require('ubus').connect();
    ensure(bus, 'no-ubus');
    exclusive(bus);
    if (q.phase === 'prepare') {
        let r = managedBss(bus, s.profile, q.dst);
        ensure(r.section.ieee80211k == '1' || r.section.rrm_neighbor_report == '1', 'neighbor-report-unavailable');
        let list = bus.call(r.obj, 'get_clients', {});
        ensure(type(list?.clients) == 'object', 'client-state-unknown');
        ensure(!list.clients[q.mac]?.assoc, 'already-associated');
        let v = bus.call(r.obj, 'rrm_nr_get_own', {})?.value;
        ensure(v && lc(v[0]) === q.dst && v[1] === s.profile.ssid && reportOK(v[2], q.dst, r.channel),
            'bad-neighbor-report');
        return { state:'prepared', report:v[2], channel:r.channel, band:r.freq < 3000 ? 2 : 5 };
    }
    ensure(q.phase === 'send', 'invalid-steer');
    let reports = [];
    if (type(q.reports) == 'array' && length(q.reports) >= 1 && length(q.reports) <= 3) {
        for (let item in q.reports) {
            ensure(address(item?.dst) && type(item.channel) == 'int' &&
                reportOK(item.report, item.dst, item.channel), 'invalid-steer');
            push(reports, item.report);
        }
    } else {
        ensure(type(q.channel) == 'int' && reportOK(q.report, q.dst, q.channel), 'invalid-steer');
        push(reports, q.report);
    }
    let r = managedBss(bus, s.profile, q.src);
    let srcBand = r.freq < 3000 ? 2 : 5;
    let fallbackOK = q.fallback === true && srcBand === 5 && q.band === 2;
    ensure(srcBand === q.band || fallbackOK, 'band-mismatch');
    ensure(r.section.bss_transition == '1', 'btm-disabled');
    let list = bus.call(r.obj, 'get_clients', {});
    let sta = list?.clients?.[q.mac];
    ensure(sta?.assoc && sta.authorized, 'not-associated');
    ensure(sta.extended_capabilities?.[2] & 8, 'btm-unavailable');
    // Defence in depth behind the controller policy: 30 s per station, 5 s per AP.
    let key = run + 'steer-' + replace(q.mac, /:/g, ''), last = read(key), ap = read(run + 'steer-last');
    ensure(!last || last.boot !== boot || now() - last.at >= 30, 'station-cooldown');
    ensure(!ap || ap.boot !== boot || now() - ap.at >= 5, 'ap-rate-limit');
    let token = 1 + (now() + hex(substr(replace(q.mac, /:/g, ''), 10))) % 255;
    save(key, { boot, at:now() });
    save(run + 'steer-last', { boot, at:now() });
    bus.call(r.obj, 'bss_transition_request', { addr:q.mac, dialog_token:token,
        neighbors:reports, disassociation_imminent:false, disassociation_timer:0,
        abridged:false, validity_period:50, mbo_reason:0, cell_pref:0, reassoc_delay:0 });
    ensure(!bus.error(), 'request-error');
    return { state:'submitted', token };
}
// 802.11k neighbour lists for active mode. 'own' returns this AP's managed
// BSS reports; 'set' installs the other APs' reports in hostapd and leaves a
// hint of the operating classes in use for the agent's beacon requests.
function neighborAgent(q, s) {
    ensure(cfg.steering === 'active', 'steering-not-enabled');
    ensure(s.revision === q.revision && s.epoch === q.epoch && !s.pending, 'unverified-revision');
    let bus = require('ubus').connect(), mine = [];
    ensure(bus, 'no-ubus');
    let radios = bus.call('network.wireless', 'status', {}) || {};
    for (let dev, r in radios) {
        if (!r?.up || r.pending) continue;
        for (let net in (r.interfaces || [])) {
            if (index(cfg.target, net.section) < 0 || !net.ifname) continue;
            let obj = 'hostapd.' + net.ifname, b = bus.call(obj, 'get_status', {});
            if (b?.status != 'ENABLED' || b.ssid !== s.profile.ssid) continue;
            let v = bus.call(obj, 'rrm_nr_get_own', {})?.value;
            if (v && reportOK(v[2], lc(b.bssid), b.channel))
                push(mine, { obj, bssid:lc(b.bssid), report:v[2], freq:b.freq, channel:b.channel });
        }
    }
    if (q.phase === 'own') {
        let out = [];
        for (let m in mine) push(out, { bssid:m.bssid, report:m.report, freq:m.freq });
        return { state:'listed', reports:out };
    }
    ensure(q.phase === 'set' && type(q.reports) == 'array' && length(q.reports) <= 32, 'invalid-neighbors');
    let list = [], classes = [];
    for (let n in q.reports) {
        ensure(address(n?.bssid) && type(n.freq) == 'int' && reportOK(n.report, n.bssid,
            hex(substr(n.report, 22, 2))), 'invalid-neighbors');
        push(list, [n.bssid, s.profile.ssid, n.report]);
        let k = n.freq < 3000 ? 81 : n.freq < 5250 ? 115 : n.freq < 5350 ? 118 : n.freq < 5730 ? 121 : 124;
        if (n.freq >= 5000 && index(classes, k) < 0) push(classes, k);
    }
    let set = 0;
    for (let m in mine) {
        let others = filter(list, x => x[0] !== m.bssid);
        bus.call(m.obj, 'rrm_nr_set', { list:others });
        if (!bus.error()) set++;
    }
    save(run + 'neighbors.json', { at:now(), classes });
    return { state:'neighbors-set', interfaces:set, neighbors:length(list) };
}

function agent(q) {
    acquire('agent');
    if (cmd == 'abort') fs.unlink(run + 'guard');
    let s = read(stateFile) || { revision:0 };
    if (s.pending && (cmd == 'abort' || s.pending.boot !== boot || now() >= s.pending.until))
        return restore(s);
    if (cmd == 'guard' || cmd == 'abort') {
        if (cmd == 'guard') save(run + 'guard', { boot, at:now() });
        return { state:'idle' };
    }
    ensure((q?.v === 1 || q?.v === 2) && q.node === cfg.id && valid(q.epoch, /^[0-9a-f-]{36}$/) &&
        type(q.revision) == 'int' && q.revision > 0, 'invalid-request');
    ensure(!s.epoch || s.epoch === q.epoch, 'epoch-conflict');
    ensure(q.revision >= s.revision && q.revision >= (s.failed || 0), 'older-revision');
    if (q.op === 'trial') return trialAgent(q, s);
    if (q.op === 'steer') return steerAgent(q, s);
    if (q.op === 'neighbors') return neighborAgent(q, s);
    if (q.op == 'confirm') {
        let t = s.pending;
        ensure(t && t.token === q.token && t.revision === q.revision, 'invalid-confirm');
        let gaps = missing(t.profile);
        if (length(gaps)) return { state:'starting', missing:gaps };
        ensure(now() < t.until && fs.readfile(wireless) === t.after, 'confirmation-expired');
        save(stateFile, { epoch:q.epoch, revision:t.revision, profile:t.profile });
        return { state:'verified' };
    }
    ensure(!s.pending, 'pending');
    let p = profile(q.profile, true);
    ensure(q.revision != s.revision || encode(profile(s.profile, true)) === encode(p), 'revision-conflict');
    let original = fs.readfile(wireless);
    let plan = inspect(p);
    if (q.op == 'preview') {
        let guard = read(run + 'guard');
        ensure(guard?.boot === boot && now() - guard.at < 10, 'watchdog-required');
        return { state:'ready', targets:keys(plan.old), changed:plan.changed };
    }
    ensure(q.op == 'apply', 'invalid-operation');
    ensure(q.revision !== s.failed, 'rolled-back');
    if (!length(plan.changed)) {
        // Nothing was written, so a down radio is not caused by this revision.
        let gaps = missing(p);
        if (length(gaps)) return { state:'inactive', missing:gaps };
        if (q.revision != s.revision)
            save(stateFile, { epoch:q.epoch, revision:q.revision, profile:p });
        return { state:'verified' };
    }
    ensure(q.revision > s.revision, 'local-drift');
    let guard = read(run + 'guard');
    ensure(guard?.boot === boot && now() - guard.at < 10, 'watchdog-required');
    let before = fs.readfile(wireless), values = {};
    ensure(before && original === before, 'concurrent-edit');
    for (let name in plan.changed) values[name] = p;
    let after = stage(values, before);
    ensure(before === fs.readfile(wireless), 'concurrent-edit');
    s.epoch = q.epoch;
    clean(uci.cursor());
    s.pending = { revision:q.revision, profile:p, before, after, old:plan.old,
        token:uuid(), boot, until:now() + 90 };
    save(stateFile, s);
    write(wireless, after);
    reload();
    return { state:'applied', token:s.pending.token };
}

const desired = root + 'desired.json', draft = root + 'draft.json';
function peers() {
    let list = [], first;
    ensure(valid(cfg.canary, idRE) && cfg.canary !== cfg.id, 'choose-canary');
    uci.cursor().foreach('meshmon', 'node', function(n) {
        if (n.sync != '1') return;
        let id = n['.name'];
        ensure(valid(id, idRE) && id !== cfg.id && n.host !== 'local' &&
            valid(n.host, /^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$/), 'invalid-peer');
        let peer = { id, host:n.host };
        if (id === cfg.canary) first = peer;
        else push(list, peer);
    });
    ensure(first, 'canary-not-enrolled');
    unshift(list, first);
    push(list, { id:cfg.id, host:'local' });
    return list;
}
function request(peer, msg) {
    let path = run + 'request';
    msg.node = peer.id;
    save(path, msg);
    let command = '/usr/bin/mesh-sync receive';
    if (peer.host !== 'local')
        command = '/usr/bin/dbclient -T -K 5 -I 15 -o BatchMode=yes ' +
            '-o StrictHostKeyChecking=yes -o PasswordAuthentication=no ' +
            '-i /etc/mesh-sync/key root@' + peer.host + ' ' + command;
    let pipe = fs.popen('exec ' + command + ' <' + path, 'r');
    let body = pipe && pipe.read(4096);
    let rc = pipe ? pipe.close() : -1;
    fs.unlink(path);
    if (rc || !body) return { state:'offline' };
    try {
        let reply = json(body);
        if (valid(reply.state, /^[a-z-]+$/)) return reply;
    } catch (e) {}
    return { state:'invalid-reply' };
}
// Keep only bounded, well-formed reasons from a receiver reply.
function gaps(result) {
    let out = [];
    for (let m in (type(result.missing) == 'array' ? slice(result.missing, 0, 16) : []))
        if (valid(m?.section, /^[a-zA-Z0-9_]{1,64}$/) && valid(m.why, /^[a-z0-9-]{1,32}$/))
            push(out, { section:m.section, why:m.why });
    return length(out) ? out : null;
}
function describe(item) {
    let m = item?.missing;
    return type(m) == 'array' && length(m) ?
        ' ' + join(',', map(m, x => x.section + ':' + x.why)) : '';
}
// Roaming keys travel as v2 so a 0.6 receiver refuses them visibly instead
// of verifying a profile it cannot apply.
function wire(p) { return roams(p) ? 2 : 1; }
function record(peer, revision, result) {
    let status = { revision, state:result.state, at:now() };
    let detail = gaps(result);
    if (detail) status.missing = detail;
    save(run + peer.id + '.json', status);
    if (cmd != 'reconcile') print(peer.id + ' ' + result.state + describe(status) + '\n');
}
// Offline peers and peers whose matching configuration is merely not serving
// yet do not block the others. Nothing was written to an inactive peer.
function soft(state) { return state == 'offline' || state == 'inactive'; }
function rollout(d, list) {
    let stop = false, complete = true;
    for (let peer in list) {
        if (stop) {
            record(peer, d.revision, { state:'queued' });
            continue;
        }
        let msg = { v:wire(d.profile), epoch:d.epoch, revision:d.revision, op:'apply', profile:d.profile };
        let res = request(peer, msg);
        if (res.state == 'applied' && valid(res.token, /^[0-9a-f-]{36}$/)) {
            record(peer, d.revision, res);
            let ack = { v:wire(d.profile), epoch:d.epoch, revision:d.revision, op:'confirm', token:res.token };
            for (let i = 0; i < 12; i++) {
                sleep(4000);
                res = request(peer, ack);
                if (res.state != 'starting') break;
            }
            if (res.state != 'verified') stop = true;
        }
        record(peer, d.revision, res);
        if (peer.id === cfg.canary && res.state == 'verified' && d.passed !== peer.id) {
            d.passed = peer.id;
            save(desired, d);
        }
        if (res.state != 'verified') {
            complete = false;
            if ((peer.id === cfg.canary && d.passed !== peer.id) || !soft(res.state)) stop = true;
        }
    }
    return { state:complete ? 'verified' : 'incomplete', revision:d.revision };
}
// Presets for the shared fast-roaming options. 'on' enables 802.11r with a
// common mobility domain, 802.11k neighbour and beacon reports and 802.11v
// BSS transition on every managed interface; 'off' disables them everywhere;
// 'unmanaged' returns each option to the APs. 'set' edits single keys.
function roamingDraft(p, mode, args) {
    let out = profile(p, true);
    if (mode == 'set') {
        ensure(length(args), 'invalid-roaming');
        for (let a in args) {
            let m = match(a, /^([a-z0-9_]+)=(.*)$/);
            ensure(m && ROAM[m[1]], 'invalid-roaming');
            if (m[2] === '') delete out[m[1]];
            else out[m[1]] = lc(m[2]);
        }
        return profile(out, true);
    }
    for (let k in roamKeys) delete out[k];
    if (mode == 'unmanaged') return out;
    ensure(mode == 'on' || mode == 'off', 'invalid-roaming');
    if (mode == 'off') {
        out.ieee80211r = '0';
        out.ieee80211k = '0';
        out.bss_transition = '0';
        return profile(out, true);
    }
    let md = args[0] ?? p.mobility_domain ?? substr(require('digest').md5(p.ssid), 0, 4);
    ensure(length(args) <= 1 && valid(lc(md), ROAM.mobility_domain), 'invalid-roaming');
    out.ieee80211r = '1';
    out.mobility_domain = lc(md);
    out.ft_over_ds = '0';
    out.ft_psk_generate_local = '1';
    out.ieee80211k = '1';
    out.bss_transition = '1';
    return profile(out, true);
}

// Rollback restores credentials. Roaming options carry over unless the
// previous profile managed them itself, so a rollback never leaves FT
// half-configured across the APs.
function previous(d) {
    let p = { ...d.previous };
    if (!roams(p)) for (let k in roamKeys) if (d.profile[k] != null) p[k] = d.profile[k];
    return profile(p, true);
}
// History contains public profile metadata only. Retain one private rollback profile.
function advance(d, next, action) {
    let history = d.history || [];
    if (!length(history))
        push(history, { revision:d.revision, ssid:d.profile.ssid,
            encryption:d.profile.encryption, action:'baseline' });
    push(history, { revision:d.revision + 1, ssid:next.ssid,
        encryption:next.encryption, roaming:next.ieee80211r ?? null, action, timestamp:time() });
    if (length(history) > 20) shift(history);
    let updated = { epoch:d.epoch, revision:d.revision + 1,
        previous:d.profile, profile:next, history };
    save(desired, updated);
    fs.unlink(run + 'preview');
    fs.unlink(run + 'review');
    return updated;
}

function checkPeer(peer, d, p) {
    let r = request(peer, { v:wire(p), op:'preview', epoch:d.epoch,
        revision:d.revision + 1, profile:p });
    for (let k in ['targets','changed']) {
        if (r[k] == null) r[k] = [];
        ensure(type(r[k]) == 'array' && length(r[k]) <= 64, 'invalid-reply');
        for (let section in r[k]) ensure(valid(section, /^[a-zA-Z0-9_]+$/), 'invalid-reply');
    }
    return { id:peer.id, state:r.state, targets:r.targets, changed:r.changed };
}

// Enrollment never provisions shell access. The receiver must already trust
// the restricted sync key and the controller must know the SSH host key.
function candidate(data, d) {
    let c = uci.cursor(), id = data.id, host = data.host;
    ensure(valid(id, idRE) && id !== cfg.id, 'invalid-node');
    ensure(valid(host, /^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$/) && host !== 'local', 'invalid-host');
    ensure(valid(data.parent, idRE) && data.parent !== id &&
        c.get('meshmon', data.parent) == 'node', 'invalid-parent');
    ensure(type(data.label) == 'string' && length(data.label) <= 80 &&
        !match(data.label, /[[:cntrl:]]/), 'invalid-label');
    ensure(data.port === '' || valid(data.port, /^[a-zA-Z0-9_.-]{1,15}$/), 'invalid-port');
    let existing = c.get_all('meshmon', id);
    ensure(!existing || (existing['.type'] == 'node' && existing.host === host &&
        existing.sync != '1'), 'node-conflict');
    let duplicate = false;
    c.foreach('meshmon', 'node', function(n) {
        if (n.host === host && n['.name'] !== id) duplicate = true;
    });
    ensure(!duplicate, 'duplicate-host');
    return { id, host, parent:data.parent, label:data.label || id, port:data.port };
}

// A canary that is configured and still enrolled. After the only AP is
// removed there is none, and the next enrolled AP takes the role.
function firstReady() {
    return valid(cfg.canary, idRE) && uci.cursor().get('meshmon', cfg.canary, 'sync') == '1';
}
function pairing() {
    return loadfile('/usr/share/mesh-sync/pair.uc')()({
        cfg, idRE, run, ensure, write, read, save, now, valid
    });
}
function web(d, list) {
    let a = job.action, data = job.data;
    ensure(data.revision === d.revision, 'revision-changed');
    ensure(firstReady() || index(['discover', 'close', 'probe', 'enroll', 'remove'], a) >= 0, 'add-first-ap');
    if (a === 'discover' || a === 'close') {
        fs.unlink(run + 'window');
        if (a === 'discover') save(run + 'window', { token:uuid(), until:now()+180 });
        return { state:a === 'discover' ? 'searching' : 'closed' };
    }
    if (a == 'remove') {
        // Stop managing and monitoring one AP. Its Wi-Fi keeps the last
        // applied settings; its forced-command keys are removed on the AP.
        let c = uci.cursor(), id = data.id;
        ensure(valid(id, idRE) && id !== cfg.id && c.get('meshmon', id) == 'node' &&
            c.get('meshmon', id, 'host') !== 'local', 'invalid-node');
        ensure(!length(keys(c.changes('meshmon') || {})), 'pending-config');
        ensure(c.delete('meshmon', id) && c.commit('meshmon'), 'remove-failed');
        if (cfg.canary === id) {
            let nextCanary = null;
            c.foreach('meshmon', 'node', function(n) {
                if (!nextCanary && n.sync == '1' && n.host !== 'local' && n['.name'] !== cfg.id)
                    nextCanary = n['.name'];
            });
            if (nextCanary) c.set('meshsync', 'local', 'canary', nextCanary);
            else c.delete('meshsync', 'local', 'canary');
            c.commit('meshsync');
            cfg.canary = nextCanary;
        }
        fs.unlink(run + id + '.json');
        fs.unlink('/var/run/meshmon/' + id + '.json');
        system('/etc/init.d/meshmon reload >/dev/null', 10000);
        return { state:'removed', id, canary:cfg.canary };
    }
    if (a == 'rollback') {
        ensure(d.previous, 'no-previous-profile');
        d = advance(d, previous(d), 'rollback');
        save(draft, d.profile);
        return rollout(d, list);
    }
    let file = run + 'review';
    if (a == 'preview' || a == 'probe') {
        fs.unlink(file);
        let p = d.profile, peer = null, checks = [];
        if (a == 'probe') {
            peer = candidate(data, d);
            if (data.session != null) {
                ensure(!uci.cursor().get('meshmon',peer.id),'node-conflict');
                pairing().pair(peer,data);
            }
            // Never disclose the shared credential before explicit enrollment.
            let r = checkPeer(peer, d, { ssid:'mesh-check', encryption:'psk2', key:'probe-only' });
            // Say why the check failed: offline (SSH), watchdog-required, unsupported-interface...
            ensure(r.state == 'ready' && length(r.targets),
                'check-failed-' + (r.state == 'ready' ? 'no-targets' : substr(r.state, 0, 40)));
            push(checks, { id:peer.id, state:r.state, targets:r.targets, changed:[] });
        } else {
            ensure(type(data.key) == 'string', 'invalid-passphrase');
            let base = { ssid:data.ssid, encryption:data.encryption,
                key:data.key === '' ? d.profile.key : data.key };
            for (let k in roamKeys) if (d.profile[k] != null) base[k] = d.profile[k];
            if (data.roaming != null) {
                ensure(index(['on','off','unmanaged'], data.roaming) >= 0, 'invalid-roaming');
                let md = data.mobility_domain;
                base = roamingDraft(base, data.roaming, md == null || md === '' ? [] : [md]);
            }
            p = profile(base, true);
            for (let item in list) {
                let r = checkPeer(item, d, p);
                push(checks, r);
                if (r.state != 'ready' && !(r.state == 'offline' &&
                    item.id !== cfg.canary && item.host !== 'local'))
                    return { state:'preview-blocked', checks };
            }
        }
        let token = uuid();
        save(file, { token, until:now()+300, revision:d.revision, list, peer, profile:p, checks });
        let roamChanged = false;
        for (let k in roamKeys) if ((p[k] ?? null) !== (d.profile[k] ?? null)) roamChanged = true;
        return { state:'review', token, checks, key_changed:p.key !== d.profile.key, roaming_changed:roamChanged };
    }
    let review = read(file);
    ensure(review && review.token === data.token && now() < review.until &&
        review.revision === d.revision && encode(review.list) === encode(list), 'preview-required');
    if (a == 'enroll') {
        let peer = candidate(review.peer, d);
        let r = checkPeer(peer, d, { ssid:'mesh-check', encryption:'psk2', key:'probe-only' });
        ensure(r.state == 'ready' && encode(r.targets) === encode(review.checks[0].targets),
            'targets-changed');
        let c = uci.cursor();
        ensure(!length(keys(c.changes('meshmon') || {})), 'pending-config');
        if (!c.get('meshmon', peer.id)) {
            ensure(c.set('meshmon', peer.id, 'node'), 'create-node');
            for (let k in ['host','label','parent','port'])
                if (length(peer[k])) ensure(c.set('meshmon', peer.id, k, peer[k]), 'configure-node');
        }
        ensure(c.set('meshmon', peer.id, 'sync', '1') && c.commit('meshmon'), 'enroll-failed');
        fs.unlink(file);
        // The first enrolled AP becomes the canary, and the controller's own
        // baseline settings are published to it as revision 1.
        if (!firstReady()) {
            ensure(c.set('meshsync', 'local', 'canary', peer.id) && c.commit('meshsync'), 'enroll-failed');
            cfg.canary = peer.id;
        }
        ensure(system('/etc/init.d/meshmon reload >/dev/null', 10000) == 0, 'reload-monitor');
        if (!d.revision) d = advance(d, d.profile, 'publish');
        return rollout(d, peers());
    }
    ensure(a == 'publish' && !review.peer, 'preview-required');
    // Recheck target identities before the first write.
    for (let i = 0; i < length(list); i++) {
        let r = checkPeer(list[i], d, review.profile);
        ensure(encode(r) === encode(review.checks[i]), 'targets-changed');
    }
    d = advance(d, review.profile, 'publish');
    save(draft, d.profile);
    return rollout(d, list);
}

// Active steering requests queued by mesh-roam. Each request is used once,
// must be fresh and must match the published revision. Results are kept in
// RAM for the dashboard; association changes are observed by mesh-roam.
function steerController(d, list) {
    let q = read(run + 'steer');
    fs.unlink(run + 'steer');
    if (!q) return { state:'idle' };
    ensure(cfg.steering === 'active', 'steering-not-enabled');
    ensure(q.revision === d.revision && type(q.at) == 'int' && now() - q.at <= 3, 'stale-request');
    let byId = {}, c = uci.cursor();
    for (let peer in list) byId[peer.id] = peer;
    let from = byId[q.from], to = byId[q.to];
    let fallback = q.fallback === true;
    ensure(from && to && (fallback || from.id !== to.id), 'unknown-pair');
    ensure(c.get('meshmon', from.id, 'roam_disabled') != '1', 'maintenance');
    let rawCands = type(q.candidates) == 'array' && length(q.candidates) ? slice(q.candidates, 0, 3) :
        [{ dst:q.dst, to:q.to }];
    let prepared = [], firstErr = null;
    for (let cand in rawCands) {
        let peer = byId[cand?.to];
        if (!peer || (!fallback && peer.id === from.id) || !address(cand?.dst) || cand.dst === q.src) continue;
        ensure(peer.id !== to.id || c.get('meshmon', peer.id, 'roam_disabled') != '1', 'maintenance');
        if (c.get('meshmon', peer.id, 'roam_disabled') == '1') continue;
        let t = request(peer, { v:1, epoch:d.epoch, revision:d.revision, op:'steer',
            mac:q.mac, src:q.src, dst:cand.dst, phase:'prepare' });
        if (t.state === 'prepared' && type(t.report) == 'string' && type(t.channel) == 'int')
            push(prepared, { dst:cand.dst, to:peer.id, report:t.report, channel:t.channel, band:t.band });
        else if (!firstErr) firstErr = 'target-' + t.state;
    }
    let result = { at:now(), mac:q.mac, from:from.id, to:to.id, revision:d.revision };
    if (!length(prepared))
        result.state = firstErr || 'target-unknown';
    else {
        let primary = prepared[0];
        let msg = { v:1, epoch:d.epoch, revision:d.revision, op:'steer', mac:q.mac,
            src:q.src, dst:primary.dst, phase:'send', report:primary.report,
            channel:primary.channel, band:primary.band };
        if (length(prepared) > 1)
            msg.reports = map(prepared, x => ({ dst:x.dst, report:x.report, channel:x.channel }));
        if (fallback) msg.fallback = true;
        let r = request(from, msg);
        result.state = r.state === 'submitted' ? 'submitted' : 'source-' + r.state;
        if (type(r.token) == 'int') result.token = r.token;
    }
    let log = read(run + 'steer-log') || { items:[] };
    push(log.items, result);
    if (length(log.items) > 32) shift(log.items);
    save(run + 'steer-log', log);
    return result;
}
// Keep every managed AP's 802.11k neighbour list in step with the others.
function distribute(d, list) {
    if (cfg.steering !== 'active') return;
    let all = [], reached = [];
    for (let peer in list) {
        // Only peers that verified this revision; offline ones would only add timeouts.
        let st = read(run + peer.id + '.json');
        if (st?.revision !== d.revision || st.state !== 'verified') continue;
        let r = request(peer, { v:1, epoch:d.epoch, revision:d.revision, op:'neighbors', phase:'own' });
        if (r.state !== 'listed' || type(r.reports) != 'array') continue;
        push(reached, peer);
        for (let n in slice(r.reports, 0, 8))
            if (valid(n?.bssid, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) &&
                valid(n.report, /^[0-9a-fA-F]+$/) && length(n.report) >= 26 && length(n.report) <= 510 &&
                length(n.report) % 2 == 0 && type(n.freq) == 'int' && length(all) < 24)
                push(all, { bssid:n.bssid, report:n.report, freq:n.freq });
    }
    let digest = encode(all), sent = read(run + 'neighbors-sent');
    if (sent?.digest === digest && now() - sent.at < 120) return;
    for (let peer in reached)
        request(peer, { v:1, epoch:d.epoch, revision:d.revision, op:'neighbors', phase:'set', reports:all });
    save(run + 'neighbors-sent', { digest, at:now() });
}

function trialController(d, list) {
    ensure(length(ARGV) == 6 && d.revision > 0 && ARGV[1] !== ARGV[2], 'invalid-pair');
    let pair = {}, c = uci.cursor();
    for (let peer in list) pair[peer.id] = peer;
    let from = pair[ARGV[1]], to = pair[ARGV[2]];
    ensure(from && to && from.host !== to.host, 'unknown-pair');
    for (let n in [from,to])
        ensure(c.get('meshmon', n.id, 'roam_disabled') != '1', 'maintenance');
    let ids = trialKeys(ARGV[3], ARGV[4], ARGV[5]);
    function ask(peer, phase, extra) {
        return request(peer, { ...ids, ...extra, op:'trial', phase, source:peer.id === from.id,
            v:1, epoch:d.epoch, revision:d.revision });
    }
    let phase = cmd === 'trial-check' ? 'check' : 'armed';
    let a = ask(from,phase,{}), b = ask(to,phase,{});
    ensure(a.state == 'ready', 'source-' + a.state);
    ensure(b.state == 'ready', 'target-' + b.state);
    ensure(a.band === b.band && (a.band === 2 || a.band === 5), 'band-mismatch');
    let result = { state:'ready', from:from.id, to:to.id, mac:ids.mac, at:now(), revision:d.revision };
    if (cmd === 'trial-check') return result;
    let start = now();
    let target = ask(to,'prepare',{ band:b.band, channel:b.channel });
    ensure(target.state == 'prepared', 'target-' + target.state);
    ensure(now() - start <= 5, 'stale-target');
    let log = run + 'trial-result';
    result.state = 'submission-unknown';
    save(log, result);
    let response = ask(from,'send',{ band:a.band, channel:a.channel,
        targetChannel:b.channel, report:target.report });
    if (response.state !== 'submitted') {
        if (response.state !== 'offline') result.state = 'source-' + response.state;
        save(log, result);
        ensure(false, result.state);
    }
    result.token = response.token;
    result.at = now();
    result.state = 'observing';
    save(log, result);
    let outcome = 'observation-incomplete';
    for (let i = 0; i < 10 && now() - result.at < 10; i++) {
        sleep(1000);
        let dest = ask(to, 'observe', {}), src = ask(from, 'observe', {});
        result.elapsed = now() - result.at;
        if (src.state !== 'observed' || dest.state !== 'observed' || result.elapsed > 10) {
            outcome = 'observation-incomplete';
            break;
        }
        if (dest.authorized && dest.attached == 1 && !src.attached) {
            outcome = 'target-authorized';
            break;
        }
        outcome = src.authorized && !dest.attached ? 'still-on-source' : 'association-unclear';
    }
    result.state = outcome;
    save(log, result);
    return result;
}

function controller() {
    ensure(cfg.controller == '1', 'controller-only');
    acquire('controller');
    let d = read(desired);
    if (cmd == 'save-draft') {
        ensure(d, 'initialize-first');
        let p = profile(read(draft), true);
        let input = split(fs.stdin.read(4096), '\n');
        for (let i = 0; i < length(fields); i++)
            if (length(input[i] || '')) p[fields[i]] = input[i];
        save(draft, profile(p, true));
        fs.unlink(run + 'preview');
        return { state:'draft-saved' };
    }
    if (cmd == 'init') {
        ensure(!d && !fs.stat(draft), 'already-initialized');
        let c = uci.cursor();
        clean(c);
        let baseline = profile(iface(c, ARGV[1]));
        ensure(type(cfg.target) == 'array' && index(cfg.target, ARGV[1]) >= 0, 'use-target-section');
        save(draft, baseline);
        save(desired, { epoch:uuid(), revision:0, profile:baseline });
        return { state:'initialized' };
    }
    if (cmd == 'reconcile' && !d?.revision) return { state:'idle' };
    ensure(d, 'initialize-first');
    // Before the first AP is enrolled there is no canary yet. Discovery,
    // pairing and enrollment still work; enrolling it publishes revision 1.
    if (job && !firstReady()) return web(d, []);
    let list = peers();
    if (cmd === 'trial-check' || cmd === 'trial-run') return trialController(d, list);
    if (cmd === 'steer') return steerController(d, list);
    if (job) return web(d, list);
    if (cmd == 'status') {
        for (let peer in list) {
            let item = read(run + peer.id + '.json');
            let current = item?.revision === d.revision;
            print(peer.id + ' ' + (current ? item.state + describe(item) : 'queued') + '\n');
        }
        return { state:'desired', revision:d.revision };
    }
    if (cmd == 'roaming') {
        let p = profile(read(draft), true);
        if (length(ARGV) == 1) {
            let shown = {};
            for (let k in roamKeys) shown[k] = p[k] ?? null;
            print(encode(shown) + '\n');
            return { state:roams(p) ? 'managed' : 'unmanaged' };
        }
        p = roamingDraft(p, ARGV[1], slice(ARGV, 2));
        save(draft, p);
        fs.unlink(run + 'preview');
        return { state:'draft-saved', roaming:roams(p) ? (p.ieee80211r ?? 'partial') : 'unmanaged' };
    }
    if (cmd == 'preview' || cmd == 'publish') {
        let p = profile(read(draft), true);
        let proposal = { revision:d.revision + 1, profile:p, peers:list };
        if (cmd == 'preview') {
            fs.unlink(run + 'preview');
            print(encode({ ssid:p.ssid, encryption:p.encryption, key_changed:p.key !== d.profile.key }) + '\n');
            for (let peer in list) {
                let r = request(peer, { v:wire(p), op:'preview', epoch:d.epoch,
                    revision:proposal.revision, profile:p });
                print(peer.id + ' ' + r.state + ' targets=' + encode(r.targets || []) + ' change=' + encode(r.changed || []) + '\n');
                ensure(r.state == 'ready' || (r.state == 'offline' &&
                    peer.id !== cfg.canary && peer.host !== 'local'), 'preview-blocked');
            }
            save(run + 'preview', proposal);
            return { state:'review', revision:proposal.revision };
        }
        ensure(encode(read(run + 'preview')) === encode(proposal), 'preview-required');
        d = advance(d, p, 'publish');
    } else if (cmd == 'rollback') {
        ensure(d.previous, 'no-previous-profile');
        d = advance(d, previous(d), 'rollback');
        save(draft, d.profile);
        fs.unlink(run + 'preview');
    } else ensure(cmd == 'reconcile', 'invalid-command');
    let result = rollout(d, list);
    if (cmd == 'reconcile') distribute(d, list);
    return result;
}

try {
    if (cmd == 'web') {
        job = read(run + 'queue');
        if (!job) exit(0);
        let result;
        try {
            ensure(now() - job.at < 120, 'job-expired');
            result = controller();
        } catch (e) {
            if (reason == 'busy') exit(0);
            result = { state:reason };
        }
        save(run + 'reply', { id:job.id, result });
        fs.unlink(run + 'queue');
        exit(0);
    }
    if (cmd == 'list') {
        uci.cursor().foreach('wireless', 'wifi-iface', function(s) {
            if (s.mode != 'ap') return;
            let row = { section:s['.name'], anonymous:s['.anonymous'], device:s.device, ssid:s.ssid,
                encryption:s.encryption, hidden:s.hidden == '1', disabled:s.disabled == '1' };
            for (let k in roamKeys) if (s[k] != null) row[k] = s[k];
            print(encode(row) + '\n');
        });
        exit(0);
    }
    ensure(length(boot) && valid(cfg?.id, idRE), 'configure-local-id');
    if (cmd === 'pair') {
        ensure(cfg.controller != '1' && length(ARGV) === 1,'ap-only');
        acquire('pair');
        inspect({});
        pairing().offer();
        exit(0);
    }
    if (cmd === 'discovery-loop') {
        ensure(cfg.controller == '1','controller-only');
        pairing().listen();
        exit(0);
    }
    if (cmd === 'trial-radios') {
        let bus = require('ubus').connect();
        let radios = bus.call('network.wireless', 'status', {});
        for (let dev, r in radios) {
            if (!r.up || r.pending) continue;
            for (let net in (r.interfaces || [])) {
                if (!net.ifname || index(cfg.target || [], net.section) < 0) continue;
                let b = bus.call('hostapd.' + net.ifname, 'get_status', {});
                if (b?.status === 'ENABLED')
                    print(encode({ node:cfg.id, section:net.section, bssid:b.bssid, mhz:b.freq }) + '\n');
            }
        }
        exit(0);
    }
    if (cmd === 'trial-arm' || cmd === 'trial-cancel') {
        acquire('agent');
        fs.unlink(permit);
        if (cmd === 'trial-arm') {
            let s = read(stateFile);
            ensure(length(ARGV) == 4 && s?.revision && !s.pending && !s.failed, 'unverified-revision');
            let keys = trialKeys(ARGV[1], ARGV[2], ARGV[3]);
            exclusive(require('ubus').connect());
            save(permit, { boot, revision:s.revision, keys, until:now()+120 });
            print('One trial approved for 120 seconds\n');
        }
        exit(0);
    }
    if (cmd == 'receive') {
        let q = json(fs.stdin.read(4096));
        print(encode(agent(q)) + '\n');
    } else if (cmd == 'guard' || cmd == 'abort') {
        agent(null);
    } else {
        let result = controller();
        if (cmd != 'reconcile') print(encode(result) + '\n');
        if (result.state == 'incomplete') exit(1);
    }
} catch (e) {
    // Never log a thrown exception or return profile material to the caller.
    if (cmd == 'receive') print(encode({ state:reason }) + '\n');
    else {
        if (cmd != 'reconcile') warn(reason + '\n');
        exit(1);
    }
}
