"""Run Pickture's production media pipeline against controlled fixtures on macOS."""
import argparse
import csv
import json
import subprocess as sp
import sys
import tarfile
import tempfile
import uuid
from contextlib import contextmanager
from pathlib import Path

sys.dont_write_bytecode = True
from fixtures import generate

HERE = Path(__file__).resolve().parent
PROFILES = {
    'loopback': (0, 0), '500ms': (500, 0), '800ms': (800, 0),
    '1mbit': (0, 1_000_000), 'mixed': (650, 1_000_000), 'revisit': (500, 1_000_000),
}
SERVER = ['podman', 'exec', '-u', 'pickture', 'pickture-smb']
SERVER_INPUT = ['podman', 'exec', '-i', '-u', 'pickture', 'pickture-smb']
SIM = ['xcrun', 'simctl']


def output(*args):
    return sp.check_output(args, text=True).strip()


def check_server():
    if output('podman', 'port', 'pickture-smb', '445/tcp') != '127.0.0.1:1445':
        raise RuntimeError('Expected pickture-smb on loopback port 1445')
    existing = int(output(*SERVER, 'du', '-sk', '/photos').split()[0]) * 1024
    # Reserve two 500 MB copies plus 200 MB for seed files, caches and allocation overhead.
    if existing + 1_200_000_000 >= 2_000_000_000:
        raise RuntimeError('Media budget exceeded. Check existing benchmark folders.')


@contextmanager
def upload(media):
    name = 'SMB-Bench-' + uuid.uuid4().hex
    remote = '/photos/' + name
    print('Temporary server directory', remote, flush=True)
    sp.run([*SERVER, 'mkdir', remote], check=True)
    try:
        with sp.Popen([*SERVER_INPUT, 'tar', '-xf', '-', '-C', remote], stdin=sp.PIPE) as proc:
            with tarfile.open(fileobj=proc.stdin, mode='w|', format=tarfile.USTAR_FORMAT) as archive:
                for file in media.iterdir():
                    archive.add(file, arcname=file.name)
            proc.stdin.close()
            if proc.wait():
                raise RuntimeError('Fixture upload failed')
        yield name
    finally:
        # Only remove files inside the unique directory created above.
        sp.run([*SERVER, 'find', remote, '-maxdepth', '1', '-type', 'f', '-delete'], check=True)
        sp.run([*SERVER, 'rmdir', remote], check=True)


@contextmanager
def mount(folder, mountpoint, profile):
    rtt, bps = PROFILES[profile]
    flag = folder / 'shape'
    with sp.Popen([sys.executable, HERE / 'relay.py', folder, str(rtt), str(bps)],
                  stdout=sp.PIPE, text=True) as relay:
        try:
            port = int(relay.stdout.readline())
            sp.run(['expect', HERE / 'mount.exp', str(port), mountpoint], check=True)
            try:
                flag.touch()
                yield
            finally:
                flag.unlink(missing_ok=True)
                if mountpoint.is_mount():
                    sp.run(['umount', mountpoint], check=True)
        finally:
            relay.terminate()


@contextmanager
def simulator(udid, info):
    devices = json.loads(output(*SIM, 'list', 'devices', 'available', '--json'))['devices']
    runtime, device = next(((runtime, d) for runtime, group in devices.items() for d in group
                            if d['udid'] == udid), (None, None))
    if not device or 'ipad-mini' not in device['deviceTypeIdentifier'].lower():
        raise ValueError('Select an available iPad mini simulator UDID')
    with info.open('a') as stream:
        print(runtime, device['name'], file=stream)
    boot = device['state'] == 'Shutdown'
    if boot:
        sp.run([*SIM, 'boot', udid], check=True)
    try:
        sp.run([*SIM, 'bootstatus', udid], check=True)
        yield
    finally:
        if boot:
            sp.run([*SIM, 'shutdown', udid], check=True)


