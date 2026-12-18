'use strict';
'require view';
'require poll';
'require rpc';
'require ui';

const read = rpc.declare({ object:'meshmon', method:'status', reject:true });

const readRoaming = rpc.declare({ object:'meshmon', method:'roaming', reject:true });
const editNode = rpc.declare({ object:'meshsync', method:'edit_node',
    params:['id','label','parent','port','min_mbps','roam_disabled','canary'], reject:true });
const saveClientRule = rpc.declare({ object:'meshsync', method:'client_rule',
    params:['mac','name','steer','prefer'], reject:true });
const setRoamProfile = rpc.declare({ object:'meshsync', method:'set_roam', params:['profile'], reject:true });
const reconnectStreams = rpc.declare({ object:'meshsync', method:'reconnect', reject:true });

function el(tag, cls, text) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text != null) node.textContent = text;
    return node;
}
function table(headers, rows) {
    const t = el('table', 'table cbi-section-table');
    const header = t.createTHead().insertRow();
    header.className = 'tr table-titles';
    for (const title of headers) header.append(el('th', 'th', title));
    const body = t.createTBody();
    for (const fields of rows) {
        const tr = body.insertRow();
        tr.className = 'tr cbi-section-table-row';
        fields.forEach((v, i) => {
            const td = tr.insertCell();
            td.className = 'td';
            td.dataset.title = headers[i];
            td.append(v == null ? '—' : v);
        });
    }
    if (!rows.length) {
        const td = body.insertRow().insertCell();
        td.colSpan = headers.length;
        td.append(el('em', '', 'No current readings'));
    }
    return t;
}
function display(x, unit) { return x == null ? '—' : x + unit; }
function speed(l) { return l?.carrier === false ? 'Down' : display(l?.speed_mbps, ' Mbps'); }
function rate(k) { return k == null ? '—' : (k / 1000).toFixed(1); }
function alerts(n) {
    const items = [];
    if (n.uplink === 'slow') items.push('Below ' + n.min_mbps + ' Mbps');
    if (n.uplink === 'down') items.push('Uplink down');
    if (n.uplink === 'unmapped') items.push('Check uplink port');
    if (n.weak) items.push(n.weak + ' weak signal' + (n.weak === 1 ? '' : 's'));
    if (n.roam_disabled) items.push('Roaming paused');
    if (!items.length) return '—';
    const list = el('div');
    for (const text of items) {
        const line = el('div');
        line.append(el('strong', 'label warning', text));
        list.append(line);
    }
    return list;
}
const REASONS = {
    'radio-disabled':'radio disabled', 'radio-down':'radio down', 'radio-pending':'radio starting',
    'no-interface':'no interface', 'no-hostapd':'hostapd missing', 'no-bssid':'no BSSID',
    'ssid-mismatch':'other SSID', 'not-configured':'section not active', 'hostapd-dfs':'DFS channel check'
};
function syncState(s) {
    const text = 'r' + s.revision + ' · ' + s.state + ' · ' + s.age + 's ago';
    if (!s.missing?.length) return text;
    const box = el('div', '', text);
    for (const m of s.missing)
        box.append(el('div', 'label warning', m.section + ': ' + (REASONS[m.why] || m.why)));
    return box;
}
function path(n, nodes) {
    const seen = new Set([n.id]), parts = [];
    while (n.parent) {
        if (seen.has(n.parent)) return 'Check parent';
        seen.add(n.parent);
        n = nodes.find(p => p.id === n.parent);
        if (!n) return 'Unknown parent';
        parts.unshift(n.label);
    }
    return parts.join(' → ') || 'Root';
}
function stationCell(mac, name, ip) {
    if (!name && !ip) return mac;
    const box = el('div');
    if (name) box.append(el('strong', '', name));
    const sub = [mac, ip].filter(Boolean).join(' · ');
    box.append(el('div', '', sub));
    return box;
}
function editClientRule(c, nodes, onDone) {
    const wrap = el('div');
    const nameRow = el('div', 'cbi-value'), nameInput = el('input', 'cbi-input-text');
    nameInput.id = 'mesh-cli-name';
    nameInput.value = c.name || '';
    nameInput.placeholder = 'Optional device name';
    nameRow.append(el('label', 'cbi-value-title', 'Device name'), el('div', 'cbi-value-field'));
    nameRow.lastElementChild.append(nameInput);
    const steerRow = el('div', 'cbi-value'), steerBox = el('input');
    steerBox.type = 'checkbox';
    steerBox.id = 'mesh-cli-steer';
    steerBox.checked = c.steer !== false;
    steerRow.append(el('label', 'cbi-value-title', 'Mesh steering'), el('div', 'cbi-value-field'));
    steerRow.lastElementChild.append(steerBox, ' Allow controller to steer this device');
    const prefRow = el('div', 'cbi-value'), prefSel = el('select', 'cbi-input-select');
    prefSel.id = 'mesh-cli-prefer';
    prefSel.add(new Option('Automatic (best AP)', ''));
    for (const n of nodes) prefSel.add(new Option(n.label, n.id));
    prefSel.value = c.prefer || '';
    prefRow.append(el('label', 'cbi-value-title', 'Preferred AP'), el('div', 'cbi-value-field'));
    prefRow.lastElementChild.append(prefSel);
    wrap.append(el('p', '', c.mac + (c.ip ? ' · ' + c.ip : '')), nameRow, steerRow, prefRow);
    const actions = el('div', 'right');
    const cancel = el('button', 'cbi-button cbi-button-neutral', 'Cancel');
    cancel.type = 'button';
    cancel.onclick = () => ui.hideModal();
    const save = el('button', 'cbi-button cbi-button-apply', 'Save');
    save.type = 'button';
    save.onclick = async () => {
        save.disabled = true;
        try {
            const r = await saveClientRule(c.mac, nameInput.value.trim(), steerBox.checked, prefSel.value);
            if (r?.error) throw Error(r.error);
            ui.hideModal();
            onDone();
        } catch (e) {
            save.disabled = false;
            ui.addNotification(null, el('p', '', 'Could not save client rule: ' + e.message), 'danger');
        }
    };
    actions.append(cancel, ' ', save);
    ui.showModal('Client preferences', [wrap, actions]);
}
function clients(nodes, onRuleSaved, allNodes) {
    const rows = [];
    const lookup = allNodes || nodes;
    for (const n of nodes) {
        if (!n.radios) continue;
        for (const c of n.clients || []) {
            const r = n.radios.find(r => (r.devices || [r.dev]).includes(c.dev));
            rows.push({ n, c, r });
        }
    }
    rows.sort((a,b) => (a.c.signal_dbm ?? 0) - (b.c.signal_dbm ?? 0));
    const labelOf = id => lookup.find(x => x.id === id)?.label || id;
    return table(['Station', 'AP', 'Radio', 'Signal', 'TX / RX Mbps', 'Steering'],
        rows.map(({n,c,r}) => {
            const pref = el('div');
            if (c.steer === false) pref.append(el('span', 'label warning', 'Off'), ' ');
            else if (c.prefer) pref.append(el('span', 'label notice', 'Prefer ' + labelOf(c.prefer)), ' ');
            if (onRuleSaved) {
                const b = el('button', 'cbi-button cbi-button-neutral', 'Rule');
                b.type = 'button';
                b.onclick = () => editClientRule(c, lookup, onRuleSaved);
                pref.append(b);
            } else if (!pref.childNodes.length) {
                pref.textContent = 'Auto';
            }
            const radio = r?.channel != null ? c.dev + ' · ch ' + r.channel : c.dev;
            return [stationCell(c.mac, c.name, c.ip), n.label, radio,
                el('span', c.weak ? 'label warning' : '', display(c.signal_dbm, ' dBm')),
                rate(c.tx_kbps) + ' / ' + rate(c.rx_kbps), pref];
        }));
}

