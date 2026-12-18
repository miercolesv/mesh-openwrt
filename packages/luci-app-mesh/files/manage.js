'use strict';
'require view';
'require rpc';
'require poll';
'require ui';

const summary = rpc.declare({ object:'meshsync', method:'summary', reject:true });
const submit = rpc.declare({ object:'meshsync', method:'submit', params:['action','payload'], reject:true });
const result = rpc.declare({ object:'meshsync', method:'result', params:['id'], reject:true });
const setup = rpc.declare({ object:'meshsync', method:'setup', reject:true });
const editNode = rpc.declare({ object:'meshsync', method:'edit_node',
    params:['id','label','parent','port','min_mbps','roam_disabled','canary'], reject:true });
const setRoamProfile = rpc.declare({ object:'meshsync', method:'set_roam', params:['profile'], reject:true });
const reconnectStreams = rpc.declare({ object:'meshsync', method:'reconnect', reject:true });

function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
}
function section(root, name, help) {
    const box = el('div', 'cbi-section');
    box.append(el('h3', '', name));
    if (help) box.append(el('p', 'cbi-section-descr', help));
    root.append(box);
    return box;
}
function field(box, id, label, value, options) {
    const wrap = el('div', 'cbi-value'), holder = el('div', 'cbi-value-field'),
        title = el('label', 'cbi-value-title', label);
    const input = options ? el('select', 'cbi-input-select') : el('input', 'cbi-input-text');
    if (options) for (const [val, name] of options) input.add(new Option(name, val));
    input.id = 'mesh-' + id;
    title.htmlFor = input.id;
    input.value = value || '';
    holder.append(input);
    wrap.append(title, holder);
    box.append(wrap);
    return input;
}
function button(label, kind, fn) {
    const b = el('button', 'cbi-button cbi-button-' + kind, label);
    b.type = 'button';
    b.onclick = fn;
    return b;
}
function grid(headers, rows) {
    const t = el('table', 'table cbi-section-table');
    const head = t.createTHead().insertRow();
    head.className = 'tr table-titles';
    for (const label of headers) head.append(el('th', 'th', label));
    const body = t.createTBody();
    for (const row of rows) {
        const tr = body.insertRow();
        tr.className = 'tr cbi-section-table-row';
        row.forEach((v, i) => {
            const td = tr.insertCell();
            td.className = 'td';
            td.dataset.title = headers[i];
            td.textContent = v ?? '—';
        });
    }
    return t;
}

