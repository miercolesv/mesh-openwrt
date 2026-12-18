'use strict';
'require view';
'require rpc';
'require poll';
'require ui';

const callStatus = rpc.declare({ object: 'meshnode', method: 'status', reject: true });
const callConfigure = rpc.declare({ object: 'meshnode', method: 'configure', params: [ 'id', 'targets' ], reject: true });
const callPair = rpc.declare({ object: 'meshnode', method: 'pair', params: [ 'action' ], reject: true });
const callSteering = rpc.declare({ object: 'meshnode', method: 'steering', params: [ 'mode' ], reject: true });
const callSurvey = rpc.declare({ object: 'meshnode', method: 'survey', params: [ 'dev' ], reject: true });
const callDiag = rpc.declare({ object: 'meshnode', method: 'diag', reject: true });
const callLeave = rpc.declare({ object: 'meshnode', method: 'leave', reject: true });

const BAND = { '2g': '2.4 GHz', '5g': '5 GHz', '6g': '6 GHz' };
const STATE = {
	'serving': _('Serving'), 'radio-down': _('Radio down'), 'radio-disabled': _('Radio disabled'),
	'radio-pending': _('Radio starting'), 'hostapd-dfs': _('DFS check running'), 'ssid-mismatch': _('Other SSID'),
	'not-configured': _('Not active'), 'no-interface': _('No interface'), 'no-hostapd': _('hostapd missing')
};

function cbiTable(headers, rows) {
	return E('table', { 'class': 'table cbi-section-table' }, [
		E('tr', { 'class': 'tr table-titles' }, headers.map(h => E('th', { 'class': 'th' }, h))),
		...(rows.length ? rows.map(row => E('tr', { 'class': 'tr cbi-section-table-row' },
			row.map((v, i) => E('td', { 'class': 'td', 'data-title': headers[i] }, v ?? '—'))))
			: [ E('tr', { 'class': 'tr placeholder' }, E('td', { 'class': 'td', 'colspan': headers.length },
				E('em', {}, _('Nothing to show')))) ])
	]);
}

function badge(state) {
	if (!state)
		return null;
	return E('span', { 'class': 'label ' + (state == 'serving' ? 'success' : 'warning') }, STATE[state] || state);
}

