"""One systemd-accepted proxy connection. No request or credential logging."""
import asyncio
import ipaddress
import socket

HOSTS = {"auth.openai.com", "auth0.openai.com", "chatgpt.com", "api.openai.com"}


async def relay(reader, writer):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
    writer.write_eof()


async def main():
    client, reply = await asyncio.open_connection(sock=socket.socket(fileno=0), limit=8192)
    async with asyncio.timeout(15):
        header = await client.readuntil(b"\r\n\r\n")
        method, target, version = header.split(b"\r\n", 1)[0].decode("ascii").split()
        host, port = target.split(":")
        if (method != "CONNECT" or host not in HOSTS or port != "443"
                or version not in {"HTTP/1.0", "HTTP/1.1"}):
            reply.write(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            await reply.drain()
            return
        addresses = await asyncio.get_running_loop().getaddrinfo(
            host, 443, family=socket.AF_INET, type=socket.SOCK_STREAM)
        for *_, (ip, _) in addresses:
            addr = ipaddress.ip_address(ip)
            if not addr.is_global or addr.is_multicast:
                raise ValueError()
        # Connect to the validated numeric address. Never re-resolve the name.
        upstream, send = await asyncio.open_connection(addresses[0][4][0], 443)
        reply.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        await reply.drain()
    await asyncio.gather(relay(client, send), relay(upstream, reply))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except (ValueError, OSError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
        pass
