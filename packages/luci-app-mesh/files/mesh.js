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
const syncSubmit = rpc.declare({ object:'meshsync', method:'submit', params:['action','payload'], reject:true });
const syncResult = rpc.declare({ object:'meshsync', method:'result', params:['id'], reject:true });

async function runSync(action, payload) {
    const r = await syncSubmit(action, JSON.stringify(payload || {}));
    if (r?.error) throw Error(r.error);
    if (!r?.id) throw Error('queue-failed');
    for (let i = 0; i < 60; i++) {
        await new Promise(ok => setTimeout(ok, 500));
        const res = await syncResult(r.id);
        if (res?.state && res.state !== 'running') return res;
    }
    throw Error('timeout');
}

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

const BLOCKS_5G = {
    40: [[36,40],[44,48],[52,56],[60,64],[100,104],[108,112],[116,120],[124,128],[132,136],[140,144],[149,153],[157,161]],
    80: [[36,40,44,48],[52,56,60,64],[100,104,108,112],[116,120,124,128],[132,136,140,144],[149,153,157,161]],
    160: [[36,40,44,48,52,56,60,64],[100,104,108,112,116,120,124,128]]
};

function blockChannels(band, ch, width) {
    if (band === '2g') return [ch];
    if (width === 20) return [ch];
    const list = BLOCKS_5G[width];
    return list ? (list.find(b => b.includes(ch)) || null) : null;
}

function validChannelsFor(info, width) {
    const byCh = new Map((info.channels || []).map(c => [c.ch, c]));
    const out = [];
    for (const c of info.channels || []) {
        const blk = blockChannels(info.band, c.ch, width);
        if (!blk) continue;
        if (info.band === '5g') {
            if (!blk.every(s => byCh.has(s))) continue;
            const dfs = blk.some(s => byCh.get(s)?.dfs);
            out.push({ ch:c.ch, freq:c.freq, dfs });
        } else {
            if (width === 40 && !byCh.has(c.ch + 4) && !byCh.has(c.ch - 4)) continue;
            out.push({ ch:c.ch, freq:c.freq, dfs:false });
        }
    }
    return out;
}

