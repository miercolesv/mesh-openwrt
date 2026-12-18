"""Render the production LuCI view offline with synthetic samples."""
import json
import os
from pathlib import Path

root = Path(__file__).resolve().parents[1]
view = (root / 'packages/luci-app-mesh/files/mesh.js').read_text()
labels = {'flint': 'Living room', 'hall': 'Entrance hall',
          'floor1': 'First floor', 'attic': 'Attic'}
nodes = []
events = list(map(json.loads, (root / 'tests/fixtures/home.jsonl').read_text().splitlines()))
for first, event in zip(events[:4], events[4:]):
    name, data = event['node_id'], event['data']
    radios, clients, busy = [], [], {}
    for old, b in zip(first['data']['bss'], data['bss']):
        s = b['survey']
        prev = old['survey']
        pct = None
        if prev and s:
            pct = (1000 * (s['busy_ms'] - prev['busy_ms']) //
                   (s['active_ms'] - prev['active_ms'])) / 10
        busy[b['dev']] = pct
        stations = b['clients']
        for station in stations or []:
            c = dict(station, dev=b['dev'])
            for k in ('tx_kbps', 'rx_kbps'):
                if c[k] is not None:
                    c[k] //= 100
            clients.append(c)
        radios.append(dict(dev=b['dev'], frequency_mhz=b['frequency_mhz'],
                           channel=b['channel'], busy_pct=pct,
                           associated=None if stations is None else len(stations),
                           noise_dbm=s and s['noise_dbm']))
    nodes.append(dict(id=name, label=labels[name], state='partial', age=2,
                      parent={'flint': None, 'attic': 'floor1'}.get(name, 'flint'),
                      board=data['board'], release=data['release'], port='wan',
                      radios=radios, clients=clients, warnings=data['warnings'],
                      history=[{}, busy], links=data['links']))
    if name == 'hall':
        clients[0].update(signal_dbm=-88, weak=True, name='Phone-Living', ip='192.168.1.42')
        nodes[-1].update(port='eth0', inferred=True, min_mbps=1000, uplink='slow', weak=1,
                         steering='shadow',
                         links=[dict(dev='eth0', carrier=True, speed_mbps=100, duplex='full')])
    else:
        nodes[-1]['steering'] = 'active'
nodes.sort(key=lambda n: list(labels).index(n['id']))
# A synthetic streamed survey from mesh-radio on the first floor's 5 GHz radio.
floor1 = next(n for n in nodes if n['id'] == 'floor1')
five = next(r for r in floor1['radios'] if r['frequency_mhz'] > 5000)
floor1['rf'] = [dict(dev=five['dev'], country='IE', age_s=120, primary=five['frequency_mhz'], width=20,
                     channels=[dict(primary=five['frequency_mhz'], center=five['frequency_mhz'], width=20,
                                    busy=48.0, allowed=True, dfs=False),
                               dict(primary=5745, center=5745, width=20, busy=6.5, allowed=True, dfs=False),
                               dict(primary=5260, center=5260, width=20, busy=2.0, allowed=True, dfs=True)],
                     neighbors=[dict(primary=five['frequency_mhz'], center=five['frequency_mhz'], width=20,
                                     dbm=-58)])]
out = root / 'build/demo.html'
out.parent.mkdir(exist_ok=True)
# Set LUCI_THEME to a local LuCI theme directory for a styled preview.
theme = os.getenv('LUCI_THEME')
styles = ''
if theme:
    css = Path(theme)
    styles = '<style>' + (css / 'cascade.css').read_text() + '</style>'
    styles += '<style media="only screen and (max-device-width: 854px)">' + (css / 'mobile.css').read_text() + '</style>'
