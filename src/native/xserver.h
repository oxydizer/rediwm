// What the desktop needs to start its private X server.
#pragma once
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <X11/Xauth.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
