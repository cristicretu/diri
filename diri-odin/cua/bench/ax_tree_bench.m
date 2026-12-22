// Times the accessibility read behind cua_observe (cua_hal_read_ax_tree_ex) and nothing else: no
// screenshot, no damage stream, no input, no focus. Prints one line of JSON, then the tree.
//
//   ax_tree_bench <pid> <window id> <reads> [find]
//
// Built and run by ax_tree_bench.py.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include "../shims/cua_shims.h"

#define CAP 256 // MAX_NODES in src/types.odin

int main(int argc, char **argv) {
    if (argc < 4) return 2;
    int32_t pid = atoi(argv[1]);
    uint32_t wid = (uint32_t)atoi(argv[2]);
    int reads = atoi(argv[3]);
    const char *find = argc > 4 ? argv[4] : NULL;
    static CuaRawNode nodes[CAP];
    int32_t n = 0;
    printf("{\"ms\":[");
    for (int i = 0; i < reads; i++) {
        double t = CACurrentMediaTime();
        n = cua_hal_read_ax_tree_ex(pid, wid, nodes, CAP, 24, 450, find);
        printf("%s%.3f", i ? "," : "", (CACurrentMediaTime() - t) * 1000.0);
    }
    printf("],\"nodes\":%d}\n", n);
    for (int32_t i = 0; i < n; i++) {
        CuaRawNode *k = &nodes[i];
        printf("%d parent=%u role=%u flags=%u [%.4f %.4f %.4f %.4f] label=%s value=%s id=%s url=%s\n", i + 1,
               k->parent_idx, k->role, k->flags, k->x, k->y, k->w, k->h, k->label, k->value, k->automation_id, k->url);
    }
    return 0;
}
