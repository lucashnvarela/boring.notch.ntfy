#!/usr/bin/env python3
"""Sample one macOS process through libproc without launching monitoring subprocesses.

CPU is the interval change in user + kernel CPU time, with 100% meaning one
fully occupied core. Memory uses decimal MB. Disk counters measure physical I/O
charged to the process since sampling began, excluding cached I/O. Empty cells
mean unavailable data, including CPU at the first sample. Helpers and children
are intentionally excluded. Network attribution requires a separate trace.
"""
from __future__ import annotations

import argparse
import csv
import ctypes
import errno
import json
import math
import os
import sys
import time
from pathlib import Path


class RUsageV2(ctypes.Structure):
    _fields_ = [('uuid', ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64) for name in (
            'user_time', 'system_time', 'pkg_idle_wkups', 'interrupt_wkups',
            'pageins', 'wired_size', 'resident_size', 'phys_footprint',
            'proc_start_abstime', 'proc_exit_abstime', 'child_user_time',
            'child_system_time', 'child_pkg_idle_wkups', 'child_interrupt_wkups',
            'child_pageins', 'child_elapsed_abstime', 'diskio_bytesread',
            'diskio_byteswritten',
        )
    ]


class RUsageV6(RUsageV2):
    # Darwin sys/resource.h, rusage_info_v6 extends v2. Keep the entire
    # 464-byte buffer even though only ri_energy_nj (offset 336) is read.
    _fields_ = [
        ('qos_and_accounting', ctypes.c_uint64 * 22),
        ('energy_nj', ctypes.c_uint64),
        ('remaining', ctypes.c_uint64 * 15),
    ]


class TaskInfo(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint64) for name in (
        'virtual_size', 'resident_size', 'total_user', 'total_system',
        'threads_user', 'threads_system',
    )] + [(name, ctypes.c_int32) for name in (
        'policy', 'faults', 'pageins', 'cow_faults', 'messages_sent',
        'messages_received', 'syscalls_mach', 'syscalls_unix', 'csw',
        'threadnum', 'numrunning', 'priority',
    )]


class MachTimebase(ctypes.Structure):
    _fields_ = [('numer', ctypes.c_uint32), ('denom', ctypes.c_uint32)]


class ProcessSampler:
    def __init__(self, pid: int):
        if sys.platform != 'darwin':
            raise RuntimeError('The resource collector requires macOS')
        if pid <= 0:
            raise ValueError('pid must be positive')
        self.pid = pid
        system = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
        system.mach_timebase_info.argtypes = [ctypes.POINTER(MachTimebase)]
        system.mach_timebase_info.restype = ctypes.c_int
        timebase = MachTimebase()
        if system.mach_timebase_info(ctypes.byref(timebase)) != 0 or timebase.denom == 0:
            raise RuntimeError('Cannot read the Mach clock conversion')
        self.seconds_per_tick = timebase.numer / timebase.denom / 1e9
        self.lib = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
        self.lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
        self.lib.proc_pid_rusage.restype = ctypes.c_int
        self.lib.proc_pidinfo.argtypes = [
            ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int,
        ]
        self.lib.proc_pidinfo.restype = ctypes.c_int
        self.identity = None
        self.version = 6

    def read(self):
        usage = RUsageV6()
        ctypes.set_errno(0)
        status = self.lib.proc_pid_rusage(self.pid, self.version, ctypes.byref(usage))
        if status and self.identity is None:
            self.version = 2
            status = self.lib.proc_pid_rusage(self.pid, self.version, ctypes.byref(usage))
        if status:
            code = ctypes.get_errno() or errno.EIO
            raise OSError(code, os.strerror(code), str(self.pid))
        identity = (usage.proc_start_abstime, bytes(usage.uuid))
        if self.identity is not None and identity != self.identity:
            raise ProcessLookupError('The sampled process exited and its PID was reused')
        self.identity = identity
        task = TaskInfo()
        count = self.lib.proc_pidinfo(self.pid, 4, 0, ctypes.byref(task), ctypes.sizeof(task))
        threads = task.threadnum if count == ctypes.sizeof(task) else None
        return time.monotonic(), usage, threads


