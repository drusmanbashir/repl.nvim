#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int error_seen;
static int record_error(Display *display, XErrorEvent *event) {
    (void)display;
    (void)event;
    error_seen = 1;
    return 0;
}

static int verify_title(Display *display, Window window, Atom property, Atom encoding, const char *text) {
    Atom type;
    int format;
    unsigned long size, extra;
    unsigned char *value = NULL;
    size_t length = strlen(text);
    int status = XGetWindowProperty(display, window, property, 0, (length + 3) / 4,
                                    False, encoding, &type, &format, &size, &extra, &value);
    int verified = status == Success && !error_seen && type == encoding && format == 8
        && size == length && extra == 0 && value && !memcmp(value, text, size);
    if (value) XFree(value);
    return verified;
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    char *end;
    errno = 0;
    Window window = strtoul(argv[1], &end, 10);
    if (errno || window == 0 || *end != '\0') return 2;

    Display *display = XOpenDisplay(NULL);
    if (!display) return 1;
    XSetErrorHandler(record_error);
    char *names[] = {"UTF8_STRING", "_NET_WM_NAME", "_NET_WM_ICON_NAME"};
    Atom atom[3];
    if (!XInternAtoms(display, names, 3, False, atom)) {
        XCloseDisplay(display);
        return 1;
    }
    unsigned char *text = (unsigned char *)argv[2];
    int length = (int)strlen(argv[2]);
    XChangeProperty(display, window, XA_WM_NAME, XA_STRING, 8, PropModeReplace, text, length);
    for (int i = 1; i < 3; ++i) {
        XChangeProperty(display, window, atom[i], atom[0], 8, PropModeReplace, text, length);
    }
    int verified = verify_title(display, window, atom[1], atom[0], argv[2])
        && verify_title(display, window, atom[2], atom[0], argv[2]);
    XCloseDisplay(display);
    return verified ? 0 : 1;
}
