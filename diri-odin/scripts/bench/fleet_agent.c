// Stand-in for the Claude CLI in fleet.py: speaks stream-json, uses ~1 MB, and stamps every piece of
// text with a sequence number and the time it was written, so the reader can tell how late each one
// is and whether any is missing. Built by fleet.py. No model, no network.
//   FLEET_RATE  pieces of text a second (20)      FLEET_SECS  how long it streams (20)
//   FLEET_TOOL_EVERY  pieces between tool calls (100; 0 = none)
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static double env_num(const char *k, double d) { const char *v = getenv(k); return v && *v ? atof(v) : d; }
static unsigned long long now_us(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000; }

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--version")) { puts("2.1.346 (Claude Code)"); return 0; }
        if (!strcmp(argv[i], "text")) { puts("Bench thread"); return 0; } // a title job
    }
    signal(SIGPIPE, SIG_DFL);
    double rate = env_num("FLEET_RATE", 20), secs = env_num("FLEET_SECS", 20);
    int tool_every = (int)env_num("FLEET_TOOL_EVERY", 100);
    setvbuf(stdout, NULL, _IOLBF, 1 << 16);
    printf("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"fleet-%d\"}\n", getpid());
    int n = (int)(rate * secs), tool = 0;
    int pad = (int)env_num("FLEET_PAD", 0); // extra letters per piece, for long replies
    char *seg = calloc((size_t)n + 1, 96 + (size_t)pad), *end = seg; // the text since the last tool call: the final answer
    unsigned long long t0 = now_us(), step = (unsigned long long)(1e6 / rate);
    t0 += (unsigned long long)getpid() * 7919ull % step; // agents don't write in lockstep
    for (int i = 0; i < n; i++) {
        unsigned long long due = t0 + (unsigned long long)i * step, t = now_us();
        if (due > t) usleep((useconds_t)(due - t));
        int len = sprintf(end, "#%d@%llu the ledger total is right. ", i, now_us());
        for (int k = 0; k < pad; k++) end[len++] = k % 8 == 7 ? ' ' : 'a' + (i + k) % 26;
        printf("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"%s\"}}}\n", end);
        end += len;
        if (tool_every > 0 && i % tool_every == tool_every - 1 && i < n - 1) {
            end = seg;
            printf("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t%d_%d\",\"name\":\"Read\",\"input\":{\"file_path\":\"src/module_%d.ts\"}}]}}\n", getpid(), tool, tool);
            printf("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t%d_%d\",\"content\":\"export const x = 1\"}]}}\n", getpid(), tool);
            tool++;
        }
    }
    printf("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"%s\",\"duration_ms\":%d}\n", seg, (int)(secs * 1000));
    return 0;
}
