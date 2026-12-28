// Finding and starting apps the way the desktop's own menu does: by the name a person uses for them
// ("Discord", "Files", "Visual Studio Code"), in any language, or by what they are for ("browser").
// Private to linux_cua_shim.c. Reads the desktop entries only when an app is opened.

typedef struct {
    char name[128], exec[1024], wmclass[128], id[160], dir[256];
    bool terminal;
    int score;
} DeskApp;

// Lower case for ASCII, Latin-1, Greek and Cyrillic, which is enough to compare names.
static void app_fold(const char *in, char *out, size_t cap) {
    size_t n = 0;
    while (*in && n + 3 < cap) {
        uint32_t c;
        const char *was = in;
        if (!way_utf8(&in, &c)) {
            in = was + 1;
            continue;
        }
        if ((c >= 'A' && c <= 'Z') || (c >= 0xC0 && c <= 0xDE && c != 0xD7) || (c >= 0x391 && c <= 0x3A9) || (c >= 0x410 && c <= 0x42F)) c += 32;
        else if (c >= 0x400 && c <= 0x40F) c += 80;
        if (c == 0x451) c = 0x435; // ё is often written е
        if (c < 128) out[n++] = c;
        else if (c < 0x800) {
            out[n++] = 0xC0 | c >> 6;
            out[n++] = 0x80 | (c & 63);
        } else {
            out[n++] = 0xE0 | (c >> 12 & 15);
            out[n++] = 0x80 | (c >> 6 & 63);
            out[n++] = 0x80 | (c & 63);
        }
    }
    out[n] = 0;
}
static bool app_word(const char *text, const char *word) {
    size_t n = strlen(word);
    for (const char *p = text; n && (p = strstr(p, word)); p++)
        if ((p == text || strchr(" -_.;", p[-1])) && (!p[n] || strchr(" -_.;", p[n]))) return true;
    return false;
}

// What people call a kind of app, and how desktop entries say it.
static const char *app_role(const char *q) {
    static const struct { const char *words, *token; } roles[] = {
        {"browser;web browser;браузер;", "webbrowser"},
        {"terminal;console;терминал;консоль;", "terminalemulator"},
        {"files;file manager;explorer;finder;файлы;проводник;файловый менеджер;", "inode/directory"},
        {"calculator;calc;калькулятор;", "calculator"},
        {"mail;email;почта;", "x-scheme-handler/mailto"},
        {"text editor;notepad;блокнот;текстовый редактор;", "texteditor"},
        {"telegram;телеграм;телеграмм;", "x-scheme-handler/tg"},
        {"discord;дискорд;", "x-scheme-handler/discord"},
        {"steam;стим;", "x-scheme-handler/steam"},
    };
    size_t n = strlen(q);
    for (size_t i = 0; i < sizeof(roles) / sizeof(*roles); i++)
        for (const char *p = roles[i].words; (p = strstr(p, q)); p++)
            if ((p == roles[i].words || p[-1] == ';') && p[n] == ';') return roles[i].token;
    return NULL;
}

static bool app_program(const char *exec, char *out, size_t cap) {
    // The first word that isn't `env` or an assignment, without its folder.
    char word[512];
    while (*exec) {
        exec += strspn(exec, " \"");
        size_t n = strcspn(exec, " \"");
        if (!n || n >= sizeof(word)) return false;
        memcpy(word, exec, n);
        word[n] = 0;
        exec += n;
        const char *base = strrchr(word, '/');
        base = base ? base + 1 : word;
        if (!strcmp(base, "env") || strchr(word, '=')) continue;
        app_fold(base, out, cap);
        return true;
    }
    return false;
}

static void app_trim(char *id) {
    size_t n = strlen(id);
    if (n > 8 && !strcmp(id + n - 8, ".desktop")) id[n - 8] = 0;
}