// Inputs are locally measured channel blocks. Never infer regulatory permission
// or a full bonded channel from the reported primary frequency alone.
function rankSurvey(s, nodes, now) {
    const n = nodes.find(n => n.id === s.node);
    const radio = n?.radios?.find(r => (r.devices || [r.dev]).includes(s.dev));
    const widthOK = w => [20, 40, 80, 160].includes(w);
    const percent = v => Number.isFinite(v) && v >= 0 && v <= 100;
    const validBlock = b => Number.isInteger(b.center) && b.center >= 2400 && b.center <= 7125 &&
        widthOK(b.width);
    if (!radio || s.primary !== radio.frequency_mhz || !widthOK(s.width) ||
        !Number.isInteger(s.measured) || now < s.measured || now - s.measured > 900 ||
        !/^[A-Z]{2}$/.test(s.country) || s.country.length !== 2 ||
        !Array.isArray(s.channels) || s.channels.length > 64 ||
        !Array.isArray(s.neighbors) || s.neighbors.length > 256 ||
        !s.neighbors.every(b => validBlock(b) && Number.isFinite(b.dbm) && b.dbm >= -127 && b.dbm < 0))
        throw Error('Check the AP, current frequency, country, measurements and survey time.');
    const band = f => f < 3000 ? 2 : f < 5925 ? 5 : 6;
    const seen = new Set(), scores = [];
    for (const c of s.channels) {
        if (c.allowed !== true || c.dfs !== false || c.width !== s.width) continue;
        if (!validBlock(c) || !Number.isInteger(c.primary) || band(c.primary) !== band(s.primary) ||
            Math.abs(c.primary - c.center) > (s.width-20)/2 ||
            (c.primary - c.center + (s.width-20)/2) % 20 !== 0 ||
            !percent(c.busy) || seen.has(c.primary)) throw Error('Incomplete or ambiguous channel evidence.');
        seen.add(c.primary);
        let overlap = 0;
        for (const b of s.neighbors) {
            const shared = Math.max(0, Math.min(c.center + c.width/2, b.center + b.width/2) -
                Math.max(c.center - c.width/2, b.center - b.width/2));
            const weight = Math.max(0, Math.min(1, (b.dbm + 90) / 40));
            overlap += weight * shared / c.width;
        }
        overlap = Math.min(1, overlap);
        const cost = 0.5 * c.busy/100 + 0.4 * overlap + (c.primary === s.primary ? 0 : 0.1);
        scores.push({ primary:c.primary, center:c.center, busy:c.busy, overlap, cost });
    }
    const current = scores.find(c => c.primary === s.primary);
    if (!current || scores.length < 2) throw Error('Need the current channel and an eligible alternative.');
    scores.sort((a,b) => a.cost-b.cost);
    const best = scores[0], gain = current.cost-best.cost;
    // A tie between different blocks holds. Primaries inside one block share its evidence.
    const tie = scores.some(c => c !== best && c.center !== best.center && c.cost-best.cost <= 1e-9);
    const change = gain >= 0.10-1e-9 && !tie && best.center !== current.center;
    return { scores, choice:change ? best.primary : current.primary, change };
}