return view.extend({
    handleSaveApply:null, handleSave:null, handleReset:null,
    render() {
        const root = el('div'), content = el('div'), message = el('div');
        root.append(el('h2', '', 'Mesh Wi-Fi'), message, content);
        let model, status, updateDiscovery, busy = false;
        function notify(text, error) {
            message.replaceChildren(el('p', error ? 'alert-message error' : 'alert-message notice', text));
        }
        function editAP(n, data) {
            const box = el('div');
            const lbl = field(box, 'edit-label', 'Display name', n.label || n.id);
            let par, prt, spd, can;
            if (n.id !== data.controller) {
                const others = data.nodes.filter(x => x.id !== n.id).map(x => [x.id, x.label]);
                par = field(box, 'edit-parent', 'Wired parent', n.parent || data.controller, others);
                prt = field(box, 'edit-port', 'AP uplink port', n.port || '');
                prt.placeholder = 'e.g. wan, eth0';
                spd = field(box, 'edit-speed', 'Expected uplink (Mbps)', n.min_mbps ? String(n.min_mbps) : '');
                spd.placeholder = '1000 (default) or 2500';
            }
            const mWrap = el('div', 'cbi-value'), maint = el('input');
            maint.type = 'checkbox';
            maint.id = 'mesh-edit-maint';
            maint.checked = !!n.roam_disabled;
            mWrap.append(el('label', 'cbi-value-title', 'Roaming maintenance'), el('div', 'cbi-value-field'));
            mWrap.lastElementChild.append(maint, ' Exclude this AP from roaming steering');
            box.append(mWrap);
            if (n.id !== data.controller && n.enrolled && n.id !== data.canary) {
                const cWrap = el('div', 'cbi-value');
                can = el('input');
                can.type = 'checkbox';
                can.id = 'mesh-edit-canary';
                cWrap.append(el('label', 'cbi-value-title', 'First AP (canary)'), el('div', 'cbi-value-field'));
                cWrap.lastElementChild.append(can, ' Apply Wi-Fi changes to this AP first');
                box.append(cWrap);
            }
            const actions = el('div', 'right');
            actions.append(button('Cancel', 'neutral', () => ui.hideModal()), ' ',
                button('Save', 'apply', async () => {
                    try {
                        const r = await editNode(n.id, lbl.value, par ? par.value : undefined, prt ? prt.value : undefined,
                            spd ? spd.value : undefined, maint.checked, can ? can.checked : undefined);
                        if (r?.error) throw Error(r.error);
                        ui.hideModal();
                        notify('Updated ' + n.id + '.');
                        await refresh(true);
                    } catch (e) { notify('Save failed — ' + e.message, true); }
                }));
            ui.showModal('Edit ' + n.label, [box, actions]);
        }
        function report(data) {
            const t = grid(['Access point', 'Role', 'Revision', 'Last result', 'Age', ''],
                data.nodes.map(n => {
                    const baseRole = n.id === data.controller ? 'Controller' :
                        n.id === data.canary ? 'First AP' : n.enrolled ? 'Managed' : 'Monitoring only';
                    const role = [baseRole, n.live_steering || null, n.roam_disabled ? 'paused' : null].filter(Boolean).join(' · ');
                    return [n.label, role, n.revision,
                        n.missing?.length ? n.state + ' · ' + n.missing.join(', ') : n.state,
                        n.age == null ? null : n.age + 's', null];
                }));
            // Edit button for every node; Remove button for every AP (controller stays).
            data.nodes.forEach((n, i) => {
                const cell = t.tBodies[0].rows[i].lastElementChild;
                cell.textContent = '';
                const editBtn = button('Edit', 'neutral', () => editAP(n, data));
                editBtn.disabled = busy;
                cell.append(editBtn);
                if (n.id === data.controller) return;
                const b = button('Remove', 'negative', () => confirm('Remove ' + n.label,
                    'Stop managing and monitoring ' + n.label + '? Its Wi-Fi keeps the current settings. ' +
                    'Afterwards select Leave mesh on its Mesh node page to remove the controller\'s keys there.',
                    el('p', '', n.id + ' · ' + (n.host || '')), 'remove', { id:n.id }));
                b.disabled = busy;
                cell.append(' ', b);
            });
            status.replaceChildren(t);
        }
        async function refresh(force) {
            try {
                const data = await summary();
                if (data.setup) return drawSetup(data.setup);
                if (data.error) throw Error(data.error);
                if (force || !model) {
                    model = data;
                    draw();
                } else if (model.revision !== data.revision && !busy) {
                    notify('Revision changed. Reload this page before submitting edits.', true);
                }
                report(data);
                updateDiscovery(data.discovery);
            } catch (e) { notify('Cannot read the controller. Check mesh-sync initialization and permissions.', true); }
        }
        async function run(action, data) {
            if (busy) return;
            busy = true;
            const buttons = content.querySelectorAll('button');
            buttons.forEach(b => b.disabled = true);
            notify('Waiting for the controller…');
            try {
                const request = submit(action, JSON.stringify({ ...data, revision:model.revision }));
                delete data.key;
                delete data.code;
                const response = await request;
                if (!response.id) throw Error(response.error || 'Request rejected');
                for (let i = 0; i < 300; i++) {
                    await new Promise(resolve => setTimeout(resolve, 1000));
                    const r = await result(response.id);
                    if (r.state === 'running') continue;
                    if (r.state === 'searching' || r.state === 'closed') {
                        await refresh(false);
                        notify(r.state === 'searching' ? 'Waiting for AP advertisements…' : 'Discovery stopped.');
                    } else if (r.state === 'review') {
                        notify('Review the selected interfaces before continuing.');
                        review(action, data, r);
                    } else if (r.state === 'removed') {
                        await refresh(true);
                        notify('Removed ' + r.id + (r.canary ? ' (First AP is now ' + r.canary + ')' : '') +
                            '. Select Leave mesh on its Mesh node page to finish.');
                    } else if (['verified','incomplete'].includes(r.state)) {
                        await refresh(true);
                        notify(r.state === 'verified' ? 'All participating APs verified.' :
                            'Rollout incomplete. Check the AP results below. Offline nodes retry automatically.', r.state !== 'verified');
                    } else {
                        const failed = (r.checks || []).filter(c => c.state !== 'ready').map(c => c.id + ' ' + c.state);
                        throw Error([r.state, ...failed].join(' · '));
                    }
                    return;
                }
                throw Error('Timed out. Check status before retrying.');
            } catch (e) { notify('Controller response — ' + e.message, true); }
            finally {
                busy = false;
                buttons.forEach(b => b.disabled = false);
                if (action === 'discover' || action === 'probe') await refresh(false);
            }
        }
        function confirm(title, text, table, action, data) {
            const actions = el('div', 'right');
            actions.append(button('Cancel', 'neutral', () => ui.hideModal()), ' ',
                button(action === 'remove' ? 'Remove' : title, ['rollback', 'remove'].includes(action) ? 'negative' : 'apply', () => {
                    ui.hideModal();
                    run(action, data);
                }));
            ui.showModal(title, [el('p', '', text), table, actions]);
        }
        function review(action, data, r) {
            const pair = action === 'probe';
            confirm(pair ? 'Enroll AP' : 'Apply', pair ?
                'Enroll ' + data.id + ' at ' + data.host + ' and sync the current profile to the listed interfaces?' :
                'Publish “' + data.ssid + '” (' + data.encryption + '). ' +
                (r.key_changed ? 'The password will change. ' : 'The password stays the same. ') +
                (r.roaming_changed ? 'Fast roaming settings change on every managed AP. ' : '') +
                'Changed radios may disconnect clients. Offline APs catch up later.',
                grid(['AP', 'Result', 'Targets', 'Changes'], r.checks.map(c =>
                    [c.id, c.state, c.targets.join(', ') || '—', pair || c.state === 'offline' ? 'On sync' : c.changed.join(', ') || 'None'])),
                pair ? 'enroll' : 'publish', { token:r.token });
        }
        // First run: this router is not a controller yet.
        function drawSetup(info) {
            if (busy) return;
            model = null;
            content.replaceChildren();
            const box = section(content, 'Set up the controller',
                'Make this router the controller for the mesh. Its current Wi-Fi settings become the shared profile. No access point changes until you enroll the first one below this step.');
            if (!info.id || !info.targets.length) {
                const p = el('p', '', 'First choose this router\'s node ID and main Wi-Fi networks under ');
                const a = el('a', '', 'Network → Mesh node');
                a.href = L.url('admin/network/mesh-node');
                p.append(a, '.');
                box.append(p);
                return;
            }
            if (info.enrolled) {
                box.append(el('p', 'alert-message warning', 'This router is enrolled as an access point of another controller. Remove that enrollment before making it a controller.'));
                return;
            }
            box.append(grid(['Node ID', 'Managed networks', 'Shared SSID'], [[info.id, info.targets.join(', '), info.ssid]]));
            const actions = el('div', 'cbi-page-actions');
            actions.append(button('Set up this router as controller', 'apply', async () => {
                busy = true;
                notify('Generating keys and saving the baseline…');
                try {
                    const r = await setup();
                    if (r.error) throw Error(r.error);
                    notify('Controller ready. Add the first access point below.');
                } catch (e) { notify('Setup failed — ' + e.message, true); }
                finally { busy = false; await refresh(true); }
            }));
            box.append(actions);
        }
        function draw() {
            content.replaceChildren();
            if (model.revision === 0) {
                const first = section(content, 'Add the first access point',
                    'Use Discover wired access points below. The first AP you enroll receives each change before the others, and enrolling it publishes this router\'s current Wi-Fi settings (“' + model.ssid + '”, ' + model.encryption + ') as revision 1.');
                first.append(el('p', 'cbi-section-descr', 'On the AP, choose its networks under Network → Mesh node and select Start pairing there.'));
            }
            const p = section(model.revision === 0 ? el('div') : content, 'Shared profile · Revision ' + model.revision,
                'Only the selected AP interfaces are managed. Use a wired connection when applying changes.');
            const ssid = field(p, 'ssid', 'SSID', model.ssid);
            const mode = field(p, 'security', 'Encryption', model.encryption, [
                ['psk2','WPA2-PSK'], ['psk2+ccmp','WPA2-PSK (CCMP)'], ['sae-mixed','WPA2/WPA3'], ['sae','WPA3-SAE']]);
            const key = field(p, 'key', 'New password');
            key.type = 'password';
            key.autocomplete = 'new-password';
            key.placeholder = 'Leave blank to keep current';
            const check = field(p, 'repeat', 'Confirm password');
            check.type = 'password';
            check.autocomplete = 'new-password';
            const r = model.roaming;
            const current = !r ? 'Each AP keeps its own settings' : r.ieee80211r === '1' ?
                '802.11r on · mobility domain ' + (r.mobility_domain || '—') + ' · 802.11k ' +
                (r.ieee80211k === '1' ? 'on' : 'off') + ' · 802.11v ' + (r.bss_transition === '1' ? 'on' : 'off') :
                'Fast roaming off on all managed APs';
            const roam = field(p, 'roaming', 'Fast roaming (802.11r/k/v)', '', [
                ['', 'Keep · ' + current], ['on', 'On for all managed APs'],
                ['off', 'Off for all managed APs'], ['unmanaged', 'Leave to each AP']]);
            const domain = field(p, 'domain', 'Mobility domain', r?.mobility_domain || '');
            domain.placeholder = '4 hex digits, blank derives one from the SSID';
            domain.maxLength = 4;
            const controls = el('div', 'cbi-page-actions');
            controls.append(button('Preview', 'action', () => {
                if (!ssid.value || new TextEncoder().encode(ssid.value).length > 32)
                    return notify('Enter an SSID of 1–32 bytes.', true);
                if (key.value !== check.value) return notify('Passwords do not match.', true);
                if (key.value && !/^[ -~]{8,63}$/.test(key.value))
                    return notify('Use 8–63 printable ASCII characters.', true);
                if (domain.value && !/^[0-9a-fA-F]{4}$/.test(domain.value))
                    return notify('The mobility domain is four hexadecimal digits.', true);
                const data = { ssid:ssid.value, encryption:mode.value, key:key.value };
                if (roam.value) data.roaming = roam.value;
                if (roam.value === 'on' && domain.value) data.mobility_domain = domain.value.toLowerCase();
                key.value = check.value = '';
                run('preview', data);
            }));
            if (model.previous) controls.append(' ', button('Rollback', 'negative', () =>
                confirm('Rollback', 'Restore the previous shared profile as a new revision? This can interrupt Wi-Fi.',
                    el('p', '', model.previous.ssid + ' · ' + model.previous.encryption), 'rollback', {})));
            p.append(controls);
            const live = section(content, 'Synchronization');
            status = el('div');
            live.append(status);
            const syncBar = el('div', 'cbi-page-actions');
            const profSel = field(live, 'roam-profile', 'Roaming sensitivity', model.roam_profile || 'normal', [
                ['sensitive', 'Sensitive (2 samples, -68 dBm, 5 dB)'],
                ['normal', 'Normal (3 samples, -70 dBm, 6 dB)'],
                ['lazy', 'Lazy (5 samples, -74 dBm, 8 dB)']]);
            syncBar.append(button('Save sensitivity', 'action', async () => {
                try {
                    const r = await setRoamProfile(profSel.value);
                    if (r?.error) throw Error(r.error);
                    notify('Roaming sensitivity set to ' + profSel.value + '.');
                } catch (e) { notify('Could not save sensitivity — ' + e.message, true); }
            }), ' ', button('Reconnect monitoring', 'neutral', async () => {
                try {
                    const r = await reconnectStreams();
                    if (r?.error) throw Error(r.error);
                    notify('Monitoring streams restarted.');
                    await refresh(false);
                } catch (e) { notify('Reconnect failed — ' + e.message, true); }
            }));
            live.append(syncBar);
            const history = section(content, 'Revision history', 'Last 20 desired revisions. The immediately preceding profile can be restored.');
            history.append(grid(['Revision', 'Action', 'SSID', 'Encryption', 'Fast roaming', 'Time'],
                model.history.slice().reverse().map(h => [h.revision, h.action, h.ssid, h.encryption,
                    h.roaming === '1' ? 'On' : h.roaming === '0' ? 'Off' : null,
                    h.timestamp ? new Date(h.timestamp * 1000).toLocaleString() : null])));
            const discovery = section(content, 'Discover wired access points',
                'Open a three-minute window, then select Start pairing under Network → Mesh node on the new AP (or run mesh-sync pair there). Choose its node ID and networks on that page first. Use trusted HTTPS.');
            const toggle = button('Start discovery', 'action', () => run(open ? 'close' : 'discover', {}));
            const timer = el('p'), peers = el('p'), list = el('div');
            let open = false, session = null;
            discovery.append(peers, toggle, timer, list);
            const pair = section(content, 'Enroll an access point',
                'Select a discovered AP above or check an already paired AP. Confirm its address and wiring before enrollment.');
            const options = model.nodes.filter(n => !n.enrolled);
            const pick = field(pair, 'candidate', 'Access point', '', [['','New paired AP'], ...options.map(n => [n.id,n.label])]);
            const id = field(pair, 'id', 'Node ID'), host = field(pair, 'host', 'Hostname or IPv4'),
                label = field(pair, 'label', 'Display name'),
                parent = field(pair, 'parent', 'Wired parent', model.controller, model.nodes.map(n => [n.id,n.label])),
                port = field(pair, 'port', 'AP uplink port');
            const code = field(pair, 'code', 'One-time pairing code');
            code.type = 'password';
            code.autocomplete = 'off';
            const codeRow = code.closest('.cbi-value');
            codeRow.remove();
            const enroll = el('div', 'cbi-page-actions');
            const checkAP = button('Check AP', 'action', () => {
                const data = { id:id.value, host:host.value, label:label.value, parent:parent.value, port:port.value };
                if (session) {
                    if (!/^[a-f0-9]{32}$/.test(code.value.trim())) return notify('Paste the one-time code from this AP.', true);
                    data.code = code.value.trim();
                    data.session = session;
                    code.value = '';
                }
                run('probe', data);
            });
            function choose(candidate) {
                session = candidate?.session || null;
                code.value = '';
                if (session) enroll.before(codeRow);
                else codeRow.remove();
                checkAP.textContent = session ? 'Pair and check AP' : 'Check AP';
                for (const [k, input] of Object.entries({id, host, label, parent, port})) {
                    input.value = candidate?.[k] || (k === 'parent' ? model.controller : '');
                    input.disabled = !!candidate && (!session || k === 'id' || k === 'host');
                }
            }
            pick.onchange = () => choose(options.find(n => n.id === pick.value));
            updateDiscovery = d => {
                const hints = (d?.hints || []).map(ip => {
                    const known = model.nodes.find(n => n.host === ip);
                    return known ? ip + ' (' + known.label + ')' : ip;
                });
                peers.textContent = hints.length ? 'Seen by usteer · ' + hints.join(', ') : 'No IPv4 peers reported by usteer.';
                open = !!d?.seconds;
                toggle.textContent = open ? 'Stop discovery' : 'Start discovery';
                timer.textContent = open ? d.seconds + 's remaining · ' + d.offers.length + ' advertising' : '';
                list.replaceChildren();
                if (open) for (const item of d.offers) {
                    const b = button(item.id + ' · ' + item.host, 'neutral', () => {
                        pick.value = '';
                        choose(item);
                        code.focus();
                        notify('Match the ID and address on the AP. Pairing installs restricted keys. Wi-Fi sync needs separate enrollment.');
                    });
                    b.disabled = busy || model.nodes.some(n => n.id === item.id || n.host === item.host);
                    list.append(b, ' ');
                }
                if (session && (!open || !d.offers.some(x => x.session === session))) {
                    session = null;
                    code.value = '';
                    codeRow.remove();
                    id.disabled = host.disabled = false;
                    checkAP.textContent = 'Check AP';
                    if (!busy) notify('Offer ended. Start discovery again to pair, or check an already paired AP.');
                }
            };
            enroll.append(checkAP);
            pair.append(enroll);
        }
        poll.add(() => refresh(false), 5);
        refresh(true);
        return root;
    }
});
