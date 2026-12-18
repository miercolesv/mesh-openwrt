#!/usr/bin/env python3
"""Pseudonymize mesh traces before sharing them.

Reads JSON or JSON Lines (agent snapshots, mesh-roam samples and replays,
roam_probe reports, mesh-diag output) and writes the same structure with:

- every MAC address, also inside longer strings, replaced by a stable
  locally administered pseudonym,
- SSIDs replaced by ssid-XXXXXX and boot IDs by a stable fake UUID,
- credential-looking fields (key, password, psk, sae_password, token, code)
  removed.

The same --key-file gives the same pseudonyms across files, so walks can be
correlated. Without it a random key is used and the mapping is lost on exit.
Keep the key file private: it allows re-identification by brute force.
"""
import argparse
import hashlib
import hmac
import ipaddress
import json
import os
import re
import sys
from pathlib import Path

MAC = re.compile(r'(?<![0-9A-Fa-f:])([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})(?![0-9A-Fa-f:])')
IPV4 = re.compile(r'(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}(?![0-9.])')
UUID = re.compile(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', re.IGNORECASE)
SECRET_KEYS = {'key', 'password', 'passphrase', 'psk', 'sae_password', 'wpa_psk', 'secret', 'proof',
               'private_key', 'r0kh', 'r1kh'}
# String tokens/codes are pairing or confirmation secrets; integer code/token
# fields are 802.11v BTM status codes and dialog tokens in agent telemetry.
STRING_SECRET_KEYS = {'token', 'code'}
SSID_KEYS = {'ssid'}
HOST_KEYS = {'ip', 'host', 'hints'}
CLIENT_NAME_KEYS = {'hostname'}
TEST_NETS = ('192.0.2', '198.51.100', '203.0.113')


class Pseudonymizer:
    def __init__(self, key):
        self.key = key

    def digest(self, kind, value):
        return hmac.new(self.key, f'{kind}:{value}'.encode(), hashlib.sha256).digest()

    def mac(self, value):
        d = bytearray(self.digest('mac', value.lower())[:6])
        d[0] = (d[0] & 0xfc) | 0x02  # locally administered, unicast
        return ':'.join(f'{b:02x}' for b in d)

    def ip(self, value):
        try:
            addr = ipaddress.ip_address(value)
        except ValueError:
            return None
        d = self.digest('ip', addr.compressed)
        if addr.version == 4:
            return f'{TEST_NETS[d[0] % len(TEST_NETS)]}.{(d[1] % 254) + 1}'
        groups = [f'{d[i]:02x}{d[i + 1]:02x}' for i in range(0, 12, 2)]
        return 'fd00:0000:' + ':'.join(groups)

    def text(self, value):
        value = MAC.sub(lambda m: self.mac(m.group(1)), value)
        return IPV4.sub(lambda m: self.ip(m.group(0)) or m.group(0), value)

    def ssid(self, value):
        return 'ssid-' + self.digest('ssid', value).hex()[:6]

    def hostname(self, value, prefix='host'):
        return f'{prefix}-' + self.digest(prefix, value.lower()).hex()[:6]

    def uuid(self, value):
        h = self.digest('uuid', value.lower()).hex()
        return f'{h[:8]}-{h[8:12]}-4{h[13:16]}-8{h[17:20]}-{h[20:32]}'

    def walk(self, x, field=None, has_mac=False):
        if isinstance(x, dict):
            out = {}
            dict_has_mac = any(k.lower() == 'mac' for k in x)
            for k, v in x.items():
                kl = k.lower()
                if kl in SECRET_KEYS and isinstance(v, (str, int)) and not isinstance(v, bool):
                    continue
                if kl in STRING_SECRET_KEYS and isinstance(v, str):
                    continue
                out[self.text(k)] = self.walk(v, kl, dict_has_mac)
            return out
        if isinstance(x, list):
            return [self.walk(v, field, has_mac) for v in x]
        if isinstance(x, str):
            if field in SSID_KEYS:
                return self.ssid(x)
            if field in ('boot_id', 'epoch') and UUID.match(x):
                return self.uuid(x)
            if field in HOST_KEYS:
                mapped = self.ip(x)
                if mapped is not None:
                    return mapped
                if field == 'host' and x != 'local':
                    return self.hostname(x, 'host')
            if field in CLIENT_NAME_KEYS or (field == 'name' and has_mac):
                return self.hostname(x, 'client')
            return self.text(x)
        return x


def load_key(path):
    if path is None:
        return os.urandom(32)
    p = Path(path)
    if not p.exists():
        old = os.umask(0o077)
        try:
            p.write_bytes(os.urandom(32).hex().encode() + b'\n')
        finally:
            os.umask(old)
    key = bytes.fromhex(p.read_text().strip())
    if len(key) < 16:
        raise SystemExit('key file must hold at least 16 random bytes in hex')
    return key


def sanitize(stream, out, p):
    data = stream.read()
    try:
        out.write(json.dumps(p.walk(json.loads(data)), indent=2) + '\n')
        return
    except json.JSONDecodeError:
        pass
    for number, line in enumerate(data.splitlines(), 1):
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except json.JSONDecodeError:
            raise SystemExit(f'line {number}: not JSON; refusing to pass it through')
        out.write(json.dumps(p.walk(value), separators=(',', ':')) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('files', nargs='*', type=Path, help='input files (default stdin)')
    parser.add_argument('--key-file', help='hex key file, created if missing, for stable pseudonyms')
    parser.add_argument('--out-dir', type=Path, help='write NAME.shared.* here instead of stdout')
    args = parser.parse_args()
    p = Pseudonymizer(load_key(args.key_file))
    if not args.files:
        return sanitize(sys.stdin, sys.stdout, p)
    for f in args.files:
        with f.open() as stream:
            if args.out_dir:
                args.out_dir.mkdir(parents=True, exist_ok=True)
                name = f.name.replace('.local', '')
                target = args.out_dir / (Path(name).stem + '.shared' + (f.suffix or '.json'))
                with target.open('x') as out:
                    sanitize(stream, out, p)
                print(target)
            else:
                sanitize(stream, sys.stdout, p)


if __name__ == '__main__':
    main()
