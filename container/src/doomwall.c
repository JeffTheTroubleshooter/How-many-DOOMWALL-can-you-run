// doomwall.c - headless doomgeneric backend for the "100 computers play DOOM" wall.
//
// The real DOOM engine (doomgeneric) runs inside this process. Frames are
// encoded to JPEG and streamed over WebSocket; keyboard/mouse input comes
// back over the same socket. A built-in bot plays whenever no human has
// control, so the game never stops and never restarts on hand-off.
//
// Endpoints (default port 8666):
//   GET /ws          WebSocket  (binary = JPEG frames, text = commands/status)
//   GET /frame.jpg   one snapshot
//   GET /status      JSON status
//   GET /            tiny test page
//
// Client -> server text commands:
//   fps N | q N | s 1|2 | take | release | kd CODE | ku CODE | m DX BUTTONS
//
// License: GPLv2 (same as doomgeneric / Chocolate Doom).

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>

#include "doomgeneric.h"
#include "doomkeys.h"
#include "doomstat.h"
#include "d_event.h"
#include "d_player.h"
#include "g_game.h"
#include "p_local.h"
#include "r_main.h"
#include "tables.h"
#include "m_fixed.h"
#include "sha1.h"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_WRITE_NO_STDIO
#include "stb_image_write.h"

#define W DOOMGENERIC_RESX
#define H DOOMGENERIC_RESY

/* ------------------------------------------------------------------ */
/* options                                                             */
/* ------------------------------------------------------------------ */
static int  opt_port = 8666;
static int  opt_id = 0;
static int  opt_skill = 2;          // 0..4 (sk_baby..sk_nightmare)
static int  opt_random_map = 1;
static int  opt_bot_god = 0;
static int  opt_level_minutes = 10; // bot warps to a new random map after this (0 = never)
static int  opt_quiet = 0;
static int  opt_respawn_after = 12;   // seconds a dead bot stays dead ("SIGNAL LOST"), 0 = stays dead
static int  newround_pending = 0;     // set by /newround: everybody starts a fresh game
static int  opt_respawn_default = 12; // the --respawn-after value (endless mode)
// ---- rounds (set by /newround?respawn=0&pressure=S&sudden=S&protect=0|1) ----
static int  round_pressure = 0;       // 1 = Last Bot Standing pressure is on
static int  round_pressure_after = 240, round_sudden_after = 480;   // seconds into the round
static int  round_protect = 0;        // 1 = this bot cannot drop below a little health (never shown in status)
static uint32_t round_start_ms = 0;
static int  pend_respawn = -1, pend_pressure = 0, pend_pa = 240, pend_sa = 480, pend_protect = 0;
static int  eliminate_pending = 0;
static int  opt_debug = 0;            // --debug enables the "die" test command
static int  deaths = 0, was_dead = 0, status_dirty = 0;
static int  opt_start_ep = 0, opt_start_map = 0;   // --map E M : first map to play (then random)
static uint32_t rng_state = 1;

static uint32_t rnd(void) { uint32_t x = rng_state; x ^= x << 13; x ^= x >> 17; x ^= x << 5; return rng_state = x; }
static int rndi(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

static void logf_(const char *fmt, ...) {
    if (opt_quiet) return;
    va_list ap; va_start(ap, fmt);
    fprintf(stderr, "[doomwall %d] ", opt_id); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap);
}

/* ------------------------------------------------------------------ */
/* time                                                                */
/* ------------------------------------------------------------------ */
static uint32_t now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)(ts.tv_sec * 1000ull + ts.tv_nsec / 1000000ull);
}
static uint32_t start_ms;

/* ------------------------------------------------------------------ */
/* input injection (shared by human and bot)                           */
/* ------------------------------------------------------------------ */
static unsigned char key_down[256];
static int mouse_dx_acc = 0;
static int mouse_buttons = 0, mouse_buttons_sent = 0;

static void post_key(int k, int down) {
    if (k <= 0 || k > 255) return;
    if (key_down[k] == (down ? 1 : 0)) return;
    key_down[k] = down ? 1 : 0;
    event_t ev; memset(&ev, 0, sizeof ev);
    ev.type = down ? ev_keydown : ev_keyup;
    ev.data1 = k;
    ev.data2 = down ? k : 0;
    D_PostEvent(&ev);
}
static void release_all_keys(void) {
    for (int k = 1; k < 256; k++) if (key_down[k]) post_key(k, 0);
    mouse_dx_acc = 0; mouse_buttons = 0;
}
static void flush_mouse(void) {
    if (mouse_dx_acc != 0 || mouse_buttons != mouse_buttons_sent) {
        event_t ev; memset(&ev, 0, sizeof ev);
        ev.type = ev_mouse; ev.data1 = mouse_buttons; ev.data2 = mouse_dx_acc; ev.data3 = 0;
        D_PostEvent(&ev);
        mouse_dx_acc = 0; mouse_buttons_sent = mouse_buttons;
    }
}

/* ------------------------------------------------------------------ */
/* control state                                                       */
/* ------------------------------------------------------------------ */
static int controller_fd = -1;      // websocket fd of the human in control, -1 = bot
static uint32_t controller_last_input = 0;
#define HUMAN_IDLE_TIMEOUT_MS (5u * 60u * 1000u)

/* ------------------------------------------------------------------ */
/* the bot                                                             */
/* ------------------------------------------------------------------ */
static struct {
    int started;              // we've kicked off a game
    mobj_t *target;
    int target_recheck;
    int turn_left_tics;       // when >0, keep turning by turn_step
    int turn_step;            // mouse dx per tic
    int strafe_tics, strafe_dir;
    int run;
    int wander_timer;
    fixed_t lastx, lasty; int stuck_check, stuck_count;
    int use_timer;
    int dead_tics;
    int nonlevel_tics;
    int level_tics;
    int back_tics;
    int fire_hold;
    line_t *goal_line; angle_t goal_ang; int goal_tics; int goal_dist; int scan_timer;
    line_t *recent[8]; int recent_until[8]; int recent_pos;
    int area_tics; fixed_t minx, maxx, miny, maxy;   // "trapped in one small room" detector
} bot;