manage = (root / 'packages/luci-app-mesh/files/manage.js').read_text()
node = (root / 'packages/luci-app-mesh-ap/files/node.js').read_text()
dark = 'true' if theme and theme.endswith('-dark') else 'false'
out.write_text('<!doctype html><html data-darkmode="' + dark + '">'+"""<meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1">
<title>Mesh preview</title>""" + styles + """
<body><div id="maincontent" class="container">
<p>Offline preview · Synthetic readings · No changes reach a router</p>
<button class="cbi-button" id="monitor">Mesh topology</button>
<button class="cbi-button" id="manage">Mesh Wi-Fi</button>
<button class="cbi-button" id="node">Mesh node</button>
<button class="cbi-button" id="first">First run</button>
<div id="notes"></div><div id="app"></div><div id="modal"></div></div><script>
// Minimal stand-ins for the LuCI runtime: E(), _(), L.url, String.format.
window._ = s => s;
String.prototype.format = function(...a) { let i = 0; return this.replace(/%[sd]/g, () => a[i++]); };
const L = { url: p => '#' + p };
function E(tag, attrs, children) {
    const n = document.createElement(tag);
    if (Array.isArray(attrs) || typeof attrs !== 'object' || attrs instanceof Node) { children = attrs; attrs = {}; }
    for (const [k, v] of Object.entries(attrs || {})) {
        if (v == null) continue;
        if (typeof v === 'function') n.addEventListener(k, v);
        else n.setAttribute(k, v);
    }
    const add = c => { if (c == null || c === '') return; if (Array.isArray(c)) c.forEach(add);
        else n.append(c instanceof Node ? c : String(c)); };
    add(children);
    return n;
}
let firstRun = false, nodeConf = {id:'hall', targets:['wifinet2','wifinet3']};
const nodes = """ + json.dumps(nodes).replace('<', r'\u003c') + """;
const meta = {ssid:'Home', encryption:'psk2+ccmp',revision:2,canary:'floor1',controller:'flint',
    roam_profile:'normal', steering:'active',
    previous:{ssid:'Home',encryption:'psk2'},history:[
        {revision:1,action:'baseline',ssid:'Home',encryption:'psk2'},
        {revision:2,action:'publish',ssid:'Home',encryption:'psk2+ccmp'}]};
for (const n of nodes) Object.assign(n,{enrolled:n.id!=='attic',host:n.id+'.lan',
    live_steering:n.steering||null, roam_disabled:false,
    radio_cfg:(n.radios||[]).map((r,idx)=>({radio:'radio'+idx,band:r.frequency_mhz<3000?'2g':'5g',
        channel:String(r.channel),htmode:r.frequency_mhz<3000?'HE20':'HE80',
        width:r.frequency_mhz<3000?20:80,family:'HE',country:'PA',
        txpower:r.frequency_mhz<3000?17:null,live_txpower:r.frequency_mhz<3000?17:20,
        max_txpower:r.frequency_mhz<3000?20:23,dev:r.dev,status:'serving'})),
    sync:n.id==='attic'?null:{revision:2,state:'verified',age:4}});
nodes[1].observed = {state:'inferred',parent:'flint',parent_port:'lan1',port:'eth0',mismatch:true};
nodes[1].sync = {revision:2,state:'inactive',age:4,missing:[{section:'wifinet3',why:'radio-down'}]};
let discovery = {seconds:0,offers:[],hints:['192.0.2.34']};
const modal=document.querySelector('#modal');
const notes=document.querySelector('#notes');
const ui={showModal(title,items){modal.replaceChildren(...items)},hideModal(){modal.replaceChildren()},
    addNotification(t,node,cls){notes.replaceChildren(E('div',{'class':'alert-message '+(cls||'')},node))},
    createHandlerFn(ctx,fn){return ev=>fn.call(ctx,ev)}};
let pending;
const rpc={declare:({object,method})=>async(...args)=>{
    if(object==='meshnode'){
        if(method==='status')return {node:{...nodeConf,controller:false,canary:null,steering:'shadow'},
            sync:{revision:2,pending:null,failed:null,enrolled:true},
            sections:[
                {section:'wifinet2',device:'radio0',band:'2g',ssid:'Home',encryption:'psk2+ccmp',selected:true,problem:null,state:'serving'},
                {section:'wifinet3',device:'radio1',band:'5g',ssid:'Home',encryption:'psk2+ccmp',selected:true,problem:null,state:'radio-down'},
                {section:'wifinet4',device:'radio0',band:'2g',ssid:'Recovery',encryption:'psk2',selected:false,
                    problem:'hidden network; keep recovery networks out of sync',state:null}],
            pair:{running:true,code:'0123456789abcdef0123456789abcdef',seconds:164,result:null},
            surveys:[{dev:'phy1-ap0',age:300,channels:6,neighbors:4}],survey_running:false,
            interfaces:[{dev:'phy0-ap0',frequency_mhz:2412,width:20},{dev:'phy1-ap0',frequency_mhz:5180,width:80}],
            radios:[],services:{usteer:{running:1}},warnings:['radio1 is not up']};
        if(method==='configure'){nodeConf={id:args[0],targets:args[1]};return {state:'saved'};}
        if(method==='diag')return {text:'cudy,m3000-v2 · OpenWrt 25.12.6\\n\\nSync hall · verified r2\\n  wifinet3 PROBLEM radio-down'};
        return {state:'started'};
    }
    if(method==='setup'){firstRun=false;return {state:'initialized'};}
    if(method==='edit_node'){
        const [id,label,parent,port,min_mbps,roam_disabled,canary]=args;
        const n=nodes.find(x=>x.id===id);
        if(n){if(label)n.label=label;if(parent)n.parent=parent;if(port!=null)n.port=port;
            if(roam_disabled!=null)n.roam_disabled=!!roam_disabled;if(n.observed)n.observed.mismatch=false;}
        if(canary)meta.canary=id;
        return {state:'saved',id};
    }
    if(method==='client_rule'){
        const [mac,name,steer,prefer]=args;
        for(const n of nodes)for(const c of n.clients||[])if(c.mac===mac){c.name=name||c.name;c.steer=steer;c.prefer=prefer||null;}
        return {state:'saved',mac};
    }
    if(method==='set_roam'){meta.roam_profile=args[0];return {state:'saved',profile:args[0]};}
    if(method==='reconnect')return {state:'restarted'};
    if(method==='summary'&&firstRun)return {error:'controller-only',setup:{id:'flint',targets:['default_radio0','default_radio1'],enrolled:false,ssid:'Home'}};
    if(method==='status')return {nodes};
    if(method==='roaming')return {seen:90,revision:2,mode:'active',profile:meta.roam_profile,sources:['flint','floor1'],excluded:['hall'],
        steers:[{mac:'02:00:00:00:01:0c',name:'Phone-Living',from:'flint',to:'floor1',state:'submitted',age:12}],
        trial:{mac:'02:00:00:00:01:0d',from:'floor1',to:'flint',state:'target-authorized',age:90},
        clients:[{mac:'02:00:00:00:01:0c',name:'Phone-Living',ip:'192.168.1.42',source:'flint',signal:-79,baseline:'IDLE',
            thresh:-70,min_gain:6,fallback:false,to:'floor1',gain:9,reason:'would suggest'}],
        history:[{at:50,mac:'02:00:00:00:01:0d',kind:'association changed',from:'floor1',to:'flint'}]};
    if(method==='summary')return {...meta,discovery,nodes:nodes.map(n=>({...n,...n.sync,
        missing:(n.sync?.missing||[]).map(m=>m.section+': '+m.why)}))};
    if(method==='submit'){
        const [action,raw]=args,data=JSON.parse(raw);
        if(action==='discover'){
            discovery={seconds:180,offers:[{id:'newap',host:'192.0.2.34',session:'fixture'}]};
            pending={state:'searching'};
        }else if(action==='radio-list'){
            const ch2=[1,2,3,4,5,6,7,8,9,10,11,12,13].map(c=>({ch:c,freq:2407+5*c,dfs:false}));
            const ch5=[36,40,44,48,52,56,60,64,100,104,108,112,116,120,124,128,132,136,140,144,149,153,157,161,165]
                .map(c=>({ch:c,freq:5000+5*c,dfs:c>=52&&c<=144}));
            const n=nodes.find(x=>x.id===data.id)||nodes[0];
            const list=(n.radio_cfg||[]).map(c=>({...c,
                channels:c.band==='2g'?ch2:ch5, widths:c.band==='2g'?[20,40]:[20,40,80,160]}));
            pending=data.id?{state:'radios',id:n.id,radios:list}:{state:'radios',nodes:{}};
        }else if(action==='radio-set'){
            const n=nodes.find(x=>x.id===data.id);
            const c=n?.radio_cfg?.find(x=>x.radio===data.radio);
            if(c){
                c.channel=data.channel;c.htmode=data.htmode;c.width=Number(data.htmode.replace(/[^0-9]+/,''));
                if(data.txpower!=null){
                    c.txpower=data.txpower==='auto'||data.txpower===''?null:Number(data.txpower);
                    if(c.txpower!=null)c.live_txpower=c.txpower;
                }
                if(data.country!=null)
                    c.country=data.country==='auto'||data.country===''?null:data.country;
            }
            pending={state:'applied',id:data.id,radio:data.radio,channel:data.channel,htmode:data.htmode,
                txpower:c?.txpower??null,country:c?.country??null};
        }else if(['preview','probe'].includes(action)) {
            discovery={seconds:0,offers:[]};
            pending={state:'review',token:'sample',key_changed:!!data.key,checks:[
                {id:data.id||'floor1',state:'ready',targets:['main'],changed:['main']}]};
        }else pending={state:'verified'};
        return {id:'sample'};
    }
    return pending;
}};
const view={extend:x=>x}, poll={add:fn=>window.refreshMesh=fn};
const topology=(function(view,rpc,poll,ui){
""" + view + """
})(view,rpc,poll,ui);
const settings=(function(view,rpc,poll,ui){
""" + manage + """
})(view,rpc,poll,ui);
const nodePage=(function(view,rpc,poll,ui){
""" + node + """
})(view,rpc,poll,ui);
const app=document.querySelector('#app');
document.querySelector('#manage').onclick=()=>{notes.replaceChildren();app.replaceChildren(settings.render());};
document.querySelector('#node').onclick=()=>{notes.replaceChildren();nodePage.load().then(d=>app.replaceChildren(nodePage.render(d)));};
document.querySelector('#first').onclick=()=>{firstRun=true;notes.replaceChildren();app.replaceChildren(settings.render());};
document.querySelector('#monitor').onclick=()=>app.replaceChildren(topology.render());
document.querySelector('#monitor').click();
</script>""")
print(out)
