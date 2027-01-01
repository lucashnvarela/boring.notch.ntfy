#!/usr/bin/env python3
"""Render local benchmark sessions with no third-party packages or network access.

Usage: report.py SESSION [SESSION ...] [--out DIRECTORY]
"""
from __future__ import annotations

import argparse
import csv
from datetime import datetime, timezone
import html
import json
import math
from pathlib import Path
import statistics
import sys

METRICS = {
    'cpu_pct': ('CPU', '%'),
    'rss_mb': ('Resident memory', 'MB'),
    'footprint_mb': ('Physical footprint', 'MB'),
    'threads': ('Threads', 'count'),
    'idle_wakeups': ('Package idle wakeups', 'count'),
    'interrupt_wakeups': ('Interrupt wakeups', 'count'),
    'energy_mj': ('Process energy', 'mJ'),
    'read_bytes': ('Disk reads', 'bytes'),
    'write_bytes': ('Disk writes', 'bytes'),
}
LIMITATIONS = [
    'CPU utilization uses 100% for one logical core. CPU and memory statistics describe recorded samples, so brief activity between samples may be missed.',
    'Publish-window CPU is an estimate based on sample overlap from first request to last response. Session CPU includes recovery and quiet time.',
    'RSS, physical footprint and allocation totals measure different things and must be compared separately. Memory units follow the collector.',
    'Network bytes are observed process-level counter increases. Loopback and short-lived sockets may be undercounted. Missing samples are not zero traffic.',
    'Process energy is the macOS estimated cumulative energy attributed to this PID. Average mW is the recorded mJ change divided by elapsed seconds. It excludes other processes and whole-system costs.',
    'Wakeup fields are cumulative libproc counters. They are unavailable on earlier sessions and cannot establish battery cost.',
    'Disk byte fields are cumulative counters. The report uses their first-to-last increase, excluding any detected counter reset.',
    'Repeat summaries average run means with equal weight. Percentiles shown for individual runs use linear interpolation and are descriptive, especially for short runs.',
    'Memory slope is a least-squares trend over the sampled interval. A positive slope alone does not establish a leak.',
    'Published, processed and cleared counts describe different events. Processing observations do not establish durable storage or cross-device delivery.',
    'Observed latency runs from publisher request start through application insertion. It includes local HTTP and server delivery time. Missing observations cannot be treated as zero latency.',
    'Recovery experiments retry ENOTCONN only in the temporary profiling build. Unmodified recovery sessions use the application policy.',
    'The local server, workload generator, instrumentation and other applications share host resources. Measurements do not isolate whole-device energy cost.',
    'Compare runs with matching hardware, build configuration, topic count, preview settings, workload and duration. No pass/fail thresholds are assumed.',
    'Time Profiler groups count sampled stacks containing matching symbols. Groups overlap. Inlining, missing symbols and brief calls can hide work.',
    'Instruments traces remain separate evidence. This report does not infer energy, wakeups, leaks, GPU cost or call-stack attribution from CPU samples.',
]


def number(value):
    try:
        result = float(value)
        return result if math.isfinite(result) else None
    except (TypeError, ValueError):
        return None


def quantile(values, q):
    values = sorted(values)
    if not values:
        return None
    offset = (len(values) - 1) * q
    lower = math.floor(offset)
    upper = math.ceil(offset)
    return values[lower] + (values[upper] - values[lower]) * (offset - lower)


def distribution(values):
    values = [v for v in values if v is not None]
    if not values:
        return {'count': 0}
    return {
        'count': len(values), 'mean': statistics.fmean(values),
        'median': statistics.median(values), 'min': min(values), 'max': max(values),
        'p95': quantile(values, .95), 'p99': quantile(values, .99),
        'sample_stddev': statistics.stdev(values) if len(values) > 1 else None,
    }


def slope(points):
    if len(points) < 3:
        return None
    xs, ys = zip(*points)
    xmean, ymean = statistics.fmean(xs), statistics.fmean(ys)
    denominator = sum((x - xmean) ** 2 for x in xs)
    return sum((x - xmean) * (y - ymean) for x, y in points) / denominator * 3600 if denominator else None


def read_json(path, required=False):
    if not path.exists() and not required:
        return {}
    value = json.loads(path.read_text())
    if not isinstance(value, dict):
        raise ValueError(f'{path} must contain a JSON object')
    return value