// Map data (lines) is freed and rebuilt on every level load/respawn: never keep old pointers.
static void bot_forget_level(void) {
    bot.goal_line = NULL; bot.goal_tics = 0; bot.target = NULL;
    memset(bot.recent, 0, sizeof bot.recent); memset(bot.recent_until, 0, sizeof bot.recent_until);
}
static void bot_start_new_game(void) {
    bot_forget_level();
    int ep = 1, map = 1;
    if (opt_start_map) { ep = opt_start_ep; map = opt_start_map; opt_start_map = 0; }
    else if (opt_random_map) {
        if (gamemode == commercial) { ep = 1; map = rndi(1, 30); }
        else if (gamemode == retail) { ep = rndi(1, 4); map = rndi(1, 9); }
        else if (gamemode == registered) { ep = rndi(1, 3); map = rndi(1, 9); }
        else { ep = 1; map = rndi(1, 9); }
    }
    logf_("bot starting new game: skill %d episode %d map %d", opt_skill, ep, map);
    G_DeferedInitNew((skill_t)opt_skill, ep, map);
    bot.level_tics = 0;
    bot.area_tics = 0;
    bot.started = 1;
}

// Probe whether the player could stand `dist` units away at angle `ang`.
static int probe_open(mobj_t *mo, angle_t ang, int dist) {
    fixed_t x = mo->x + FixedMul(dist << FRACBITS, finecosine[ang >> ANGLETOFINESHIFT]);
    fixed_t y = mo->y + FixedMul(dist << FRACBITS, finesine[ang >> ANGLETOFINESHIFT]);
    int saved = mo->flags;
    mo->flags &= ~MF_PICKUP;                 // never pick things up remotely
    boolean ok = P_CheckPosition(mo, x, y);
    mo->flags = saved;
    if (!ok) return 0;
    if (tmceilingz - tmfloorz < mo->height) return 0;
    if (tmfloorz - mo->z > 24 * FRACUNIT) return 0;
    if (mo->z - tmfloorz > 64 * FRACUNIT) return 0; // avoid big drops
    return 1;
}

// ---- door / switch seeking: look for "special" lines (doors, switches, lifts) ----
static line_t *trav_line; static fixed_t trav_frac;
static int line_recent(line_t *l) {
    for (int i = 0; i < 8; i++) if (bot.recent[i] == l && bot.recent_until[i] > gametic) return 1;
    return 0;
}
static boolean PTR_BotLine(intercept_t *in) {
    if (!in->isaline) return true;
    line_t *li = in->d.line;
    if (li->special && !line_recent(li)) { trav_line = li; trav_frac = in->frac; return false; }
    P_LineOpening(li);
    if (openrange < 56 * FRACUNIT) return false;   // solid wall or too low: stop looking this way
    return true;
}
// find the nearest usable-looking line within `range` units, scanning 12 directions
static void bot_scan_specials(mobj_t *pmo, int range) {
    line_t *best = NULL; int bestd = 1 << 30; angle_t besta = 0;
    for (int i = 0; i < 12; i++) {
        angle_t a = pmo->angle + (angle_t)(i * (int)(ANG1 * 30));
        fixed_t x2 = pmo->x + FixedMul(range << FRACBITS, finecosine[a >> ANGLETOFINESHIFT]);
        fixed_t y2 = pmo->y + FixedMul(range << FRACBITS, finesine[a >> ANGLETOFINESHIFT]);
        trav_line = NULL;
        P_PathTraverse(pmo->x, pmo->y, x2, y2, PT_ADDLINES, PTR_BotLine);
        if (!trav_line) continue;
        int d = FixedMul(trav_frac, range << FRACBITS) >> FRACBITS;
        int turn = i <= 6 ? i : 12 - i;           // prefer things roughly ahead
        d += turn * 20;
        if (d < bestd) {
            bestd = d; best = trav_line;
            // aim at the middle of the line
            fixed_t mx = (trav_line->v1->x >> 1) + (trav_line->v2->x >> 1);
            fixed_t my = (trav_line->v1->y >> 1) + (trav_line->v2->y >> 1);
            besta = R_PointToAngle2(pmo->x, pmo->y, mx, my);
        }
    }
    if (best) { bot.goal_line = best; bot.goal_ang = besta; bot.goal_tics = 35 * 4; bot.goal_dist = bestd; }
}
static void bot_forget_line(line_t *l) {
    bot.recent[bot.recent_pos] = l; bot.recent_until[bot.recent_pos] = gametic + 35 * 20;
    bot.recent_pos = (bot.recent_pos + 1) & 7;
}

static mobj_t *bot_find_target(mobj_t *pmo) {
    mobj_t *best = NULL; fixed_t bestd = 1800 * FRACUNIT;
    for (thinker_t *th = thinkercap.next; th != &thinkercap; th = th->next) {
        if (th->function.acp1 != (actionf_p1)P_MobjThinker) continue;
        mobj_t *mo = (mobj_t *)th;
        if (mo == pmo || !(mo->flags & MF_COUNTKILL) || mo->health <= 0) continue;
        fixed_t d = P_AproxDistance(mo->x - pmo->x, mo->y - pmo->y);
        if (d >= bestd) continue;
        if (!P_CheckSight(pmo, mo)) continue;
        best = mo; bestd = d;
    }
    return best;
}

static void turn_by_angle(int32_t diff, int maxstep) {
    // angleturn -= mousex*8 (sensitivity 5) ; angleturn is angle>>16
    int a16 = diff >> 16;
    int dx = -a16 / 8;
    if (dx > maxstep) dx = maxstep;
    if (dx < -maxstep) dx = -maxstep;
    mouse_dx_acc += dx;
}

