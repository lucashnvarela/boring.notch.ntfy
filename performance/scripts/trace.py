#!/usr/bin/env python3
"""Summarize inclusive macOS Time Profiler samples for a single session."""
import argparse
import collections
import json
from pathlib import Path
import subprocess
import xml.etree.ElementTree as ET

# Match symbol names rather than image addresses so release builds remain comparable.
GROUPS = {
    'WebSocket receive': 'NtfyWebSocketClient.run(',
    'Message handling': 'NtfyManager.handleResponse(',
    'Message decoding': 'NtfyMessage.init(',
    'Inbox updates': 'NtfyStateViewModel.apply(',
    'History writes': 'NtfyHistory.Storage.write(',
    'SwiftUI view graph': 'ViewGraph',
}


def summarize(path):
    raw = subprocess.check_output([
        'xcrun', 'xctrace', 'export', '--input', str(path / 'profile.trace'),
        '--xpath', '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'
    ])
    root = ET.fromstring(raw)
    ids = {e.get('id'): e for e in root.iter() if e.get('id')}

    def resolve(element):
        return ids.get(element.get('ref'), element)

    counts = collections.Counter()
    total = 0
    for row in root.iter('row'):
        backtrace = row.find('tagged-backtrace')
        if backtrace is None:
            continue
        total += 1
        symbols = [resolve(frame).get('name', '') for frame in resolve(backtrace)]
        for label, fragment in GROUPS.items():
            if any(fragment in name for name in symbols):
                counts[label] += 1
        if any('NtfyManager.handleResponse(' in name for name in symbols):
            if any('ProcessInfo' in name and 'environment' in name for name in symbols):
                counts['Environment lookup during message handling'] += 1
    if not total:
        raise ValueError('No Time Profiler samples with backtraces were exported')
    groups = [*GROUPS, 'Environment lookup during message handling']
    summary = {'samples': total, 'inclusive_counts': {label: counts[label] for label in groups}}
    (path/'stacks.json').write_text(json.dumps(summary, indent=2)+'\n')
    return summary


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('session', type=Path)
    print(json.dumps(summarize(parser.parse_args().session), indent=2))
