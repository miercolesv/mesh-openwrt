"""Optional Chromium smoke test. Run tools/preview.py first."""
import json
import time
import os
from pathlib import Path
from playwright.sync_api import sync_playwright

url = (Path(__file__).resolve().parents[1] / 'build/demo.html').as_uri()
with sync_playwright() as pw:
    browser = pw.chromium.launch(executable_path=os.getenv('CHROMIUM'))
    for width in [1280, 375]:
        page = browser.new_page(viewport=dict(width=width, height=920), is_mobile=width < 500)
        errors = []
        page.on('pageerror', lambda e: errors.append(str(e)))
        page.set_default_timeout(5000)
        page.goto(url)
        assert 'wifinet3: radio down' in page.text_content('#app')
        page.click('[data-id=hall]')
        assert 'Below 1000 Mbps' in page.text_content('#app')
        assert 'Inferred · check saved wiring' in page.text_content('#app')
        assert '720.6' in page.text_content('#app')
        page.screenshot(path=f'build/topology-{width}.png', full_page=True)
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        page.click('text=Clients')
        assert '-88 dBm' in page.text_content('#app')
        assert 'Phone-Living' in page.text_content('#app')
        page.evaluate("nodes[1].state='stale';delete nodes[1].radios;nodes[0].label='<img src=x>';refreshMesh()")
        assert '-88 dBm' not in page.text_content('#app')
        assert not page.locator('#app img').count()
        page.evaluate("nodes[0].label='Living room'")
        page.click('text=Radio advice')
        page.wait_for_selector('text=Review candidate 5745 MHz')
        assert '1 neighbouring radios' in page.text_content('#app')
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        page.locator('#app button:has-text("Edit")').nth(1).click()
        page.wait_for_selector('#mesh-radio-width')
        page.select_option('#mesh-radio-width', '160')
        ch_opts = page.locator('#mesh-radio-channel option').all_text_contents()
        assert not any('Ch 149' in t for t in ch_opts), ch_opts
        page.select_option('#mesh-radio-width', '80')
        page.select_option('#mesh-radio-channel', '149')
        page.select_option('#mesh-radio-txpower', '17')
        page.fill('#mesh-radio-country', 'US')
        page.click('#modal button:has-text("Apply")')
        page.wait_for_selector('text=applied ch 149 (HE80)')
        assert '17 dBm · US' in page.text_content('#notes')
        assert '17 dBm · US' in page.text_content('#app')
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        fixture = dict(node='flint', dev='phy0-ap0', primary=2412, width=20, country='IE',
                       measured=int(time.time()), neighbors=[dict(center=2412, width=20, dbm=-50)],
                       channels=[dict(primary=f, center=f, width=20, allowed=True, dfs=False, busy=b)
                                 for f, b in [(2412, 60), (2462, 15)]])
        def check(data, expected):
            page.locator('input[type=file]').set_input_files(
                dict(name='test.json', mimeType='application/json', buffer=json.dumps(data).encode()))
            page.wait_for_selector('text=' + expected)
        check(fixture, 'Review candidate 2462 MHz')
        page.screenshot(path=f'build/advice-{width}.png', full_page=True)
        check(dict(fixture, measured=0), 'Hold current channel.')
        fixture['channels'][1]['dfs'] = True
        check(fixture, 'Need the current channel')
        page.click('#manage')
        assert 'inactive · wifinet3: radio-down' in page.text_content('#app')
        page.locator('#app button:has-text("Edit")').nth(1).click()
        page.wait_for_selector('#mesh-edit-speed')
        page.click('#modal button:has-text("Cancel")')
        page.select_option('#mesh-roaming', 'on')
        page.fill('#mesh-ssid', 'New Wi-Fi')
        assert 'Seen by usteer' in page.text_content('#app')
        page.screenshot(path=f'build/manage-{width}.png', full_page=True)
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        page.fill('#mesh-key', 'example123')
        page.click('#app button:has-text("Preview")')
        assert 'do not match' in page.text_content('#app')
        page.fill('#mesh-repeat', 'example123')
        page.click('#app button:has-text("Preview")')
        page.click('#modal button:has-text("Apply")')
        page.wait_for_selector('text=All participating APs verified.')
        assert page.input_value('#mesh-key') == ''
        page.click('#app button:has-text("Rollback")')
        page.click('#modal button:has-text("Cancel")')
        page.select_option('#mesh-candidate', 'attic')
        page.click('text=Check AP')
        page.click('#modal button:has-text("Enroll AP")')
        page.wait_for_selector('text=All participating APs verified.')
        assert not page.locator('#mesh-code').count()
        page.click('text=Start discovery')
        page.click('text=newap · 192.0.2.34')
        assert page.input_value('#mesh-id') == 'newap'
        assert page.is_disabled('#mesh-host')
        page.fill('#mesh-code','a'*32)
        page.click('text=Pair and check AP')
        page.wait_for_selector('#modal button:has-text("Enroll AP")')
        page.wait_for_selector('#mesh-code', state='detached')
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        page.click('#modal button:has-text("Cancel")')
        # Mesh node page on an AP: sections, pairing code, survey.
        page.click('#node')
        page.wait_for_selector('text=Pair with the controller')
        text = page.text_content('#app')
        assert '0123456789abcdef0123456789abcdef' in text and 'Radio down' in text
        assert 'hidden network' in text and 'Channel survey' in text
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        page.screenshot(path=f'build/node-{width}.png', full_page=True)
        page.click('text=Run diagnostics')
        page.wait_for_selector('text=PROBLEM radio-down')
        page.click('#app button:has-text("Save")')
        page.wait_for_selector('text=Saved. The sync receiver is running.')
        # First run on the router: set up the controller, then add the first AP.
        page.click('#first')
        page.wait_for_selector('text=Set up this router as controller')
        page.screenshot(path=f'build/setup-{width}.png', full_page=True)
        page.click('text=Set up this router as controller')
        page.wait_for_selector('text=Controller ready')
        assert not errors, errors
        print(width, 'ok')
        page.close()
    browser.close()