static void app_consider(const char *path, const char *file, const char *q, const char *role, DeskApp *best) {
    FILE *f = fopen(path, "r");
    if (!f) return;
    DeskApp a = {0};
    char line[8192], low[8192];
    int name = 0;
    bool inside = false, app = false, skip = false, quiet = false;
    char try_exec[256] = {0};
    copy_str(a.id, sizeof(a.id), file);
    app_trim(a.id); // not the first ".desktop": org.telegram.desktop.desktop
    app_fold(a.id, low, sizeof(low));
    const char *tail = strrchr(low, '.');
    if (!strcmp(low, q) || (tail && !strcmp(tail + 1, q))) name = 95;
    while (fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (line[0] == '[') {
            if (inside) break; // actions follow
            inside = !strcmp(line, "[Desktop Entry]");
            continue;
        }
        char *v = inside ? strchr(line, '=') : NULL;
        if (!v) continue;
        size_t k = strcspn(line, " =[");
        v += 1 + strspn(v + 1, " ");
#define KEY(s) (k == sizeof(s) - 1 && !strncmp(line, s, k))
        if (KEY("Type")) app = !strcmp(v, "Application");
        else if (KEY("Hidden")) skip = !strcmp(v, "true");
        else if (KEY("NoDisplay")) quiet = !strcmp(v, "true");
        else if (KEY("Terminal")) a.terminal = !strcmp(v, "true");
        else if (KEY("Exec")) copy_str(a.exec, sizeof(a.exec), v);
        else if (KEY("TryExec")) copy_str(try_exec, sizeof(try_exec), v);
        else if (KEY("Path")) copy_str(a.dir, sizeof(a.dir), v);
        else if (KEY("StartupWMClass")) copy_str(a.wmclass, sizeof(a.wmclass), v);
        else if (KEY("Name") || KEY("GenericName") || KEY("Keywords")) {
            bool own = line[0] == 'N';
            if (own && line[k] != '[') copy_str(a.name, sizeof(a.name), v);
            app_fold(v, low, sizeof(low));
            int s = 0;
            if (!strcmp(low, q)) s = own ? 100 : 55;
            else if (app_word(low, q)) s = own ? 75 : 50;
            else if (own && strlen(q) >= 3 && strstr(low, q)) s = 60;
            else if (own && strlen(low) >= 4 && app_word(q, low)) s = 58; // "Google Chrome browser"
            if (s > name) name = s;
        } else if (role && (KEY("Categories") || KEY("MimeType"))) {
            app_fold(v, low, sizeof(low));
            size_t n = strlen(role);
            for (const char *p = low; (p = strstr(p, role)); p++)
                if ((p == low || p[-1] == ';') && (!p[n] || p[n] == ';') && name < 70) name = 70;
        }
#undef KEY
    }
    fclose(f);
    char prog[256] = {0}, found[256];
    if (app_program(a.exec, prog, sizeof(prog)) && !strcmp(prog, q) && name < 90) name = 90;
    if (!app || skip || !a.exec[0] || !name || (try_exec[0] && !find_in_path(try_exec, found, sizeof(found)))) return;
    // A file handler or a setup page can share a name with the app itself.
    a.score = name * 10 - (quiet ? 400 : 0) - (int)strlen(a.name) / 4;
    if (a.score > best->score) *best = a;
}
static void app_scan(const char *dir, int depth, const char *q, const char *role, DeskApp *best) {
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        char path[1024];
        if (snprintf(path, sizeof(path), "%s/%s", dir, e->d_name) >= (int)sizeof(path)) continue;
        size_t n = strlen(e->d_name);
        if (n > 8 && !strcmp(e->d_name + n - 8, ".desktop")) app_consider(path, e->d_name, q, role, best);
        else if (depth < 2 && !strchr(e->d_name, '.')) app_scan(path, depth + 1, q, role, best);
    }
    closedir(d);
}
static bool app_find(const char *query, DeskApp *out) {
    memset(out, 0, sizeof(*out));
    char q[256], dirs[8192], one[1024];
    if (!query) return false;
    while (*query == ' ') query++;
    app_fold(query, q, sizeof(q));
    for (size_t n = strlen(q); n && q[n - 1] == ' ';) q[--n] = 0;
    app_trim(q);
    if (strlen(q) < 2) return false;
    const char *role = app_role(q), *home = getenv("HOME"), *own = getenv("XDG_DATA_HOME"), *sys = getenv("XDG_DATA_DIRS");
    if (own && *own) snprintf(one, sizeof(one), "%s", own);
    else snprintf(one, sizeof(one), "%s/.local/share", home ? home : "");
    snprintf(dirs, sizeof(dirs), "%s:%s:/usr/local/share:/usr/share:/run/current-system/sw/share:/var/lib/snapd/desktop:/var/lib/flatpak/exports/share:%s/.local/share/flatpak/exports/share",
             one, sys ? sys : "", home ? home : "");
    char *save = NULL;
    for (char *d = strtok_r(dirs, ":", &save); d; d = strtok_r(NULL, ":", &save)) {
        if (*d != '/' || snprintf(one, sizeof(one), "%s/applications", d) >= (int)sizeof(one)) continue;
        app_scan(one, 0, q, role, out);
    }
    return out->score > 0;
}

