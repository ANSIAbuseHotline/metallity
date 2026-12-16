#ifndef TERMHOST_HELP_PROBE_H
#define TERMHOST_HELP_PROBE_H

#include <stddef.h>

enum { HelpOutputLimit = 65536 };
double helpMonotonicTime(void);
int readAppletHelp(const char *binary,const char *option,double deadline,
                   char *output,size_t capacity,size_t *length);

#endif
