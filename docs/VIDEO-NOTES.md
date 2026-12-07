> Build log from the 300-wall run. Dec 7 reorganization: scripts now live in `lib/`, settings in `config/`; `scale.sh`, `new-round.sh` and the start/stop/destroy helpers were removed (use the dashboard START ROUND and `uninstall.sh`).

# DOOM WALL – video fact sheet

Plain-language notes for the YouTube video. **Measured** = a number I actually recorded.
**ESTIMATE** = my projection, not measured. Nothing here is rounded up for effect.

---

## 1. The one-sentence version

Every container runs its **own real copy of DOOM**, plays it with a little robot, and streams the picture to a web page that looks like a security-camera wall. Click a screen, press **Take Control**, and you play that one. Press **Esc** and the robot picks up exactly where you stopped.

## 2. What each piece is (in plain words)

| Piece | What it is | Why it matters |
|---|---|---|
| **Proxmox** | Free software that turns a normal PC into a "server farm in a box". You manage VMs and containers from a web page. | It's what lets 4 small PCs act like one big machine (a *cluster*). |
| **Container (LXC)** | A mini Linux computer that shares the host's brain (kernel). Starts in about a second, uses almost no RAM. | This is why hundreds fit. Each container here uses about **17 MB of RAM** (measured). |
| **VM (virtual machine)** | A full pretend computer with its own kernel (the old Windows 2000 videos). Heavy: hundreds of MB each. | 300 VMs would not fit; 300 containers do. Good contrast for the video. |
| **Alpine Linux** | A tiny Linux (~3 MB download). | Smallest sensible OS for each container. |
| **doomgeneric** | A small open-source version of the DOOM engine that can be built into any program (it's what people use to "run DOOM on everything"). | The game genuinely runs *inside* each container. The browser only shows the picture. |
| **Freedoom** | A free, legal, DOOM-compatible set of levels, monsters and art made by volunteers. | Original DOOM's data files are still copyrighted. Freedoom is free to share, so nothing here is pirated. If you own DOOM you can drop in your own file. |
| **The bot** | Code inside the game program. It walks, turns at walls, aims and shoots monsters it can see, opens doors, and stays dead when it dies (until the next round). | Random starting map and random habits per container, so the 100s of screens all look different. |
| **The stream** | The game program takes a picture of the game, compresses it to a small JPEG and sends it over a WebSocket. Keys and mouse come back the same way. | Small grid pictures (a few frames a second) for the wall, full speed when you take control. |
| **NVR dashboard** | "NVR" = network video recorder, the screen at a security desk. The page shows every container as a camera: **ID on the left, IP address on the right**, a red LIVE dot, a clock and which node it's on. | The visual hook. Dead or offline cameras turn into **NO SIGNAL / SIGNAL LOST** static. |

## 3. The hardware (four-node cluster, Proxmox 9.3.1)

| Node | CPU threads | RAM |
|---|---|---|
| node1 (full-size PC, dashboard) | 8 | 7.7 GB |
| node2 | 6 | 31 GB |
| node4 | 4 | 3.7 GB |
| node3 | 4 | 11.6 GB |
| **Total** | **22** | **about 54 GB** |

"Not 1, not 2, not 3, but 4 mini PCs and a full-size PC" – check the on-screen count before saying this: the cluster has **4 nodes** in total (one of them is the full-size PC). Say whichever matches what is actually on the desk.

## 4. Real measured numbers

**On the build computer (8 cores), 100 games running at the same time, Freedoom, robot playing:**
- RAM: about **13 MB per game**, about **1.3 GB for all 100** (measured).
- CPU: about **2.2% of one core per game** with nobody watching, about **2.5%** while the wall streams to a browser; about **2.5 cores in total for 100** (measured).
- Network: the dashboard receiving all 100 tiles at once used about **2.8 MB/s (about 22 Mbit/s)** (measured).
- Each game program is **one 0.5 MB file**, no libraries (measured file size 511 KB).

**On the real Proxmox node, 5 containers (CT 301–305):**
- RAM per container (what Proxmox counts): about **17 MB** (measured), limit set to 64 MB.
- Disk per container: **256 MB** allocated, about **39 MB used** (measured inside CT 301).
- Node after starting them: CPU about 97–98% idle, about 5.8 GB RAM still available, swap unused (measured).
- Starting the whole group of 5 (create + install + start) took under a minute (measured, mostly first-time template download).

**Difficulty / deaths (measured on the build computer, 16 robots per setting, a few minutes, respawn after 12 s):**

| Setting | Deaths per robot per minute | Kills per robot | Note |
|---|---|---|---|
| 3 Hurt Me Plenty | 0.46 | 10.4 | 16 robots, 4.7 min |
| **4 Ultra-Violence (default)** | **0.51** | 11.7 | 13 robots, 4.7 min |
| 5 Nightmare | 1.33 | 5.7 | 15 robots, 4.7 min; monsters faster and come back to life |

Plain reading: on the default setting a robot dies about once every 2 minutes; on Nightmare about once every 45 seconds. These are small samples (13–16 robots, ~5 minutes), on random Freedoom levels, so treat them as a rough guide.

**How to say this on camera:** you do not need to recite the table. Hold one tile or the header and pick one or two numbers: "Each of these is about 17 megabytes. A hundred of them was about a core or two and 22 megabit on the network." Cut to the wall, not a spreadsheet.

## 5. What 300 will need (ESTIMATES – later measured in 7d)

300 containers has **not been run yet**. These are projections from the numbers above:

- **RAM: about 5 GB total** (300 × ~17 MB). Easy even for the 3.7 GB node if it only gets a share. Plan to keep at least 1 GB free on every node.
- **CPU: about 7–8 cores' worth** if each game costs what it did on the build computer. The cluster has 22 threads, but they are not equal speed, so the small 4-thread nodes should get fewer. **CPU, not RAM, is the limit.**
- **Suggested split (ESTIMATE, by CPU threads):** node1 ~100, node2 ~90, node3 ~60, node4 ~50. Adjust after watching real load on a 5, then 50 per node test.
- **Network to the dashboard: about 8 MB/s (about 65 Mbit/s)** if all 300 tiles are streamed to one browser at once (3 × the measured 100). The dashboard shows all 300 tiles on one screen (~2 frames/s per tile, one shared connection).
- **Disk: 256 MB × 300 = 75 GB allocated at most; about 12 GB really used** (300 × ~39 MB). The `local-lvm` has room (about 335 GB free on the dashboard node). It is thin-provisioned.
- **Dead bots cost less:** a bot that has lost signal stops sending pictures until it reboots.
- **Still to build before 300:** a private network that reaches all 4 nodes (Proxmox SDN VXLAN), and the 100-per-page dashboard. Only the one node has the private network today. **Update:** this was built, and 300 has been run — use the real numbers in §7d, not only these estimates.

**How to say this on camera:** do not read the estimate list. After the climb hits 300, one line is enough: "CPU is the limit, not memory. The small boxes get fewer games so they don't melt." Then go to the cluster bar or the real 300-run numbers.

## 6. The crash-bug story (good "behind the scenes" segment)

- During the first real test, one container's game **crashed** on a big level and its tile went to NO SIGNAL for 2 seconds before the auto-restart brought it back.
- Cause: original DOOM from 1993 has fixed-size buffers. A very large Freedoom level (E3M9) filled one up and the program wrote past the end of it.
- I reproduced it on purpose: 30 copies forced onto that level crashed **13 times in 3 minutes**.
- Fix: made the buffer 4× bigger and added a safety check that skips a wall piece rather than overflowing. After the fix: **30 of 30 survived 4 minutes** on that same level (measured).
- Fun line: "DOOM crashed because of a 1993 limit that nobody hit with 1990s levels. Running hundreds of copies at random levels found it in minutes."

**How to say this on camera:** 20–30 seconds, after the wall is up. "The first time I tried this, one of them just died. Not the bot — the program. 1993 DOOM had a tiny buffer, and a huge Freedoom level wrote past the end of it. I forced 30 copies onto that level: 13 crashes in 3 minutes. I made the buffer bigger and added a safety check. Same test: 30 of 30, four minutes, no crash."

## 7. New: difficulty and death = SIGNAL LOST

- **Difficulty** is one setting, `DIFFICULTY` in `config/doomwall.conf`: 1 Easy, 2 Medium, 3 Hurt Me Plenty, **4 Ultra-Violence (default)**, 5 Nightmare (monsters are faster and come back to life, so the wall dies much faster).
- When a robot **dies**, its tile turns into static with **SIGNAL LOST · ☠ DEAD · DEATHS n**. ID and IP stay visible.
- In **Last Bot Standing**, dead bots stay **SIGNAL LOST** until the next **START ROUND**.
- In **Endless**, a dead bot reboots after about **12 seconds** and is back in the fight. The wall never ends.
- The header shows **ALIVE / DEAD / OFFLINE** counts, plus a count per node.
- If **you** die while in control: a big **YOU DIED** screen. Press **Space** to respawn and keep playing, or **Esc** to hand the dead game back to the robot (it stays dead until the next round).
- Each game now remembers its death count.
- Press **START ROUND** (or run `./new-round.sh`) and pick **Last Bot Standing** or **Endless**. Last Bot Standing is the default. Every bot starts a fresh game at once.


## 7b. Video concept: "LAST BOT STANDING"

**The idea:** 300 bots, hardest difficulty, **nobody respawns**. The wall goes dark one tile at a time. The last bot alive gets a gold **WINNER** banner with its container ID and IP.

**Settings** (in `config/doomwall.conf`, then run `lib/update-containers.sh` on each node that has containers):
- `DIFFICULTY="5"` (Nightmare) – or `"4"` for a longer round
- For Last Bot Standing, dead bots stay dead until the next START ROUND. For an always-on wall, pick **Endless** in the same START ROUND dialog (or `./new-round.sh --endless`).

**What the dashboard does:**
- The header **ALIVE** number is big and green, next to the red **DEAD** count and the OFFLINE count.
- When exactly **one** bot is left alive (and nobody respawns), the page shows a gold **LAST BOT STANDING – CT <id> · <ip>** banner with its node, kills and map, and the winner tile gets a glowing gold border and a crown.
- **START ROUND** button (or `./new-round.sh`): opens the start dialog. Pick Last Bot Standing (default) or Endless, then START. Every bot starts a fresh game at once. After boot the wall shows the last winner, or **PRESS START ROUND TO BEGIN**.

**Tested (on the build computer, 12 bots, no respawn):** killed 8 -> the wall showed 2 alive / 10 dead and they **stayed dead for the 16 seconds I watched**; killed down to one -> winner banner and crown appeared for that container; pressed START ROUND -> 12 of 12 alive again within 4 seconds. **Now also run on the real 300 wall — see 7e.**

**How long will a round last? (measured at 300, difficulty 4, pressure at 3 min, sudden death at 7 min):** about **7½ minutes** to one winner on the real wall (7:42 and 7:38). See 7e for the drop-off counts.

**Shots for this concept:** (1) full wall, ALIVE 300; (2) time-lapse of tiles going to static with the ALIVE number falling; (3) zoom on a death (SIGNAL LOST); (4) the last 5, then last 2 – cut to the survivors' tiles; (5) the WINNER banner; (6) take control of the winner for a victory lap, or press START ROUND for a rematch.

**Lines:** "300 containers. One survives." / "Every one of these is a separate computer, and every one of them is trying to kill the same monsters." / "Container one-two-three… is the last bot standing."

## 7c. New: one-step setup script + live cluster resource bar

**`doomwall.sh` (menu option 1, lib/setup.py)** (run on any node): looks at the cluster, asks "how many?",
does the math, prints FITS / TIGHT / DOES NOT FIT per node, shows the plan, and
only after you type YES builds the private network across all nodes (Proxmox
SDN VXLAN, `doomnet` 10.77.0.0/16, vmbr0 untouched), the containers and the
dashboard. `--dry-run` shows everything and changes nothing. `--uninstall` removes
only DOOM WALL things.

Dry run on the real cluster (Dec 1, 2026, read-only), **300 containers**:

| Node | CPU | RAM total / free | Safe max | Planned | VMIDs | Verdict |
|---|---|---|---|---|---|---|
| node1 | 8 | 7.7 / 5.4 GB | 169 (RAM) | 105 (incl. the 5 existing) | 301-405 | FITS |
| node4 | 4 | 3.7 / 1.9 GB | 37 (RAM) | 22 | 406-427 | FITS |
| node3 | 4 | 11.6 / 9.7 GB | 111 (CPU) | 69 | 428-496 | FITS |
| node2 | 6 | 31.2 / 29.2 GB | 167 (CPU) | 104 | 497-600 | FITS |
| **Total** | 22 | 54.2 GB | **~484** | **300** | | **FITS** |

300 games ≈ 5.0 GB RAM actual (18.8 GB worst case at the 64 MB limit),
~7.5 CPU cores (ESTIMATE – CPU per game was measured on a faster PC),
75 GB disk allocated (~12 GB really used), 300 IPs.
**500** → DOES NOT FIT (node1 and node4 run out of RAM; safe max ≈ 484).

On camera: "the script says this cluster can safely run about 484 – let's find
out if it's right."

**Resource bar** (top of the dashboard): the whole cluster as one machine –
CPU % of all 22 threads, RAM used / 54 GB, disk, network, running guests – live
every 2 s from the Proxmox API; click for each node. Real reading with the 3 test
games running: CPU 0.7–1.3 %, RAM 7.3 G / 54.2 G, disk 45 G / 799 G, 4/4 nodes.
Great shot: watch the CPU bar climb as containers start.

## 7d. THE 300 RUN (real, Dec 1 2026, about 17:33-18:14 AST)

* `./doomwall.sh setup --count 300` built the cross-node network (all 4 nodes stayed reachable:
  SSH + web UI checked right after the network change), then created containers in rounds of
  20 per node, all nodes at once, watching RAM / swap / out-of-memory after every round. ~40 minutes.
* Result: **300 / 300 running and answering**, 0 failed creates, 0 swap used, no out-of-memory.

| Node | CPU threads | DOOM containers | Node CPU | Node RAM used |
|---|---|---|---|---|
| node1 | 8 | 109 | 42 % | 4.0 / 7.7 GB |
| node2 | 6 | 104 | 64 % | 3.9 / 31.2 GB |
| node3 | 4 | 65 | 85 % | 3.0 / 11.6 GB |
| node4 | 4 | 22 | 24 % | 2.1 / 3.7 GB |
| **Cluster** | 22 | **300** | **52-57 %** | **12.9 / 54.2 GB** |

* Real CPU per game on this cluster: about 3.5 % of a core (node1), 4.5-5 % (node2, node4), 6 % (node3) –
  more than the 2.5 % measured on the build PC. node3 hit ~90 % at 63 games, so it was capped at 65
  and 4 containers moved to node1 (CT 601-604). The script now watches real CPU too (stops a node at 85 %).
* RAM really is tiny: 300 games added only ~5 GB to the whole cluster.
* Disk: 65 GB used of 799 GB in the whole cluster.
* Dashboard ALL view (20 x 15 grid, all 300 live at once, ~2 frames/s per tile): the wall's video
  is ~5.5 MB/s. Headless Firefox on a 16-thread desktop used ~2.1 CPU cores (13 % of that PC) and ~2.8 GB RAM to show all 300.
* On camera: "Four old PCs, 22 CPU threads, 300 copies of DOOM. The slowest box tapped out first."

* Bug found on camera day (Brave): the first ALL view showed every tile as NO SIGNAL. Cause: the dashboard
  server opened 300 connections per open tab and ran out of file handles (limit 1024) as soon as 3-4 tabs were
  open; also Chrome/Brave allow only ~30 WebSockets per server, so normal 100-tile pages were only 30% live.
  Fix: one shared stream per browser tab, one connection per container on the server, limit raised to 65536.
  Tested with Brave + Firefox, 5 tabs at once.

## 7e. Last Bot Standing on the real 300 wall (Dec 1 2026, evening AST)

Both test rounds started all 300 games at once with respawn off, pressure at 3 min and sudden death at 7 min. Both ended with exactly one winner.

| Round | Command | Winner | Time (America/Puerto_Rico) | How many left |
|---|---|---|---|---|
| First test (pre-chosen survivor, later removed) | `./new-round.sh` | **CT 457** | **7:42** (20:12:29–20:20:12 AST) | 214 at 0:40, 54 at 3:41, 30 at 7:08, 1 at 7:42 |
| Random | `./new-round.sh --lbs` | **CT 365** (a real last survivor, not a tie) | **7:38** (20:21:14–20:28:52 AST) | 156 at 1:00, 98 at 2:00, 74 at 3:00, 52 at 4:00, 39 at 5:00, 29 at 6:00, 21 at 7:03, 1 at 7:38 |

Most of the last bots died in the first 30–40 seconds of sudden death. The gold WINNER banner shows the CT number and the round time; the winner's tile gets a crown. Start from the **START ROUND** button or `./new-round.sh` (see §10). Every round has a random winner.


## 7f. Filming the climb (1 → 10 → 50 → 100 → 200 → 300)

The containers are already built. Between shots, on the dashboard node in `/root/doom-wall`, run one command so exactly N games are running. It only starts or stops containers tagged `doomwall`. Nothing is created or deleted, and other guests are never touched.

```
./scale.sh 1
./scale.sh 10
./scale.sh 50
./scale.sh 100
./scale.sh 200
./scale.sh 300
./scale.sh            # how many are running now (same as --status)
```

Each command is quick. Give the newly started games a few seconds to boot before the next shot. Stopped containers stay on the wall as dark **OFFLINE** tiles, so the header count (ALIVE N / OFFLINE the rest) matches what is actually playing. You do not need to hide them.

**Easy on-camera pattern:** start in Endless (START ROUND → Endless → START) so tiles stay alive while you climb. Say the number, run the command, wait for the ALIVE count, then talk. Or climb first with no round, then start Endless or Last Bot Standing when you reach 300.

**Lines you can use:**
- "Let's start with one." / "Now ten." / "Fifty." / "A hundred." / "Two hundred." / "Three hundred. That's the whole wall."
- "Each one of these is a real copy of DOOM in its own container. I'm just turning more of them on."
- At 300, if you want the fight: "Last bot standing. Nobody comes back." (START ROUND, leave Last Bot Standing checked, START.)
- If you want the always-on wall: "And they just keep going. A bot dies, it reboots, the wall never ends." (Endless.)

**Going past 300:** after the 300 shot, start **Endless** (so new bots join the fight and stay ALIVE), hard-refresh the wall once if you have not since the last dashboard update, then on camera run:

```
./add-more.sh 50
```

It creates 50 new doomwall containers (same template, tag, network, and game), starts them, and the open dashboard grows from 300 to 350 tiles by itself — no page reload. Progress looks like `Adding DOOM 605 … 654` and ends with `Now running 350 DOOMs`. `./scale.sh` then treats 350 as the full wall. Off camera you can preview with `./add-more.sh --dry-run 50`. To undo only those 50 (not the original 300), `./add-more.sh --remove-added` and type YES — do not do that on camera unless you mean to. Placement stays under the 85% CPU cap and skips nodes that are already full. Never touch vmbr0 or any non-doomwall guest.

## 8. Suggested on-camera lines

- Hook: **"This is 300 containers… all running DOOM."** (say it once the ALIVE count is 300.)
- "Not 1, not 2, not 3… but 4 computers in one cluster, and one of them is a full-size PC."
- "Each of these is a separate Linux computer. Each one uses about 17 megabytes of memory."
- "Those aren't videos. Every one of these screens is a real copy of DOOM running in its own container, being played by a robot."
- Endless: "Watch what happens when a robot dies… *signal lost*. Twelve seconds later it reboots and is back in the fight."
- Last Bot Standing: "This time nobody comes back. Watch the wall go dark, one tile at a time."
- "Want to play? Click any camera, hit Take Control… I'm in. Now I'll leave – and the robot takes over exactly where I stopped."
- "I turned the difficulty up. Then I turned it to Nightmare. Look at the dead counter."
- Ending: type the destroy command, type **YES** on camera, watch the wall go to NO SIGNAL.

## 9. Shot list

1. **Cold open:** the full wall (all green LIVE), the ALIVE counter at the full number, "This is 300 containers running DOOM."
2. **The hardware:** the 4 nodes on the desk, then the Proxmox web page showing the cluster (22 threads, ~54 GB).
3. **One container:** open one in Proxmox, show it's tiny (64 MB limit, ~17 MB used, 256 MB disk).
4. **The climb:** `./scale.sh 1`, then 10, 50, 100, 200, 300. Cut or speed between shots. ALIVE count is the number. (The create script is a setup shot if you want it, not the climb itself.)
5. **Zoom on a tile:** ID left, IP right, LIVE dot, clock, node colour.
6. **Take Control:** click, fullscreen, play for 15 seconds, press Esc, show the robot continuing.
7. **Deaths:** in Endless, zoom on a tile going to SIGNAL LOST, then rebooting; in Last Bot Standing, it stays dark. Show the header DEAD counter.
8. **Pull the plug:** unplug one node. Its tiles go NO SIGNAL (header shows that node 0 alive).
9. **Numbers slide:** RAM per game, CPU, network, disk. (Use measured numbers; label 300-container ones as estimates until measured.)
10. **The crash story:** 20 seconds, with the 13 crashes in 3 minutes.
11. **Finale:** destroy command, type YES, wall goes dark.

## 10. Commands to have ready (on the dashboard node, in `/root/doom-wall`)

- `./make-dashboard-list.sh` – refresh the list the page reads
- `./new-round.sh` / `./new-round.sh --wait` – start a Last Bot Standing round (same as the START ROUND button), optionally wait and print the winner. `--lbs` is a harmless alias.
- `./new-round.sh --endless` – start Endless (dead bots reboot, the wall never ends)
- `./new-round.sh --status` – show the current round
- `./scale.sh N` – run exactly N doomwall games, same split as the planner; `./scale.sh` shows the count
- `./add-more.sh 50` / `./add-more.sh --dry-run 50` – create 50 more and grow the live wall; `--remove-added` undoes only those (type YES)
- `lib/update-containers.sh` – push a new program/settings (difficulty) into this node's running containers
- `./stop-containers.sh` / `./start-containers.sh`
- `./destroy-containers.sh` – asks you to type YES
- `cd /root/doom-wall && ./doomwall.sh setup --dry-run` – the plan for N containers, changes nothing
- Dashboard: **http://<dashboard-node>:8080** (service `doomwall-dashboard`)
- Health check: `python3 /root/doom-wall/tests/check-wall.py`
