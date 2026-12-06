#ifndef GASPARD_TERMINAL_H
#define GASPARD_TERMINAL_H

#include <windows.h>

int gaspard_terminal_register(HINSTANCE instance);
int gaspard_terminal_open(HINSTANCE instance, const char *directory,
			  const char *program);

#endif