def safe_metadata(metadata):
    # Only export reporting fields. Tokens and arbitrary environment variables stay out.
    fields = ('scenario', 'revision', 'duration_s', 'hardware', 'macos', 'topics', 'previews', 'preview_sound',
              'build', 'started_at', 'power_source', 'sample_interval_s', 'warmup_s',
              'instrumented', 'server_version', 'hostname', 'notes', 'status', 'pid',
              'memory_unit', 'machine', 'cpu', 'ram_bytes', 'timestamp', 'power', 'processor',
              'memory_bytes', 'trace', 'ntfy', 'rate', 'messages', 'bytes', 'mark_all', 'recovery', 'retry_enotconn', 'manual')
    result = {key: metadata[key] for key in fields if key in metadata}
    if isinstance(result.get('trace'), str) and Path(result['trace']).is_absolute():
        result['trace'] = Path(result['trace']).name
    return result


def network_summary(path, pid, span, warnings):
    """Report only observed counter increases for the target PID."""
    rows = []
    if path.exists() and pid:
        with path.open(newline='') as stream:
            for row in csv.reader(stream):
                if len(row) >= 4 and row[1].endswith(f'.{pid}') and all(x.isdigit() for x in row[2:4]):
                    rows.append((int(row[2]), int(row[3])))
    if len(rows) < 2:
        warnings.append('No usable network counter interval for this process')
        return {}
    if len(rows) < span * .95:
        warnings.append('Network counters cover only part of the recording')
    result = {'network_samples': len(rows)}
    for index, name in enumerate(('bytes_in', 'bytes_out')):
        values = [row[index] for row in rows]
        if any(b < a for a, b in zip(values, values[1:])):
            warnings.append(f'{name} reset as sockets changed. No traffic total is available')
        else:
            result[name] = values[-1] - values[0]
    return result


def publish_cpu(path, started, samples):
    """Time-weight CPU intervals overlapping the actual publish window."""
    if not started or not path.exists():
        return None
    with path.open(newline='') as stream:
        requests = list(csv.DictReader(stream))
    if not requests:
        return None
    first = min(float(r['sent']) for r in requests) - started
    last = max(float(r['response']) for r in requests) - started
    total = duration = 0
    for previous, current in zip(samples, samples[1:]):
        if current['cpu_pct'] is None:
            continue
        overlap = min(last, current['elapsed_s']) - max(first, previous['elapsed_s'])
        if overlap > 0:
            total += overlap * current['cpu_pct']
            duration += overlap
    return total / duration if duration else None