def sample(pid: int, directory: Path, duration: float, interval: float = 1):
    """Block for duration seconds and write resources.csv plus collection.json.

    Return the collection diagnostics dictionary. Initial access errors raise.
    Exit/access errors after collection starts end the run and are recorded.
    """
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError('duration must be finite and positive')
    if not math.isfinite(interval) or interval <= 0:
        raise ValueError('interval must be finite and positive')
    collector = ProcessSampler(pid)
    started, initial, initial_threads = collector.read()
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    diagnostics = {
        'pid': pid, 'source': f'libproc proc_pid_rusage v{collector.version} + proc_pidinfo taskinfo',
        'duration_requested_s': duration, 'interval_s': interval, 'samples': 0,
        'cpu_basis': '100% equals one logical core; CPU may exceed 100%',
        'memory_unit': 'decimal MB (1,000,000 bytes)',
        'disk_basis': 'physical I/O charged to process; cumulative since first sample',
        'network': 'separate from libproc; check network.csv when using profile.sh',
        'scope': 'target process only; excludes helpers and children',
        'seconds_per_mach_tick': collector.seconds_per_tick,
        'start_wall_time': time.time(), 'errors': [],
    }
    fields = ['elapsed_s', 'cpu_pct', 'rss_mb', 'threads', 'read_bytes',
              'write_bytes', 'footprint_mb', 'idle_wakeups', 'interrupt_wakeups', 'energy_mj']
    previous_time = started
    previous_cpu = initial.user_time + initial.system_time
    last_time = started
    next_at = started
    deadline = started + duration
    try:
        with (directory / 'resources.csv').open('w', newline='') as stream:
            writer = csv.DictWriter(stream, fieldnames=fields)
            writer.writeheader()
            current = (started, initial, initial_threads)
            while True:
                observed, usage, threads = current
                elapsed = observed - started
                cpu = usage.user_time + usage.system_time
                delta = observed - previous_time
                cpu_pct = (100 * (cpu - previous_cpu) * collector.seconds_per_tick / delta
                           if delta > 0 and cpu >= previous_cpu else None)
                writer.writerow({
                    'elapsed_s': f'{elapsed:.6f}',
                    'cpu_pct': '' if cpu_pct is None else f'{cpu_pct:.6f}',
                    'rss_mb': f'{usage.resident_size / 1e6:.6f}',
                    'threads': '' if threads is None else threads,
                    'energy_mj': ((usage.energy_nj - initial.energy_nj) / 1e6
                                  if collector.version == 6 and initial.energy_nj > 0
                                  and usage.energy_nj >= initial.energy_nj else ''),
                    'idle_wakeups': usage.pkg_idle_wkups - initial.pkg_idle_wkups,
                    'interrupt_wakeups': usage.interrupt_wkups - initial.interrupt_wkups,
                    'read_bytes': max(0, usage.diskio_bytesread - initial.diskio_bytesread),
                    'write_bytes': max(0, usage.diskio_byteswritten - initial.diskio_byteswritten),
                    'footprint_mb': f'{usage.phys_footprint / 1e6:.6f}',
                })
                stream.flush()
                diagnostics['samples'] += 1
                previous_time, previous_cpu, last_time = observed, cpu, observed
                if observed >= deadline:
                    break
                next_at = min(deadline, next_at + interval)
                # Missed deadlines must not create artificial high-frequency bursts.
                if next_at < time.monotonic():
                    next_at = min(deadline, time.monotonic() + interval)
                time.sleep(max(0, next_at - time.monotonic()))
                try:
                    current = collector.read()
                except OSError as error:
                    diagnostics['errors'].append(str(error))
                    break
    except BaseException as error:
        diagnostics['errors'].append(type(error).__name__ + ': ' + str(error))
        raise
    finally:
        diagnostics['duration_observed_s'] = last_time - started
        diagnostics['cpu_seconds'] = max(0, previous_cpu - initial.user_time - initial.system_time) * collector.seconds_per_tick
        diagnostics['complete'] = last_time >= deadline and not diagnostics['errors']
        (directory / 'collection.json').write_text(json.dumps(diagnostics, indent=2) + '\n')
    return diagnostics


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pid', type=int)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--duration', type=float, default=60)
    parser.add_argument('--interval', type=float, default=1)
    args = parser.parse_args()
    result = sample(args.pid, args.directory, args.duration, args.interval)
    print(json.dumps(result, indent=2))
    return 0 if result['complete'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
