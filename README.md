# DOOM WALL – 100 computers playing DOOM at the same time

**What this is:** a program you install on your Proxmox server that runs DOOM
on an NVR-style security-camera wall. A bunch of containers each run DOOM with
a bot trying to beat the game, and when a bot dies, its screen goes to
**NO SIGNAL**.

Every Proxmox container runs its **own real copy of DOOM** with a little robot
player. A web page that looks like a security-camera system (NVR) shows all
of them live. Click any screen, press **TAKE CONTROL**, and you play that
container's game full screen. Press **Esc** and the robot takes over again
right where you left off. The game never restarts.

```
 container 101 ─┐
 container 102 ─┤   (each one: DOOM + robot + video stream, about 13 MB of RAM)
      ...       ├──>  dashboard server (on one Proxmox node)  ──>  your browser
 container 200 ─┘
```

---

## What's in this folder

| Folder / file | What it is |
|---|---|
| `test-local.sh` | Try everything on ONE Linux PC, no Proxmox needed |
| `start-dashboard.sh` | Starts the camera-wall web page |
| `doomwall-setup.sh` | **Easiest way**: asks how many containers, checks your cluster's resources, sets up the network, creates everything |
| `proxmox/doomwall.sh` | **Interactive menu**: setup, status, add more, restart the dashboard, and full uninstall |
| `proxmox/doomwall.conf` | **The only file you edit**: node names, numbers, network |
| `proxmox/create-containers.sh` | Makes the DOOM containers |
| `proxmox/make-dashboard-list.sh` | Tells the web page where every container is |
| `proxmox/start-containers.sh` / `stop-containers.sh` | Start / stop them all |
| `proxmox/destroy-containers.sh` | Deletes them all (asks you to type YES) |
| `container/bin/doomwall` | The game program (already built, works on Alpine) |
| `container/build.sh` | Rebuilds the game program from source (you don't need to) |
| `wads/freedoom1.wad` | Free, legal DOOM game data (Freedoom) |
| `dashboard/` | The web page and its small server |
| `screens/` | Screenshots from testing |

---

## Step 1 – Try it on your PC first (2 minutes, nothing changes on your servers)

On any Linux computer with Python 3, in this folder:

```
./test-local.sh 6
```

Open **http://localhost:8080** in your browser. You'll see 6 games playing.
Stop it with:

```
./test-local.sh stop
```

---

## The easy way: `doomwall-setup.sh` (whole cluster, one script)

Copy this folder to any Proxmox node as `/root/doom-wall`, then in that node's Shell:

```
cd /root/doom-wall
./doomwall-setup.sh --dry-run     # look first: shows everything, changes NOTHING
./doomwall-setup.sh               # the real thing (asks you to type YES)
```

What it does, in order:

1. **Looks at your cluster** (read-only): every node, CPU threads, RAM total/free,
   storage free, bridges, existing guests and VMIDs.
2. **Checks each node can be reached safely** using Proxmox's own SSH host keys
   (no changes to known_hosts), and that a network reload would be safe there
   (ifupdown2 installed, running network = config file, nothing pending).
3. **Asks how many containers** (it suggests the largest safe number), the
   and the difficulty (1-5). Every game is Last Bot Standing (start a round from the dashboard).
4. **Calculates** RAM, CPU, disk and IP addresses from the measured numbers
   (17 MB RAM per game, 64 MB limit, ~2.5% of a core, 256 MB disk) and prints a
   table: per node *FITS / TIGHT / DOES NOT FIT*, plus the whole-cluster total.
   Containers are split in proportion to what each node can really hold, so a
   small node (e.g. 3.7 GB RAM) gets fewer.
5. **Shows exactly what will change** and waits for you to type **YES**.
6. **Network**: makes one private network that spans every node, using
   Proxmox SDN (a VXLAN zone `dwall`, switch `doomnet`, 10.77.0.0/16). It rides
   over your normal LAN; **vmbr0 is not changed**. The dashboard node gets the
   address 10.77.0.1 on it. (The old single-node `vmbr77` test bridge is retired.)
7. **Containers**: moves existing DOOM WALL containers onto `doomnet`, creates
   the missing ones on every node (static IPs from 10.77.1.1 up), pushes the
   difficulty setting.
8. **Dashboard**: rebuilds the container list and (re)starts the
   `doomwall-dashboard` service.

Running it again is safe: existing containers are kept, only missing ones are
made. It never touches a guest without the `doomwall` tag.

To remove everything it made, use the menu on a Proxmox node:

```
cd /root/doom-wall/proxmox
./doomwall.sh                 # pick 5 (Removal), then 1 (Full uninstall), type YES
./doomwall.sh uninstall --dry-run   # list first, change nothing
```

The uninstall itself is one standalone script, `proxmox/doomwall-uninstall.sh`. It needs nothing
from `/root/doom-wall`, so you can copy just that file to `/root` of any node and run it even if the
game folder, dashboard, or network are already gone (it is safe to re-run):

```
/root/doomwall-uninstall.sh --dry-run   # list everything, change nothing
/root/doomwall-uninstall.sh             # same list, then type YES (capital letters) to proceed
```

It destroys the containers first (stop, then `destroy --purge`, locked ones unlocked, every node in
parallel), then re-reads every node and **stops without touching the network, service, or files if
any tagged container is still there**. Only after zero remain does it remove the rest.

Full uninstall stops and deletes every container tagged `doomwall`, removes the
DOOM network setup created (SDN zone `dwall`, vnet `doomnet`, subnet 10.77.0.0/16,
and the dashboard address file), disables and removes the `doomwall-dashboard`
service, deletes the `doom-wall` folder on every node (the local copy last),
and deletes DOOM Wall backups (`/root/doom-wall-backup-*` on every node,
script-made `*.bak` files such as `doomwall.conf.bak`, and `add-more-state.json`).
It leaves alone: other guests, `vmbr0`, other SDN zones, and the Alpine template.

`./doomwall-setup.sh --uninstall` is the older, narrower path (containers +
network + disable the service; it does not delete the game folders, unit file, or backups).

Non-interactive example: `./doomwall-setup.sh --dry-run --count 300 --difficulty 5`

## Live cluster resource bar

The top of the dashboard shows the whole Proxmox cluster added together, live
every 2 seconds: nodes online, **CPU %** (of all threads), **RAM used / total**,
**disk used / total**, network traffic of the guests, and how many guests /
DOOM containers are running. Click it for a per-node table. The numbers come
from the Proxmox API (`pvesh get /cluster/resources`, read-only), so the
dashboard must run on a Proxmox node. Off-cluster it just shows "n/a".

## The whole wall on one screen

The dashboard always shows every container at once (300 → a 20×15 grid on a
1920×1080 screen). `/` opens that view directly; `?page=all` still works (it is
the same picture). Each tile gets 2 frames per second at half resolution, and
all tiles share ONE connection to the dashboard server. Take Control still
works. Each tile is just the picture plus a tiny number; a dead bot is a dark
red tile marked DEAD. Per-node alive counts live in the cluster bar (click it).

Why one shared connection: Chrome/Brave only keep about 30 WebSocket connections per
server open, and the server has a file-handle limit, so any wall bigger than 20 tiles
is delivered over a single `/mux` connection that the dashboard server fans out
(one upstream connection per container, shared by all open tabs).
The dashboard service also runs with `LimitNOFILE=65536`.

## Step 2 – Copy the folder to your first Proxmox node (manual way)

From your PC (change the IP to your first node's IP):

```
scp package/doom-wall.tar.gz root@192.168.1.10:/root/
ssh root@192.168.1.10
mkdir -p /root/doom-wall && tar -C /root/doom-wall -xzf /root/doom-wall.tar.gz
```

(Or upload the file with WinSCP / FileZilla, then use the node's **Shell**
button in the Proxmox web page for the commands below.)

## Step 3 – Edit the settings (one time)

```
nano /root/doom-wall/proxmox/doomwall.conf
```

Change at least:

* `NODES=` – your 4 node names exactly as Proxmox shows them, with their
  numbers. Example: `NODES="pve1:101-125 pve2:126-150 pve3:151-175 pve4:176-200"`.
  The numbers must not already be used by another VM or container.
  (The scripts will never touch an existing VM, they just skip that number.)
* `ROOTFS_STORAGE=` – where container disks go (`local-lvm`, `local-zfs`...).
* Network: leave `NET_MODE="dhcp"` to let your router give out addresses, **or**
  use `NET_MODE="static"` with a free range (see "Network" below). 100 containers
  need 100 addresses, and many home routers only hand out about 100 to 150.

Save with **Ctrl+O, Enter, Ctrl+X**.

## Step 4 – Test with 5 containers

```
cd /root/doom-wall/proxmox
./create-containers.sh 5
./make-dashboard-list.sh
cd .. && ./start-dashboard.sh
```

Open the address it prints (for example **http://192.168.1.10:8080**).
You should see 5 DOOM screens with the container number on the left and its
IP on the right. Click one and try **TAKE CONTROL**.

Press **Ctrl+C** in the shell to stop the web page (the games keep running).

## Step 5 – Go to 100

```
cd /root/doom-wall/proxmox
./create-containers.sh all
./make-dashboard-list.sh
cd .. && ./start-dashboard.sh
```

`all` builds the rest of the containers on **every** node. It copies this
folder to the other nodes for you (Proxmox clusters already let nodes log in
to each other). Containers that already exist are skipped, so it's safe to
run again. It takes about 5 to 10 seconds per container.

If `all` can't reach a node, copy the folder there (Step 2) and run
`./create-containers.sh` on that node. It makes that node's 25.

---

## Playing

* **Click** a screen → **TAKE CONTROL** (or double-click a screen).
* It goes full screen. Click the picture to use the mouse for turning.

| Key | Does |
|---|---|
| W / ↑ | forward |
| S / ↓ | back |
| A / D | strafe left / right |
| ← / → | turn |
| Ctrl, F or left mouse | fire |
| Space or E | open doors / switches |
| Shift | run |
| 1-7 | weapons |
| Tab | map |
| **Esc** | give the game back to the robot |

Only one person controls a game at a time. If you close the browser or walk
away for 5 minutes, the robot takes over again.

## Everyday commands (run in `/root/doom-wall/proxmox`)

The easiest everyday entry is the menu. Run it as root on a Proxmox node and pick a number:

```
./doomwall.sh                 # prompt-driven menu (setup, status, add, uninstall)
```

It walks you through each step (including a dry-run plus y/N before adding containers, and a YES
gate before any deletion). Removal's main action is a full uninstall (containers, DOOM network,
dashboard service, game files, and DOOM Wall backups). A dry-run lists it first. You can still
undo only the containers created by `add-more.sh`. Other guests, vmbr0, other SDN zones, and
the Alpine template are never touched. You can also pass a command if you do not want the menu,
for example `./doomwall.sh status`, `./doomwall.sh add 50 --dry-run`, or
`./doomwall.sh uninstall --dry-run`.

```
./stop-containers.sh          # stop all 100 (nothing deleted)
./start-containers.sh         # start them again
./stop-containers.sh pve4     # just one node
./make-dashboard-list.sh      # after starting, if IPs changed (DHCP)
./new-round.sh                # start a Last Bot Standing round (START ROUND button)
./new-round.sh --endless      # start Endless: dead bots reboot, the wall never ends
./new-round.sh --wait         # Last Bot Standing: wait and print the winner
./scale.sh 10                 # run exactly 10 games (rest stay stopped, not deleted)
./scale.sh 300                # run all of them again
./scale.sh                    # how many are running now
./add-more.sh 50              # create 50 more, start them, add them to the live wall
./add-more.sh --dry-run 50    # show the plan only
./add-more.sh --remove-added  # undo only those added containers (type YES)
./destroy-containers.sh       # DELETE all DOOM containers – shows the list, type YES
```

`destroy-containers.sh` only lists containers these scripts made (they carry
the tag `doomwall` and a number from your settings). Anything else is never
touched. If you don't type exactly `YES`, nothing is deleted.

## Network

* **DHCP** (default): easiest, but make sure your router can hand out 100 more
  addresses. Run `./make-dashboard-list.sh` after the containers start so the
  page knows their addresses.
* **Static**: set `NET_MODE="static"`, `STATIC_START="192.168.1.101"`,
  `STATIC_GATEWAY="192.168.1.1"`. Container 101 gets .101, 102 gets .102 and so
  on. Choose a range your router does **not** hand out by DHCP.
* The browser only talks to the dashboard server (port 8080), which passes
  the video along. You can also run `./start-dashboard.sh --scan 192.168.1.101-192.168.1.200`
  to find games without the list.

## Using the real DOOM instead of Freedoom

Freedoom is free and legal and looks like DOOM. If you own DOOM, copy your
own `doom1.wad` / `doom.wad` / `doom2.wad` into `wads/` and set
`WAD="doom.wad"` in `doomwall.conf` before creating the containers. Please
don't download WADs from random sites.

## Fun ideas for the video

* Start with 0, run `./start-containers.sh` and watch the wall light up and the
  ONLINE counter climb to 100.
* Pull the power on one node. Its 25 screens turn into **NO SIGNAL** static,
  and the header shows that node at 0/25.
* Take control of one game while 99 robots keep playing.
* End with `./destroy-containers.sh` and type YES on camera.
* In OBS, add the dashboard as a **Browser Source** or capture the browser window.

## Measured numbers (tested on the build computer)

* One game uses **about 13 MB of RAM** and **about 2 to 3% of one CPU core**,
  with the robot playing and the video streaming. Alpine itself adds only a few MB.
* 100 games running at the same time used about 1.3 GB of RAM and about 2.5 CPU
  cores in total, while streaming to the web page.
* The web page with all 100 screens uses about 2.8 MB/s (around 22 Mbit/s) of
  network. Fine on wired gigabit.
* Each container is set to 64 MB of RAM and 1 GB of disk. That's plenty, and
  you can change it in `doomwall.conf`.

## Difficulty, deaths and "Last Bot Standing"

In `proxmox/doomwall.conf`:

* `DIFFICULTY` – 1 Easy, 2 Medium, 3 Hurt Me Plenty, **4 Ultra-Violence (default)**, 5 Nightmare.

After changing it, run `./update-containers.sh` on each node (it only touches running DOOM containers,
and restarts the games in them). New containers use the setting automatically. `RESPAWN_AFTER` in the
config file is the default if a game is started with no round: use the START ROUND dialog (or
`./new-round.sh`) so every bot is clearly in Last Bot Standing or Endless.

The header shows **ALIVE / DEAD / OFFLINE**. If you take control and die, a YOU DIED screen appears:
**Space** respawns, **Esc** hands the (dead) game to the bot.

## Rounds: LAST BOT STANDING or ENDLESS

Press **START ROUND** in the header (or run `proxmox/new-round.sh` on the node where the dashboard
runs) and pick a mode. Last Bot Standing is the default. After boot, or when no round is running,
the wall shows the last winner, or **PRESS START ROUND TO BEGIN**.

* **Last Bot Standing** — set the pressure and sudden-death times if you want, then START. Dead bots
  stay SIGNAL LOST until one is left. Every round has a random winner.
  `./new-round.sh --wait` prints the countdown and the winner at the end.
* **Endless** — dead bots reboot (about 12 seconds) and the wall never ends. Pressure is off.
  `./new-round.sh --endless` starts this from the shell.

`./new-round.sh --status` shows the current round. `--lbs` is a harmless alias for Last Bot Standing.

**How Last Bot Standing works**

* All games restart at the same moment with **respawn off** – a bot that dies stays SIGNAL LOST.
* So it always ends, the round puts on pressure (both times can be changed in the START ROUND box or with
  `--pressure MIN --sudden MIN`):
  * **Pressure** (default after **3 min**): every hit hurts more, +50 % per minute.
  * **Sudden death** (default after **7 min**): every bot still alive loses health every second, faster and faster.
    Nobody can hide in a corner; the round is over a minute or two later.
* The dashboard server watches every game once a second. A bot is **out** when it dies, or when its
  container does not answer for 10 s (a container that comes back after a crash is told it is out).
* When **one** bot is left it wins: gold **LAST BOT STANDING** banner with its CT number and the round time,
  crown on its tile. It cannot die any more, so the screen stays frozen on the winner until you press
  **START ROUND** again.
* **Tie** (the last bots die in the same second): the server picks one of them as the winner.
* The header shows the phase (LAST BOT STANDING / PRESSURE / SUDDEN DEATH), the round clock and how many are left.

## A four-node cluster (300 wall, Dec 1 2026)

* **300 DOOM containers running**, built with `./doomwall-setup.sh --count 300`:
  node1 109 (CT 301-405 + 601-604), node4 22 (406-427), node3 65 (428-492), node2 104 (497-600).
  64 MB RAM / 256 MB disk each, difficulty 4. Start a Last Bot Standing or Endless round from START ROUND.
  `./scale.sh N` starts or stops only doomwall containers so exactly N are running, in the same split.
  `./add-more.sh N` creates N new ones (same template, tag, and network) and the dashboard grows by itself.
* Private game network: Proxmox SDN VXLAN zone `dwall`, switch `doomnet`, 10.77.0.0/16 across all 4 nodes
  (MTU 1450). The dashboard node has 10.77.0.1 (file `/etc/network/interfaces.d/doomwall-gw`). The hosts' LAN
  bridge is not changed. The old test bridge vmbr77 was retired (saved under `/etc/network/doomwall-vmbr77.disabled`).
* node3's CPU is slower (about 6% of a core per game), so it was stopped at 65 instead of 69 and the
  other 4 went to node1 as CT 601-604.
* Dashboard: **http://<dashboard-node>:8080** (all 300 tiles on one screen),
  service `doomwall-dashboard`.
* **Last Bot Standing on the real 300 wall** (Dec 1 2026, evening, America/Puerto_Rico / AST).
  Both rounds started all 300 games at once, respawn off, pressure at 3 min, sudden death at 7 min,
  and both ended with exactly one winner.
  * First test (a pre-chosen survivor, feature later removed): **CT 457** won after **7:42** (20:12:29–20:20:12 AST).
    Left: 214 at 0:40, 54 at 3:41, 30 at 7:08, 1 at 7:42.
  * Random (`./new-round.sh --lbs`): **CT 365** won after **7:38** (20:21:14–20:28:52 AST).
    Left: 156 at 1:00, 98 at 2:00, 74 at 3:00, 52 at 4:00, 39 at 5:00, 29 at 6:00, 21 at 7:03, 1 at 7:38.
* Quick health check: `python3 /root/doom-wall/tests/check-wall.py`.
* Remove everything: `cd /root/doom-wall/proxmox && ./doomwall.sh` and pick 5, then 1 (Full
  uninstall), or `./doomwall.sh uninstall`. Type YES. A dry-run is in the submenu.
  This deletes every doomwall-tagged container, the DOOM network (dwall / doomnet / 10.77.0.0/16),
  the dashboard service, the game folders, and DOOM Wall backups (`doom-wall-backup-*`,
  script-made `*.bak`, and `add-more-state.json`). It never touches vmbr0, other guests, other SDN
  zones, or the Alpine template.

## If something goes wrong

* **Screen shows NO SIGNAL**: that container is stopped or its game isn't
  answering. On its node, run `pct exec <number> -- rc-service doomwall restart`.
* **Page is empty**: run `./make-dashboard-list.sh` again, then reload the page.
* **"number already used by something else"**: change that node's range in
  `NODES=`.
* **Test one container directly**: open `http://<container IP>:8666/` in a browser.