def load_session(path):
    path = path.resolve()
    metadata = safe_metadata(read_json(path / 'metadata.json', required=True))
    warnings = []
    rows = []
    with (path / 'resources.csv').open(newline='') as stream:
        reader = csv.DictReader(stream)
        if 'elapsed_s' not in (reader.fieldnames or []):
            raise ValueError(f'{path}/resources.csv requires elapsed_s')
        for row in reader:
            time = number(row.get('elapsed_s'))
            if time is None or time < 0:
                warnings.append('A sample with an invalid timestamp was excluded')
                continue
            rows.append({'elapsed_s': time, **{key: number(row.get(key)) for key in METRICS}})
    if any(b['elapsed_s'] < a['elapsed_s'] for a, b in zip(rows, rows[1:])):
        warnings.append('Sample timestamps arrived out of order and were sorted')
    rows.sort(key=lambda row: row['elapsed_s'])
    if not rows:
        warnings.append('No usable resource samples were recorded')
    span = rows[-1]['elapsed_s'] - rows[0]['elapsed_s'] if rows else 0
    stats = {key: distribution([row[key] for row in rows]) for key in METRICS}
    for key in ('rss_mb', 'footprint_mb'):
        points = [(row['elapsed_s'], row[key]) for row in rows if row[key] is not None]
        stats[key]['slope_mb_per_hour'] = slope(points)
        stats[key]['last_minus_first_mb'] = points[-1][1] - points[0][1] if points else None
    for key in ('read_bytes', 'write_bytes', 'idle_wakeups', 'interrupt_wakeups', 'energy_mj'):
        values = [row[key] for row in rows if row[key] is not None]
        reset = any(b < a for a, b in zip(values, values[1:]))
        stats[key]['counter_reset'] = reset
        stats[key]['total_delta'] = values[-1] - values[0] if len(values) > 1 and not reset else None
        if reset:
            warnings.append(f'{METRICS[key][0]} counter reset. Its total delta is unavailable')
    if span < 60:
        warnings.append('Less than one minute of samples. Treat this session as a short observation')
    missing = [METRICS[key][0] for key, value in stats.items() if not value['count']]
    if missing:
        warnings.append('No samples for ' + ', '.join(missing))
    stacks = read_json(path / 'stacks.json')
    work = read_json(path / 'workload.json')
    workload = {key: work[key] for key in ('planned', 'accepted', 'processed', 'cleared', 'errors', 'publish_s', 'history_bytes', 'preview_batches', 'sound_requests') if key in work}
    diag = read_json(path / 'collection.json')
    connection_file = path/'connections.json'
    if connection_file.exists():
        for event in json.loads(connection_file.read_text()):
            if event[0] == 'failure' and len(event) == 6:
                warnings.append(f'{event[1]} connection failed ({event[3]} {event[4]}), retry decision {event[5]}')
    energy = stats['energy_mj']['total_delta']
    if (energy is not None and span > 0 and rows[0]['energy_mj'] is not None
            and rows[-1]['energy_mj'] is not None):
        workload['average_process_mw'] = round(energy / span, 4)
    if not diag.get('complete'):
        warnings.append('Collection was incomplete or unverified')
    active_cpu = publish_cpu(path/'published.csv', diag.get('start_wall_time'), rows)
    if active_cpu is not None:
        workload['publish_window_cpu_pct'] = round(active_cpu, 4)
    workload.update(network_summary(path/'network.csv', diag.get('pid'), span, warnings))
    if diag.get('cpu_seconds') is not None:
        workload['cpu_seconds'] = diag['cpu_seconds']
    latency_values = [number(value) for value in work.get('latencies_ms', [])]
    workload['latency_ms'] = distribution(latency_values)
    publish = number(work.get('publish_s'))
    accepted = number(work.get('accepted'))
    processed = number(work.get('processed'))
    workload['accepted_per_second'] = accepted / publish if accepted is not None and publish and publish > 0 else None
    workload['observed_processing_fraction'] = processed / accepted if processed is not None and accepted and accepted > 0 else None
    if accepted is not None and processed is not None and accepted != processed:
        warnings.append('Accepted and processed counts differ. Inspect the event logs and observation window')
    if number(work.get('errors')):
        warnings.append('The generator reported publishing errors')
    if metadata.get('mark_all') and work.get('cleared') != processed:
        warnings.append('The recorded clear count differs from the number of inserted messages')
    if 'preview_batches' in work:
        batches = work['preview_batches']
        expected_sounds = batches if metadata.get('preview_sound') else 0
        if bool(batches) != metadata.get('previews') or work.get('sound_requests') != expected_sounds:
            warnings.append('Recorded preview batches or sound requests differ from the selected mode')
    if not work:
        warnings.append('No workload summary was provided')
    return {'name': path.name, 'metadata': metadata, 'samples': rows,
            'sample_span_s': span, 'statistics': stats, 'workload': workload,
            'warnings': list(dict.fromkeys(warnings)), 'stacks': stacks}


def group_runs(runs):
    groups = {}
    fields = ('scenario', 'revision', 'hardware', 'macos', 'topics', 'previews', 'preview_sound', 'build', 'duration_s', 'warmup_s', 'instrumented',
              'power', 'processor', 'memory_bytes', 'trace', 'ntfy', 'rate', 'messages', 'bytes',
              'mark_all', 'recovery', 'retry_enotconn', 'manual')
    for run in runs:
        config = {key: run['metadata'].get(key) for key in fields}
        signature = json.dumps(config, sort_keys=True)
        groups.setdefault(signature, {'configuration': config, 'runs': []})['runs'].append(run)
    output = []
    for group in groups.values():
        members = group.pop('runs')
        group['run_names'] = [run['name'] for run in members]
        group['repeat_count'] = len(members)
        group['run_means'] = {key: distribution([run['statistics'][key].get('mean') for run in members])
                              for key in METRICS if key not in ('read_bytes', 'write_bytes', 'idle_wakeups', 'interrupt_wakeups', 'energy_mj')}
        output.append(group)
    return output