function openRadioModal(node, info, preChannel, onDone) {
    const family = info.family || 'HE';
    const widths = (info.widths && info.widths.length) ? info.widths : (info.band === '2g' ? [20, 40] : [20, 40, 80]);
    const wSel = el('select', 'cbi-input-select');
    wSel.id = 'mesh-radio-width';
    for (const w of widths) {
        const o = el('option', '', w + ' MHz (' + family + w + ')');
        o.value = String(w);
        wSel.append(o);
    }
    wSel.value = String(widths.includes(info.width) ? info.width : widths[widths.length - 1]);

    const cSel = el('select', 'cbi-input-select');
    cSel.id = 'mesh-radio-channel';
    const txSel = el('select', 'cbi-input-select');
    txSel.id = 'mesh-radio-txpower';
    const countryInput = el('input', 'cbi-input-text');
    countryInput.id = 'mesh-radio-country';
    countryInput.maxLength = 2;
    countryInput.placeholder = 'Auto (e.g. US, DE, PA, 00)';
    const origCountry = info.country || '';
    countryInput.value = origCountry;
    const note = el('p', 'alert-message warning');
    note.style.display = 'none';

    function syncTxPower(wanted) {
        const countryChanged = countryInput.value.trim().toUpperCase() !== origCountry;
        const limit = (countryChanged || !info.max_txpower) ? 30 : Math.min(30, Math.max(info.max_txpower, info.txpower || 0));
        txSel.replaceChildren();
        const autoOpt = el('option', '', (!countryChanged && info.max_txpower != null)
            ? 'Auto (driver max ' + info.max_txpower + ' dBm)' : 'Auto (driver default)');
        autoOpt.value = 'auto';
        txSel.append(autoOpt);
        for (let p = 0; p <= limit; p++) {
            const o = el('option', '', p + ' dBm (' + Math.round(Math.pow(10, p / 10)) + ' mW)');
            o.value = String(p);
            txSel.append(o);
        }
        const pick = wanted != null ? String(wanted) : txSel.value;
        txSel.value = [...txSel.options].some(o => o.value === pick) ? pick : 'auto';
    }

    function syncChannels(wanted) {
        const w = Number(wSel.value);
        const list = validChannelsFor(info, w);
        cSel.replaceChildren();
        const autoOpt = el('option', '', 'Auto');
        autoOpt.value = 'auto';
        cSel.append(autoOpt);
        for (const c of list) {
            const o = el('option', '', 'Ch ' + c.ch + ' (' + c.freq + ' MHz' + (c.dfs ? ' · DFS' : '') + ')');
            o.value = String(c.ch);
            o.dataset.dfs = c.dfs ? '1' : '0';
            cSel.append(o);
        }
        const pick = wanted != null ? String(wanted) : cSel.value;
        cSel.value = [...cSel.options].some(o => o.value === pick) ? pick : 'auto';
        updateNote();
    }
    function updateNote() {
        const msgs = [];
        if (cSel.selectedOptions[0]?.dataset?.dfs === '1')
            msgs.push('DFS channel: 5 GHz will pause ~60s for radar check before clients reconnect.');
        if (countryInput.value.trim().toUpperCase() !== origCountry)
            msgs.push('Changing country updates allowed channels and TX power limits after Apply. Use Auto channel if the current channel is not allowed in the new country.');
        if (msgs.length) {
            note.textContent = msgs.join(' ');
            note.style.display = '';
        } else {
            note.style.display = 'none';
        }
    }
    wSel.onchange = () => syncChannels(cSel.value);
    cSel.onchange = updateNote;
    countryInput.oninput = () => { syncTxPower(txSel.value); updateNote(); };
    syncTxPower(info.txpower != null ? String(info.txpower) : 'auto');
    syncChannels(preChannel != null ? String(preChannel) : (info.channel || 'auto'));

    const row = (labelText, field) => {
        const d = el('div', 'cbi-value');
        d.append(el('label', 'cbi-value-title', labelText), el('div', 'cbi-value-field', ''));
        d.lastChild.append(field);
        return d;
    };
    const meta = [info.radio, info.band === '2g' ? '2.4 GHz' : '5 GHz',
        info.live_txpower != null ? 'live ' + info.live_txpower + ' dBm' : null,
        info.country ? 'country ' + info.country : null,
        info.status ? 'status: ' + info.status : null].filter(Boolean).join(' · ');
    const statusP = el('p', '', 'Changing channel, width, TX power, or country briefly interrupts clients on this radio. If hostapd fails to start, the AP rolls back automatically.');
    const save = el('button', 'btn cbi-button cbi-button-action', 'Apply');
    const cancel = el('button', 'btn cbi-button', 'Cancel');
    cancel.onclick = ui.hideModal;
    save.onclick = async () => {
        const countryVal = countryInput.value.trim().toUpperCase();
        if (countryVal && !/^([A-Z]{2}|00)$/.test(countryVal)) {
            ui.addNotification(null, el('p', '', 'Country must be a 2-letter code (e.g. US, DE, PA), 00, or blank for default.'), 'danger');
            return;
        }
        save.disabled = cancel.disabled = true;
        save.textContent = 'Applying…';
        try {
            const htmode = family + wSel.value;
            const payload = { id:node.id, radio:info.radio, channel:cSel.value, htmode, txpower:txSel.value };
            if (countryVal !== origCountry) payload.country = countryVal || 'auto';
            const res = await runSync('radio-set', payload);
            const extra = [
                txSel.value === 'auto' ? 'TX auto' : txSel.value + ' dBm',
                countryVal || 'country auto'
            ].join(' · ');
            ui.hideModal();
            if (res.state === 'applied')
                ui.addNotification(null, el('p', '', node.label + ' ' + info.radio + ': applied ch ' + cSel.value + ' (' + htmode + ') · ' + extra + '.'), 'info');
            else if (res.state === 'dfs-cac')
                ui.addNotification(null, el('p', '', node.label + ' ' + info.radio + ': DFS radar check started on ch ' + cSel.value + ' (' + htmode + ', ~60s) · ' + extra + '.'), 'info');
            else if (res.state === 'unchanged')
                ui.addNotification(null, el('p', '', node.label + ' ' + info.radio + ': already on ch ' + cSel.value + ' (' + htmode + ') · ' + extra + '.'), 'info');
            else if (res.state === 'rolled-back')
                ui.addNotification(null, el('p', '', node.label + ' ' + info.radio + ': rolled back (' + (res.why || 'failed to start') + ').'), 'danger');
            else
                ui.addNotification(null, el('p', '', 'Radio change failed: ' + (res.state || 'error')), 'danger');
            if (onDone) onDone();
        } catch (e) {
            save.disabled = cancel.disabled = false;
            save.textContent = 'Apply';
            ui.addNotification(null, el('p', '', 'Radio change failed: ' + e.message), 'danger');
        }
    };
    const actions = el('div', 'right');
    actions.append(cancel, ' ', save);
    ui.showModal('Edit radio · ' + node.label, [
        el('p', '', meta),
        row('Width (MHz)', wSel),
        row('Channel', cSel),
        row('TX power', txSel),
        row('Country', countryInput),
        note,
        statusP,
        actions
    ]);
}