return view.extend({
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,

	load() {
		return callStatus();
	},

	run(fn, done) {
		return fn().then(r => {
			if (r.error)
				throw new Error(r.reason ? r.error + ': ' + r.reason : (r.message || r.error));
			if (done)
				done(r);
		}).catch(e => ui.addNotification(null, E('p', {}, e.message), 'danger'))
		  .then(() => this.refresh());
	},

	confirm(title, text, label, fn) {
		ui.showModal(title, [
			E('p', {}, text),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn cbi-button', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button cbi-button-action important',
					'click': () => { ui.hideModal(); fn(); } }, label)
			])
		]);
	},

	refresh() {
		return callStatus().then(data => {
			this.data = data;
			this.update();
		}).catch(() => {});
	},

	renderNode(data) {
		const n = data.node;
		const id = E('input', { 'class': 'cbi-input-text', 'id': 'mesh-node-id', 'value': n.id || '',
			'placeholder': _('e.g. hall, floor1, attic'), 'disabled': data.sync.enrolled ? '' : null });
		this.boxes = data.sections.map(s => E('input', { 'type': 'checkbox', 'data-section': s.section,
			'checked': s.selected ? '' : null, 'disabled': (s.problem && !s.selected) ? '' : null }));
		this.targets = E('div');
		this.drawTargets(data);

		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('This node')),
			E('div', { 'class': 'cbi-section-descr' },
				_('Choose the main Wi-Fi networks the controller may manage on this device, one per band. Leave guest, IoT and hidden recovery networks out.')),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title', 'for': 'mesh-node-id' }, _('Node ID')),
				E('div', { 'class': 'cbi-value-field' }, [ id,
					data.sync.enrolled ? E('div', { 'class': 'cbi-value-description' }, _('Fixed after enrollment.')) : '' ])
			]),
			this.targets,
			E('div', { 'class': 'cbi-page-actions' }, E('button', { 'class': 'btn cbi-button cbi-button-save',
				'click': ui.createHandlerFn(this, () => {
					const targets = this.boxes.filter(b => b.checked).map(b => b.dataset.section);
					if (!/^[A-Za-z0-9][A-Za-z0-9_]{0,31}$/.test(id.value))
						return ui.addNotification(null, E('p', {}, _('Use 1-32 letters, digits or underscores for the node ID.')), 'danger');
					if (!targets.length)
						return ui.addNotification(null, E('p', {}, _('Choose at least one Wi-Fi network.')), 'danger');
					return this.run(() => callConfigure(id.value, targets),
						() => ui.addNotification(null, E('p', {}, _('Saved. The sync receiver is running.')), 'info'));
				}) }, _('Save')))
		]);
	},

	drawTargets(data) {
		this.targets.replaceChildren(cbiTable(
			[ _('Use'), _('Section'), _('Band'), _('SSID'), _('Security'), _('State') ],
			data.sections.map((s, i) => [
				this.boxes[i],
				E('span', {}, [ s.section, s.problem ? E('div', { 'class': 'cbi-value-description' }, s.problem) : '' ]),
				BAND[s.band] || s.band || s.device, s.ssid, s.encryption || _('open'), badge(s.state)
			])));
	},

	update() {
		const data = this.data, n = data.node, s = data.sync;
		this.summary.textContent = [
			n.controller ? _('Controller') : n.id ? _('Access point') : _('Not set up'),
			n.id ? _('ID') + ' ' + n.id : null,
			s.revision != null ? _('profile') + ' r' + s.revision : _('no profile yet'),
			s.pending != null ? _('change') + ' r' + s.pending + ' ' + _('pending') : null,
			s.failed != null ? 'r' + s.failed + ' ' + _('rolled back') : null
		].filter(Boolean).join(' · ');

		for (const row of this.targets.querySelectorAll('tr.cbi-section-table-row')) {
			const box = row.querySelector('input[type=checkbox]'), cell = row.lastElementChild;
			const sec = data.sections.find(x => x.section == box?.dataset.section);
			if (cell && sec)
				cell.replaceChildren(badge(sec.state) || '—');
		}

		if (this.pairBox) {
			const p = data.pair;
			const items = [];
			if (p.running && p.code) {
				items.push(E('p', {}, [ _('One-time code:') + ' ', E('strong', {}, p.code) ]),
					E('p', {}, (p.seconds > 0 ? p.seconds + _('s left.') + ' ' : '') +
						_('Select this node in the router\'s discovery list and paste the code.')),
					E('button', { 'class': 'btn cbi-button cbi-button-negative',
						'click': ui.createHandlerFn(this, () => this.run(() => callPair('cancel'))) }, _('Cancel pairing')));
			}
			else if (p.running) {
				items.push(E('p', {}, E('em', { 'class': 'spinning' }, _('Starting…'))));
			}
			else {
				if (p.result == 'paired')
					items.push(E('div', { 'class': 'alert-message success' }, _('Paired. Finish with Enroll AP on the router.')));
				else if (p.result)
					items.push(E('div', { 'class': 'alert-message warning' }, _('Last attempt:') + ' ' + p.result));
				items.push(E('button', { 'class': 'btn cbi-button cbi-button-action',
					'disabled': (!n.id || !n.targets.length) ? '' : null,
					'click': ui.createHandlerFn(this, () => this.run(() => callPair('start'))) }, _('Start pairing')));
				if (!n.id)
					items.push(E('div', { 'class': 'cbi-value-description' }, _('Save a node ID and networks first.')));
				if (s.enrolled || s.paired)
					items.push(' ', E('button', { 'class': 'btn cbi-button cbi-button-negative',
						'click': () => this.confirm(_('Leave the mesh'),
							_('Remove the controller\'s keys and this node\'s enrollment? Wi-Fi keeps its current settings and steering returns to usteer. Remove the node on the router\'s Mesh Wi-Fi page too.'),
							_('Leave'), () => this.run(callLeave,
								r => ui.addNotification(null, E('p', {}, _('Left the mesh. Removed %d keys.').format(r.keys_removed)), 'info'))) },
						_('Leave mesh')));
			}
			this.pairBox.replaceChildren(...items);
		}

		const next = n.steering == 'active' ? 'shadow' : 'active';
		this.steerBox.replaceChildren(
			E('p', {}, _('Mode') + ': ' + (n.steering == 'active' ? _('Active') : _('Shadow')) + ' · usteer ' +
				(data.services.usteer?.running ? _('running') : _('stopped'))),
			E('button', { 'class': 'btn cbi-button ' + (next == 'active' ? 'cbi-button-action' : 'cbi-button-neutral'),
				'click': () => this.confirm(next == 'active' ? _('Active steering') : _('Shadow mode'),
					next == 'active'
						? _('Stop usteer on this node and let the controller steer clients here? Enable it on every node that takes part, then restart monitoring on the router.')
						: _('Hand steering back to usteer on this node?'),
					next == 'active' ? _('Switch') : _('Return'),
					() => this.run(() => callSteering(next),
						r => ui.addNotification(null, E('p', {}, r.message || _('Done.')), 'info'))) },
				next == 'active' ? _('Switch to active steering') : _('Return to shadow mode')));

		const surveyItems = [];
		if (data.survey_error)
			surveyItems.push(E('div', { 'class': 'alert-message warning' }, _('Last survey error:') + ' ' + data.survey_error));
		surveyItems.push(cbiTable([ _('Interface'), _('MHz'), _('Width'), _('Last survey'), '' ],
			data.interfaces.map(i => {
				const last = data.surveys.find(x => x.dev == i.dev);
				return [ i.dev, i.frequency_mhz, i.width ? i.width + ' MHz' : null,
					last ? Math.round(last.age / 60) + ' ' + _('min ago') + ' · ' + last.neighbors + ' ' + _('neighbours') : null,
					E('button', { 'class': 'btn cbi-button cbi-button-action', 'disabled': data.survey_running ? '' : null,
						'click': () => this.confirm(_('Channel survey'),
							_('Scan all channels on %s? Clients on this radio may notice a gap of a few seconds.').format(i.dev),
							_('Scan'), () => this.run(() => callSurvey(i.dev),
								() => ui.addNotification(null, E('p', {}, _('Survey started. Results appear in Radio advice on the router.')), 'info'))) },
						data.survey_running ? _('Running…') : _('Survey')) ];
			})));
		this.surveyBox.replaceChildren(...surveyItems);
	},

	render(data) {
		this.data = data;
		this.summary = E('div', { 'class': 'cbi-map-descr' });
		this.steerBox = E('div');
		this.surveyBox = E('div');
		this.pairBox = data.node.controller ? null : E('div');
		const out = E('pre', { 'style': 'white-space:pre-wrap' });

		const page = E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, _('Mesh node')),
			this.summary,
			this.renderNode(data),
			this.pairBox ? E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Pair with the controller')),
				E('div', { 'class': 'cbi-section-descr' },
					_('On the router open Network → Mesh Wi-Fi and select Start discovery, then start pairing here. Enter the code on the router within three minutes.')),
				this.pairBox
			]) : '',
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Roaming steering')),
				E('div', { 'class': 'cbi-section-descr' },
					_('Shadow: usteer steers and the controller only records what it would do. Active: the controller is the only steering authority; usteer is stopped on this node and restored when you switch back. Turn fast roaming on in Mesh Wi-Fi first.')),
				this.steerBox
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Channel survey')),
				E('div', { 'class': 'cbi-section-descr' },
					_('Scans every channel once and streams the result to the router for 15 minutes; see Status → Mesh topology → Radio advice. Clients on that radio can notice a short gap. Run it off-peak, one radio at a time.')),
				this.surveyBox
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Diagnostics')),
				E('div', { 'class': 'cbi-section-descr' },
					_('Read-only. The output leaves out SSIDs, passwords and MAC addresses, so it is safe to share.')),
				E('button', { 'class': 'btn cbi-button cbi-button-action',
					'click': ui.createHandlerFn(this, () => this.run(callDiag, r => out.textContent = r.text)) }, _('Run diagnostics')),
				out
			])
		]);
		this.update();
		poll.add(() => this.refresh(), 3);
		return page;
	}
});
