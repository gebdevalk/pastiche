/* A file browser in a window of its own: Nuklear (vendor/nuklear) drawn with SDL2.
 * `pstc_browse` is what the word `browse` calls (src/basics.zig). */
#include <dirent.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#include <SDL.h>

#define NK_INCLUDE_FIXED_TYPES
#define NK_INCLUDE_STANDARD_IO
#define NK_INCLUDE_STANDARD_VARARGS
#define NK_INCLUDE_DEFAULT_ALLOCATOR
#define NK_INCLUDE_VERTEX_BUFFER_OUTPUT
#define NK_INCLUDE_FONT_BAKING
#define NK_INCLUDE_DEFAULT_FONT
#define NK_IMPLEMENTATION
#define NK_SDL_RENDERER_IMPLEMENTATION
#include "nuklear.h"
#include "nuklear_sdl_renderer.h"

#define ROW 30
#define HEAD 34
#define FOOT 36
#define PAD 16
#define GAP 10
#define FONT_SIZE 17

/* warm dark greys and a terracotta accent */
#define PAPER nk_rgb(38, 38, 36)
#define SHEET nk_rgb(48, 48, 46)
#define RAISED nk_rgb(61, 60, 57)
#define HOVER nk_rgb(75, 73, 69)
#define EDGE nk_rgb(68, 66, 62)
#define INK nk_rgb(236, 233, 225)
#define FAINT nk_rgb(160, 156, 146)
#define ACCENT nk_rgb(201, 100, 66)
#define ACCENT_HOVER nk_rgb(216, 118, 85)
#define PICKED nk_rgb(92, 61, 49)

struct entry {
    char name[NAME_MAX + 1];
    int is_dir;
    long long size;
};

struct listing {
    char dir[PATH_MAX];
    struct entry *at;
    int len, cap;
    int readable;
};

/* folders first, then by name */
static int order(const void *a, const void *b) {
    const struct entry *x = a, *y = b;
    if (x->is_dir != y->is_dir) return y->is_dir - x->is_dir;
    int n = strcasecmp(x->name, y->name);
    return n ? n : strcmp(x->name, y->name);
}

static void join(char *out, const char *dir, const char *name) {
    snprintf(out, PATH_MAX, "%s%s%s", dir, strcmp(dir, "/") ? "/" : "", name);
}

static void list(struct listing *l, int hidden) {
    l->len = 0;
    DIR *d = opendir(l->dir);
    l->readable = d != NULL;
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (!hidden && e->d_name[0] == '.') continue;
        if (l->len == l->cap) {
            int cap = l->cap ? l->cap * 2 : 64;
            struct entry *at = realloc(l->at, cap * sizeof *at);
            if (!at) break;
            l->at = at;
            l->cap = cap;
        }
        struct entry *to = &l->at[l->len++];
        snprintf(to->name, sizeof to->name, "%s", e->d_name);
        char full[PATH_MAX];
        struct stat st;
        join(full, l->dir, e->d_name);
        int known = stat(full, &st) == 0;
        to->is_dir = known && S_ISDIR(st.st_mode);
        to->size = known && !to->is_dir ? (long long)st.st_size : -1;
    }
    closedir(d);
    qsort(l->at, l->len, sizeof *l->at, order);
}

static void up(char *dir) {
    char *slash = strrchr(dir, '/');
    if (!slash) return;
    if (slash == dir) slash++;
    *slash = 0;
}