static void bot_tick(void) {
    static unsigned char want[256];
    memset(want, 0, sizeof want);
    player_t *p = &players[consoleplayer];

    if (!bot.started) {
        bot.nonlevel_tics++;
        if (bot.nonlevel_tics > 5) bot_start_new_game();
        goto apply;
    }

    if (menuactive) { // a human left a menu open: close it
        if ((gametic & 15) < 2) want[KEY_ESCAPE] = 1;
        goto apply;
    }

    if (gamestate != GS_LEVEL) {
        bot_forget_level();
        bot.nonlevel_tics++;
        if (gamestate == GS_INTERMISSION) {
            if ((bot.nonlevel_tics % 40) < 2 && bot.nonlevel_tics > 70) want[KEY_USE] = 1;
        } else if (gamestate == GS_FINALE) {
            if ((bot.nonlevel_tics % 40) < 2) want[KEY_USE] = 1;
            if (bot.nonlevel_tics > 35 * 25) { bot.nonlevel_tics = 0; bot_start_new_game(); }
        } else if (gamestate == GS_DEMOSCREEN) {
            if (bot.nonlevel_tics > 35) { bot.nonlevel_tics = 0; bot_start_new_game(); }
        }
        goto apply;
    }
    bot.nonlevel_tics = 0;
    bot.level_tics++;
    if (opt_level_minutes > 0 && bot.level_tics > opt_level_minutes * 60 * 35
        && (players[consoleplayer].playerstate != PST_DEAD || opt_respawn_after > 0)) { bot_start_new_game(); goto apply; }

    mobj_t *pmo = p->mo;
    if (!pmo) goto apply;
    if (opt_bot_god) p->cheats |= CF_GODMODE;

    if (p->playerstate == PST_DEAD) {
        bot.dead_tics++;
        bot_forget_level();
        // stay dead for opt_respawn_after seconds (the tile shows SIGNAL LOST), then press "use" to respawn
        if (opt_respawn_after > 0 && bot.dead_tics > opt_respawn_after * 35 && (bot.dead_tics % 20) < 2) want[KEY_USE] = 1;
        goto apply;
    }
    bot.dead_tics = 0;

    // trapped in a small area for 90 s (locked door, puzzle...)? -> new random map
    if (bot.area_tics == 0) { bot.minx = bot.maxx = pmo->x; bot.miny = bot.maxy = pmo->y; }
    if (pmo->x < bot.minx) bot.minx = pmo->x; if (pmo->x > bot.maxx) bot.maxx = pmo->x;
    if (pmo->y < bot.miny) bot.miny = pmo->y; if (pmo->y > bot.maxy) bot.maxy = pmo->y;
    if (++bot.area_tics >= 90 * 35) {
        int trapped = (bot.maxx - bot.minx) < 640 * FRACUNIT && (bot.maxy - bot.miny) < 640 * FRACUNIT;
        bot.area_tics = 0;
        if (trapped) { logf_("bot seems trapped - new map"); bot_start_new_game(); goto apply; }
    }

    // --- target selection ---
    if (bot.target && (bot.target->health <= 0 || bot.target->thinker.function.acp1 != (actionf_p1)P_MobjThinker))
        bot.target = NULL;
    if (--bot.target_recheck <= 0) {
        bot.target = bot_find_target(pmo);
        bot.target_recheck = 4 + (rnd() & 3);
    }

    if (bot.target) {
        mobj_t *t = bot.target;
        angle_t want_ang = R_PointToAngle2(pmo->x, pmo->y, t->x, t->y);
        int32_t diff = (int32_t)(want_ang - pmo->angle);
        turn_by_angle(diff, 260);
        int32_t ad = diff < 0 ? -diff : diff;
        fixed_t d = P_AproxDistance(t->x - pmo->x, t->y - pmo->y);
        if (ad < (int32_t)(ANG1 * 7) || bot.fire_hold > 0) { want[KEY_FIRE] = 1; if (ad < (int32_t)(ANG1*7)) bot.fire_hold = 6; }
        if (bot.fire_hold > 0) bot.fire_hold--;
        if (d > 420 * FRACUNIT && probe_open(pmo, pmo->angle, 48)) want[KEY_UPARROW] = 1;
        else if (d < 140 * FRACUNIT) want[KEY_DOWNARROW] = 1;
        // dodge: strafe back and forth
        if (--bot.strafe_tics <= 0) { bot.strafe_tics = rndi(12, 40); bot.strafe_dir = rndi(-1, 1); }
        if (bot.strafe_dir < 0 && probe_open(pmo, pmo->angle + ANG90, 40)) want[KEY_STRAFE_L] = 1;
        if (bot.strafe_dir > 0 && probe_open(pmo, pmo->angle - ANG90, 40)) want[KEY_STRAFE_R] = 1;
        bot.turn_left_tics = 0;
        goto apply;
    }
    bot.fire_hold = 0;

    // --- exploring ---
    if (bot.back_tics > 0) { bot.back_tics--; want[KEY_DOWNARROW] = 1; }
    else want[KEY_UPARROW] = 1;
    if (bot.run) want[KEY_RSHIFT] = 1;

    // stuck detection every 12 tics
    if (++bot.stuck_check >= 12) {
        bot.stuck_check = 0;
        fixed_t moved = P_AproxDistance(pmo->x - bot.lastx, pmo->y - bot.lasty);
        bot.lastx = pmo->x; bot.lasty = pmo->y;
        if (moved < 10 * FRACUNIT) bot.stuck_count++; else bot.stuck_count = 0;
        if (bot.stuck_count >= 2) {
            want[KEY_USE] = 1;                 // maybe it's a door / switch
            if (bot.goal_line) { bot_forget_line(bot.goal_line); bot.goal_line = NULL; bot.goal_tics = 0; }
            bot.stuck_count = 0;
            bot.back_tics = rndi(0, 1) ? rndi(4, 10) : 0;
            int tics = rndi(8, 22);
            bot.turn_left_tics = tics;
            bot.turn_step = (rndi(0, 1) ? 1 : -1) * rndi(90, 160);
        }
    }

    // head for doors / switches we can see
    if (--bot.scan_timer <= 0) {
        bot.scan_timer = 12 + (rnd() & 7);
        if (!bot.goal_line || bot.goal_tics <= 0) bot_scan_specials(pmo, 320);
    }
    if (bot.goal_line && bot.goal_tics > 0 && bot.back_tics <= 0) {
        bot.goal_tics--;
        fixed_t mx = (bot.goal_line->v1->x >> 1) + (bot.goal_line->v2->x >> 1);
        fixed_t my = (bot.goal_line->v1->y >> 1) + (bot.goal_line->v2->y >> 1);
        angle_t ga = R_PointToAngle2(pmo->x, pmo->y, mx, my);
        int32_t diff = (int32_t)(ga - pmo->angle);
        turn_by_angle(diff, 200);
        int dist = P_AproxDistance(mx - pmo->x, my - pmo->y) >> FRACBITS;
        int32_t ad = diff < 0 ? -diff : diff;
        if (ad > (int32_t)(ANG1 * 40)) want[KEY_UPARROW] = 0;     // turn first
        if (dist < 110 && (gametic & 7) == 0) want[KEY_USE] = 1;
        if (dist < 40 || bot.goal_tics == 0) { bot_forget_line(bot.goal_line); bot.goal_line = NULL; bot.goal_tics = 0; }
        bot.turn_left_tics = 0;
        goto exploring_done;
    }
    bot.goal_line = NULL;

    // wall ahead? choose the most open direction
    if (bot.turn_left_tics <= 0 && !probe_open(pmo, pmo->angle, 64)) {
        int best = 0, bestscore = -1;
        for (int i = 1; i <= 8; i++) {
            int sgn = (i & 1) ? 1 : -1;
            int step = (i + 1) / 2;               // 1..4 -> 30..120 degrees
            angle_t a = pmo->angle + (angle_t)(sgn * step * (int)(ANG1 * 30));
            int score = probe_open(pmo, a, 64) + probe_open(pmo, a, 128) + probe_open(pmo, a, 192);
            score = score * 10 + (int)(rnd() % 7);
            if (score > bestscore) { bestscore = score; best = sgn * step * 30; }
        }
        // convert degrees to tics at a fixed mouse step
        int step = 150;                           // mouse units per tic (~8.4 deg)
        int a16 = best * 65536 / 360;             // angle>>16 units
        int tics = (a16 < 0 ? -a16 : a16) / (step * 8) + 1;
        bot.turn_left_tics = tics;
        bot.turn_step = best > 0 ? -step : step;
        if ((rnd() % 4) == 0) want[KEY_USE] = 1;
    }

    // random wandering so the 100 screens all look different
    if (--bot.wander_timer <= 0) {
        bot.wander_timer = rndi(40, 160);
        bot.run = (rnd() % 3) == 0;
        if (bot.turn_left_tics <= 0 && (rnd() % 2)) {
            bot.turn_left_tics = rndi(3, 12);
            bot.turn_step = (rndi(0, 1) ? 1 : -1) * rndi(40, 120);
        }
        if ((rnd() % 4) == 0) { bot.strafe_tics = rndi(8, 25); bot.strafe_dir = rndi(0,1) ? 1 : -1; }
        else bot.strafe_dir = 0;
    }
    if (bot.turn_left_tics > 0) { bot.turn_left_tics--; mouse_dx_acc += bot.turn_step; }
    if (bot.strafe_dir && bot.strafe_tics-- > 0) {
        if (bot.strafe_dir < 0) want[KEY_STRAFE_L] = 1; else want[KEY_STRAFE_R] = 1;
    }
exploring_done:
    // poke "use" now and then: opens doors and presses switches we bump into
    if (--bot.use_timer <= 0) { bot.use_timer = rndi(25, 60); want[KEY_USE] = 1; }

apply:
    {
        static const int botkeys[] = { KEY_UPARROW, KEY_DOWNARROW, KEY_LEFTARROW, KEY_RIGHTARROW,
            KEY_STRAFE_L, KEY_STRAFE_R, KEY_FIRE, KEY_USE, KEY_RSHIFT, KEY_ESCAPE };
        for (unsigned i = 0; i < sizeof botkeys / sizeof botkeys[0]; i++)
            post_key(botkeys[i], want[botkeys[i]]);
    }
}

