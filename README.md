# DOOM WALL

300 DOOM games (Freedoom, with bots) running in LXC containers across a Proxmox cluster, shown as an
NVR-style camera wall in a web page. Click a tile to take control. Last Bot Standing rounds.

## How it works

1. **Run the menu.** On a Proxmox node, as root, in this folder (`/root/doom-wall`), run `./doomwall.sh`. That is the starting point for setup, status, adding containers, and removal.

![The DOOM WALL menu](docs/images/01-menu.png)

2. **Status.** Option 2 (or `./doomwall.sh status`) shows how many containers are running on each node, the dashboard address, and whether a round is in progress. If no round is running, bots that die stay dead until you press START ROUND on the dashboard.

![Status](docs/images/02-status.png)

3. **Add more containers.** Option 3 asks how many to add, shows a dry-run plan, and only creates them if you confirm. `./doomwall.sh add 50 --dry-run` prints the plan and changes nothing.

![Add more containers](docs/images/03-add-more.png)

4. **Removal.** Option 5 opens the removal submenu: a full uninstall, a dry-run of that uninstall, or removing only the containers "Add more" created. A typed `YES` (capital letters) is required before anything is deleted.

![Removal](docs/images/05-removal.png)

Dashboard: `http://<this node>:8080`. Shortcuts: `./doomwall.sh status`, `./doomwall.sh add 50 [--dry-run]`, `./doomwall.sh uninstall [--dry-run]`.

## Remove everything

`./doomwall.sh` > 5 > Full uninstall runs **`./uninstall.sh`** (one script, same thing either way).
`./uninstall.sh --dry-run` lists what it would remove and changes nothing. `uninstall.sh` also works on
its own (copy it anywhere, even when this folder is gone) and is safe to re-run.

It stops and destroys every container tagged `doomwall` on every node, **checks that none are left
(and stops if any are)**, then removes the DOOM network (SDN zone `dwall`, vnet `doomnet`,
10.77.0.0/16), the dashboard service, `doom-wall-backup-*` folders and this folder.
It never touches `vmbr0`, other guests or VMs, other SDN zones, or the Alpine template.

## Layout

```
doomwall.sh      the only thing to run (the menu)
uninstall.sh     standalone full uninstall
README.md
lib/             helpers the menu uses (setup.py, add-more.*, create/update-containers.sh,
                 make-dashboard-list.sh, status.sh, start-dashboard.sh, dw.py, common.sh)
config/          doomwall.conf (your settings, made from doomwall.conf.example the first time)
container/       game program (container/bin/doomwall), Alpine bits, build.sh
dashboard/       web page and server (systemd unit: doomwall-dashboard.service)
wads/            Freedoom game data (wads/get-freedoom.sh fetches it)
docs/            DETAILS.md (long notes), VIDEO-NOTES.md (build log), images/ (menu screenshots)
tests/           mock tests that never touch a real cluster (see tests/README.txt)
```

## Setup

Setup looks at your cluster, asks how many containers and the difficulty, shows the plan, and (after YES)
creates a private VXLAN network across the nodes, the containers (tag `doomwall`, IDs from 301), and the
dashboard service. Your node names and ID ranges end up in `config/doomwall.conf`. Long notes, measured
numbers and troubleshooting: `docs/DETAILS.md`.

## Tests (on a normal computer, with fake pvesh/pct/ssh)

```
tests/doomwall-menu-box.sh    # menu, add more, removal
tests/add-more-box.sh         # add 50 to a 300 wall
tests/uninstall-box.sh        # full uninstall, incl. the bug where ssh ate the loop's input
```

## Credits

The game in each container is [doomgeneric](https://github.com/ozkl/doomgeneric) (GPL-2.0), which is
based on [id Software's DOOM source](https://github.com/id-Software/DOOM).

The IWADs are [Freedoom](https://github.com/freedoom/freedoom)
([freedoom.github.io](https://freedoom.github.io/)), under a BSD-style license
(see `wads/FREEDOOM-COPYING.txt`).

`container/src/stb_image_write.h` is from [stb](https://github.com/nothings/stb) (public domain).
