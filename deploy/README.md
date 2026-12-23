# Hosting 24Scope publicly

You can put either server on the internet:

- **The bare-metal OS** (`build/24scope.iso`): the whole stack, from the TCP/IP
  stack up, is this project's assembly. See [Option A](#option-a-host-the-bare-metal-os).
- **The desktop frontend server** (`frontend.exe` / `frontend_server`), which
  runs on Windows, Linux or macOS. See [Option B](#option-b-host-the-desktop-server).

Neither speaks HTTPS, so in both cases [Caddy](https://caddyserver.com/) sits in
front. It gets and renews a free certificate from Let's Encrypt, redirects
`http://` to `https://`, compresses responses and adds cache and security
headers. Visitors only ever talk to Caddy; the 24Scope server is reachable only
from Caddy.

## Before you start

- A machine with a public IP address: a small Linux VPS, or a home machine with
  ports 80 and 443 forwarded to it by your router.
- A domain or subdomain with a DNS `A` record pointing at that IP, for example
  `radar.example.com`.
- Ports 80 and 443 open in the firewall. Let's Encrypt connects on port 80 or
  443 to confirm you control the domain. Do **not** open or forward 8091.
- Caddy: your distribution's `caddy` package on Linux
  (<https://caddyserver.com/docs/install>), `scoop install caddy` on Windows, or
  `brew install caddy` on macOS.

## Option A: host the bare-metal OS

### A1. On a Linux server, in QEMU (recommended)

```
browser ──HTTPS──▶ Caddy :443 ──▶ 127.0.0.1:8091 ──QEMU──▶ 24Scope OS :8091
```

QEMU forwards the OS's port 8091 to `127.0.0.1:8091` on the host, so only
Caddy can reach it. With KVM, a VPS that exposes it, or any Linux box with
virtualisation enabled, the OS runs at near-native speed. Without KVM it falls
back to emulation, which is slower but works.

1. Install QEMU and UEFI firmware (Debian/Ubuntu):
   `sudo apt install qemu-system-x86 ovmf caddy`
2. Put the project at `/opt/x86-24scope`, and either build the ISO there with
   `./build_os.sh` (needs `nasm`, `lld` and `python3`) or copy
   `build/24scope.iso` from a machine that built it.
3. Try it in the foreground:

   ```bash
   cd /opt/x86-24scope
   deploy/run_os_server.sh
   # another terminal: curl http://127.0.0.1:8091/
   ```

4. Run it as a service so it starts at boot and restarts if it stops:

   ```bash
   sudo useradd --system --groups kvm --home /opt/x86-24scope 24scope
   sudo chown -R 24scope /opt/x86-24scope/build
   sudo cp deploy/24scope-os.service /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now 24scope-os
   ```

   The OS writes its log to `build/serial.log`.

5. Point Caddy at it. On Debian/Ubuntu the `caddy` package runs as a service
   reading `/etc/caddy/Caddyfile`:

   ```bash
   sudo sh -c 'sed "s/{\$SITE_ADDRESS}/radar.example.com/" deploy/Caddyfile > /etc/caddy/Caddyfile'
   sudo systemctl reload caddy
   ```

   Then open `https://radar.example.com/`.

### A2. On real hardware at home

```
browser ──HTTPS──▶ router :443 ──▶ Caddy box ──LAN──▶ 24Scope PC :8091
```

The OS boots from a USB stick (`make_metal_usb.bat`) and gets its address by
DHCP. Caddy has to run on a second machine on the same network (a Raspberry Pi
is plenty), because the OS can't run anything else:

1. Give the 24Scope PC a fixed address: a DHCP reservation for its MAC address
   in your router, for example `192.168.1.50`.
2. On the Caddy machine, change the last line of `deploy/Caddyfile` from
   `reverse_proxy 127.0.0.1:8091` to `reverse_proxy 192.168.1.50:8091` and run
   Caddy with your domain as in step A1.5.
3. Forward ports 80 and 443 on your router to the **Caddy machine**, never to
   the 24Scope PC.

Anyone on your home network can still reach the PC on port 8091 directly; only
the internet is kept out.

## Option B: host the desktop server

```
browser ──HTTPS──▶ Caddy :443 ──HTTP──▶ frontend server 127.0.0.1:8091
```

1. Build it for localhost only, so nobody can bypass Caddy:

   ```cmd
   :: Windows (cmd)
   set FRONTEND_DEFS=-DLOCALHOST_ONLY
   build.bat
   ```

   ```bash
   # Linux / macOS
   FRONTEND_DEFS=-DLOCALHOST_ONLY ./build.sh
   ```

2. Start it from the project root (it serves files from `frontend/static`
   relative to the current folder), then Caddy:

   ```powershell
   # Windows (PowerShell)
   Start-Process .\frontend.exe
   $env:SITE_ADDRESS = "radar.example.com"
   caddy run --config deploy\Caddyfile
   ```

   ```bash
   # Linux / macOS
   ./frontend_server &
   SITE_ADDRESS=radar.example.com caddy run --config deploy/Caddyfile
   ```

To keep both running after you log out, run them as services: on Linux, a
systemd unit for `frontend_server` plus the `caddy` package's own service; on
Windows, a scheduled task that starts at boot, or a service wrapper such as
NSSM.

## The status server

The backend status server (port 8080, desktop only) asks
`24data.ptfs.app/controllers` whether it is up at most once every 30 seconds,
and gives up after about 5–8 seconds. It is safe to run, but it isn't needed
for the radar site; if you don't publish it, leave port 8080 closed.

## What the servers do to stay up

**The OS:**

- One event loop serves up to 32 connections at once. TCP sends never block,
  so a slow or stalled visitor only occupies their own slot; further
  connections wait their turn.
- A visitor who stops acknowledging data for about 5 seconds, or reads more
  slowly than about 3 KB/s, is dropped, so trickling readers can't hold slots.
  One who connects but sends no request never gets a slot at all.
- Frames for other machines are dropped, nothing but DHCP is accepted before
  the OS has an address, and TCP resets or SYNs that don't match the
  connection's sequence numbers are ignored (RFC 5961).

**The desktop server:**

- Each connection runs on its own thread, and at most 64 are served at once.
  Past that, new connections get an immediate `503` or reset.
- A client that sends nothing is dropped after 5 seconds, and one that stops
  reading a response after 15 seconds.

**Both:**

- Only `.svg`, `.png` and `.jpg` files are served, so the OS's loader and WiFi
  firmware stay private. Paths containing `..`, `\`, `:` or control characters
  are refused, and malformed `%` escapes get a `400`.