async function editRadio(node, matchRadio, preChannel, btn, onDone) {
    const prevText = btn ? btn.textContent : '';
    if (btn) { btn.disabled = true; btn.textContent = '…'; }
    try {
        const res = await runSync('radio-list', { id:node.id });
        if (res.state !== 'radios' || !Array.isArray(res.radios) || !res.radios.length)
            throw Error(res.state || 'no-radios');
        const info = res.radios.find(r =>
            (matchRadio.radio && r.radio === matchRadio.radio) ||
            (matchRadio.dev && r.dev === matchRadio.dev) ||
            (matchRadio.band && r.band === matchRadio.band)) || res.radios[0];
        openRadioModal(node, info, preChannel, onDone);
    } catch (e) {
        ui.addNotification(null, el('p', '', 'Could not read radios from ' + node.label + ': ' + e.message), 'danger');
    } finally {
        if (btn) { btn.disabled = false; btn.textContent = prevText; }
    }
}

function showSurvey(box, survey, nodes, title, onRefresh) {
    try {
        const result = rankSurvey(survey, nodes, Math.floor(Date.now()/1000));
        const summaryP = el('p', '', (result.change ? 'Review candidate ' : 'Hold ') + result.choice + ' MHz');
        if (result.change && onRefresh) {
            const n = nodes.find(x => x.id === survey.node);
            if (n) {
                const band = result.choice < 3000 ? '2g' : '5g';
                const ch = band === '2g' ? Math.round((result.choice - 2407) / 5) : Math.round((result.choice - 5000) / 5);
                const applyBtn = el('button', 'cbi-button cbi-button-action', 'Apply ch ' + ch);
                applyBtn.type = 'button';
                applyBtn.onclick = () => editRadio(n, { dev:survey.dev, band }, ch, applyBtn, onRefresh);
                summaryP.append(' ', applyBtn);
            }
        }
        box.append(el('h4', '', title || (survey.node + ' · ' + survey.dev + ' · ' + survey.country + ' · ' + survey.width + ' MHz')),
            summaryP,
            table(['Primary MHz','Busy','Weighted overlap','Cost'], result.scores.map(c =>
                [c.primary, c.busy + '%', c.overlap.toFixed(2), c.cost.toFixed(3)])));
    } catch (e) {
        if (title) box.append(el('h4', '', title));
        box.append(el('p', 'alert-message warning', 'Hold current channel. ' + e.message));
    }
}

