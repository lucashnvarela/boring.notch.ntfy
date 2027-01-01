"""Profile a disposable Boring Notch Release build against a private ntfy instance."""
import argparse
import concurrent.futures
import contextlib
import csv
import datetime
import json
import os
from pathlib import Path
import platform
import signal
import sys
import subprocess
import tempfile
import time

from collect import sample
from stress import ROOT, Server, stop

TARGET = ROOT / '.local'
if os.environ.get('BENCH_UPSTREAM') == '1':
    TARGET /= 'upstream'
APP = TARGET / 'build/Build/Products/Release/Boring Notch.app'
BINARY = APP / 'Contents/MacOS/Boring Notch'


def write(path, obj):
    path.write_text(json.dumps(obj, indent=2)+'\n')


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def events(log):
    return [line.split() for line in log.read_text(errors='replace').splitlines() if line.startswith('BENCH ')]


def wait_ready(app, log, topics):
    for _ in range(300):
        if app.poll() is not None:
            raise RuntimeError(f'Profiling process exited ({app.returncode})')
        lines = events(log)
        ready = {r[2] for r in lines if r[:2] == ['BENCH', 'ready']}
        if ['BENCH','launched'] in lines and ready == set(topics):
            return
        time.sleep(.1)
    raise TimeoutError('No launch or history catch-up marker for every topic')


@contextlib.contextmanager
def monitors(pid, out, duration, trace):
    with contextlib.ExitStack() as stack:
        network = stack.enter_context((out/'network.csv').open('w'))
        net = subprocess.Popen(['nettop', '-P', '-n', '-x', '-p', str(pid), '-J', 'bytes_in,bytes_out',
                                '-L', str(int(duration)+1)], stdout=network, stderr=subprocess.DEVNULL)
        stack.callback(stop, net)
        if trace:
            log = stack.enter_context((out/'trace.log').open('w'))
            record = subprocess.Popen(['xcrun', 'xctrace', 'record', '--template', trace,
                                       '--attach', str(pid), '--time-limit', f'{duration}s',
                                       '--output', str(out/'profile.trace')], stdout=log, stderr=log)
            stack.callback(stop, record)
        yield
        # nettop buffers redirected CSV until it exits. Let the final sample flush.
        try:
            net.wait(timeout=4)
        except subprocess.TimeoutExpired:
            stop(net)
        if trace:
            if record.wait(timeout=90):
                raise RuntimeError(f'Instruments failed, inspect {out}/trace.log')


def exercise(server, scenario, out):
    if scenario.get('recovery'):
        time.sleep(2)
        offline = time.time()
        server.close()
        time.sleep(3)
        server.start()
        write(out/'restart.json', {'shutdown_requested': offline, 'ready': time.time()})
    return server.publish(scenario, out)