// Splits an Exec line into arguments, as its specification says, with `target` for the file or
// address. Never through a shell. Returns the count, 0 when it doesn't fit.
static int app_argv(const DeskApp *a, const char *target, char *buf, size_t cap, char **argv, int max) {
    int n = 0;
    size_t used = 0;
    bool given = false;
    for (const char *p = a->exec; *p;) {
        p += strspn(p, " \t");
        if (!*p) break;
        if (n + 2 >= max) return 0;
        char *start = buf + used;
        bool quoted = false, any = false;
        for (; *p && (quoted || (*p != ' ' && *p != '\t')); p++) {
            char c = *p;
            const char *add = NULL;
            if (c == '"') {
                quoted = !quoted;
                any = true;
                continue;
            }
            if (c == '\\' && p[1]) c = *++p;
            else if (c == '%' && p[1]) {
                c = *++p;
                if (c != '%') {
                    if (strchr("fFuU", c) && target && *target && !given) {
                        add = target;
                        given = true;
                    } else if (c == 'c') add = a->name;
                    else continue;
                }
            }
            size_t len = add ? strlen(add) : 1;
            if (used + len + 1 >= cap) return 0;
            memcpy(buf + used, add ? add : &c, len);
            used += len;
            any = true;
        }
        if (!any || (buf + used == start && !quoted)) continue; // a field code with nothing to say
        buf[used++] = 0;
        argv[n++] = start;
    }
    if (target && *target && !given && n && n + 1 < max) argv[n++] = (char *)target;
    argv[n] = NULL;
    return n;
}

// The classes a window of the last opened app can have, folded, each between semicolons.
static _Thread_local char g_app_classes[1024];
// Whether a window belongs to it: apps start through wrappers and hand over to a running copy, so
// the process that was started is often not the one with the window. app_start gives it a session of
// its own, which what it started keeps after it has ended.
bool cua_linux_opened_app_owns(int32_t pid, const char *app_class, int32_t started) {
    if (pid > 1 && started > 1 && getsid(pid) == started) return true;
    for (int hop = 0, at = pid; at > 1 && started > 1 && hop < 12; hop++, at = cua_hal_parent_pid(at))
        if (at == started) return true;
    char low[256];
    app_fold(app_class ? app_class : "", low, sizeof(low));
    size_t n = strlen(low);
    for (const char *p = g_app_classes; n && (p = strstr(p, low)); p++)
        if (p > g_app_classes && p[-1] == ';' && p[n] == ';') return true;
    return false;
}

static pthread_mutex_t g_app_pids_mu = PTHREAD_MUTEX_INITIALIZER;
static pid_t g_app_pids[256];
static void app_reap(pid_t add) {
    pthread_mutex_lock(&g_app_pids_mu);
    for (size_t i = 0; i < sizeof(g_app_pids) / sizeof(*g_app_pids); i++) {
        if (g_app_pids[i] <= 0) continue;
        pid_t done = waitpid(g_app_pids[i], NULL, WNOHANG);
        if (done > 0 || (done < 0 && errno == ECHILD)) g_app_pids[i] = 0;
    }
    if (add > 0) {
        for (size_t i = 0; i < sizeof(g_app_pids) / sizeof(*g_app_pids); i++) {
            if (g_app_pids[i] <= 0) {
                g_app_pids[i] = add;
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_app_pids_mu);
}

static CuaOpenResult app_start(char *const argv[], const char *dir, const char *name) {
    CuaOpenResult res = {0};
    char bin[1024], disp[64];
    if (!find_in_path(argv[0], bin, sizeof(bin))) {
        snprintf(res.error, sizeof(res.error), "could not start %s: %s isn't installed", name, argv[0]);
        return res;
    }
    detect_display(disp, sizeof(disp));
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        const char *home = getenv("HOME");
        if (chdir(dir && *dir ? dir : home && *home ? home : "/")) { /* where we are will do */ }
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) {
            dup2(dn, 0);
            dup2(dn, 1);
            dup2(dn, 2);
            if (dn > 2) close(dn);
        }
        if (disp[0]) setenv("DISPLAY", disp, 1);
        close_inherited();
        execv(bin, argv);
        _exit(127);
    }
    if (pid < 0) {
        copy_str(res.error, sizeof(res.error), "fork failed");
        return res;
    }
    app_reap(pid);
    res.ok = true;
    res.pid = pid;
    copy_str(res.app_name, sizeof(res.app_name), name);
    return res;
}

