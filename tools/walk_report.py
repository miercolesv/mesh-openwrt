#!/usr/bin/env python3
"""Summarize walk tests for a baseline versus candidate comparison.

Each argument is LABEL=FILE. A file is either a roam_probe report (the JSON
printed by `roam_probe.py report`) or mesh-roam replay output (JSON Lines from
`mesh-roam replay`, or the live /var/run/meshmon/roam snapshots collected over
time). Use the same label for every file of one policy, for example

    walk_report.py usteer=walk1.json usteer=walk1-roam.jsonl \\
                   shadow=walk2.json shadow=walk2-roam.jsonl

Probe reports give interruption and loss per transition window. Replay
output gives observed moves, quick returns, suggestions and BTM outcomes.
Replay compares recommendations only; an improvement needs paired live walks.
"""
import argparse
import json
import math
import statistics
import sys
from collections import Counter, OrderedDict
from pathlib import Path

MOVES = {'association changed', 'returned within 60s', 'suggested target authorized',
         'different target authorized', 'trace target authorized', 'trace different target'}


def nearest_rank(values, q):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[max(0, math.ceil(q * len(ordered)) - 1)]


def load(path):
    text = Path(path).read_text()
    try:
        data = json.loads(text)
        if isinstance(data, dict) and 'windows' in data:
            return 'probe', data
        if isinstance(data, dict) and 'history' in data:
            return 'replay', [data]
    except json.JSONDecodeError:
        pass
    frames = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.strip():
            try:
                frame = json.loads(line)
            except json.JSONDecodeError:
                raise SystemExit(f'{path}:{number}: not JSON')
            if not isinstance(frame, dict) or 'history' not in frame:
                raise SystemExit(f'{path}:{number}: not mesh-roam output')
            frames.append(frame)
    if not frames:
        raise SystemExit(f'{path}: empty')
    return 'replay', frames


class Policy:
    def __init__(self):
        self.walks = 0
        self.excess = []
        self.missing = []
        self.stalls = 0
        self.unbounded = 0
        self.events = OrderedDict()
        self.reasons = Counter()
        self.excluded = Counter()
        self.frames = 0

    def add_probe(self, r):
        self.walks += 1
        for w in r.get('windows', []):
            if w.get('excess_ms') is None:
                self.unbounded += 1
            elif w.get('sender_stall'):
                self.stalls += 1
            else:
                self.excess.append(w['excess_ms'])
            if w.get('missing_20ms') is not None:
                self.missing.append(w['missing_20ms'])

    def add_replay(self, frames):
        for f in frames:
            self.frames += 1
            for e in f.get('history', []):
                # Each frame repeats the rolling history; keep one copy per event.
                key = (e.get('at'), e.get('mac'), e.get('kind'), e.get('from'), e.get('to'))
                self.events[key] = e
            for c in f.get('clients', []):
                self.reasons[c.get('reason')] += 1
            for node in f.get('excluded', []):
                self.excluded[node] += 1

    def summary(self):
        kinds = Counter(e['kind'] for e in self.events.values())
        refused = sum(n for k, n in kinds.items() if k.startswith('BTM refused') or k == 'trace refused')
        return OrderedDict([
            ('walks', self.walks),
            ('transitions', len(self.excess)),
            ('excluded_windows', self.stalls + self.unbounded),
            ('median_excess_ms', round(statistics.median(self.excess), 2) if self.excess else None),
            ('p95_excess_ms', nearest_rank(self.excess, .95)),
            ('worst_excess_ms', max(self.excess) if self.excess else None),
            ('missed_20ms_total', sum(self.missing) if self.missing else None),
            ('missed_20ms_worst', max(self.missing) if self.missing else None),
            ('moves_observed', sum(n for k, n in kinds.items() if k in MOVES)),
            ('returns_within_60s', kinds['returned within 60s']),
            ('suggestions', kinds['would suggest'] + kinds['transition requested']),
            ('suggested_target_authorized', kinds['suggested target authorized'] + kinds['trace target authorized']),
            ('different_target', kinds['different target authorized'] + kinds['trace different target']),
            ('no_move_observed', kinds['no move observed']),
            ('btm_refused', refused),
            ('accepted_without_move', kinds['accepted without observed move'] +
             kinds['trace accepted without observed move']),
            ('roam_frames', self.frames),
            ('top_reasons', dict(self.reasons.most_common(5))),
            ('excluded_frames', dict(self.excluded)),
        ])


def table(results):
    labels = list(results)
    rows = [k for k in next(iter(results.values())) if not isinstance(next(iter(results.values()))[k], dict)]
    out = ['| Metric | ' + ' | '.join(labels) + ' |', '| --- |' + ' --- |' * len(labels)]
    for k in rows:
        out.append('| ' + k.replace('_', ' ') + ' | ' +
                   ' | '.join('—' if results[l][k] is None else str(results[l][k]) for l in labels) + ' |')
    for l in labels:
        extra = results[l]
        if extra['top_reasons']:
            out.append(f'\n{l} decisions: ' + ', '.join(f'{k} ×{v}' for k, v in extra['top_reasons'].items()))
        if extra['excluded_frames']:
            out.append(f'{l} excluded: ' + ', '.join(f'{k} ×{v}' for k, v in extra['excluded_frames'].items()))
    small = [l for l in labels if 0 < results[l]['transitions'] < 10]
    if small:
        out.append('\nFewer than ten transitions for ' + ', '.join(small) +
                   '. Show the individual trials rather than relying on p95.')
    return '\n'.join(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('inputs', nargs='+', metavar='LABEL=FILE')
    parser.add_argument('--json', action='store_true', help='print JSON instead of a Markdown table')
    args = parser.parse_args()
    policies = OrderedDict()
    for item in args.inputs:
        label, sep, path = item.partition('=')
        if not sep or not label or not path:
            parser.error(f'{item}: use LABEL=FILE')
        kind, data = load(path)
        policy = policies.setdefault(label, Policy())
        policy.add_probe(data) if kind == 'probe' else policy.add_replay(data)
    results = OrderedDict((l, p.summary()) for l, p in policies.items())
    if args.json:
        json.dump(results, sys.stdout, indent=2)
        print()
    else:
        print(table(results))


if __name__ == '__main__':
    main()