function advice(box, nodes, survey, setSurvey, onRefresh) {
    const rows = [];
    for (const node of nodes) {
        const usedCfg = new Set();
        for (const radio of node.radios || []) {
            const band = radio.frequency_mhz < 3000 ? '2g' : '5g';
            const cfg = (node.radio_cfg || []).find(c =>
                (c.dev && (radio.devices || [radio.dev]).includes(c.dev)) || c.band === band);
            if (cfg) usedCfg.add(cfg.radio);
            rows.push({ node, radio, cfg, band });
        }
        for (const cfg of node.radio_cfg || []) {
            if (usedCfg.has(cfg.radio)) continue;
            rows.push({ node, radio:null, cfg, band:cfg.band });
        }
    }
    const headerBar = el('p', '');
    headerBar.append(el('span', '', 'Manage per-AP channel, bandwidth (MHz), TX power, and country centrally, or compare surveys below. '));
    const refBtn = el('button', 'cbi-button cbi-button-neutral', 'Refresh radios');
    refBtn.type = 'button';
    refBtn.onclick = async () => {
        refBtn.disabled = true;
        refBtn.textContent = 'Refreshing…';
        try {
            const res = await runSync('radio-list', {});
            if (res.state !== 'radios') throw Error(res.state || 'failed');
            ui.addNotification(null, el('p', '', 'Radio settings refreshed from enrolled APs.'), 'info');
            if (onRefresh) onRefresh();
        } catch (e) {
            ui.addNotification(null, el('p', '', 'Refresh failed: ' + e.message), 'danger');
        } finally {
            refBtn.disabled = false;
            refBtn.textContent = 'Refresh radios';
        }
    };
    headerBar.append(refBtn);

    box.append(el('h3', '', 'Radio advice & channels'),
        headerBar,
        table(['AP','Radio','Channel / TX','Busy','Overlap',''], rows.map(({node,radio,cfg,band}) => {
            const peers = radio ? rows.filter(p => p.radio && p.node.id !== node.id &&
                p.radio.frequency_mhz === radio.frequency_mhz) : [];
            const radioCell = radio
                ? (radio.dev + ' · ' + radio.frequency_mhz + ' MHz')
                : el('span', 'label warning', (cfg.radio || 'radio') + ' · ' + (cfg.status || 'down'));
            let chText;
            if (radio) {
                const uciCh = cfg?.channel === 'auto' ? 'auto (' + radio.channel + ')' : String(radio.channel);
                chText = cfg?.htmode ? uciCh + ' · ' + cfg.htmode : uciCh;
            } else {
                chText = (cfg.channel || '—') + (cfg.htmode ? ' · ' + cfg.htmode : '');
            }
            const txText = cfg
                ? (cfg.txpower != null ? cfg.txpower + ' dBm'
                    : (cfg.live_txpower != null ? 'auto (' + cfg.live_txpower + ' dBm)' : 'auto'))
                : null;
            const txCountry = [txText, cfg?.country].filter(Boolean).join(' · ');
            let chCell = chText;
            if (txCountry) {
                chCell = el('div');
                chCell.append(el('div', '', chText), el('div', '', txCountry));
            }
            const btn = el('button', 'cbi-button cbi-button-action', 'Edit');
            btn.type = 'button';
            btn.onclick = () => editRadio(node, { radio:cfg?.radio, dev:radio?.dev || cfg?.dev, band }, null, btn, onRefresh);
            return [node.label, radioCell, chCell, radio ? display(radio.busy_pct, '%') : '—',
                peers.map(p => p.node.label).join(', ') || '—', btn];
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
            (s.age_s + (n.age || 0)) + 's old · ' + s.neighbors.length + ' neighbouring radios', onRefresh);
    }
    box.append(el('h3', '', 'Compare a measured survey'),
        el('p', '', 'Local JSON only. Check allowed channels and width against the AP first. DFS blocks are excluded.'));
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
    showSurvey(box, survey, nodes, null, onRefresh);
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
            if (mode === 'Radio advice') return advice(content, nodes, survey, s => { survey = s; draw(); }, refresh);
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