// Starts a program that may stay for hours, like a browser's first window, and doesn't wait for it.
// It belongs to nobody here afterwards, so there is no child left to collect.
bool cua_linux_start(char *const argv[]) {
    char bin[1024];
    if (!find_in_path(argv[0], bin, sizeof(bin))) return false;
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        pid_t own = fork();
        if (own) _exit(own < 0);
        int dn = open("/dev/null", O_RDWR);
        for (int i = 0; dn >= 0 && i < 3; i++) dup2(dn, i);
        close_inherited();
        execv(bin, argv);
        _exit(127);
    }
    int st = 1;
    while (pid > 0 && waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return pid > 0 && !st;
}

// The classes a window of this app can have.
static void app_remember(const DeskApp *a) {
    char prog[256] = {0}, all[1024];
    app_program(a->exec, prog, sizeof(prog));
    const char *tail = strrchr(a->id, '.');
    snprintf(all, sizeof(all), ";%s;%s;%s;%s;", a->wmclass, a->id, tail ? tail + 1 : a->id, prog);
    app_fold(all, g_app_classes, sizeof(g_app_classes));
}

// Which app xdg-open is about to use, so that its window is known when it comes.
static void app_expect_default(const char *target) {
    char tool[256], kind[160], id[160];
    if (!find_in_path("xdg-mime", tool, sizeof(tool))) return;
    const char *scheme = strstr(target, "://");
    for (int step = 0; step < 2; step++) {
        if (!step && scheme) {
            snprintf(kind, sizeof(kind), "x-scheme-handler/%.*s", (int)(scheme - target > 40 ? 40 : scheme - target), target);
            continue;
        }
        char *argv[] = {tool, "query", step ? "default" : "filetype", step ? kind : (char *)target, NULL};
        uint8_t *buf = NULL;
        if (run_argv_io_timeout(argv, NULL, NULL, 0, 1500, &buf, 4096) <= 0 || !buf) {
            free(buf);
            return;
        }
        buf[strcspn((char *)buf, ";\r\n")] = 0;
        copy_str(step ? id : kind, step ? sizeof(id) : sizeof(kind), (char *)buf);
        free(buf);
    }
    DeskApp a;
    if (id[0] && app_find(id, &a)) app_remember(&a);
}

static CuaOpenResult app_open(const char *target, const char *app) {
    CuaOpenResult res = {0};
    char buf[4096], low[1024], bin[1024];
    char *argv[64];
    g_app_classes[0] = 0;
    if (!app || !*app) {
        if (!target || !*target) {
            copy_str(res.error, sizeof(res.error), "app or target is required");
            return res;
        }
        // A file or an address goes to whatever opens it here. A bare word is an app's name.
        if (strchr(target, '/') || strstr(target, "://") || access(target, F_OK) == 0) {
            app_expect_default(target);
            char *open_with[] = {"xdg-open", (char *)target, NULL};
            return app_start(open_with, NULL, "the default app");
        }
        app = target;
        target = NULL;
    }
    if (target && !strcmp(app, target)) target = NULL;
    DeskApp a;
    if (app[0] != '/' && app_find(app, &a)) {
        app_remember(&a);
        int n = app_argv(&a, target, buf, sizeof(buf), argv + 2, 60);
        if (n > 0) {
            if (!a.terminal) return app_start(argv + 2, a.dir, a.name[0] ? a.name : app);
            // A program for the terminal needs one around it.
            DeskApp t;
            char tbuf[1024];
            char *targv[16], *full[64];
            int tn = app_find("terminal", &t) && !t.terminal ? app_argv(&t, NULL, tbuf, sizeof(tbuf), targv, 14) : 0;
            if (tn > 0 && tn + n + 2 < (int)(sizeof(full) / sizeof(*full))) {
                char prog[256] = {0};
                app_program(t.exec, prog, sizeof(prog));
                for (int i = 0; i < tn; i++) full[i] = targv[i];
                full[tn] = !strcmp(prog, "gnome-terminal") ? "--" : "-e";
                for (int i = 0; i < n; i++) full[tn + 1 + i] = argv[2 + i];
                full[tn + 1 + n] = NULL;
                snprintf(g_app_classes, sizeof(g_app_classes), ";%s;", prog);
                return app_start(full, a.dir, a.name[0] ? a.name : app);
            }
            snprintf(res.error, sizeof(res.error), "no terminal emulator is installed to run %.80s", a.name[0] ? a.name : app);
            return res;
        }
    }
    if (find_in_path(app, bin, sizeof(bin))) {
        const char *base = strrchr(app, '/');
        app_fold(base ? base + 1 : app, low, sizeof(low) - 4);
        snprintf(g_app_classes, sizeof(g_app_classes), ";%.900s;", low);
        char *plain[] = {bin, (char *)target, NULL};
        return app_start(plain, NULL, app);
    }
    snprintf(res.error, sizeof(res.error), "no app called %.80s is installed here", app);
    return res;
}