/* ------------------------------------------------------------------ */
/* JPEG frame cache                                                    */
/* ------------------------------------------------------------------ */
typedef struct { unsigned char *data; size_t len, cap; } buf_t;
static void buf_put(buf_t *b, const void *d, size_t n) {
    if (b->len + n > b->cap) { b->cap = (b->len + n) * 2 + 1024; b->data = realloc(b->data, b->cap); }
    memcpy(b->data + b->len, d, n); b->len += n;
}
static void jpg_cb(void *ctx, void *data, int size) { buf_put((buf_t *)ctx, data, (size_t)size); }

static uint32_t frame_no = 0;
#define NCACHE 4
static struct { int q, s; uint32_t frame; buf_t b; } cache[NCACHE];
static unsigned char rgb[W * H * 3];

static buf_t *get_jpeg(int q, int s) {
    int slot = -1, oldest = 0;
    for (int i = 0; i < NCACHE; i++) {
        if (cache[i].q == q && cache[i].s == s) { slot = i; break; }
        if (cache[i].frame < cache[oldest].frame) oldest = i;
    }
    if (slot >= 0 && cache[slot].frame == frame_no && cache[slot].b.len) return &cache[slot].b;
    if (slot < 0) slot = oldest;
    cache[slot].q = q; cache[slot].s = s; cache[slot].frame = frame_no; cache[slot].b.len = 0;
    int ow = W / s, oh = H / s;
    for (int y = 0; y < oh; y++) for (int x = 0; x < ow; x++) {
        uint32_t px = DG_ScreenBuffer[(y * s) * W + x * s];
        unsigned char *o = &rgb[(y * ow + x) * 3];
        o[0] = (px >> 16) & 255; o[1] = (px >> 8) & 255; o[2] = px & 255;
    }
    stbi_write_jpg_to_func(jpg_cb, &cache[slot].b, ow, oh, 3, rgb, q);
    return &cache[slot].b;
}

/* ------------------------------------------------------------------ */
/* networking                                                          */
/* ------------------------------------------------------------------ */
#define MAXCLIENTS 24
typedef struct {
    int fd;
    int ws;                 // 1 after websocket upgrade
    int close_after_write;
    unsigned char in[16384]; size_t inlen;
    buf_t out; size_t outoff;
    int fps, q, s;
    uint32_t next_frame_ms, next_status_ms;
} client_t;
static client_t clients[MAXCLIENTS];
static int listen_fd = -1;

static void client_close(client_t *c) {
    if (c->fd < 0) return;
    if (c->fd == controller_fd) {
        controller_fd = -1; release_all_keys(); bot.area_tics = 0;
        logf_("human disconnected - bot takes over");
    }
    close(c->fd); c->fd = -1; c->ws = 0; c->inlen = 0; c->out.len = 0; c->outoff = 0;
}

static void client_flush(client_t *c) {
    while (c->outoff < c->out.len) {
        ssize_t n = send(c->fd, c->out.data + c->outoff, c->out.len - c->outoff, MSG_NOSIGNAL | MSG_DONTWAIT);
        if (n > 0) { c->outoff += (size_t)n; continue; }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        client_close(c); return;
    }
    c->out.len = 0; c->outoff = 0;
    if (c->close_after_write) client_close(c);
}
static size_t client_pending(client_t *c) { return c->out.len - c->outoff; }