def fmt(value, digits=2):
    return '—' if number(value) is None else f'{float(value):,.{digits}f}'


def cell(value):
    if isinstance(value, (dict, list)):
        value = json.dumps(value, ensure_ascii=False)
    return str(value).replace('|', '\\|').replace('\n', ' ')


def markdown(report):
    out = ['# Boring Notch performance report', '', 'Generated ' + report['generated_at'], '',
           '| Session | Scenario | Revision | Samples | Span (s) | CPU mean (%) | CPU p95 (%) | RSS mean (MB) | RSS peak (MB) |',
           '|---|---|---|---:|---:|---:|---:|---:|---:|']
    for run in report['runs']:
        meta, stats = run['metadata'], run['statistics']
        out.append('| ' + ' | '.join(map(cell, [run['name'], meta.get('scenario', 'Unknown'), str(meta.get('revision', 'Unknown'))[:12],
                   len(run['samples']), fmt(run['sample_span_s']), fmt(stats['cpu_pct'].get('mean'), 3),
                   fmt(stats['cpu_pct'].get('p95'), 3), fmt(stats['rss_mb'].get('mean')), fmt(stats['rss_mb'].get('max'))])) + ' |')
    out.extend(['', '## Repeated scenarios', '', 'Each group uses matching recorded configuration. Values summarize run means with equal weight.', '',
                '| Scenario | Revision | Repeats | CPU mean (%) | CPU run-mean range (%) | RSS mean (MB) |',
                '|---|---|---:|---:|---|---:|'])
    for group in report['groups']:
        config, stats = group['configuration'], group['run_means']
        out.append('| ' + ' | '.join(map(cell, [config.get('scenario'), str(config.get('revision'))[:12], group['repeat_count'],
                   fmt(stats['cpu_pct'].get('mean'), 3), fmt(stats['cpu_pct'].get('min')) + ' to ' + fmt(stats['cpu_pct'].get('max')),
                   fmt(stats['rss_mb'].get('mean'))])) + ' |')
    for run in report['runs']:
        out.extend(['', '## ' + run['name'], '', '| Setting | Value |', '|---|---|'])
        out.extend('| ' + cell(k) + ' | ' + cell(v) + ' |' for k, v in run['metadata'].items())
        out.extend(['', '| Metric | Count | Mean | Median | P95 | P99 | Peak |', '|---|---:|---:|---:|---:|---:|---:|'])
        for key in ('cpu_pct', 'rss_mb', 'footprint_mb', 'threads'):
            stats = run['statistics'][key]
            out.append('| ' + ' | '.join([METRICS[key][0] + ' (' + METRICS[key][1] + ')', str(stats['count']),
                       *[fmt(stats.get(k)) for k in ('mean', 'median', 'p95', 'p99', 'max')]]) + ' |')
        out.extend(['', 'RSS change was ' + fmt(run['statistics']['rss_mb'].get('last_minus_first_mb')) + ' MB over the recorded interval. '
                    + 'The fitted slope was ' + fmt(run['statistics']['rss_mb'].get('slope_mb_per_hour')) + ' MB/hour.', '',
                    'Disk counter increases were ' + fmt(run['statistics']['read_bytes'].get('total_delta'), 0) + ' bytes read and '
                    + fmt(run['statistics']['write_bytes'].get('total_delta'), 0) + ' bytes written.', '',
                    '| Workload | Value |', '|---|---|'])
        for key, value in run['workload'].items():
            if key != 'latency_ms':
                out.append('| ' + cell(key) + ' | ' + cell(value if value is not None else 'Unavailable') + ' |')
        for metric in ('idle_wakeups', 'interrupt_wakeups'):
            if run['statistics'][metric].get('total_delta') is not None:
                out.append('| ' + METRICS[metric][0] + ' | ' + fmt(run['statistics'][metric]['total_delta'], 0) + ' |')
        energy = run['statistics']['energy_mj']['total_delta']
        if energy is not None:
            out.append('| Process energy (mJ) | ' + fmt(energy, 3) + ' |')
        latency = run['workload']['latency_ms']
        out.append('| Observed latency p95 (ms) | ' + fmt(latency.get('p95')) + ' |')
        if run['stacks']:
            out.extend(['', f"Inclusive Time Profiler counts across {run['stacks']['samples']} samples",
                        '', '| Stack contains | Samples |', '|---|---:|'])
            for label, count in run['stacks']['inclusive_counts'].items():
                out.append('| ' + cell(label) + ' | ' + str(count) + ' |')
        if run['warnings']:
            out.extend(['', 'Observations', ''])
            out.extend('- ' + text for text in run['warnings'])
    out.extend(['', '## Measurement limits', ''])
    out.extend('- ' + text for text in report['limitations'])
    return '\n'.join(out) + '\n'


