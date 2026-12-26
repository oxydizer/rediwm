/* Standalone synthetic contact replay; no devices, compositor or real clock. */
#include <touchpadphysics.h>
#include <touchpadphysics-evdev.h>
#include <assert.h>
#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#define MS UINT64_C(1000000)
#define BASE (1000 * MS)
struct probe {
    tpp_engine_t *engine;
    tpp_evdev_decoder_t *decoder;
    uint64_t period, next_tick, now;
    uint64_t first_pointer, first_scroll, first_momentum;
    unsigned pointers, scrolls, coasts, stops, cancelled, buttons, ticks;
    unsigned active;
};

static void observe(struct probe *p, const tpp_event_batch_t *batch, uint64_t now) {
    assert(!batch->overflow);
    assert(batch->need_vsync_tick == tpp_need_vsync_tick(p->engine));
    for (uint32_t i = 0; i < batch->count; ++i) {
        const tpp_event_t *e = &batch->events[i];
        switch (e->type) {
        case TPP_EVENT_POINTER_MOTION:
            assert(isfinite(e->data.pointer_motion.dx) && isfinite(e->data.pointer_motion.dy));
            if (!p->first_pointer) p->first_pointer = now;
            ++p->pointers;
            break;
        case TPP_EVENT_SCROLL:
            assert(isfinite(e->data.scroll.dx) && isfinite(e->data.scroll.dy));
            if (e->data.scroll.scroll_phase == TPP_PHASE_BEGAN ||
                e->data.scroll.scroll_phase == TPP_PHASE_CHANGED) {
                if (!p->first_scroll) p->first_scroll = now;
                ++p->scrolls;
            }
            if (e->data.scroll.momentum_phase == TPP_PHASE_BEGAN ||
                e->data.scroll.momentum_phase == TPP_PHASE_CHANGED) {
                if (!p->first_momentum) p->first_momentum = now;
                ++p->coasts;
            }
            break;
        case TPP_EVENT_SCROLL_STOP:
            assert(e->data.scroll_stop.horizontal || e->data.scroll_stop.vertical);
            ++p->stops;
            if (e->data.scroll_stop.reason == TPP_SCROLL_STOP_CANCELLED) ++p->cancelled;
            break;
        case TPP_EVENT_BUTTON: ++p->buttons; break;
        default: break;
        }
    }
}

static struct probe open_probe(unsigned hz, unsigned phase_us, bool momentum) {
    tpp_evdev_caps_t caps = {
        .x_max = 10000, .y_max = 6000, .x_res = 100, .y_res = 100,
        .num_slots = 5, .is_buttonpad = true,
    };
    tpp_device_info_t device;
    tpp_evdev_caps_to_device_info(&caps, &device);
    tpp_config_t config;
    tpp_config_default(&config);
    config.tap_to_click = false;
    config.tap_drag = false;
    config.momentum_enabled = momentum;
    struct probe p = {
        .engine = tpp_engine_create(&device, &config),
        .decoder = tpp_evdev_decoder_create(&caps, &device),
        .period = UINT64_C(1000000000) / hz,
        .next_tick = BASE + 1000 * (uint64_t)phase_us,
        .now = BASE,
    };
    assert(p.engine && p.decoder);
    assert(!tpp_need_vsync_tick(p.engine));
    return p;
}

static void close_probe(struct probe *p) {
    tpp_engine_destroy(p->engine);
    tpp_evdev_decoder_destroy(p->decoder);
}

/* Only run ticks requested by upstream. Calls occur at virtual VBlank, not
 * after a sleep. The event observation time is the call time, never a
 * resampled sensor timestamp. */
static void advance(struct probe *p, uint64_t time, bool inclusive) {
    assert(time >= p->now);
    while (p->next_tick < time || (inclusive && p->next_tick == time)) {
        if (tpp_need_vsync_tick(p->engine)) {
            tpp_event_batch_t batch;
            tpp_tick_vsync(p->engine, p->next_tick, p->next_tick, &batch);
            ++p->ticks;
            observe(p, &batch, p->next_tick);
        }
        p->next_tick += p->period;
    }
    p->now = time;
}

static void raw(struct probe *p, uint16_t type, uint16_t code, int32_t value, uint64_t time) {
    assert(!tpp_evdev_decoder_feed(p->decoder, type, code, value, time, NULL));
}

/* Type-B slots, centroids in the center of a 100x60 mm pad. Input tuples go
 * through the public decoder instead of bypassing its tracking state. */
static void report(struct probe *p, uint64_t time, unsigned fingers, int dx, int dy) {
    advance(p, time, false);
    for (unsigned s = 0; s < (p->active > fingers ? p->active : fingers); ++s) {
        raw(p, TPP_EV_ABS, TPP_ABS_MT_SLOT, (int)s, time);
        if (s >= fingers) {
            raw(p, TPP_EV_ABS, TPP_ABS_MT_TRACKING_ID, -1, time);
            continue;
        }
        if (s >= p->active)
            raw(p, TPP_EV_ABS, TPP_ABS_MT_TRACKING_ID, 100 + (int)s, time);
        raw(p, TPP_EV_ABS, TPP_ABS_MT_POSITION_X, 3600 + 2000 * (int)s + dx, time);
        raw(p, TPP_EV_ABS, TPP_ABS_MT_POSITION_Y, 2200 + dy, time);
    }
    p->active = fingers;
    tpp_evdev_frame_t frame;
    assert(tpp_evdev_decoder_feed(p->decoder, TPP_EV_SYN, TPP_SYN_REPORT, 0, time, &frame));
    assert(frame.ev_time_ns == time && frame.n_contacts == (int)fingers &&
           !frame.syn_dropped && frame.n_buttons == 0);
    tpp_push_contacts(p->engine, frame.ev_time_ns, frame.ev_time_ns, frame.contacts, frame.n_contacts);
    advance(p, time, true);
}

