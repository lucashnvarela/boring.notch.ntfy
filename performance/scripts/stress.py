"""Loopback-only ntfy fixture and paced synthetic publisher."""
import concurrent.futures
import contextlib
import csv
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
HOST = '127.0.0.1'


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


class Server:
    def __init__(self, tmp, count):
        self.binary = ROOT / '.local/ntfy'
        self.tmp = tmp
        with socket.socket() as sock:
            sock.bind((HOST, 0))
            self.port = sock.getsockname()[1]
        self.origin = f'http://{HOST}:{self.port}'
        self.topics = [f'bench-{i:02}' for i in range(count)]
        self.token = 'tk_' + secrets.token_hex(15)[:29]
        self.process = None

    def request(self, route, body=None, headers=None):
        # No proxy, redirects, configurable destinations or external credentials.
        conn = http.client.HTTPConnection(HOST, self.port, timeout=5)
        try:
            conn.request('GET' if body is None else 'POST', route, body,
                         {'Authorization': 'Bearer ' + self.token, **(headers or {})})
            response = conn.getresponse()
            data = response.read()
            if response.status != 200:
                raise RuntimeError(f'{route}: HTTP {response.status}')
            return json.loads(data)
        finally:
            conn.close()

    def start(self):
        config = self.tmp / 'server.yml'
        if not config.exists():
            hashed = subprocess.check_output(['/usr/sbin/htpasswd', '-niB', '-C', '10', 'benchmark'],
                                             input=secrets.token_hex(24)+'\n', text=True).strip().split(':')[1]
            config.write_text(f'''base-url: "{self.origin}"
listen-http: "{HOST}:{self.port}"
auth-file: "{self.tmp}/auth.db"
cache-file: "{self.tmp}/messages.db"
auth-default-access: deny-all
auth-users:
  - "benchmark:{hashed}:user"
auth-access:
  - "benchmark:bench-*:rw"
auth-tokens:
  - "benchmark:{self.token}"
visitor-request-limit-exempt-hosts: "{HOST}"
web-root: disable
''')
        with (self.tmp / 'server.log').open('ab') as log:
            self.process = subprocess.Popen([self.binary, 'serve', '--config', config],
                                            cwd=self.tmp, stdout=log, stderr=log,
                                            env={k:v for k,v in os.environ.items() if not k.startswith('NTFY_')})
        for _ in range(100):
            if self.process.poll() is not None:
                error = (self.tmp / 'server.log').read_text()[-500:].replace(self.token, '[redacted]')
                raise RuntimeError(error)
            try:
                if self.request('/v1/account')['username'] == 'benchmark':
                    return
            except OSError:
                pass
            time.sleep(.1)
        raise TimeoutError('ntfy failed to start')

    def close(self):
        if self.process:
            stop(self.process)

    @contextlib.contextmanager
    def running(self):
        try:
            if self.topics:
                self.start()
                for topic in self.topics:
                    self.request('/v1/account/subscription', json.dumps({'base_url': self.origin, 'topic': topic}),
                                 {'Content-Type':'application/json'})
            yield self
        finally:
            self.close()

    def publish(self, scenario, output):
        n = scenario['messages']
        start = time.monotonic()

        def send(i):
            topic = self.topics[i % len(self.topics)]
            body = ('Synthetic event %d ' % i).ljust(scenario.get('bytes', 128), 'x')
            headers = {'Title': f'Benchmark {i}', 'Priority':str(1+i%5)}
            if i % 4 == 0:
                headers.update({'Click': self.origin, 'Actions': 'view, Local, ' + self.origin})
            sent = time.time()
            try:
                data = self.request('/'+topic, body, headers)
                return (i, topic, data['id'], sent, time.time(), '')
            except (OSError, RuntimeError, http.client.HTTPException, ValueError, KeyError) as error:
                return (i, topic, '', sent, time.time(), str(error))

        futures = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            for i in range(n):
                time.sleep(max(0, start+i/scenario['rate']-time.monotonic()))
                futures.append(pool.submit(send, i))
        elapsed = time.monotonic()-start
        rows = [f.result() for f in futures]
        with (output/'published.csv').open('w', newline='') as file:
            writer = csv.writer(file)
            writer.writerow(['index','topic','id','sent','response','error'])
            writer.writerows(rows)
        return {r[2]:r[3] for r in rows if r[2]}, elapsed
