#ifndef TERMHOST_TERMINAL_H
#define TERMHOST_TERMINAL_H

#include <signal.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t terminalStopping;

static inline void terminalStop(int signalNumber)
{
    (void)signalNumber;
    terminalStopping = 1;
}

static inline void terminalSignals(void)
{
    struct sigaction action = {.sa_handler = terminalStop};
    sigemptyset(&action.sa_mask);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
}

static inline struct winsize terminalSize(void)
{
    struct winsize size = {0};
    ioctl(STDOUT_FILENO, TIOCGWINSZ, &size);
    if (size.ws_col == 0) size.ws_col = 80;
    if (size.ws_row == 0) size.ws_row = 24;
    return size;
}

static inline void terminalPause(long milliseconds)
{
    struct timespec delay = {milliseconds / 1000, (milliseconds % 1000) * 1000000};
    nanosleep(&delay, NULL);
}
#endif