function showSurvey(box, survey, nodes, title) {
    try {
        const result = rankSurvey(survey, nodes, Math.floor(Date.now()/1000));
        box.append(el('h4', '', title || (survey.node + ' · ' + survey.dev + ' · ' + survey.country + ' · ' + survey.width + ' MHz')),
            el('p', '', (result.change ? 'Review candidate ' : 'Hold ') + result.choice + ' MHz'),
            table(['Primary MHz','Busy','Weighted overlap','Cost'], result.scores.map(c =>
                [c.primary, c.busy + '%', c.overlap.toFixed(2), c.cost.toFixed(3)])));
    } catch (e) {
        if (title) box.append(el('h4', '', title));
        box.append(el('p', 'alert-message warning', 'Hold current channel. ' + e.message));
    }
}

function advice(box, nodes, survey, setSurvey) {
    const radios = [];
    for (const node of nodes) for (const radio of node.radios || []) radios.push({node,radio});
    box.append(el('h3', '', 'Radio advice'),
        el('p', '', 'Shared primary frequencies are a reason to measure. Width, signal and airtime determine actual overlap.'),
        table(['AP','Interface','Channel','MHz','Busy','Same primary on'], radios.map(({node,radio}) => {
            const peers = radios.filter(p => p.node.id !== node.id && p.radio.frequency_mhz === radio.frequency_mhz);
            return [node.label, radio.dev, radio.channel, radio.frequency_mhz, display(radio.busy_pct, '%'),
                peers.map(p => p.node.label).join(', ') || '—'];
        })));
    // Surveys run by an operator with mesh-radio on the AP and streamed by its agent.
    const live = [];
    for (const n of nodes) for (const s of n.rf || []) live.push({ n, s });
    box.append(el('h3', '', 'Measured surveys'),
        el('p', '', 'From mesh-radio survey on each AP, up to 15 minutes old. Change one AP at a time and survey again before the next.'));
    if (!live.length)
        box.append(el('p', '', 'No recent survey. Run mesh-radio survey on an AP off-peak to compare channels.'));
    for (const { n, s } of live) {
        const measured = Math.floor(Date.now()/1000) - s.age_s - (n.age || 0);
        showSurvey(box, { ...s, node:n.id, measured }, nodes,
            n.label + ' · ' + s.dev + ' · ' + (s.country || '—') + ' · ' + s.width + ' MHz · ' +
            (s.age_s + (n.age || 0)) + 's old · ' + s.neighbors.length + ' neighbouring radios');
    }
    box.append(el('h3', '', 'Compare a measured survey'),
        el('p', '', 'Local JSON only. Check allowed channels and width against the AP first. DFS blocks are excluded. This page cannot change channels.'));
    const input = el('input', 'cbi-input-file');
    input.type = 'file';
    input.accept = '.json';
    input.onchange = async () => {
        const f = input.files[0];
        if (!f) return;
        try {
            if (f.size > 65536) throw Error();
            setSurvey(JSON.parse(await f.text()));
        } catch (_) { setSurvey({}); }
    };
    box.append(input);
    if (!survey) return box.append(el('p', '', 'Hold current channels until comparable measurements are available.'));
    showSurvey(box, survey, nodes);
}

