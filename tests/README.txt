Automated checks used while building (not needed to run DOOM WALL).
Need: node + puppeteer-core (installed in /workspace/doom-wall-testtools on the build box) and google-chrome.
  test-local.sh 12 ; node ui-test.js      -> grid, take control, input, Esc -> bot resumes (screens 01-07)
  test-local.sh 100; node grid100.js      -> 10x10 wall, CPU/RAM, bandwidth, NO SIGNAL (screens 08-10)
  node mouse.js                               -> mouse turning + pointer lock
  python3 measure-cpu-ram.py "label"          -> per-process CPU/RAM of all running doomwall games

cluster-bar.js        screenshots of the live cluster resource bar (run tests/test-local.sh with
                      DASH_ARGS="--cluster-json tests/fixtures/cluster-resources.json" first;
                      generate that file with: python3 tests/make-example-cluster.py)
mock-apply/run.sh     runs the REAL apply path of lib/setup.py (menu option 1) with fake pvesh/pct/ssh
                      against generated example cluster answers (192.0.2.x). Nothing real is touched.
make-example-cluster.py  writes example (fake) pvesh answers into tests/fixtures/ (gitignored)
                      replay: python3 tests/make-example-cluster.py &&
                              python3 lib/setup.py --mock tests/fixtures/cluster-readonly.json --dry-run --count 300
pages-test.js         paged wall (box, local games) — kept as a history test; the live wall is all-tiles
all-view-test.js      ALL view through the shared /mux connection + Take Control (box, local games)
all-view-firefox.js   ALL view against a running wall with headless Firefox: tile counts, screenshot, browser CPU
                      (pass the dashboard URL; there is no default lab address)
check-wall.py         health-check a running dashboard: python3 tests/check-wall.py [host:port]
                      default is 127.0.0.1:8080

uninstall-box.sh      box test of uninstall.sh. Reproduces the first uninstall's bug (plain ssh inside a
                      while-read loop ate the loop's input, so only 1 container was destroyed): the vendored old script
                      (old-buggy/, the old proxmox/ layout) must leave containers behind, the new one must remove all of them
                      on every node, abort if any remain, handle locked containers, and be safe to re-run.

wall-ready-box.sh     box test for "added containers but no signal": native-CPU Alpine template per node, NODES rolled back
                      when creates fail, Add more / Restart dashboard refuse when the DOOM network or containers are missing,
                      missing dashboard service is installed, status says when no round is running.

doomwall-menu-box.sh  box test of doomwall.sh (fake pvesh/pct/ssh/systemctl/SDN; nothing real is touched).
                      Covers the menu, add-more y/N, the YES gate, and full uninstall (containers, DOOM network,
                      dashboard, game files, and doom-wall-backup-*/.bak/add-more-state; other guests, vmbr0, and
                      other SDN zones must survive).