HTML = r'''<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Boring Notch performance</title>
<style>
:root{color-scheme:dark;--bg:#101318;--panel:#1a2029;--line:#303a48;--text:#e9eef5;--muted:#aab8ca;--accent:#77b7ff}*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px/1.6 system-ui,sans-serif}main{max-width:1180px;margin:auto;padding:42px 28px}h1{font-size:34px;margin:6px 0 8px;letter-spacing:-.7px}h2{font-size:21px;margin:0 0 16px}p{color:var(--muted)}.eyebrow{color:var(--accent);font-size:12px;letter-spacing:2px;text-transform:uppercase}.panel{background:var(--panel);border:1px solid var(--line);border-radius:16px;padding:24px;margin:22px 0}.controls{display:flex;flex-wrap:wrap;gap:14px;align-items:center}select{background:#111821;border:1px solid var(--line);color:var(--text);padding:10px;border-radius:8px;max-width:100%}label{color:var(--muted)}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:16px;margin:22px 0}.card{padding:18px;border:1px solid var(--line);border-radius:12px}.card strong{display:block;font-size:27px;font-weight:600}.card small{color:var(--muted)}.scroll{overflow:auto}table{width:100%;border-collapse:collapse;font-size:13px}th{text-align:left;color:var(--muted);font-weight:500;white-space:nowrap}td,th{padding:12px 10px;border-bottom:1px solid var(--line)}td{font-variant-numeric:tabular-nums}svg{width:100%;display:block;touch-action:pan-y}.legend{display:flex;gap:16px;flex-wrap:wrap;font-size:12px;margin-top:8px}.swatch{display:inline-block;width:10px;height:10px;border-radius:50%;margin-right:6px}.note{font-size:13px;color:var(--muted)}details{border-top:1px solid var(--line);padding:12px 0}summary{cursor:pointer}pre{white-space:pre-wrap;word-break:break-word;font-size:12px;color:var(--muted)}.hover{font-size:13px;min-height:23px;color:var(--accent)}a{color:var(--accent)}button{border:1px solid var(--line);background:#26374d;color:var(--text);padding:10px 14px;border-radius:8px;cursor:pointer}@media(max-width:600px){main{padding:24px 12px}.panel{padding:16px}h1{font-size:27px}}
</style>
<main><div class="eyebrow">Local resource measurements</div><h1>Boring Notch performance</h1><p id="subtitle"></p>
<div class="panel"><div class="controls"><label>Scenario <select id="scenario"></select></label><label>Metric <select id="metric"></select></label><button id="download">Download summary JSON</button></div><div class="cards" id="cards"></div><svg id="chart" viewBox="0 0 1050 300" role="img" aria-label="Resource timeline"></svg><div class="hover" id="hover">Move over the chart to inspect samples</div><div id="legend" class="legend"></div><p class="note">Elapsed time aligns each run. Gaps indicate missing samples. Metrics use collector units. Cumulative disk counters are shown as recorded.</p></div>
<div class="panel"><h2>Session comparison</h2><p class="note">Highlighted rows missed deliveries within the recording window. Footprint is the mean physical memory charged to the process.</p><div class="scroll"><table><thead><tr><th>Session</th><th>Revision</th><th>Span</th><th>CPU mean</th><th>CPU p95</th><th>RSS mean</th><th>Footprint</th><th>Mean mW</th><th>Publishing CPU</th><th>Processed / accepted</th><th>Clears</th><th>Latency p95</th></tr></thead><tbody id="rows"></tbody></table></div></div>
<div class="panel"><h2>Repeated measurements</h2><p class="note">Groups match the recorded configuration. Each run has equal weight.</p><div class="scroll"><table><thead><tr><th>Scenario</th><th>Revision</th><th>Runs</th><th>CPU mean</th><th>CPU run-mean range</th><th>RSS mean</th></tr></thead><tbody id="groups"></tbody></table></div></div>
<div class="panel"><h2>Session details</h2><div id="details"></div></div>
<div class="panel"><h2>How to interpret this report</h2><ul id="limits"></ul></div><p class="note">Generated locally. This report loads no external scripts, fonts or telemetry.</p></main>
<script type="application/json" id="data">__DATA__</script>
<script>
'use strict';
const data=JSON.parse(document.getElementById('data').textContent), $=id=>document.getElementById(id);
const colors=['#77b7ff','#72d7b4','#ffc477','#d5a4ff','#ff8fa3','#a6ca66','#5dd5e3',
              '#e47e49','#e4bcf9','#aaaaff','#f0dc86','#bcddf9','#d69eb6'];
function runName(run) {
    const m=run.metadata, t=m.timestamp?.slice(11,19)||'';
    return [m.scenario || run.name,t,m.trace].filter(Boolean).join(' · ');
}
const metrics=__METRICS__, fmt=(v,n=2)=>v==null?'—':Number(v).toLocaleString(undefined,{maximumFractionDigits:n,minimumFractionDigits:n});
function node(tag,text){const el=document.createElement(tag);if(text!=null)el.textContent=text;return el}
function tr(parent,values){const row=node('tr');values.forEach(v=>row.append(node('td',v)));parent.append(row)}
$('subtitle').textContent=`${data.runs.length} sessions · Generated ${data.generated_at}`;
['All scenarios',...new Set(data.runs.map(r=>String(r.metadata.scenario||'Unknown')))].forEach(s=>{const op=node('option',s);op.value=s;$('scenario').append(op)});
Object.entries(metrics).forEach(([key,[label,unit]])=>{const op=node('option',label+(unit?' ('+unit+')':''));op.value=key;$('metric').append(op)});
const svgNS='http://www.w3.org/2000/svg';function svg(tag,attrs){const el=document.createElementNS(svgNS,tag);Object.entries(attrs).forEach(([k,v])=>el.setAttribute(k,v));return el}
let visible=[],xmax=1;
function render(){visible=data.runs.filter(r=>$('scenario').value==='All scenarios'||String(r.metadata.scenario||'Unknown')===$('scenario').value);const metric=$('metric').value,unit=metrics[metric][1];
$('rows').replaceChildren();$('cards').replaceChildren();$('legend').replaceChildren();$('details').replaceChildren();$('chart').replaceChildren();
const values=visible.flatMap(r=>r.samples.map(s=>s[metric]).filter(v=>v!=null));
[['Sessions',visible.length],['Samples',values.length],['Lowest recorded',values.length?fmt(Math.min(...values))+' '+unit:'—'],['Highest recorded',values.length?fmt(Math.max(...values))+' '+unit:'—']].forEach(([label,value])=>{const c=node('div');c.className='card';c.append(node('small',label),node('strong',value));$('cards').append(c)});
xmax=Math.max(1,...visible.map(r=>r.samples.length?r.samples.at(-1).elapsed_s:0));const ymax=values.length?Math.max(1,...values)*1.08:1;
for(let i=0;i<=4;i++){const y=245-i*52;const line=svg('line',{x1:72,y1:y,x2:1024,y2:y,stroke:'#303a48'});const text=svg('text',{x:63,y:y+4,'text-anchor':'end',fill:'#aab8ca','font-size':11});text.textContent=fmt(ymax*i/4,1);$('chart').append(line,text)}
for(let i=0;i<=4;i++){const t=svg('text',{x:72+i*238,y:278,'text-anchor':'middle',fill:'#aab8ca','font-size':11});t.textContent=fmt(xmax*i/4,0)+' s';$('chart').append(t)}
visible.forEach((r,index)=>{let path='',continuous=false;const color=colors[index%colors.length];r.samples.forEach(s=>{if(s[metric]==null){continuous=false;return}const x=72+s.elapsed_s/xmax*952,y=245-s[metric]/ymax*208;path+=(continuous?' L':' M')+x.toFixed(2)+' '+y.toFixed(2);continuous=true});$('chart').append(svg('path',{d:path,stroke:color,fill:'none','stroke-width':2}));const item=node('span'),sw=node('span');sw.className='swatch';sw.style.background=color;item.append(sw,document.createTextNode(runName(r)));$('legend').append(item);
const s=r.statistics,w=r.workload;
tr($('rows'),[runName(r),String(r.metadata.revision||'Unknown').slice(0,7),
    fmt(r.sample_span_s,0)+' s',fmt(s.cpu_pct.mean,3)+'%',fmt(s.cpu_pct.p95,3)+'%',
    fmt(s.rss_mb.mean)+' MB',fmt(s.footprint_mb.mean)+' MB',
    fmt(w.average_process_mw,3),
    w.publish_window_cpu_pct==null?'—':fmt(w.publish_window_cpu_pct,3)+'%',
    w.planned?(w.processed??'—')+' / '+(w.accepted??'—'):'—',
    r.metadata.mark_all?w.cleared:'—',w.latency_ms.p95==null?'—':fmt(w.latency_ms.p95)+' ms']);
if (w.planned && w.processed!==w.planned) $('rows').lastElementChild.style.color='#ffa891';
const detail=node('details');detail.append(node('summary',r.name));const list=node('ul');r.warnings.forEach(w=>list.append(node('li',w)));detail.append(list,node('pre',JSON.stringify({metadata:r.metadata,statistics:r.statistics,workload:r.workload,stacks:r.stacks},null,2)));$('details').append(detail)});
$('groups').replaceChildren();data.groups.filter(g=>$('scenario').value==='All scenarios'||String(g.configuration.scenario||'Unknown')===$('scenario').value).forEach(g=>{const s=g.run_means;tr($('groups'),[g.configuration.scenario||'Unknown',String(g.configuration.revision||'Unknown').slice(0,12),g.repeat_count,fmt(s.cpu_pct.mean,3)+'%',fmt(s.cpu_pct.min)+'–'+fmt(s.cpu_pct.max)+'%',fmt(s.rss_mb.mean)+' MB'])});
$('hover').textContent=values.length?'Move over the chart to inspect samples':'No samples for the selected metric';}
$('chart').addEventListener('pointermove',e=>{const box=$('chart').getBoundingClientRect();const time=Math.max(0,Math.min(xmax,((e.clientX-box.left)/box.width*1050-72)/952*xmax)),m=$('metric').value;const parts=visible.map(r=>{const valid=r.samples.filter(s=>s[m]!=null);if(!valid.length||time>r.sample_span_s+.5)return null;const p=valid.reduce((a,b)=>Math.abs(a.elapsed_s-time)<Math.abs(b.elapsed_s-time)?a:b);return runName(r)+' '+fmt(p[m])+' '+metrics[m][1]+' at '+fmt(p.elapsed_s,1)+' s'}).filter(Boolean);$('hover').textContent=parts.join(' · ')});
$('scenario').addEventListener('change',render);$('metric').addEventListener('change',render);data.limitations.forEach(text=>$('limits').append(node('li',text)));
$('download').addEventListener('click',()=>{const blob=new Blob([JSON.stringify(data,null,2)],{type:'application/json'}),url=URL.createObjectURL(blob),a=node('a');a.href=url;a.download='summary.json';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000)});render();
</script></html>'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('sessions', type=Path, nargs='+')
    parser.add_argument('--out', type=Path, help='Output directory. Defaults to the single session, or ./performance-report')
    args = parser.parse_args()
    out = args.out or (args.sessions[0] if len(args.sessions) == 1 else Path('performance-report'))
    try:
        runs = [load_session(path) for path in dict.fromkeys(path.resolve() for path in args.sessions)]
        report = {'schema_version': 1, 'generated_at': datetime.now(timezone.utc).isoformat(),
                  'runs': runs, 'groups': group_runs(runs), 'limitations': LIMITATIONS}
        out.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(report, indent=2, ensure_ascii=False, allow_nan=False)
        (out / 'summary.json').write_text(payload + '\n')
        (out / 'report.md').write_text(markdown(report))
        # Escape HTML-significant characters even inside the non-executable JSON script.
        embedded = payload.replace('&', '\\u0026').replace('<', '\\u003c').replace('>', '\\u003e')
        (out / 'report.html').write_text(HTML.replace('__DATA__', embedded).replace('__METRICS__', json.dumps(METRICS)))
    except (OSError, ValueError, TypeError) as error:
        parser.exit(1, f'Report generation failed. {error}\n')
    print(out.resolve() / 'report.html')


if __name__ == '__main__':
    main()
