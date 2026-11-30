#include "HostProcess.h"
#include <errno.h>
#ifdef __APPLE__
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return value.tv_sec + value.tv_nsec / 1000000000.0;
}

/* WNOWAIT retains our direct child until every group signal has been sent.
 * Its PID/group ID cannot be recycled underneath a later kill(-pid, ...).
 * We never signal an ID recovered from disk or signal after reaping it. */
static int exited(pid_t pid) {
    siginfo_t info;
    memset(&info, 0, sizeof(info));
    if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) < 0)
        return errno == EINTR ? 0 : -1;
    return info.si_pid == pid;
}

int amplifier_run_helper(const char *executable, char *const argv[], char *const env[],
                         const char *directory, const char *log, const char *pid_file,
                         double timeout, amplifier_helper_result *result) {
    memset(result, 0, sizeof(*result));
    result->status = -1;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_t actions;
    int error = posix_spawnattr_init(&attributes);
    if (error) return error;
    error = posix_spawn_file_actions_init(&actions);
    if (error) { posix_spawnattr_destroy(&attributes); return error; }
    sigset_t empty, defaults;
    sigemptyset(&empty); sigemptyset(&defaults);
    sigaddset(&defaults, SIGTERM); sigaddset(&defaults, SIGINT); sigaddset(&defaults, SIGPIPE);
    if (!(error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)) &&
        !(error = posix_spawnattr_setpgroup(&attributes, 0)) &&
        !(error = posix_spawnattr_setsigmask(&attributes, &empty)) &&
        !(error = posix_spawnattr_setsigdefault(&attributes, &defaults)) &&
        !(error = posix_spawn_file_actions_addchdir_np(&actions, directory)) &&
        !(error = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)) &&
        !(error = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, log, O_WRONLY | O_APPEND | O_NOFOLLOW, 0600)) &&
        !(error = posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO))) {
        pid_t pid = 0;
        error = posix_spawn(&pid, executable, &actions, &attributes, argv, env);
        if (!error) result->pid = pid;
    }
    posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes);
    if (error) return error;
    pid_t pid = result->pid;
    if (pid_file) {
        int fd = open(pid_file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (fd < 0) error = errno;
        else {
            char text[32]; int length = snprintf(text, sizeof(text), "%d\n", pid);
            if (write(fd, text, length) != length || fsync(fd) < 0) error = EIO;
            close(fd);
        }
    }
    double end = now() + timeout;
    int done = 0;
    while (!error && !(done = exited(pid)) && now() < end) usleep(10000);
    if (done < 0) return ECHILD; /* Ownership unknown: never signal a recycled ID. */
    if (!done) {
        result->timed_out = !error;
        kill(-pid, SIGTERM);
        end = now() + 1.0;
        while (!(done = exited(pid)) && now() < end) usleep(10000);
        if (done < 0) return ECHILD;
    }
    /* Even a successful transient leader must not leave an orphan helper.
     * The unreaped leader still reserves this exact process-group identity. */
    kill(-pid, SIGKILL);
    end = now() + 2.0;
    while (!(done = exited(pid)) && now() < end) usleep(10000);
    if (done != 1) return error ? error : EBUSY;
    int status = 0;
    if (waitpid(pid, &status, 0) != pid) return ECHILD;
    result->status = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    /* Observation only after reap. Reuse can conservatively defer recovery;
     * it can never cause another process group to be signalled. */
    end = now() + 2.0;
    while (kill(-pid, 0) == 0 && now() < end) usleep(10000);
    result->settled = kill(-pid, 0) < 0 && errno == ESRCH;
    return error;
}
#else
int amplifier_run_helper(const char *executable, char *const argv[], char *const env[],
                         const char *directory, const char *log, const char *pid_file,
                         double timeout, amplifier_helper_result *result) { return ENOTSUP; }
#endif