def run(name, trace, duration):
    s = json.loads((ROOT/'scenarios'/f'{name}.json').read_text())
    seconds = s['duration_s'] if duration is None else duration
    if s.get('manual'):
        print('Manual workload:', s['manual'], flush=True)
    count = s['messages']
    if seconds < 2 or not 0 <= s['topics'] <= 100 or not 0 <= count <= 100000:
        raise ValueError('Invalid scenario limits')
    if s.get('mark_all') and count > 50*s['topics']:
        raise ValueError('Mark-all would exceed the per-topic message limit')
    if count and (not s['topics'] or not 0 < s['rate'] <= 200 or count/s['rate'] + (5 if s.get('recovery') else 0) >= seconds):
        raise ValueError('Invalid load or insufficient recording time')
    if command('/usr/libexec/PlistBuddy','-c','Print CFBundleIdentifier',str(APP/'Contents/Info.plist')) != 'theboringteam.boringnotch.profiling':
        raise RuntimeError('Refusing to run a non-profiling bundle')
    now = datetime.datetime.now(datetime.timezone.utc)
    out = ROOT/'results'/(now.strftime('%Y%m%dT%H%M%S.%fZ-')+name)
    out.mkdir(parents=True)
    metadata = dict(s, scenario=name, duration_s=seconds, build='Release', timestamp=now.isoformat(),
                    instrumented='preview-markers-v3',
                    revision=(TARGET/'revision').read_text().strip(), trace=trace,
                    hardware=command('sysctl','-n','hw.model'), macos=platform.mac_ver()[0],
                    processor=command('sysctl','-n','machdep.cpu.brand_string'),
                    memory_bytes=int(command('sysctl','-n','hw.memsize')),
                    power=command('pmset','-g','batt').splitlines()[0], previews=s.get('previews',False),
                    warmup_s=4, ntfy='v2.41.0' if s['topics'] else None)
    metadata['preview_sound'] = metadata['previews'] and s.get('preview_sound', True)
    write(out/'metadata.json', metadata)
    print(out, flush=True)
    if s.get('retry_enotconn') and TARGET.name == 'upstream':
        raise ValueError('The recovery experiment requires the fork')
    with tempfile.TemporaryDirectory(prefix='notch-bench-') as tmp:
        tmp = Path(tmp)
        with Server(tmp, s['topics']).running() as server:
            env = dict(os.environ, BENCH_PORT=str(server.port), BENCH_TOKEN=server.token,
                       BENCH_TOPICS=','.join(server.topics), BENCH_DIR=str(tmp/'history'),
                       BENCH_RETRY='1' if s.get('retry_enotconn') else '0',
                       BENCH_SOUND=str(int(metadata['preview_sound'])),
                       BENCH_PREVIEW=str(int(metadata['previews'])), BENCH_READ_AFTER=str(count) if s.get('mark_all') else '')
            log = tmp/'events.log'
            with log.open('wb') as stream:
                app = subprocess.Popen([BINARY], cwd=tmp, env=env, stdout=stream, stderr=subprocess.DEVNULL)
                try:
                    wait_ready(app, log, server.topics)
                    time.sleep(metadata['warmup_s'])
                    with monitors(app.pid, out, seconds, trace), concurrent.futures.ThreadPoolExecutor(1) as pool:
                        workload = pool.submit(exercise, server, s, out)
                        diagnostics = sample(app.pid, out, seconds)
                        cutoff = time.time()
                        sent, elapsed = workload.result()
                        if not diagnostics['complete']:
                            raise RuntimeError('Resource collection incomplete')
                    markers = events(log)
                    previews = [r[3] for r in markers if len(r)==4 and r[1]=='preview' and float(r[2])<=cutoff]
                    rows = [r[2:] for r in markers if len(r)==5 and r[1]=='event' and float(r[3])<=cutoff]
                    with (out/'events.csv').open('w', newline='') as f:
                        writer = csv.writer(f)
                        writer.writerow(['id','observed','event'])
                        writer.writerows(rows)
                    received = {key:float(t) for key,t,kind in rows if kind=='message' and key in sent}
                    result = dict(preview_batches=len(previews), sound_requests=previews.count('sound'),
                                  planned=count, accepted=len(sent), processed=len(received),
                                  cleared=len({key for key,_,kind in rows if kind=='clear'}),
                                  errors=count-len(sent), publish_s=elapsed,
                                  latencies_ms=[1000*(t-sent[key]) for key,t in received.items()],
                                  history_bytes=sum(f.stat().st_size for f in (tmp/'history').glob('*.sealed')))
                    write(out/'workload.json', result)
                    print({k:v for k,v in result.items() if k!='latencies_ms'}, flush=True)
                    expected = 'sound' if metadata['preview_sound'] else 'silent'
                    if (bool(previews) != metadata['previews'] or any(mode != expected for mode in previews)):
                        print(f'Preview mismatch in {out.name}. Rebuild the profiling app and check preview settings.',
                              file=sys.stderr, flush=True)
                        return False
                    if count != len(received) or (s.get('mark_all') and result['cleared'] != count):
                        print(f'Delivery mismatch in {out.name}', file=sys.stderr, flush=True)
                        return False
                    return True
                finally:
                    stop(app)
                    write(out/'connections.json', [r[1:] for r in events(log) if r[1] != 'event'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scenarios', nargs='+', choices=sorted(p.stem for p in (ROOT/'scenarios').glob('*.json')))
    parser.add_argument('--repeat', type=int, default=1)
    parser.add_argument('--duration', type=int)
    parser.add_argument('--trace', help='Instruments template, e.g. Time Profiler')
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error('repeat must be positive')
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    successful = True
    for _ in range(args.repeat):
        for scenario in args.scenarios:
            if not run(scenario, args.trace, args.duration):
                successful = False
    if not successful:
        raise SystemExit(1)
