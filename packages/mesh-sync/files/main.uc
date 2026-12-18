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
    let data;
    try { data = json(fs.readfile(path)); } catch (e) { ensure(false, 'invalid-state'); }
    ensure(type(data) == 'object', 'invalid-state');
    return data;
}
function write(path, data) {
    let tmp = path + '.new', f = fs.open(tmp, 'w', 0600);
    let written = f ? f.write(data) : -1;
    if (f) f.close();
    if (written != length(data) || !fs.chmod(tmp, 0600) || !fs.rename(tmp, path)) {
        fs.unlink(tmp);
        ensure(false, 'write-failed');
    }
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
    fs.unlink(dir + '/delta/wireless');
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
    fs.unlink(dir + '/delta/wireless');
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

// Per-AP radio channel & width (htmode) control. Only manages wifi-device
// sections backing at least one managed target. Rejects invalid channel/width
// blocks (e.g. ch 149 + HE160) and rolls back automatically if hostapd fails.
const CH_2G = [1,2,3,4,5,6,7,8,9,10,11,12,13];
const CH_5G = [36,40,44,48,52,56,60,64,100,104,108,112,116,120,124,128,132,136,140,144,149,153,157,161,165];
const BLOCKS_5G = {
    '40': [[36,40],[44,48],[52,56],[60,64],[100,104],[108,112],[116,120],[124,128],[132,136],[140,144],[149,153],[157,161]],
    '80': [[36,40,44,48],[52,56,60,64],[100,104,108,112],[116,120,124,128],[132,136,140,144],[149,153,157,161]],
    '160': [[36,40,44,48,52,56,60,64],[100,104,108,112,116,120,124,128]]
};
function radioFreq(band, ch) {
    if (band === '2g') return ch == 14 ? 2484 : 2407 + 5 * ch;
    return 5000 + 5 * ch;
}
function radioBlock(band, ch, width) {
    if (band === '2g') {
        if (index(CH_2G, ch) < 0) return null;
        if (width === 20) return [ch];
        if (width === 40) return [ch];
        return null;
    }
    if (band === '5g') {
        if (width === 20) return index(CH_5G, ch) >= 0 ? [ch] : null;
        let list = BLOCKS_5G['' + width];
        if (!list) return null;
        for (let b in list) if (index(b, ch) >= 0) return b;
        return null;
    }
    return null;
}
function radioWiphyInfo(band, dev) {
    let nl;
    try { nl = require('nl80211'); } catch (e) { return null; }
    let C = nl?.const;
    if (!C) return null;
    function nlReq(cmd, flags, attrs) {
        try { return nl.request(cmd, flags, attrs); } catch (e) { return null; }
    }
    let wiphy = null, live_txpower = null;
    if (dev) {
        for (let i in (nlReq(C.NL80211_CMD_GET_INTERFACE, C.NLM_F_DUMP, {}) || [])) {
            if (i.ifname === dev) {
                if (type(i.wiphy) == 'int') wiphy = i.wiphy;
                if (type(i.wiphy_tx_power_level) == 'int' && i.wiphy_tx_power_level >= 0)
                    live_txpower = int(i.wiphy_tx_power_level / 100);
                break;
            }
        }
        if (wiphy == null) {
            let m = match(dev, /^phy([0-9]+)-/);
            if (m) wiphy = int(m[1]);
        }
    }
    let phys = nlReq(C.NL80211_CMD_GET_WIPHY, C.NLM_F_DUMP,
        wiphy != null ? { wiphy, split_wiphy_dump:true } : { split_wiphy_dump:true });
    if (type(phys) == 'object') phys = [phys];
    if (type(phys) != 'array') return null;
    let targetBand = band === '2g' ? 2 : 5, chosen = null, freqs = {}, max_txpower = null;
    for (let p in phys) {
        let found = {}, maxp = null;
        for (let b in (p?.wiphy_bands || [])) {
            for (let f in (b?.freqs || [])) {
                if (type(f?.freq) != 'int') continue;
                let fb = f.freq < 3000 ? 2 : f.freq < 5925 ? 5 : 6;
                if (fb !== targetBand) continue;
                let ch = fb == 2 ? (f.freq == 2484 ? 14 : int((f.freq - 2407) / 5)) : int((f.freq - 5000) / 5);
                let ok = !f.disabled && !(f.no_ir && !f.radar);
                found[ch] = { ch, freq:f.freq, ok, dfs:!!f.radar };
                if (ok && type(f.max_tx_power) == 'int' && f.max_tx_power >= 0) {
                    let dbm = int(f.max_tx_power / 100);
                    if (maxp == null || dbm > maxp) maxp = dbm;
                }
            }
        }
        if (length(keys(found))) { chosen = p; freqs = found; max_txpower = maxp; break; }
    }
    if (!chosen) return null;
    let reg = nlReq(C.NL80211_CMD_GET_REG, 0, type(chosen.wiphy) == 'int' ? { wiphy:chosen.wiphy } : {}) ||
        nlReq(C.NL80211_CMD_GET_REG, 0, {});
    let country = type(reg?.reg_alpha2) == 'string' ? reg.reg_alpha2 : null;
    let has160 = false;
    if (band === '5g') {
        for (let b in (chosen.wiphy_bands || [])) {
            if (type(b?.vht_capa) == 'int' && ((b.vht_capa >> 2) & 3) > 0) has160 = true;
            for (let it in (b?.iftype_data || []))
                if (type(it?.he_cap_phy) == 'array' && length(it.he_cap_phy) > 0 && (it.he_cap_phy[0] & 0x08))
                    has160 = true;
        }
    }
    return { freqs, country, has160, live_txpower, max_txpower };
}
function radioManagedDevices(c) {
    let devs = {}, order = [];
    for (let name in (type(cfg.target) == 'array' ? cfg.target : [])) {
        let s = c.get_all('wireless', name);
        if (!s || !valid(s.device, /^[a-zA-Z0-9_]+$/)) continue;
        if (!devs[s.device]) {
            devs[s.device] = { radio:s.device, targets:[] };
            push(order, s.device);
        }
        push(devs[s.device].targets, name);
    }
    return { devs, order };
}
function radioStatus(bus, radioName, targets) {
    let wireless = bus?.call('network.wireless', 'status', {}) || {};
    let r = wireless[radioName];
    let dev = null, live_channel = null, live_freq = null, st = 'down';
    if (!r) return { dev, live_channel, live_freq, status:'down', retry_failed:false };
    if (r.disabled) return { dev, live_channel, live_freq, status:'disabled', retry_failed:false };
    if (r.pending) st = 'pending';
    else if (!r.up) st = 'down';
    else {
        st = 'no-interface';
        let anyDfs = false, allEnabled = true, seen = 0;
        for (let net in (r.interfaces || [])) {
            if (index(targets, net.section) < 0) continue;
            seen++;
            if (!net.ifname) { allEnabled = false; st = 'no-interface'; continue; }
            if (!dev) dev = net.ifname;
            let b = bus.call('hostapd.' + net.ifname, 'get_status', {});
            if (type(b?.status) != 'string') { allEnabled = false; st = 'no-hostapd'; }
            else if (b.status === 'ENABLED') {
                if (live_channel == null && type(b.channel) == 'int') live_channel = b.channel;
                if (live_freq == null && type(b.freq) == 'int') live_freq = b.freq;
            } else if (b.status === 'DFS') {
                anyDfs = true; allEnabled = false;
                if (live_channel == null && type(b.channel) == 'int') live_channel = b.channel;
                if (live_freq == null && type(b.freq) == 'int') live_freq = b.freq;
            } else {
                allEnabled = false;
                st = substr('hostapd-' + lc(replace(b.status, /[^A-Za-z0-9]+/g, '-')), 0, 32);
            }
        }
        if (seen > 0) {
            if (allEnabled) st = 'serving';
            else if (anyDfs && st === 'no-interface') st = 'dfs';
            else if (anyDfs && (st === 'serving' || st === 'dfs')) st = 'dfs';
        }
    }
    return { dev, live_channel, live_freq, status:st, retry_failed:!!r.retry_setup_failed };
}
function radioStage(radioName, opts, before) {
    let dir = run + 'stage';
    fs.mkdir(dir, 0700);
    fs.mkdir(dir + '/delta', 0700);
    fs.unlink(dir + '/delta/wireless');
    write(dir + '/wireless', before);
    let c = uci.cursor(dir, dir + '/delta', dir + '/empty');
    ensure(c.get('wireless', radioName) == 'wifi-device', 'unknown-radio');
    ensure(c.set('wireless', radioName, 'channel', opts.channel), 'stage-failed');
    ensure(c.set('wireless', radioName, 'htmode', opts.htmode), 'stage-failed');
    for (let k in ['txpower', 'country']) {
        if (!exists(opts, k)) continue;
        if (opts[k] == null) {
            if (c.get('wireless', radioName, k) != null)
                ensure(c.delete('wireless', radioName, k), 'stage-failed');
        } else {
            ensure(c.set('wireless', radioName, k, opts[k]), 'stage-failed');
        }
    }
    ensure(c.commit('wireless'), 'stage-failed');
    fs.unlink(dir + '/delta/wireless');
    let check = uci.cursor(dir, dir + '/delta', dir + '/empty');
    ensure(check.get('wireless', radioName, 'channel') === opts.channel &&
        check.get('wireless', radioName, 'htmode') === opts.htmode, 'verify-stage');
    for (let k in ['txpower', 'country'])
        if (exists(opts, k))
            ensure((check.get('wireless', radioName, k) ?? null) === opts[k], 'verify-stage');
    let next = fs.readfile(dir + '/wireless');
    ensure(length(next) > 0, 'empty-stage');
    return next;
}
function radioAgent(q, s) {
    let c = uci.cursor();
    let managed = radioManagedDevices(c), devs = managed.devs, order = managed.order;
    let bus = require('ubus').connect();
    ensure(bus, 'no-ubus');
    if (q.phase === 'list') {
        let out = [];
        for (let rname in order) {
            let d = c.get_all('wireless', rname);
            if (!d || d['.type'] != 'wifi-device') continue;
            let band = d.band;
            if (band != '2g' && band != '5g') {
                let ch = int(d.channel || 0);
                band = ch >= 36 ? '5g' : '2g';
            }
            let st = radioStatus(bus, rname, devs[rname].targets);
            let hm = type(d.htmode) == 'string' ? d.htmode : null;
            let m = hm ? match(hm, /^(HT|VHT|HE|EHT)(20|40|80|160)$/) : null;
            let family = m ? m[1] : (band === '5g' ? 'HE' : 'HE');
            let width = m ? int(m[2]) : null;
            let info = radioWiphyInfo(band, st.dev);
            let channels = [];
            if (info) {
                let base = band === '2g' ? CH_2G : CH_5G;
                for (let ch in base) {
                    let f = info.freqs[ch];
                    if (f && f.ok) push(channels, { ch, freq:f.freq, dfs:f.dfs });
                }
            } else {
                let base = band === '2g' ? CH_2G : CH_5G;
                for (let ch in base)
                    push(channels, { ch, freq:radioFreq(band, ch), dfs:(band === '5g' && ch >= 52 && ch <= 144) });
            }
            let widths = band === '2g' ? [20, 40] : [20, 40, 80];
            if (band === '5g' && (width === 160 || !info || info.has160)) {
                // Only offer 160 MHz if at least one full 160 MHz block is allowed.
                let okMap = {};
                for (let item in channels) okMap[item.ch] = true;
                for (let blk in BLOCKS_5G['160']) {
                    let allOk = true;
                    for (let ch in blk) if (!okMap[ch]) allOk = false;
                    if (allOk) { push(widths, 160); break; }
                }
            }
            let txpower = valid(d.txpower, /^[0-9]{1,2}$/) && int(d.txpower) >= 0 && int(d.txpower) <= 30 ? int(d.txpower) : null;
            push(out, { radio:rname, band, channel:type(d.channel) == 'string' ? d.channel : 'auto',
                htmode:hm, width, family,
                country:valid(d.country, /^([A-Z]{2}|00)$/) ? d.country : (info?.country ?? null),
                txpower, live_txpower:info?.live_txpower ?? null, max_txpower:info?.max_txpower ?? null,
                dev:st.dev, live_channel:st.live_channel, live_freq:st.live_freq, status:st.status,
                channels, widths });
        }
        return { state:'radios', radios:out };
    }
    ensure(q.phase === 'set', 'invalid-radio-op');
    ensure(!s.pending, 'pending');
    clean(c);
    ensure(valid(q.radio, /^[a-zA-Z0-9_]+$/) && devs[q.radio], 'unknown-radio');
    let d = c.get_all('wireless', q.radio);
    ensure(d && d['.type'] == 'wifi-device', 'unknown-radio');
    let band = d.band;
    if (band != '2g' && band != '5g') {
        let ch = int(d.channel || 0);
        band = ch >= 36 ? '5g' : '2g';
    }
    ensure(band === '2g' || band === '5g', 'unsupported-band');
    let hm = match(q.htmode || '', /^(HT|VHT|HE|EHT)(20|40|80|160)$/);
    ensure(hm && type(q.htmode) == 'string', 'invalid-htmode');
    let width = int(hm[2]);
    ensure((band === '2g' && (width === 20 || width === 40)) ||
        (band === '5g' && index([20, 40, 80, 160], width) >= 0), 'invalid-htmode');
    ensure(type(q.channel) == 'string' && (q.channel === 'auto' || match(q.channel, /^[0-9]{1,3}$/)), 'invalid-channel');
    let hasTx = exists(q, 'txpower') && q.txpower != null;
    let txVal = null;
    if (hasTx) {
        let raw = type(q.txpower) == 'int' ? '' + q.txpower : q.txpower;
        ensure(type(raw) == 'string' && (raw === 'auto' || raw === '' ||
            (valid(raw, /^[0-9]{1,2}$/) && int(raw) >= 0 && int(raw) <= 30)), 'invalid-txpower');
        txVal = (raw === 'auto' || raw === '') ? null : '' + int(raw);
    }
    let hasCountry = exists(q, 'country') && q.country != null;
    let countryVal = null;
    if (hasCountry) {
        ensure(type(q.country) == 'string' &&
            (q.country === 'auto' || q.country === '' || valid(q.country, /^([A-Z]{2}|00)$/)), 'invalid-country');
        countryVal = (q.country === 'auto' || q.country === '') ? null : q.country;
    }
    let curTx = valid(d.txpower, /^[0-9]{1,2}$/) ? '' + int(d.txpower) : null;
    let curCountry = valid(d.country, /^([A-Z]{2}|00)$/) ? d.country : null;
    let countryChanging = hasCountry && countryVal !== curCountry;
    let chStr = q.channel;
    let curSt = radioStatus(bus, q.radio, devs[q.radio].targets);
    if (chStr !== 'auto') {
        let ch = int(chStr);
        let blk = radioBlock(band, ch, width);
        ensure(blk != null, 'invalid-channel-width');
        // Skip the old regulatory-domain check when country is changing; hostapd + rollback validates the new domain.
        let info = !countryChanging ? radioWiphyInfo(band, curSt.dev) : null;
        if (info) {
            if (band === '5g') {
                for (let sub in blk) ensure(info.freqs[sub]?.ok, 'channel-not-allowed');
            } else {
                ensure(info.freqs[ch]?.ok, 'channel-not-allowed');
                if (width === 40)
                    ensure((ch <= 9 && info.freqs[ch + 4]?.ok) || (ch >= 5 && info.freqs[ch - 4]?.ok),
                        'channel-not-allowed');
            }
        }
    }
    let effTx = hasTx ? (txVal != null ? int(txVal) : null) : (curTx != null ? int(curTx) : null);
    let effCountry = hasCountry ? countryVal : curCountry;
    if (d.channel === chStr && d.htmode === q.htmode && (!hasTx || curTx === txVal) &&
        (!hasCountry || curCountry === countryVal) && (curSt.status === 'serving' || curSt.status === 'dfs'))
        return { state:'unchanged', radio:q.radio, channel:chStr, htmode:q.htmode,
            txpower:effTx, country:effCountry,
            live_channel:curSt.live_channel, live_freq:curSt.live_freq };
    let before = fs.readfile(wireless);
    ensure(before, 'read-wireless');
    let stageOpts = { channel:chStr, htmode:q.htmode };
    if (hasTx) stageOpts.txpower = txVal;
    if (hasCountry) stageOpts.country = countryVal;
    let after = radioStage(q.radio, stageOpts, before);
    ensure(before === fs.readfile(wireless), 'concurrent-edit');
    write(wireless, after);
    reload();
    let last = { status:'down', live_channel:null, live_freq:null };
    for (let i = 0; i < 10; i++) {
        sleep(1000);
        last = radioStatus(bus, q.radio, devs[q.radio].targets);
        if (last.status === 'serving')
            return { state:'applied', radio:q.radio, channel:chStr, htmode:q.htmode,
                txpower:effTx, country:effCountry,
                live_channel:last.live_channel, live_freq:last.live_freq };
        if (last.status === 'dfs')
            return { state:'dfs-cac', radio:q.radio, channel:chStr, htmode:q.htmode,
                txpower:effTx, country:effCountry,
                live_channel:last.live_channel, live_freq:last.live_freq };
        if (last.retry_failed) break;
    }
    if (fs.readfile(wireless) === after) {
        write(wireless, before);
        reload();
    }
    return { state:'rolled-back', radio:q.radio, why:last.retry_failed ? 'setup-failed' : last.status };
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
    let minRev = q?.op === 'radio' ? 0 : 1;
    ensure((q?.v === 1 || q?.v === 2) && q.node === cfg.id && valid(q.epoch, /^[0-9a-f-]{36}$/) &&
        type(q.revision) == 'int' && q.revision >= minRev, 'invalid-request');
    ensure(!s.epoch || s.epoch === q.epoch, 'epoch-conflict');
    ensure(q.op === 'radio' || (q.revision >= s.revision && q.revision >= (s.failed || 0)), 'older-revision');
    if (q.op === 'radio') return radioAgent(q, s);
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
        command = '/usr/bin/dbclient -T -K 5 -I 20 -o BatchMode=yes ' +
            '-o StrictHostKeyChecking=yes -o PasswordAuthentication=no ' +
            '-i /etc/mesh-sync/key root@' + peer.host + ' ' + command;
    let pipe = fs.popen('exec ' + command + ' <' + path, 'r');
    let body = pipe && pipe.read(16384);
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

function radioSanitize(raw) {
    let out = [];
    for (let r in (type(raw) == 'array' ? slice(raw, 0, 8) : [])) {
        if (!valid(r?.radio, /^[a-zA-Z0-9_]{1,32}$/)) continue;
        let band = r.band === '2g' || r.band === '5g' ? r.band : null;
        if (!band) continue;
        let channel = r.channel === 'auto' || valid(r.channel, /^[0-9]{1,3}$/) ? r.channel : 'auto';
        let htmode = valid(r.htmode, /^(HT|VHT|HE|EHT)(20|40|80|160)$/) ? r.htmode : null;
        let width = type(r.width) == 'int' && index([20,40,80,160], r.width) >= 0 ? r.width : null;
        let family = valid(r.family, /^(HT|VHT|HE|EHT)$/) ? r.family : 'HE';
        let country = valid(r.country, /^([A-Z]{2}|00)$/) ? r.country : null;
        let txpower = type(r.txpower) == 'int' && r.txpower >= 0 && r.txpower <= 30 ? r.txpower : null;
        let live_txpower = type(r.live_txpower) == 'int' && r.live_txpower >= 0 && r.live_txpower <= 36 ? r.live_txpower : null;
        let max_txpower = type(r.max_txpower) == 'int' && r.max_txpower >= 0 && r.max_txpower <= 36 ? r.max_txpower : null;
        let dev = valid(r.dev, /^[a-zA-Z0-9_.-]{1,15}$/) ? r.dev : null;
        let live_channel = type(r.live_channel) == 'int' && r.live_channel >= 1 && r.live_channel <= 233 ? r.live_channel : null;
        let live_freq = type(r.live_freq) == 'int' && r.live_freq >= 2400 && r.live_freq <= 7125 ? r.live_freq : null;
        let status = valid(r.status, /^[a-z0-9-]{1,32}$/) ? r.status : 'unknown';
        let channels = [];
        for (let c in (type(r.channels) == 'array' ? slice(r.channels, 0, 64) : []))
            if (type(c?.ch) == 'int' && c.ch >= 1 && c.ch <= 233 && type(c.freq) == 'int')
                push(channels, { ch:c.ch, freq:c.freq, dfs:!!c.dfs });
        let widths = [];
        for (let w in (type(r.widths) == 'array' ? slice(r.widths, 0, 8) : []))
            if (type(w) == 'int' && index([20,40,80,160], w) >= 0) push(widths, w);
        push(out, { radio:r.radio, band, channel, htmode, width, family, country,
            txpower, live_txpower, max_txpower, dev,
            live_channel, live_freq, status, channels, widths });
    }
    return out;
}
function radioFetch(d, peer) {
    let r = request(peer, { v:1, epoch:d.epoch, revision:d.revision, op:'radio', phase:'list' });
    if (r.state !== 'radios') return { id:peer.id, state:r.state, radios:[] };
    let radios = radioSanitize(r.radios);
    save(run + 'radios-' + peer.id + '.json', { at:now(), radios });
    return { id:peer.id, state:'radios', radios };
}
function radioList(d, list, targetId) {
    if (targetId != null && targetId !== '') {
        ensure(valid(targetId, idRE), 'invalid-node');
        let peer = filter(list, p => p.id === targetId)[0];
        ensure(peer, 'unknown-node');
        let r = radioFetch(d, peer);
        return { state:r.state, id:peer.id, radios:r.radios };
    }
    let nodes = {};
    for (let peer in list) nodes[peer.id] = radioFetch(d, peer);
    return { state:'radios', nodes };
}
function radioSet(d, list, data) {
    ensure(valid(data?.id, idRE), 'invalid-node');
    ensure(valid(data.radio, /^[a-zA-Z0-9_]{1,32}$/), 'unknown-radio');
    ensure(type(data.channel) == 'string' && (data.channel === 'auto' || match(data.channel, /^[0-9]{1,3}$/)), 'invalid-channel');
    ensure(valid(data.htmode, /^(HT|VHT|HE|EHT)(20|40|80|160)$/), 'invalid-htmode');
    let peer = filter(list, p => p.id === data.id)[0];
    ensure(peer, 'unknown-node');
    let msg = { v:1, epoch:d.epoch, revision:d.revision, op:'radio', phase:'set',
        radio:data.radio, channel:data.channel, htmode:data.htmode };
    if (exists(data, 'txpower') && data.txpower != null) {
        let raw = type(data.txpower) == 'int' ? '' + data.txpower : data.txpower;
        ensure(type(raw) == 'string' && (raw === 'auto' || raw === '' ||
            (valid(raw, /^[0-9]{1,2}$/) && int(raw) >= 0 && int(raw) <= 30)), 'invalid-txpower');
        msg.txpower = (raw === 'auto' || raw === '') ? 'auto' : '' + int(raw);
    }
    if (exists(data, 'country') && data.country != null) {
        ensure(type(data.country) == 'string' &&
            (data.country === 'auto' || data.country === '' || valid(data.country, /^([A-Z]{2}|00)$/)), 'invalid-country');
        msg.country = data.country === '' ? 'auto' : data.country;
    }
    let res = request(peer, msg);
    if (res.state === 'applied' || res.state === 'dfs-cac' || res.state === 'unchanged') {
        radioFetch(d, peer);
        if (res.state === 'applied' && cfg.steering === 'active') distribute(d, list);
    }
    return { state:res.state, id:peer.id, radio:data.radio, channel:data.channel, htmode:data.htmode,
        txpower:res.txpower ?? null, country:res.country ?? null,
        live_channel:res.live_channel ?? null, live_freq:res.live_freq ?? null, why:res.why ?? null };
}

function web(d, list) {
    let a = job.action, data = job.data;
    if (a === 'radio-list') return radioList(d, list, data?.id);
    if (a === 'radio-set') return radioSet(d, list, data);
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
        fs.unlink(run + 'radios-' + id + '.json');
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
function appendSteerLog(entry) {
    let log;
    try { log = read(run + 'steer-log'); } catch (e) { log = null; }
    if (!log || type(log.items) != 'array') log = { items:[] };
    push(log.items, entry);
    if (length(log.items) > 32) shift(log.items);
    save(run + 'steer-log', log);
}

function steerController(d, list) {
    let q;
    try { q = read(run + 'steer'); } catch (e) { fs.unlink(run + 'steer'); die(e); }
    fs.unlink(run + 'steer');
    if (!q) return { state:'idle' };
    ensure(cfg.steering === 'active', 'steering-not-enabled');
    if (q.revision !== d.revision || type(q.at) != 'int' || now() - q.at > 3) {
        if (type(q.mac) == 'string' && type(q.from) == 'string' && type(q.to) == 'string')
            appendSteerLog({ at:now(), mac:q.mac, from:q.from, to:q.to, revision:d.revision, state:'stale-request' });
        ensure(false, 'stale-request');
    }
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
    appendSteerLog(result);
    return result;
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
    acquire(cmd === 'steer' ? 'steer' : 'controller');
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
    if (job && !firstReady()) {
        let localOnly = [{ id:cfg.id, host:'local' }];
        return web(d, job.action === 'radio-list' || job.action === 'radio-set' ? localOnly : []);
    }
    let list = peers();
    if (cmd === 'radios') return radioList(d, list, ARGV[1]);
    if (cmd === 'radio-set') {
        ensure(length(ARGV) >= 5 && length(ARGV) <= 7, 'usage-radio-set');
        let req = { id:ARGV[1], radio:ARGV[2], channel:ARGV[3], htmode:ARGV[4] };
        if (length(ARGV) >= 6 && ARGV[5] !== '-') req.txpower = ARGV[5];
        if (length(ARGV) >= 7 && ARGV[6] !== '-') req.country = ARGV[6];
        return radioSet(d, list, req);
    }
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
    if (cmd == 'reconcile') {
        distribute(d, list);
        for (let peer in list)
            if (!fs.stat(run + 'radios-' + peer.id + '.json')) radioFetch(d, peer);
    }
    return result;
}

try {
    if (cmd == 'web') {
        let queuePath = fs.stat(run + 'queue') ? run + 'queue' : null;
        if (!queuePath) {
            let jobsDir = run + 'jobs';
            let files = sort(filter(fs.lsdir(jobsDir) || [], f => match(f, /\.json$/)));
            let bestAt = null;
            for (let f in files) {
                let p = jobsDir + '/' + f, st = fs.stat(p);
                if (!st) continue;
                let t = st.mtime;
                if (bestAt == null || t < bestAt) { bestAt = t; queuePath = p; }
            }
        }
        if (!queuePath) exit(0);
        try { job = read(queuePath); } catch (e) { fs.unlink(queuePath); exit(0); }
        if (!job) exit(0);
        let result;
        try {
            ensure(now() - job.at < 120, 'job-expired');
            result = controller();
        } catch (e) {
            if (reason == 'busy') exit(0);
            result = { state:reason };
        }
        let replyObj = { id:job.id, result, at:now() };
        if (valid(job.id, /^[a-zA-Z0-9_-]{1,64}$/)) {
            let repliesDir = run + 'replies';
            fs.mkdir(repliesDir, 0700);
            save(repliesDir + '/' + job.id + '.json', replyObj);
            let cur = now(), rfiles = filter(fs.lsdir(repliesDir) || [], f => match(f, /\.json$/));
            for (let rf in rfiles) {
                let rp = repliesDir + '/' + rf, rdata = null;
                try { rdata = read(rp); } catch (e) {}
                if (!rdata || (type(rdata.at) == 'int' && cur - rdata.at > 300)) fs.unlink(rp);
            }
        }
        save(run + 'reply', { id:job.id, result });
        fs.unlink(queuePath);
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