function roaming(box, data, nodes, onRefresh) {
    const active = data?.mode === 'active';
    box.append(el('h3', '', active ? 'Roaming · Active steering' : 'Roaming · Shadow mode'),
        el('p', '', active ?
            'The controller is the only steering authority. It sends voluntary 802.11v requests (up to 3 ranked targets, adaptive per-client thresholds and sticky-client freeze), never a forced disconnect.' :
            'Observation only. Existing steering settings stay in control. A suggestion sends no request.'));
    if (!data || data.unavailable || !data.revision) {
        box.append(el('p', 'alert-message warning', 'Waiting for the roaming worker and a published profile.'));
        return;
    }
    const label = id => nodes.find(n => n.id === id)?.label || id;
    const controls = el('div', 'cbi-value');
    const sel = el('select', 'cbi-input-select');
    sel.id = 'mesh-roam-profile';
    for (const [val, txt] of [['sensitive','Sensitive (2 samples, -68 dBm, 5 dB)'],
        ['normal','Normal (3 samples, -70 dBm, 6 dB)'], ['lazy','Lazy (5 samples, -74 dBm, 8 dB)']])
        sel.add(new Option(txt, val));
    sel.value = data.profile || 'normal';
    sel.onchange = async () => {
        try {
            const r = await setRoamProfile(sel.value);
            if (r?.error) throw Error(r.error);
            ui.addNotification(null, el('p', '', 'Roaming sensitivity set to ' + sel.value + '.'), 'info');
            onRefresh();
        } catch (e) { ui.addNotification(null, el('p', '', 'Profile update failed: ' + e.message), 'danger'); }
    };
    const reconn = el('button', 'cbi-button cbi-button-neutral', 'Reconnect streams');
    reconn.type = 'button';
    reconn.onclick = async () => {
        reconn.disabled = true;
        try {
            const r = await reconnectStreams();
            if (r?.error) throw Error(r.error);
            ui.addNotification(null, el('p', '', 'Monitoring streams restarted.'), 'info');
            onRefresh();
        } catch (e) { ui.addNotification(null, el('p', '', 'Reconnect failed: ' + e.message), 'danger'); }
        finally { reconn.disabled = false; }
    };
    controls.append(el('label', 'cbi-value-title', 'Sensitivity'), el('div', 'cbi-value-field'));
    controls.lastElementChild.append(sel, ' ', reconn);
    box.append(el('p', '', 'Profile r' + data.revision + ' · sensitivity ' + (data.profile || 'normal') +
        (active ? ' · AP measurements from ' : ' · usteer data from ') +
        (data.sources.map(label).join(', ') || 'no APs')), controls);
    if (active) {
        const mismatched = nodes.filter(n => n.steering === 'shadow').map(n => n.label);
        if (mismatched.length)
            box.append(el('p', 'alert-message warning', 'Steering mode mismatch — ' + mismatched.join(', ') +
                ' still reporting shadow mode. Switch them on their Mesh node page, then select Reconnect streams.'));
    }
    if (data.trial) {
        const t = data.trial;
        box.append(el('h3', '', 'Last operator trial'),
            table(['Station','From','To','Observed result','Age'],
                [[t.mac, label(t.from), label(t.to), t.state, display(t.age, 's')]]),
            el('p', '', 'Authorization alone does not establish traffic recovery. Check the separate probe recording.'));
    }
    if (data.excluded.length)
        box.append(el('p', 'alert-message warning', 'Excluded from comparison — ' + data.excluded.map(label).join(', ') +
            '. Check agent version, synchronization status, maintenance and wired links.'));
    box.append(el('h3', '', 'Current decisions'),
        el('p', '', 'RSSI is measured by the serving AP. Gain compares paired client beacon reports. Adaptive thresholds adjust per client after failed or clean roams.'),
        table(['Station', 'Serving AP', 'RSSI', active ? 'Limits' : 'usteer state', 'Candidate', 'Gain', 'Decision'],
            data.clients.map(c => {
                const badge = c.reason === 'would suggest' ?
                    el('strong', 'label success', c.fallback ? 'would suggest (2.4G fallback)' : c.reason) :
                    ['sticky client freeze', 'refusal backoff', 'steering disabled'].includes(c.reason) ?
                        el('span', 'label warning', c.reason) : c.reason;
                const col4 = active ? (c.thresh != null ? c.thresh + ' dBm / ' + (c.min_gain ?? 6) + ' dB' : '—') : c.baseline;
                return [stationCell(c.mac, c.name, c.ip), label(c.source), display(c.signal, ' dBm'), col4,
                    label(c.to), display(c.gain, ' dB'), badge];
            })),
        ...(active ? [el('h3', '', 'Transition requests'),
            el('p', '', 'Submitted means the source AP sent the request. Whether the client moved shows under Recent outcomes.'),
            table(['Age', 'Station', 'From', 'To', 'Result'],
                (data.steers || []).slice().reverse().map(x => [display(x.age, 's'), stationCell(x.mac, x.name, null),
                    label(x.from), label(x.to), x.state]))] : []),
        el('h3', '', 'Recent outcomes'),
        el('p', '', 'Moves are observed associations. Their cause and end-to-end service recovery are unknown.'),
        table(['Age', 'Station', 'Observation', 'From', 'To'],
            data.history.slice().reverse().map(e => [display(data.seen-e.at, 's'), stationCell(e.mac, e.name, null),
                e.kind, label(e.from), label(e.to)])));
}