/* the first of these that is there; $PASTICHE_FONT before them all */
static void load_font(struct nk_context *ctx) {
    const char *fonts[] = {
        getenv("PASTICHE_FONT"),
        "/usr/share/fonts/truetype/ubuntu/Ubuntu-R.ttf",
        "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    };
    struct nk_font_atlas *atlas;
    struct nk_font_config config = nk_font_config(FONT_SIZE);
    struct nk_font *font = NULL;
    config.oversample_h = 3;
    config.oversample_v = 2;
    nk_sdl_font_stash_begin(&atlas);
    for (size_t i = 0; !font && i < sizeof fonts / sizeof *fonts; i++)
        if (fonts[i] && access(fonts[i], R_OK) == 0)
            font = nk_font_atlas_add_from_file(atlas, fonts[i], FONT_SIZE, &config);
    nk_sdl_font_stash_end();
    /* without any of them the built-in one stays */
    if (font) nk_style_set_font(ctx, &font->handle);
}

static void style(struct nk_context *ctx) {
    struct nk_color table[NK_COLOR_COUNT];
    for (int i = 0; i < NK_COLOR_COUNT; i++) table[i] = SHEET;
    table[NK_COLOR_TEXT] = INK;
    table[NK_COLOR_WINDOW] = PAPER;
    table[NK_COLOR_BORDER] = EDGE;
    table[NK_COLOR_BUTTON] = RAISED;
    table[NK_COLOR_BUTTON_HOVER] = HOVER;
    table[NK_COLOR_BUTTON_ACTIVE] = EDGE;
    table[NK_COLOR_TOGGLE] = RAISED;
    table[NK_COLOR_TOGGLE_HOVER] = HOVER;
    table[NK_COLOR_TOGGLE_CURSOR] = ACCENT;
    table[NK_COLOR_SCROLLBAR] = SHEET;
    table[NK_COLOR_SCROLLBAR_CURSOR] = HOVER;
    table[NK_COLOR_SCROLLBAR_CURSOR_HOVER] = FAINT;
    table[NK_COLOR_SCROLLBAR_CURSOR_ACTIVE] = FAINT;
    nk_style_from_table(ctx, table);
    ctx->style.window.padding = nk_vec2(PAD, PAD);
    ctx->style.window.spacing = nk_vec2(GAP, GAP);
    ctx->style.window.group_padding = nk_vec2(6, 6);
    ctx->style.window.group_border = 1;
    ctx->style.window.scrollbar_size = nk_vec2(10, 10);
    ctx->style.button.rounding = 8;
    ctx->style.button.border = 0;
    ctx->style.scrollv.rounding = 5;
    ctx->style.scrollv.rounding_cursor = 5;
}

static void icon(struct nk_command_buffer *cv, float x, float y, int is_dir) {
    if (is_dir) {
        nk_fill_rect(cv, nk_rect(x, y + 1, 8, 5), 2, ACCENT);
        nk_fill_rect(cv, nk_rect(x, y + 3, 18, 12), 2, ACCENT);
    } else {
        nk_stroke_rect(cv, nk_rect(x + 3, y, 12, 16), 2, 1.3f, FAINT);
        nk_stroke_line(cv, x + 6, y + 5, x + 12, y + 5, 1, FAINT);
        nk_stroke_line(cv, x + 6, y + 8, x + 12, y + 8, 1, FAINT);
        nk_stroke_line(cv, x + 6, y + 11, x + 10, y + 11, 1, FAINT);
    }
}

static void text(struct nk_command_buffer *cv, const struct nk_user_font *f, struct nk_rect r,
                 const char *s, struct nk_color ink) {
    nk_draw_text(cv, r, s, (int)strlen(s), f, nk_rgba(0, 0, 0, 0), ink);
}

/* One line of the list. True when the mouse is pressed on it. */
static int row(struct nk_context *ctx, const struct entry *e, int on) {
    struct nk_rect r;
    if (!nk_widget(&r, ctx)) return 0;
    struct nk_command_buffer *cv = nk_window_get_canvas(ctx);
    const struct nk_user_font *f = ctx->style.font;
    /* not on the part of a row that the list has scrolled out of sight */
    int over = nk_input_is_mouse_hovering_rect(&ctx->input, r)
        && nk_input_is_mouse_hovering_rect(&ctx->input, cv->clip);
    if (on || over) nk_fill_rect(cv, r, 6, on ? PICKED : RAISED);
    float middle = r.y + (r.h - f->height) / 2;
    icon(cv, r.x + 10, r.y + (r.h - 16) / 2, e->is_dir);
    text(cv, f, nk_rect(r.x + 40, middle, r.w - 140, f->height), e->name, INK);
    if (e->size >= 0) {
        char size[32];
        if (e->size < 1024) snprintf(size, sizeof size, "%lld B", e->size);
        else if (e->size < 1024 * 1024) snprintf(size, sizeof size, "%.1f KB", e->size / 1024.0);
        else snprintf(size, sizeof size, "%.1f MB", e->size / (1024.0 * 1024.0));
        float w = f->width(f->userdata, f->height, size, (int)strlen(size));
        text(cv, f, nk_rect(r.x + r.w - w - 10, middle, w + 2, f->height), size, FAINT);
    }
    return over && nk_input_is_mouse_pressed(&ctx->input, NK_BUTTON_LEFT);
}

/* The folder being shown, `~` for home; the start is cut off when it does not fit. */
static void path_line(struct nk_context *ctx, const char *dir) {
    struct nk_rect r;
    if (!nk_widget(&r, ctx)) return;
    const struct nk_user_font *f = ctx->style.font;
    const char *home = getenv("HOME");
    char full[PATH_MAX + 2], shown[PATH_MAX + 8];
    size_t n = home ? strlen(home) : 0;
    if (n > 1 && !strncmp(dir, home, n) && (dir[n] == '/' || !dir[n]))
        snprintf(full, sizeof full, "~%s", dir + n);
    else
        snprintf(full, sizeof full, "%s", dir);
    const char *from = full;
    snprintf(shown, sizeof shown, "%s", full);
    while (*from && f->width(f->userdata, f->height, shown, (int)strlen(shown)) > r.w) {
        do from++; while ((*from & 0xc0) == 0x80);
        snprintf(shown, sizeof shown, "...%s", from);
    }
    text(nk_window_get_canvas(ctx), f, nk_rect(r.x, r.y + (r.h - f->height) / 2, r.w, f->height), shown, INK);
}

static int primary_button(struct nk_context *ctx, const char *label) {
    nk_style_push_style_item(ctx, &ctx->style.button.normal, nk_style_item_color(ACCENT));
    nk_style_push_style_item(ctx, &ctx->style.button.hover, nk_style_item_color(ACCENT_HOVER));
    nk_style_push_style_item(ctx, &ctx->style.button.active, nk_style_item_color(ACCENT));
    nk_style_push_color(ctx, &ctx->style.button.text_normal, nk_rgb(255, 255, 255));
    nk_style_push_color(ctx, &ctx->style.button.text_hover, nk_rgb(255, 255, 255));
    nk_style_push_color(ctx, &ctx->style.button.text_active, nk_rgb(255, 255, 255));
    int hit = nk_button_label(ctx, label);
    nk_style_pop_color(ctx);
    nk_style_pop_color(ctx);
    nk_style_pop_color(ctx);
    nk_style_pop_style_item(ctx);
    nk_style_pop_style_item(ctx);
    nk_style_pop_style_item(ctx);
    return hit;
}

/* The path chosen is written to `out`. 1: chosen, 0: cancelled, -1: no window. */
int pstc_browse(const char *start, char *out, size_t cap) {
    struct listing l = {0};
    if (!realpath(start, l.dir)) snprintf(l.dir, sizeof l.dir, "%s", start);

    /* leave Ctrl-C to the prompt */
    SDL_SetHint(SDL_HINT_NO_SIGNAL_HANDLERS, "1");
    if (SDL_Init(SDL_INIT_VIDEO) != 0) return -1;
    SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "1");
    SDL_Window *win = SDL_CreateWindow("pastiche: browse", SDL_WINDOWPOS_CENTERED,
        SDL_WINDOWPOS_CENTERED, 660, 580, SDL_WINDOW_RESIZABLE);
    SDL_Renderer *ren = win ? SDL_CreateRenderer(win, -1, SDL_RENDERER_PRESENTVSYNC) : NULL;
    if (win && !ren) ren = SDL_CreateRenderer(win, -1, SDL_RENDERER_SOFTWARE);
    if (!ren) {
        if (win) SDL_DestroyWindow(win);
        SDL_Quit();
        return -1;
    }
    struct nk_context *ctx = nk_sdl_init(win, ren);
    style(ctx);
    load_font(ctx);

    nk_bool hidden = nk_false;
    int selected = -1, result = 0, running = 1, again = 1;
    struct nk_list_view view;

    int show = 0; /* bring the selection into view */

    while (running) {
        int fresh = again;
        if (again) {
            list(&l, hidden);
            selected = -1;
            again = 0;
        }
        int open = -1, choose = 0, parent = 0;

        SDL_Event ev;
        /* nothing moves unless something happens, so wait for it */
        int have = SDL_WaitEventTimeout(&ev, 100);
        nk_input_begin(ctx);
        while (have) {
            if (ev.type == SDL_QUIT) running = 0;
            if (ev.type == SDL_KEYDOWN) {
                SDL_Keycode k = ev.key.keysym.sym;
                if (k == SDLK_ESCAPE) running = 0;
                if (k == SDLK_BACKSPACE) parent = 1;
                if (k == SDLK_DOWN && selected < l.len - 1) selected++, show = 1;
                if (k == SDLK_UP && selected > 0) selected--, show = 1;
                if (k == SDLK_RETURN && selected >= 0) open = selected;
            }
            nk_sdl_handle_event(&ev);
            have = SDL_PollEvent(&ev);
        }
        nk_sdl_handle_grab();
        nk_input_end(ctx);

        int w, h;
        SDL_GetWindowSize(win, &w, &h);
        if (nk_begin(ctx, "browse", nk_rect(0, 0, (float)w, (float)h), NK_WINDOW_NO_SCROLLBAR)) {
            nk_layout_row_template_begin(ctx, HEAD);
            nk_layout_row_template_push_static(ctx, 58);
            nk_layout_row_template_push_dynamic(ctx);
            nk_layout_row_template_end(ctx);
            if (nk_button_label(ctx, "Up")) parent = 1;
            path_line(ctx, l.dir);

            /* what is left above the bottom row */
            float tall = (float)h - HEAD - FOOT - 2 * PAD - 2 * GAP - 15;
            if (tall < 60) tall = 60;
            if (fresh) nk_group_set_scroll(ctx, "files", 0, 0);
            if (show) {
                nk_uint x, y;
                nk_group_get_scroll(ctx, "files", &x, &y);
                float top = (float)selected * (ROW + GAP / 5), room = tall - 16;
                if (top < y) y = (nk_uint)top;
                else if (top + ROW > y + room) y = (nk_uint)(top + ROW - room);
                nk_group_set_scroll(ctx, "files", x, y);
                show = 0;
            }
            nk_layout_row_dynamic(ctx, tall, 1);
            /* the rows sit closer together than the rest */
            nk_style_push_vec2(ctx, &ctx->style.window.spacing, nk_vec2(GAP, GAP / 5));
            if (nk_list_view_begin(ctx, &view, "files", NK_WINDOW_BORDER, ROW, l.len)) {
                nk_layout_row_dynamic(ctx, ROW, 1);
                for (int i = view.begin; i < view.end && i < l.len; i++) {
                    /* a click selects; a click on what is selected opens it */
                    if (row(ctx, &l.at[i], i == selected)) {
                        if (i == selected) open = i;
                        else selected = i;
                    }
                }
                nk_list_view_end(&view);
            }
            nk_style_pop_vec2(ctx);
            /* the list's frame reaches over the gap below it, so one more */
            nk_layout_row_dynamic(ctx, 1, 1);
            nk_spacing(ctx, 1);

            nk_layout_row_template_begin(ctx, FOOT);
            nk_layout_row_template_push_static(ctx, 150);
            nk_layout_row_template_push_dynamic(ctx);
            nk_layout_row_template_push_static(ctx, 100);
            nk_layout_row_template_push_static(ctx, 100);
            nk_layout_row_template_end(ctx);
            if (nk_checkbox_label(ctx, "hidden files", &hidden)) again = 1;
            nk_label(ctx, l.readable ? "" : "cannot be read", NK_TEXT_LEFT);
            if (nk_button_label(ctx, "Cancel")) running = 0;
            if (primary_button(ctx, "Open")) {
                if (selected >= 0) open = selected;
                else choose = 1; /* the folder being shown */
            }
        }
        nk_end(ctx);

        SDL_SetRenderDrawColor(ren, 38, 38, 36, 255);
        SDL_RenderClear(ren);
        nk_sdl_render(NK_ANTI_ALIASING_ON);
        SDL_RenderPresent(ren);

        char picked[PATH_MAX] = "";
        if (open >= 0 && open < l.len) {
            join(picked, l.dir, l.at[open].name);
            if (l.at[open].is_dir) {
                snprintf(l.dir, sizeof l.dir, "%s", picked);
                again = 1;
                picked[0] = 0;
            }
        }
        if (choose) snprintf(picked, sizeof picked, "%s", l.dir);
        if (picked[0] && strlen(picked) < cap) {
            strcpy(out, picked);
            result = 1;
            running = 0;
        }
        if (parent && running) {
            up(l.dir);
            again = 1;
        }
    }

    free(l.at);
    nk_sdl_shutdown();
    SDL_DestroyRenderer(ren);
    SDL_DestroyWindow(win);
    SDL_Quit();
    return result;
}