static void ws_send(client_t *c, int opcode, const void *data, size_t n) {
    unsigned char hdr[10]; size_t hl;
    hdr[0] = 0x80 | (opcode & 15);
    if (n < 126) { hdr[1] = (unsigned char)n; hl = 2; }
    else if (n < 65536) { hdr[1] = 126; hdr[2] = (n >> 8) & 255; hdr[3] = n & 255; hl = 4; }
    else { hdr[1] = 127; for (int i = 0; i < 8; i++) hdr[2 + i] = (unsigned char)((uint64_t)n >> (56 - 8 * i)); hl = 10; }
    buf_put(&c->out, hdr, hl); buf_put(&c->out, data, n);
    client_flush(c);
}

static void b64(const unsigned char *in, int n, char *out) {
    static const char t[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    int j = 0;
    for (int i = 0; i < n; i += 3) {
        uint32_t v = in[i] << 16 | (i + 1 < n ? in[i + 1] << 8 : 0) | (i + 2 < n ? in[i + 2] : 0);
        out[j++] = t[(v >> 18) & 63]; out[j++] = t[(v >> 12) & 63];
        out[j++] = i + 1 < n ? t[(v >> 6) & 63] : '=';
        out[j++] = i + 2 < n ? t[v & 63] : '=';
    }
    out[j] = 0;
}

static const char *mapname(char *buf) {
    if (gamestate != GS_LEVEL) { strcpy(buf, gamestate == GS_INTERMISSION ? "INTERMISSION" : gamestate == GS_FINALE ? "FINALE" : "TITLE"); return buf; }
    if (gamemode == commercial) sprintf(buf, "MAP%02d", gamemap); else sprintf(buf, "E%dM%d", gameepisode, gamemap);
    return buf;
}

static int round_secs(void) { return round_start_ms ? (int)((now_ms() - round_start_ms) / 1000) : 0; }
// Called from P_DamageMobj for the player: Last-Bot-Standing pressure and the "picked winner" floor.
int DW_PlayerDamage(int damage, int health) {
    if (round_pressure) {
        int t = round_secs() - round_pressure_after;
        if (t > 0) damage = damage + damage * t / 120;          // +50% damage per minute after the pressure starts
    }
    if (round_protect && damage > 0) {
        int floor_hp = 18 + (int)(rand() % 9);                   // can be hurt, never killed
        if (health - damage < floor_hp) damage = health > floor_hp ? health - floor_hp : 0;
    }
    return damage;
}
static int is_dead_now(void) { return gamestate == GS_LEVEL && players[consoleplayer].mo && players[consoleplayer].playerstate == PST_DEAD; }
static int respawn_in(void) {
    if (!is_dead_now() || controller_fd >= 0 || opt_respawn_after <= 0) return -1;
    int left = opt_respawn_after - bot.dead_tics / 35; return left < 0 ? 0 : left;
}
static int status_json(char *out, size_t n, int for_fd) {
    player_t *p = &players[consoleplayer];
    char mb[24];
    const char *ctrl = controller_fd < 0 ? "bot" : (controller_fd == for_fd ? "you" : "human");
    int viewers = 0; for (int i = 0; i < MAXCLIENTS; i++) if (clients[i].fd >= 0 && clients[i].ws) viewers++;
    return snprintf(out, n,
        "{\"t\":\"status\",\"id\":%d,\"ctrl\":\"%s\",\"map\":\"%s\",\"health\":%d,\"armor\":%d,\"kills\":%d,"
        "\"dead\":%d,\"respawn\":%d,\"deaths\":%d,\"respawn_in\":%d,\"viewers\":%d,\"uptime\":%u,\"tic\":%d,\"x\":%d,\"y\":%d,\"angle\":%d}",
        opt_id, ctrl, mapname(mb), p->mo ? p->health : 0, p->armorpoints, p->killcount,
        is_dead_now(), opt_respawn_after, deaths, respawn_in(), viewers, (now_ms() - start_ms) / 1000, gametic,
        p->mo ? p->mo->x >> FRACBITS : 0, p->mo ? p->mo->y >> FRACBITS : 0, p->mo ? (int)((p->mo->angle >> 16) * 360 / 65536) : 0);
}

static void http_reply(client_t *c, const char *status, const char *ctype, const void *body, size_t n) {
    char h[512];
    int hl = snprintf(h, sizeof h, "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
        "Access-Control-Allow-Origin: *\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", status, ctype, n);
    buf_put(&c->out, h, (size_t)hl); if (n) buf_put(&c->out, body, n);
    c->close_after_write = 1; client_flush(c);
}

static const char test_page[] =
"<!doctype html><title>doomwall</title><body style='background:#000;color:#0f0;font:14px monospace'>"
"<p>doomwall container is running. Click the picture, press T to take control, R to release.</p>"
"<img id=v style='width:640px;height:480px;image-rendering:pixelated;border:1px solid #0f0'>"
"<pre id=s></pre><script>"
"const K={ArrowUp:173,ArrowDown:175,ArrowLeft:172,ArrowRight:174,ControlLeft:163,ControlRight:163,Space:162,"
"ShiftLeft:182,ShiftRight:182,AltLeft:184,KeyA:160,KeyD:161,KeyW:173,KeyS:175,Enter:13,KeyY:121,KeyN:110,"
"Digit1:49,Digit2:50,Digit3:51,Digit4:52,Digit5:53,Digit6:54,Digit7:55,Tab:9};"
"let ws=new WebSocket('ws://'+location.host+'/ws');ws.binaryType='blob';"
"ws.onopen=()=>ws.send('fps 20');ws.onmessage=e=>{if(typeof e.data=='string'){s.textContent=e.data;return;}"
"const u=URL.createObjectURL(e.data);v.onload=()=>URL.revokeObjectURL(u);v.src=u;};"
"onkeydown=e=>{if(e.code=='KeyT'){ws.send('take');return}if(e.code=='KeyR'){ws.send('release');return}"
"if(K[e.code]){ws.send('kd '+K[e.code]);e.preventDefault()}};"
"onkeyup=e=>{if(K[e.code]){ws.send('ku '+K[e.code]);e.preventDefault()}};"
"</script>";

static void handle_text_cmd(client_t *c, char *s) {
    int a = 0, b = 0;
    if (!strncmp(s, "fps ", 4)) { a = atoi(s + 4); if (a < 1) a = 1; if (a > 35) a = 35; c->fps = a; }
    else if (!strncmp(s, "q ", 2)) { a = atoi(s + 2); if (a < 10) a = 10; if (a > 95) a = 95; c->q = a; }
    else if (!strncmp(s, "s ", 2)) { a = atoi(s + 2); c->s = (a == 2) ? 2 : 1; }
    else if (opt_debug && !strcmp(s, "die")) {
        if (players[consoleplayer].mo && gamestate == GS_LEVEL) { players[consoleplayer].cheats &= ~CF_GODMODE; P_DamageMobj(players[consoleplayer].mo, NULL, NULL, 10000); }
    }
    else if (!strcmp(s, "take")) {
        if (controller_fd != c->fd) {
            release_all_keys();
            controller_fd = c->fd; controller_last_input = now_ms();
            if (opt_bot_god) players[consoleplayer].cheats &= ~CF_GODMODE;
            logf_("human took control");
        }
        c->next_status_ms = 0;
    }
    else if (!strcmp(s, "release")) {
        if (controller_fd == c->fd) { controller_fd = -1; release_all_keys(); bot.area_tics = 0; logf_("human released - bot takes over"); }
        c->next_status_ms = 0;
    }
    else if (c->fd == controller_fd && (s[0] == 'k') && (s[1] == 'd' || s[1] == 'u') && s[2] == ' ') {
        a = atoi(s + 3);
        if (a == KEY_F10 || a == KEY_F7 || a == KEY_F2 || a == KEY_F3) return; // no quit / save / load from the web
        post_key(a, s[1] == 'd'); controller_last_input = now_ms();
    }
    else if (c->fd == controller_fd && s[0] == 'm' && s[1] == ' ') {
        if (sscanf(s + 2, "%d %d", &a, &b) >= 1) {
            if (a > 400) a = 400; if (a < -400) a = -400;
            mouse_dx_acc += a; mouse_buttons = b & 7; controller_last_input = now_ms();
        }
    }
}

static void handle_ws_data(client_t *c) {
    for (;;) {
        if (c->inlen < 2) return;
        unsigned char *p = c->in;
        int op = p[0] & 15, masked = p[1] & 0x80;
        uint64_t len = p[1] & 127; size_t pos = 2;
        if (len == 126) { if (c->inlen < 4) return; len = (p[2] << 8) | p[3]; pos = 4; }
        else if (len == 127) { client_close(c); return; }
        if (masked) pos += 4;
        if (len > sizeof c->in - 16) { client_close(c); return; }
        if (c->inlen < pos + len) return;
        unsigned char *payload = p + pos;
        if (masked) { unsigned char *mk = p + pos - 4; for (uint64_t i = 0; i < len; i++) payload[i] ^= mk[i & 3]; }
        if (op == 8) { ws_send(c, 8, NULL, 0); c->close_after_write = 1; client_flush(c); return; }
        if (op == 9) ws_send(c, 10, payload, len);
        if (op == 1) {
            char tmp[256]; size_t n = len < 255 ? len : 255;
            memcpy(tmp, payload, n); tmp[n] = 0;
            // allow several commands separated by newlines
            char *save = NULL; for (char *t = strtok_r(tmp, "\n", &save); t; t = strtok_r(NULL, "\n", &save)) handle_text_cmd(c, t);
        }
        if (c->fd < 0) return;
        size_t used = pos + len;
        memmove(c->in, c->in + used, c->inlen - used); c->inlen -= used;
    }
}

static void handle_http(client_t *c) {
    c->in[c->inlen < sizeof c->in ? c->inlen : sizeof c->in - 1] = 0;
    char *end = strstr((char *)c->in, "\r\n\r\n");
    if (!end) { if (c->inlen >= sizeof c->in - 1) client_close(c); return; }
    char method[8] = {0}, path[256] = {0};
    sscanf((char *)c->in, "%7s %255s", method, path);
    char *q = strchr(path, '?'); if (q) *q = 0;
    if (!strcmp(path, "/ws")) {
        char *k = strcasestr((char *)c->in, "Sec-WebSocket-Key:");
        if (!k) { http_reply(c, "400 Bad Request", "text/plain", "no key", 6); return; }
        k += 18; while (*k == ' ') k++;
        char key[128]; int i = 0; while (k[i] && k[i] != '\r' && i < 100) { key[i] = k[i]; i++; } key[i] = 0;
        strcat(key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        sha1_context_t ctx; sha1_digest_t dig;
        SHA1_Init(&ctx); SHA1_Update(&ctx, (byte *)key, strlen(key)); SHA1_Final(dig, &ctx);
        char acc[64]; b64(dig, 20, acc);
        char h[256];
        int hl = snprintf(h, sizeof h, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Accept: %s\r\n\r\n", acc);
        size_t used = (size_t)(end + 4 - (char *)c->in);
        memmove(c->in, c->in + used, c->inlen - used); c->inlen -= used;
        buf_put(&c->out, h, (size_t)hl); client_flush(c);
        if (c->fd < 0) return;
        c->ws = 1; c->fps = 5; c->q = 45; c->s = 1; c->next_frame_ms = 0; c->next_status_ms = 0;
        int one = 1; setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        handle_ws_data(c);
        return;
    }
    if (!strcmp(path, "/frame.jpg")) { buf_t *b = get_jpeg(80, 1); http_reply(c, "200 OK", "image/jpeg", b->data, b->len); return; }
    if (!strcmp(path, "/newround")) {
        // /newround                       -> fresh game, endless mode (respawn as started)
        // /newround?respawn=0&pressure=1&pa=240&sa=480&protect=0  -> Last Bot Standing round
        char qs[256] = {0}; sscanf((char *)c->in, "%*7s %255s", qs);
        char *a = strchr(qs, '?'); int v;
        pend_respawn = -1; pend_pressure = 0; pend_pa = 240; pend_sa = 480; pend_protect = 0;
        if (a) {
            char *x;
            if ((x = strstr(a, "respawn=")) && sscanf(x + 8, "%d", &v) == 1) pend_respawn = v < 0 ? 0 : v;
            if ((x = strstr(a, "pressure=")) && sscanf(x + 9, "%d", &v) == 1) pend_pressure = v != 0;
            if ((x = strstr(a, "pa=")) && sscanf(x + 3, "%d", &v) == 1) pend_pa = v;
            if ((x = strstr(a, "sa=")) && sscanf(x + 3, "%d", &v) == 1) pend_sa = v;
            if ((x = strstr(a, "protect=")) && sscanf(x + 8, "%d", &v) == 1) pend_protect = v != 0;
        }
        newround_pending = 1; http_reply(c, "200 OK", "text/plain", "ok", 2); return;
    }
    if (!strcmp(path, "/eliminate")) { eliminate_pending = 1; http_reply(c, "200 OK", "text/plain", "ok", 2); return; }
    if (!strcmp(path, "/protect")) { round_protect = 1; http_reply(c, "200 OK", "text/plain", "ok", 2); return; }
    if (!strcmp(path, "/status")) { char js[512]; int n = status_json(js, sizeof js, -2); http_reply(c, "200 OK", "application/json", js, (size_t)n); return; }
    if (!strcmp(path, "/")) { http_reply(c, "200 OK", "text/html", test_page, sizeof test_page - 1); return; }
    http_reply(c, "404 Not Found", "text/plain", "not found", 9);
}

static void net_init(void) {
    for (int i = 0; i < MAXCLIENTS; i++) clients[i].fd = -1;
    listen_fd = socket(AF_INET6, SOCK_STREAM, 0);
    int fam6 = listen_fd >= 0;
    if (!fam6) listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1, zero = 0;
    setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    int rc;
    if (fam6) {
        setsockopt(listen_fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
        struct sockaddr_in6 a; memset(&a, 0, sizeof a); a.sin6_family = AF_INET6; a.sin6_port = htons(opt_port); a.sin6_addr = in6addr_any;
        rc = bind(listen_fd, (struct sockaddr *)&a, sizeof a);
    } else {
        struct sockaddr_in a; memset(&a, 0, sizeof a); a.sin_family = AF_INET; a.sin_port = htons(opt_port); a.sin_addr.s_addr = INADDR_ANY;
        rc = bind(listen_fd, (struct sockaddr *)&a, sizeof a);
    }
    if (rc < 0 || listen(listen_fd, 32) < 0) { perror("doomwall: bind/listen"); exit(1); }
    fcntl(listen_fd, F_SETFL, O_NONBLOCK);
    logf_("listening on port %d", opt_port);
}

static void send_due(void) {
    uint32_t t = now_ms();
    int dirty_pass = status_dirty;
    for (int i = 0; i < MAXCLIENTS; i++) {
        client_t *c = &clients[i];
        if (c->fd < 0 || !c->ws) continue;
        if (status_dirty == 1) c->next_status_ms = 0;
        if ((int32_t)(t - c->next_status_ms) >= 0) {
            char js[512]; int n = status_json(js, sizeof js, c->fd);
            ws_send(c, 1, js, (size_t)n);
            c->next_status_ms = t + 1000;
            if (c->fd < 0) continue;
        }
        // a dead bot has "lost signal": the dashboard shows static, so don't waste CPU/network on frames
        int silent = is_dead_now() && controller_fd < 0;
        if (!silent && (int32_t)(t - c->next_frame_ms) >= 0 && client_pending(c) < 4096) {
            int fps = c->fps; if (c->fd == controller_fd && fps < 30) fps = 30;
            buf_t *b = get_jpeg(c->fd == controller_fd ? (c->q > 70 ? c->q : 70) : c->q, c->fd == controller_fd ? 1 : c->s);
            ws_send(c, 2, b->data, b->len);
            c->next_frame_ms = t + 1000 / fps;
        }
    }
    if (dirty_pass) status_dirty = 0;
}

static void net_poll(int timeout_ms) {
    struct pollfd pf[MAXCLIENTS + 1]; int map[MAXCLIENTS + 1]; int n = 0;
    pf[n].fd = listen_fd; pf[n].events = POLLIN; map[n++] = -1;
    for (int i = 0; i < MAXCLIENTS; i++) if (clients[i].fd >= 0) {
        pf[n].fd = clients[i].fd; pf[n].events = POLLIN | (client_pending(&clients[i]) ? POLLOUT : 0); map[n++] = i;
    }
    int r = poll(pf, n, timeout_ms);
    if (r > 0) {
        for (int j = 0; j < n; j++) {
            if (!pf[j].revents) continue;
            if (map[j] < 0) {
                for (;;) {
                    int fd = accept(listen_fd, NULL, NULL);
                    if (fd < 0) break;
                    fcntl(fd, F_SETFL, O_NONBLOCK);
                    int slot = -1; for (int i = 0; i < MAXCLIENTS; i++) if (clients[i].fd < 0) { slot = i; break; }
                    if (slot < 0) { close(fd); continue; }
                    client_t *c = &clients[slot];
                    c->fd = fd; c->ws = 0; c->inlen = 0; c->out.len = 0; c->outoff = 0; c->close_after_write = 0;
                }
                continue;
            }
            client_t *c = &clients[map[j]];
            if (c->fd < 0) continue;
            if (pf[j].revents & POLLOUT) client_flush(c);
            if (c->fd < 0) continue;
            if (pf[j].revents & (POLLIN | POLLHUP | POLLERR)) {
                ssize_t got = recv(c->fd, c->in + c->inlen, sizeof c->in - 1 - c->inlen, 0);
                if (got <= 0) { if (got < 0 && errno == EAGAIN) continue; client_close(c); continue; }
                c->inlen += (size_t)got;
                if (c->ws) handle_ws_data(c); else handle_http(c);
            }
        }
    }
    send_due();
}

/* ------------------------------------------------------------------ */
/* doomgeneric platform hooks                                          */
/* ------------------------------------------------------------------ */
void DG_Init(void) { start_ms = now_ms(); net_init(); }
void DG_DrawFrame(void) { frame_no++; }
void DG_SleepMs(uint32_t ms) { net_poll((int)ms); }
uint32_t DG_GetTicksMs(void) { return now_ms() - start_ms; }
void DG_SetWindowTitle(const char *title) { (void)title; }

// Called by I_StartTic once per built tic: run the bot / flush human mouse, then report "no keys"
// (we post events straight to the engine, so nothing is lost or limited to one key-up per tic).
int DG_GetKey(int *pressed, unsigned char *key) {
    static int last_tic_call = -1;
    (void)pressed; (void)key;
    if (last_tic_call != gametic) {
        last_tic_call = gametic;
        if (controller_fd >= 0 && (now_ms() - controller_last_input) > HUMAN_IDLE_TIMEOUT_MS) {
            logf_("human idle too long - bot takes over");
            controller_fd = -1; release_all_keys();
        }
        {   // count deaths, and tell viewers right away when the state flips
            int d = is_dead_now();
            if (d && !was_dead) { deaths++; logf_("player died (death #%d)", deaths); }
            if (d != was_dead) { was_dead = d; status_dirty = 1; }
        }
        if (newround_pending) {
            newround_pending = 0;
            opt_respawn_after = pend_respawn >= 0 ? pend_respawn : opt_respawn_default;
            round_pressure = pend_pressure; round_pressure_after = pend_pa; round_sudden_after = pend_sa;
            round_protect = pend_protect; round_start_ms = now_ms(); deaths = 0;
            release_all_keys(); bot_start_new_game();
            logf_("NEW ROUND respawn %d pressure %d after %d/%d", opt_respawn_after, round_pressure, round_pressure_after, round_sudden_after);
        }
        if (eliminate_pending) {   // the dashboard says this bot is out of the round (e.g. it came back after a crash)
            eliminate_pending = 0; opt_respawn_after = 0; round_protect = 0;
            if (gamestate == GS_LEVEL && players[consoleplayer].mo && players[consoleplayer].playerstate != PST_DEAD)
                P_DamageMobj(players[consoleplayer].mo, NULL, NULL, 10000);
        }
        // sudden death: after round_sudden_after seconds everybody alive slowly loses health (more and more)
        if (round_pressure && !round_protect && gamestate == GS_LEVEL && (gametic % 35) == 0 && players[consoleplayer].mo
            && players[consoleplayer].playerstate != PST_DEAD) {
            int t = round_secs() - round_sudden_after;
            if (t >= 0) P_DamageMobj(players[consoleplayer].mo, NULL, NULL, 1 + t / 20);
        }
        if (round_protect && gamestate == GS_LEVEL && (gametic % 105) == 0 && players[consoleplayer].mo
            && players[consoleplayer].playerstate != PST_DEAD && players[consoleplayer].health < 35) {
            players[consoleplayer].health++; players[consoleplayer].mo->health++;    // picked winner slowly recovers a bit
        }
        if (controller_fd < 0) bot_tick();
        flush_mouse();
    }
    return 0;
}

#include <ucontext.h>
// On a crash, log where it happened (instruction + caller) so it can be fixed; the
// service supervisor restarts the game 2 seconds later.
static void crash_handler(int sig, siginfo_t *si, void *ctx) {
    char b[256]; ucontext_t *uc = (ucontext_t *)ctx;
    unsigned long ip = 0, sp = 0, ret = 0;
#if defined(__x86_64__)
    ip = uc->uc_mcontext.gregs[REG_RIP]; sp = uc->uc_mcontext.gregs[REG_RSP];
    if (sp) ret = *(unsigned long *)sp;
#endif
    int n = snprintf(b, sizeof b, "[doomwall %d] CRASH signal %d addr %p ip 0x%lx ret 0x%lx map E%dM%d gamestate %d\n",
                     opt_id, sig, si->si_addr, ip, ret, gameepisode, gamemap, (int)gamestate);
    if (write(2, b, n) < 0) {}
    signal(sig, SIG_DFL); raise(sig);
}

int main(int argc, char **argv) {
    char *dargv[64]; int dargc = 0;
    dargv[dargc++] = argv[0];
    const char *iwad = NULL;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--port") && i + 1 < argc) opt_port = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--id") && i + 1 < argc) opt_id = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--skill") && i + 1 < argc) { opt_skill = atoi(argv[++i]) - 1; if (opt_skill < 0) opt_skill = 0; if (opt_skill > 4) opt_skill = 4; }
        else if (!strcmp(argv[i], "--first-map")) opt_random_map = 0;
        else if (!strcmp(argv[i], "--bot-god")) opt_bot_god = 1;
        else if (!strcmp(argv[i], "--respawn-after") && i + 1 < argc) { opt_respawn_after = atoi(argv[++i]); if (opt_respawn_after < 0) opt_respawn_after = 0; opt_respawn_default = opt_respawn_after; }
        else if (!strcmp(argv[i], "--debug")) opt_debug = 1;
        else if (!strcmp(argv[i], "--map") && i + 2 < argc) { opt_start_ep = atoi(argv[++i]); opt_start_map = atoi(argv[++i]); }
        else if (!strcmp(argv[i], "--level-minutes") && i + 1 < argc) opt_level_minutes = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--quiet")) opt_quiet = 1;
        else if (!strcmp(argv[i], "--iwad") && i + 1 < argc) iwad = argv[++i];
        else if (!strcmp(argv[i], "--help")) {
            printf("usage: doomwall [--port 8666] [--id N] [--iwad file.wad] [--skill 1-5] [--first-map]\n"
                   "                [--bot-god] [--respawn-after 12] [--level-minutes 10] [--quiet] [extra doom args]\n");
            return 0;
        }
        else if (dargc < 60) dargv[dargc++] = argv[i];
    }
    if (iwad && dargc < 60) { dargv[dargc++] = "-iwad"; dargv[dargc++] = (char *)iwad; }
    if (dargc < 60) { dargv[dargc++] = "-nosound"; }
    int has_mb = 0; for (int i = 1; i < dargc; i++) if (!strcmp(dargv[i], "-mb")) has_mb = 1;
    if (!has_mb && dargc < 60) { dargv[dargc++] = "-mb"; dargv[dargc++] = "12"; } // zone memory; only used pages count
    dargv[dargc] = NULL;
    signal(SIGPIPE, SIG_IGN);
    { struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_sigaction = crash_handler; sa.sa_flags = SA_SIGINFO;
      sigaction(SIGSEGV, &sa, NULL); sigaction(SIGBUS, &sa, NULL); sigaction(SIGFPE, &sa, NULL); }
    rng_state = 0x9E3779B9u ^ (uint32_t)(opt_id * 2654435761u) ^ (uint32_t)time(NULL) ^ (uint32_t)getpid();
    if (!rng_state) rng_state = 1;
    for (int i = 0; i < 10; i++) rnd();

    doomgeneric_Create(dargc, dargv);
    for (;;) doomgeneric_Tick();
    return 0;
}