return view.extend({
    handleSaveApply:null, handleSave:null, handleReset:null,
    render() {
        const root = el('div'), head = el('h2', '', 'Mesh topology'), summary = el('p'),
            tabs = el('ul', 'cbi-tabmenu'), content = el('div', 'cbi-section');
        root.append(head, summary, tabs, content);
        let mode = 'Topology', selected, shadow, survey, nodes = [], failed = false;
        for (const label of ['Topology', 'Clients', 'Roaming', 'Radio advice']) {
            const li = el('li'), a = el('a', '', label);
            a.href = '#';
            a.onclick = e => { e.preventDefault(); mode = label; draw(); if (mode === 'Roaming') refresh(); };
            li.append(a);
            tabs.append(li);
        }
        function draw() {
            for (const li of tabs.children)
                li.className = li.textContent === mode ? 'cbi-tab' : 'cbi-tab-disabled';
            content.replaceChildren();
            if (failed) {
                summary.textContent = 'Controller unavailable. Retrying…';
                return;
            }
            summary.textContent = nodes.filter(n => n.radios).length + ' of ' + nodes.length + ' reporting';
            if (!nodes.length) {
                content.append(el('p', '', 'Configure /etc/config/meshmon and start meshmon.'));
                return;
            }
            if (mode === 'Radio advice') return advice(content, nodes, survey, s => { survey = s; draw(); });
            if (mode === 'Roaming') return roaming(content, shadow, nodes, refresh);
            if (mode === 'Clients') {
                content.append(el('h3', '', 'Connected clients'),
                    el('p', '', 'Weakest signal first. AP transmit and receive rates are PHY rates. Up to 64 stations per reporting AP.'),
                    clients(nodes, refresh, nodes));
                return;
            }
            const n = nodes.find(item => item.id === selected) || nodes[0];
            selected = n.id;
            content.append(table(['Access point', 'Configured path', 'Uplink', 'Status', 'SSID sync', 'Alerts'],
                nodes.map(item => {
                    const b = el('button', 'cbi-button ' + (item === n ? 'cbi-button-action' : 'cbi-button-neutral'), item.label);
                    b.type = 'button';
                    b.dataset.id = item.id;
                    b.onclick = () => { selected = item.id; draw(); };
                    const link = item.links?.find(l => l.dev === item.port);
                    const port = (item.port || 'Unset') + (item.inferred ? ' (inferred)' : '');
                    const st = [item.state + (item.age == null ? '' : ' · ' + item.age + 's ago'),
                        item.steering ? item.steering : null].filter(Boolean).join(' · ');
                    return [b, path(item, nodes), item.parent ? port + ' · ' + speed(link) : '—',
                        st, item.sync ? syncState(item.sync) : null, alerts(item)];
                })));
            const observed = nodes.filter(item => item.observed);
            if (observed.length) {
                content.append(el('h3', '', 'Learned wired paths'),
                    el('p', 'cbi-section-descr', 'Inferred from recent Ethernet forwarding records. Intermediate switches may be invisible. Saved wiring stays unchanged until applied.'),
                    table(['Access point', 'Upstream AP', 'Upstream port', 'AP port', 'Evidence'],
                        observed.map(item => {
                            const o = item.observed;
                            let ev = o.mismatch ? 'Inferred · check saved wiring' : o.state;
                            if (o.state === 'inferred' && o.mismatch && o.parent) {
                                const box = el('div');
                                box.append(el('span', '', ev), ' ');
                                const apply = el('button', 'cbi-button cbi-button-action', 'Apply');
                                apply.type = 'button';
                                apply.onclick = async () => {
                                    apply.disabled = true;
                                    try {
                                        const r = await editNode(item.id, undefined, o.parent, o.port || '', undefined, undefined, undefined);
                                        if (r?.error) throw Error(r.error);
                                        ui.addNotification(null, el('p', '', 'Updated saved wiring for ' + item.label + '.'), 'info');
                                        refresh();
                                    } catch (e) {
                                        apply.disabled = false;
                                        ui.addNotification(null, el('p', '', 'Update failed: ' + e.message), 'danger');
                                    }
                                };
                                box.append(apply);
                                ev = box;
                            }
                            return [item.label, nodes.find(x => x.id === o.parent)?.label ?? '—',
                                o.parent_port ?? '—', o.port ?? '—', ev];
                        })));
            }
            content.append(el('h3', '', n.label));
            if (!n.radios) {
                content.append(el('p', '', n.state === 'stale' ? 'No fresh telemetry.' : 'Waiting for first sample.'));
                return;
            }
            content.append(el('p', '', [n.board, n.release && 'OpenWrt ' + n.release].filter(Boolean).join(' · ')),
                table(['Radio interfaces', 'MHz', 'Channel', 'Noise', 'Associated', 'Busy', 'Last 30 samples'],
                    n.radios.map(r => {
                        const chart = el('span');
                        let count = 0;
                        for (const h of n.history || []) {
                            const v = h[r.dev];
                            const bar = el('span', '', v == null ? '·' : '▁▂▃▄▅▆▇█'[Math.min(7, Math.floor(v / 12.5))]);
                            bar.title = display(v, '%');
                            if (count++ === 15) chart.append(el('wbr'));
                            chart.append(bar);
                        }
                        return [(r.devices || [r.dev]).join(', '), r.frequency_mhz, r.channel,
                            display(r.noise_dbm, ' dBm'), r.associated,
                            r.busy_pct == null ? null : r.busy_pct.toFixed(1) + '%', chart];
                    })),
                table(['Ethernet', 'Speed', 'Duplex'], n.links.map(l => [l.dev, speed(l), l.duplex])),
                clients([n], refresh, nodes));
            if (n.warnings?.length) content.append(el('p', '', 'Missing readings — ' + n.warnings.join(', ')));
        }
        async function refresh() {
            try {
                const data = await read();
                shadow = mode === 'Roaming' ? await readRoaming().catch(() => null) : null;
                if (!Array.isArray(data.nodes)) throw Error();
                nodes = data.nodes;
                failed = false;
                const focus = content.contains(document.activeElement) && document.activeElement.dataset.id;
                if (mode === 'Radio advice' && document.activeElement?.type === 'file') return;
                draw();
                if (focus) for (const b of content.querySelectorAll('button'))
                    if (b.dataset.id === focus) b.focus({ preventScroll:true });
            } catch (_) { failed = true; draw(); }
        }
        poll.add(refresh, 3);
        refresh();
        return root;
    }
});
