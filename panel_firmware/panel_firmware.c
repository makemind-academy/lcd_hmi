/*
 * panel_firmware.c — simulated STM32 panel firmware.
 *
 * This stands in for the C firmware that would run on a real Cortex-M panel
 * board. It owns the "peripherals" (a temperature loop, a PWM backlight, an
 * LED pin) and exposes each capability as a named tool, exactly as the article
 * describes: the real-time work stays in C, and only named tools cross the
 * boundary.
 *
 * Transport: line-delimited JSON over stdio, standing in for the UART / USB-CDC
 * message layer between the board and the renderer. One request line in, one
 * response line out.
 *
 *   in : {"id":1,"tool":"device.get_temp","args":{}}
 *   out: {"id":1,"ok":true,"result":{"celsius":24.6}}
 *
 * Tools exposed (the panel's capability surface):
 *   device.get_temp      -> { celsius }          read the simulated sensor
 *   device.set_target    args { celsius }         set the heater target
 *   device.get_target    -> { celsius }
 *   panel.set_backlight  args { level: 0..100 }   PWM duty
 *   panel.get_backlight  -> { level }
 *
 * Build:  cc -O2 -o panel_firmware panel_firmware.c -lm
 *
 * Everything below is plain C with no external dependencies, so it compiles the
 * same way a freestanding firmware unit would — the simulation is the artifact.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>

/* ---- simulated peripheral state (what would live in the chip's RAM) ---- */
static double g_temp = 22.0;       /* current sensor reading, deg C        */
static double g_target = 22.0;     /* heater setpoint, deg C               */
static int    g_backlight = 70;    /* PWM duty, 0..100                     */
static double g_last_tick = 0.0;   /* wall clock of last thermal update    */

/* Monotonic-ish seconds; good enough to evolve the thermal model. */
static double now_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/*
 * Advance the first-order thermal model up to the present.
 *
 * A real board's temperature does not jump to the setpoint; it approaches it.
 * We model that with Newtonian relaxation: dT/dt = k * (target - T), plus a
 * little sensor noise so the reading looks alive instead of synthetic. This is
 * the kind of loop that, on real hardware, runs in firmware and must stay in C.
 */
static void thermal_update(void) {
    double t = now_seconds();
    double dt = t - g_last_tick;
    if (dt <= 0.0) return;
    g_last_tick = t;

    const double k = 0.25;                 /* relaxation rate, 1/s          */
    double alpha = 1.0 - exp(-k * dt);     /* exact discrete step           */
    g_temp += (g_target - g_temp) * alpha;

    /* +/- ~0.05 C of measurement noise. */
    double noise = ((double)(rand() % 1000) / 1000.0 - 0.5) * 0.1;
    g_temp += noise;
}

/* ---- tiny field extractors (no JSON lib needed for this surface) ---- */

/* Copy the value of "key":"..." into out; returns 1 on hit. */
static int json_str(const char *src, const char *key, char *out, size_t cap) {
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(src, pat);
    if (!p) return 0;
    p = strchr(p + strlen(pat), ':');
    if (!p) return 0;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    if (*p != '"') return 0;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < cap) out[i++] = *p++;
    out[i] = '\0';
    return 1;
}

/* Read the numeric value of "key": <num> into out; returns 1 on hit. */
static int json_num(const char *src, const char *key, double *out) {
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(src, pat);
    if (!p) return 0;
    p = strchr(p + strlen(pat), ':');
    if (!p) return 0;
    *out = strtod(p + 1, NULL);
    return 1;
}

/* ---- request dispatch: one line -> one response line ---- */
static void handle(const char *line) {
    double id = 0;
    json_num(line, "id", &id);

    char tool[64] = {0};
    if (!json_str(line, "tool", tool, sizeof tool)) {
        printf("{\"id\":%ld,\"ok\":false,\"error\":\"no tool\"}\n", (long)id);
        fflush(stdout);
        return;
    }

    if (strcmp(tool, "device.get_temp") == 0) {
        thermal_update();
        printf("{\"id\":%ld,\"ok\":true,\"result\":{\"celsius\":%.1f}}\n",
               (long)id, g_temp);
    } else if (strcmp(tool, "device.set_target") == 0) {
        double v;
        if (json_num(line, "celsius", &v)) {
            thermal_update();
            g_target = v;
            printf("{\"id\":%ld,\"ok\":true,\"result\":{\"celsius\":%.1f}}\n",
                   (long)id, g_target);
        } else {
            printf("{\"id\":%ld,\"ok\":false,\"error\":\"celsius required\"}\n",
                   (long)id);
        }
    } else if (strcmp(tool, "device.get_target") == 0) {
        printf("{\"id\":%ld,\"ok\":true,\"result\":{\"celsius\":%.1f}}\n",
               (long)id, g_target);
    } else if (strcmp(tool, "panel.set_backlight") == 0) {
        double v;
        if (json_num(line, "level", &v)) {
            /* Clamp at the boundary the firmware guarantees, exactly as the
             * article notes: the tool's input is narrowed to a safe range. */
            if (v < 0) v = 0;
            if (v > 100) v = 100;
            g_backlight = (int)(v + 0.5);
            printf("{\"id\":%ld,\"ok\":true,\"result\":{\"level\":%d}}\n",
                   (long)id, g_backlight);
        } else {
            printf("{\"id\":%ld,\"ok\":false,\"error\":\"level required\"}\n",
                   (long)id);
        }
    } else if (strcmp(tool, "panel.get_backlight") == 0) {
        printf("{\"id\":%ld,\"ok\":true,\"result\":{\"level\":%d}}\n",
               (long)id, g_backlight);
    } else {
        printf("{\"id\":%ld,\"ok\":false,\"error\":\"unknown tool\"}\n",
               (long)id);
    }
    fflush(stdout);
}

int main(void) {
    srand(1234);              /* fixed seed: reproducible captures          */
    g_last_tick = now_seconds();

    /* Line buffer stdout so each response flushes as a discrete UART frame. */
    setvbuf(stdout, NULL, _IOLBF, 0);

    char line[1024];
    while (fgets(line, sizeof line, stdin)) {
        if (line[0] == '\n' || line[0] == '\0') continue;
        handle(line);
    }
    return 0;
}
