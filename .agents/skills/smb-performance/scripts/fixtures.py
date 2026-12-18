"""Build a flat, synthetic camera folder in a new scratch directory."""
import shutil
import subprocess
from struct import pack


def dng(path, jpeg, far):
    # Alternate the raw SubIFD across the initial 128 KiB TIFF read boundary.
    sub_ifd = 262144 if far else 1024
    start = 524288
    raw = start + len(jpeg) + len(jpeg) % 2
    width, height = 4096, 3072
    header = bytearray(start)
    header[:8] = b'II*\0' + pack('<I', 8)

    def table(index, rows):
        header[index:index+2] = pack('<H', len(rows))
        for i, row in enumerate(sorted(rows)):
            pos = index + 2 + i * 12
            header[pos:pos+12] = pack('<HHII', *row)

    # Reduced image, JPEG strip, SubIFD pointer and DNG color metadata.
    table(8, [
        (254, 4, 1, 1), (256, 4, 1, 1920), (257, 4, 1, 1080),
        (258, 3, 3, 512), (259, 3, 1, 7), (262, 3, 1, 6),
        (273, 4, 1, start), (277, 3, 1, 3), (278, 4, 1, 1080),
        (279, 4, 1, len(jpeg)), (284, 3, 1, 1), (330, 4, 1, sub_ifd),
        (513, 4, 1, start), (514, 4, 1, len(jpeg)), (50706, 1, 4, 0x401),
        (50707, 1, 4, 0x101), (50708, 2, 9, 530), (50721, 10, 9, 550),
        (50728, 5, 3, 630), (50778, 3, 1, 21),
    ])
    header[512:518] = pack('<3H', 8, 8, 8)
    header[530:539] = b'Pickture\0'
    header[550:622] = b''.join(pack('<ii', int(i % 4 == 0), 1) for i in range(9))
    header[630:654] = pack('<6I', 1, 1, 1, 1, 1, 1)
    # Single uncompressed 16-bit Bayer strip.
    table(sub_ifd, [
        (254, 4, 1, 0), (256, 4, 1, width), (257, 4, 1, height),
        (258, 3, 1, 16), (259, 3, 1, 1), (262, 3, 1, 32803),
        (273, 4, 1, raw), (277, 3, 1, 1), (278, 4, 1, height),
        (279, 4, 1, width * height * 2), (284, 3, 1, 1),
        (33421, 3, 2, 0x20002), (33422, 1, 4, 0x02010100), (50717, 4, 1, 65535),
    ])
    row = b''.join(pack('<H', i * 16) for i in range(width))
    with path.open('xb') as stream:
        stream.write(header)
        stream.write(jpeg)
        stream.write(bytes(len(jpeg) % 2))
        stream.write(row * height)


def generate(work):
    media = work / 'media'
    media.mkdir()

    def render(options):
        subprocess.run(['ffmpeg', '-nostdin', '-loglevel', 'error', '-f', 'lavfi',
                        '-i', 'testsrc2=size=3840x2160:rate=24', *options.split()],
                       cwd=work, check=True)

    for size, name in [('3840:2160', 'big'), ('1920:1080', 'preview'), ('320:180', 'small')]:
        render(f'-vf scale={size} -frames:v 1 -q:v 3 {name}.jpg')
    render('-vf scale=1280:720 -t 3 -c:v libx264 -preset veryfast -movflags +faststart clip.mp4')
    subprocess.run(['exiftool', '-overwrite_original', '-ThumbnailImage<=small.jpg',
                    '-Make=Pickture', '-Model=Test', '-DateTimeOriginal=2026:01:01 12:00:00',
                    'big.jpg'], cwd=work, check=True)
    jpeg = (work / 'preview.jpg').read_bytes()
    for i in range(16):
        name = f'raw{i:02}' if i < 12 else f'pair{i-12:02}'
        dng(media / (name + '.dng'), jpeg, i % 2)
        if i >= 12:
            shutil.copyfile(work / 'preview.jpg', media / (name + '.jpg'))
    for i in range(20):
        shutil.copyfile(work / 'big.jpg', media / f'still{i:02}.jpg')
    for i in range(8):
        shutil.copyfile(work / 'clip.mp4', media / f'clip{i:02}.mp4')
    for name in ['raw00', 'raw03', 'raw05', 'raw07', 'raw10', 'still07']:
        (media / (name + '.xmp')).write_text(
            '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF '
            'xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
            '<rdf:Description xmlns:xmp="http://ns.adobe.com/xap/1.0/" '
            'xmp:Rating="3"/></rdf:RDF></x:xmpmeta>')
    return media
