#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

/*
 * Lightweight signed .app supervisor for the macOS Amplifier LaunchAgent.
 *
 * Spawning (rather than exec-ing over) the local Python host keeps this signed
 * bundle as the macOS TCC responsible process for the entire host process tree
 * across self-updates and child tool calls, while forwarding termination
 * signals cleanly to the child's process group.
 */

extern char **environ;
static volatile pid_t g_child = -1;

static void forward_signal(int sig) {
    pid_t child = g_child;
    if (child > 0) {
        if (kill(-child, sig) != 0 && errno == ESRCH) {
            kill(child, sig);
        }
    }
}

int main(int argc, char *argv[]) {
    if (argc < 2) {
        fprintf(stderr, "Usage: AmplifierService <executable> [args...]\n");
        return 64;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = forward_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        return 111;
    }
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t child = -1;
    int rc = posix_spawn(&child, argv[1], NULL, &attr, &argv[1], environ);
    posix_spawnattr_destroy(&attr);
    if (rc != 0) {
        fprintf(stderr, "AmplifierService: posix_spawn(%s) failed: %s\n", argv[1], strerror(rc));
        return 127;
    }
    g_child = child;

    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno == EINTR) {
            continue;
        }
        return 1;
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}