static void stroke(struct probe *p, unsigned fingers, uint64_t start, unsigned samples) {
    for (unsigned n = 0; n < samples; ++n)
        report(p, start + n * 8 * MS, fingers, fingers == 1 ? (int)n * 120 : 0,
               fingers == 2 ? (int)n * 130 : 0);
    report(p, start + samples * 8 * MS, 0, 0, 0);
}

static void settle(struct probe *p, uint64_t until) {
    advance(p, until, true);
    assert(!tpp_need_vsync_tick(p->engine));
    unsigned ticks = p->ticks;
    advance(p, until + 1000 * MS, true);
    assert(p->ticks == ticks);
}

static void latency(unsigned hz, unsigned phase) {
    struct probe p = open_probe(hz, phase, false);
    stroke(&p, 1, BASE, 16);
    settle(&p, BASE + 500 * MS);
    assert(p.first_pointer >= BASE + 8 * MS && !p.first_scroll && !p.first_momentum);
    printf("pointer\t%u\t%u\t%.3f\t%.3f\t%u\n", hz, phase,
           (p.first_pointer - BASE) / (double)MS,
           (p.first_pointer - BASE - 8 * MS) / (double)MS, p.ticks);
    close_probe(&p);

    p = open_probe(hz, phase, true);
    stroke(&p, 2, BASE, 16);
    settle(&p, BASE + 10000 * MS);
    assert(p.first_scroll >= BASE + 8 * MS && !p.first_pointer &&
           p.first_momentum >= BASE + 16 * 8 * MS && p.stops);
    printf("scroll\t%u\t%u\t%.3f\t%.3f\t%u\n", hz, phase,
           (p.first_scroll - BASE) / (double)MS,
           (p.first_scroll - BASE - 8 * MS) / (double)MS, p.ticks);
    printf("momentum\t%u\t%u\t%.3f\t%.3f\t%u\n", hz, phase,
           (p.first_momentum - BASE) / (double)MS,
           (p.first_momentum - BASE - 16 * 8 * MS) / (double)MS, p.ticks);
    close_probe(&p);
}

static void contracts(void) {
    struct probe p = open_probe(60, 0, true);
    tpp_notify_typing_activity(p.engine, BASE);
    stroke(&p, 1, BASE + 20 * MS, 16);
    advance(&p, BASE + 299 * MS, true);
    assert(!p.pointers && !p.buttons && !tpp_need_vsync_tick(p.engine));
    stroke(&p, 1, BASE + 301 * MS, 16);
    settle(&p, BASE + 800 * MS);
    assert(p.pointers && p.first_pointer >= BASE + 301 * MS);
    printf("typing\t60\t0\t%.3f\t%.3f\t%u\n",
           (p.first_pointer - BASE - 301 * MS) / (double)MS,
           (p.first_pointer - BASE - 309 * MS) / (double)MS, p.ticks);
    close_probe(&p);

    for (unsigned k = 0; k < 5; ++k) {
        p = open_probe(60, 0, true);
        stroke(&p, 2, BASE, 16);
        advance(&p, BASE + 200 * MS, true);
        assert(p.coasts && tpp_need_vsync_tick(p.engine));
        tpp_event_batch_t batch;
        if (k == 0) tpp_notify_focus_changed(p.engine, &batch);
        else if (k == 4) tpp_engine_reset(p.engine, &batch);
        else tpp_set_modifiers(p.engine, 1U << (k - 1), &batch);
        unsigned coasts = p.coasts;
        observe(&p, &batch, p.now);
        assert(p.cancelled == 1 && !tpp_need_vsync_tick(p.engine));
        settle(&p, BASE + 500 * MS);
        assert(p.coasts == coasts);
        close_probe(&p);
    }

    /* No compositor/client kinetic model runs in this experiment. Turning
     * off upstream momentum must yield active scroll plus an axis stop only. */
    p = open_probe(60, 0, false);
    stroke(&p, 2, BASE, 16);
    settle(&p, BASE + 1000 * MS);
    assert(p.scrolls && !p.coasts && p.stops);
    close_probe(&p);

    /* A stationary held contact still requests ticks in this upstream
     * revision; record this fact, then prove the no-contact path sleeps. */
    p = open_probe(60, 0, false);
    report(&p, BASE, 1, 0, 0);
    advance(&p, BASE + 500 * MS, true);
    assert(!p.pointers && tpp_need_vsync_tick(p.engine));
    unsigned held_ticks = p.ticks;
    report(&p, BASE + 510 * MS, 0, 0, 0);
    settle(&p, BASE + 1000 * MS);
    printf("stationary-held-ticks=%u idle-no-contact-ticks=0\n", held_ticks);
    close_probe(&p);
    puts("contracts-PASS typing, focus, Ctrl/Alt/Super, reset, no-momentum, idle");
}

int main(void) {
    puts("kind\thz\tphase_us\tfrom_touchdown_or_typing_ms\tfrom_first_motion_or_lift_ms\tticks");
    const unsigned rates[] = {60, 120, 165, 240};
    for (unsigned i = 0; i < sizeof rates / sizeof rates[0]; ++i)
        for (unsigned phase = 0; phase < 1000000 / rates[i]; phase += 500)
            latency(rates[i], phase);
    contracts();
    return 0;
}
