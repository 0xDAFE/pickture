"""One disposable SMB fixture per Swift test. Each stdin command gets one stdout line."""
import base64
import contextlib
import subprocess as sp
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / '.agents/skills/smb-performance/scripts'))
import benchmark


def packet(rating, label=''):
    return f'''<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
    xmp:Rating="{rating}" xmp:Label="{label}" crs:Exposure2012="+0.{rating}0"/>
 </rdf:RDF>
</x:xmpmeta>'''.encode()


def external_edit(name, data):
    # A second SMB session breaks leases as another editor would. The password
    # stays inside the container and the client only receives fixed filenames.
    command = 'del photo.xmp' if data is None else 'put - photo.xmp'
    sp.run(['podman', 'exec', '-i', 'pickture-smb', 'sh', '-ec', '''
        export PASSWD_FILE=/run/secrets/pickture-smb-password
        exec smbclient //127.0.0.1/photos -U pickture -D "$1" -c "$2"
    ''', 'editor', name, command], input=data or b'', stdout=sys.stderr, check=True, timeout=30)
    if data is None:
        sp.run([*benchmark.SERVER, 'test', '!', '-e', f'/photos/{name}/photo.xmp'], check=True)
    elif read_server(name) != data:
        raise RuntimeError('Second client did not commit the expected XMP')


def read_server(name):
    return sp.check_output([*benchmark.SERVER, 'cat', f'/photos/{name}/photo.xmp'], timeout=20)


def handle(name, folder, command):
    if command in ('rating', 'latest', 'delete'):
        data = {'rating': packet(4), 'latest': packet(3, 'Green'), 'delete': None}[command]
        external_edit(name, data)
        return base64.b64encode(data).decode() if data else 'ok'
    if command == 'read':
        data = read_server(name)
        ET.fromstring(data)  # Check well-formedness independently of SidecarCodec.
        return base64.b64encode(data).decode()
    if command in ('pause', 'disconnect'):
        (folder / 'xmp-write').write_text(command)
    elif command == 'observed':
        deadline = time.monotonic() + 45
        while not (folder / 'observed').exists():
            if time.monotonic() > deadline:
                raise TimeoutError('Relay never observed the outbound XMP write')
            time.sleep(0.01)
    elif command == 'release':
        (folder / 'release').touch()
    else:
        raise ValueError(command)
    return 'ok'


def serve(profile, output):
    benchmark.check_server()
    # Never recursively delete a directory containing a mount, even on failure.
    mountpoint = Path(tempfile.mkdtemp(prefix='Pickture-SMB-', dir='/private/tmp'))
    try:
        with tempfile.TemporaryDirectory() as scratch:
            folder = Path(scratch)
            (folder / 'enable-write-control').touch()
            media = folder / 'media'
            media.mkdir()
            (media / 'photo.jpg').write_bytes(b'synthetic image')
            (media / 'photo.xmp').write_bytes(packet(1))
            with benchmark.upload(media) as name, contextlib.ExitStack() as mounts:
                mounts.enter_context(benchmark.mount(folder, mountpoint, profile))
                print(mountpoint / name, file=output, flush=True)
                try:
                    for line in sys.stdin:
                        command = line.strip()
                        if command == 'reconnect':
                            if not mountpoint.is_mount():
                                mounts.close()
                                (folder / 'traffic.log').rename(folder / 'interrupted.log')
                                mounts.enter_context(benchmark.mount(folder, mountpoint, profile))
                            print('ok', file=output, flush=True)
                        else:
                            print(handle(name, folder, command), file=output, flush=True)
                finally:
                    (folder / 'release').touch()
    finally:
        mountpoint.rmdir()


if __name__ == '__main__':
    channel = sys.stdout
    with contextlib.redirect_stdout(sys.stderr):
        try:
            serve(sys.argv[1], channel)
        except Exception as error:
            print(f'error: {error!r}', file=channel, flush=True)
            raise