def report(folder, writer):
    lines = (folder / 'run.log').read_text().splitlines()
    network = folder / 'traffic.log'
    traffic = []
    if network.exists():
        for line in network.read_text().splitlines():
            stamp, direction, count = line.split()
            traffic.append((float(stamp), int(direction), int(count)))
    peak = next(int(line.split()[1]) for line in lines if line.startswith('peakRSS '))
    failed = [line for line in lines if line.startswith('FAILED ')]
    for line in lines:
        if line.startswith('stage '):
            _, stage, start, end, seconds = line.split()
            totals = ['', '']
            if network.exists():
                totals = [sum(n for t, d, n in traffic if d == way and float(start) <= t < float(end))
                          for way in (0, 1)]
            writer.writerow([folder.name, stage, seconds, *totals, peak, not failed])
    for error in failed:
        print(folder.name, error)
    return not failed


def run(work, results, media, args, writer):
    passed = True
    if args.mini:
        target = simulator(args.mini, results / 'environment.txt')
        profiles = ['mini']
    else:
        target = upload(media)
        profiles = args.profiles
    with target as name:
        for trial in range(1, args.trials + 1):
            for profile in profiles:
                phases = {'mini': ['cold', 'disk'], 'revisit': ['seed', 'grid']}.get(profile, ['browse'])
                with tempfile.TemporaryDirectory(dir=work) as cache:
                    for mode in phases:
                        folder = results / f'{profile}-{trial}-{mode}'
                        folder.mkdir()
                        print(folder.name, flush=True)
                        with (folder / 'run.log').open('x') as log:
                            if args.mini:
                                sp.run([*SIM, 'spawn', args.mini, work / 'bench', media, cache, mode],
                                       stdout=log, check=True)
                            else:
                                if mode == 'browse':
                                    remote = '/photos/' + name
                                    sp.run([*SERVER, 'cp', remote + '/raw00.xmp', remote + '/still07.xmp'],
                                           check=True)
                                with mount(folder, results / 'mount', profile):
                                    sp.run([work / 'bench', results / 'mount' / name, cache, mode],
                                           stdout=log, check=True)
                        passed &= report(folder, writer)
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, default=Path.cwd(), help='Pickture checkout to compile')
    parser.add_argument('--trials', type=int, default=1)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--profiles', nargs='+', choices=PROFILES, default=['loopback'])
    mode.add_argument('--mini', metavar='UDID', help='Local fixtures on iPad mini Simulator')
    args = parser.parse_args()
    if args.trials < 1 or len(args.profiles) != len(set(args.profiles)):
        parser.error('Use positive trials and specify each profile once')
    if not args.mini:
        check_server()
    repo = args.repo.resolve()
    results = Path(tempfile.mkdtemp(prefix='pickture-results-', dir='/private/tmp'))
    print('Results', results, flush=True)
    (results / 'mount').mkdir()
    (results / 'environment.txt').write_text('\n'.join([
        str(args), output('git', '-C', repo, 'rev-parse', 'HEAD'),
        output('git', '-C', repo, 'status', '--short'), output('sw_vers'), output('swiftc', '--version'),
        output('ffmpeg', '-version').splitlines()[0], output('exiftool', '-ver'),
    ]) + '\n')
    with tempfile.TemporaryDirectory(dir='/private/tmp') as scratch:
        work = Path(scratch)
        sp.run(['bash', HERE / 'compile.sh', repo, 'mini' if args.mini else 'mac'], cwd=work, check=True)
        media = generate(work)
        size = sum(file.stat().st_size for file in media.iterdir())
        print('Fixture bytes', size, flush=True)
        if size > 500_000_000:
            raise RuntimeError('Fixture exceeded its 500 MB allowance')
        with (results / 'environment.txt').open('a') as info:
            print('fixture_bytes', size, file=info)
            if not args.mini:
                print(output('podman', 'container', 'inspect', '--format', '{{.Image}}', 'pickture-smb'), file=info)
                print(output('podman', 'exec', 'pickture-smb', 'smbd', '--version'), file=info)
                print('profiles (RTT ms, bit/s)', {p: PROFILES[p] for p in args.profiles}, file=info)
        with (results / 'stages.csv').open('x', newline='', buffering=1) as stream:
            writer = csv.writer(stream)
            writer.writerow(['run', 'stage', 'seconds', 'sent_bytes', 'received_bytes',
                             'process_peak_rss_bytes', 'checks_passed'])
            if not run(work, results, media, args, writer):
                raise SystemExit('Benchmark checks failed. Inspect run.log before using timings.')


if __name__ == '__main__':
    main()
