"""Loopback-only relay. Delay delivery without blocking concurrent reads."""
import asyncio
import sys
import time
from pathlib import Path


async def serve(folder, rtt_ms, bits_per_second):
    enabled = folder / 'shape'
    control = folder / 'xmp-write' if (folder / 'enable-write-control').exists() else None
    available = [0.0, 0.0]  # One serialization budget per direction across connections.
    log = (folder / 'traffic.log').open('x', buffering=1)

    async def wait_for_release():
        while not (folder / 'release').exists():
            await asyncio.sleep(0.01)

    async def forward(reader, writer, direction):
        queue = asyncio.Queue(128)
        marker = b'rdf:Description'
        tail = b''

        async def send():
            while True:
                deadline, data = await queue.get()
                if not data:
                    return
                await asyncio.sleep(max(0, deadline - time.monotonic()))
                writer.write(data)
                await writer.drain()
                print(time.time(), direction, len(data), file=log)

        sender = asyncio.create_task(send())
        try:
            while not sender.done():
                data = await reader.read(16384 if bits_per_second else 65536)
                # Optional one-shot barrier for a synthetic sidecar write.
                if control and direction == 0 and data and control.exists():
                    if marker in tail + data:
                        command = control.read_text()
                        control.rename(folder / 'observed')
                        if command == 'disconnect':
                            raise ConnectionResetError('Injected XMP disconnect')
                        await asyncio.wait_for(wait_for_release(), timeout=15)
                    tail = (tail + data)[-(len(marker) - 1):]
                deadline = time.monotonic()
                if enabled.exists():
                    deadline += rtt_ms / 2000
                    if bits_per_second:
                        deadline = max(available[direction], deadline) + 8 * len(data) / bits_per_second
                        available[direction] = deadline
                await queue.put((deadline, data))
                if not data:
                    break
            await sender
        finally:
            sender.cancel()
            writer.close()

    async def connect(client, downstream):
        server, upstream = await asyncio.open_connection('127.0.0.1', 1445)
        try:
            await asyncio.gather(forward(client, upstream, 0), forward(server, downstream, 1))
        except (ConnectionError, asyncio.TimeoutError):
            upstream.close()
            downstream.close()

    listener = await asyncio.start_server(connect, '127.0.0.1', 0)
    async with listener:
        print(listener.sockets[0].getsockname()[1], flush=True)
        await listener.serve_forever()


if __name__ == '__main__':
    asyncio.run(serve(Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])))
