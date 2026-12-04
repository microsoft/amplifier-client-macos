#include "HostProcess.h"
#include <errno.h>
#ifdef __APPLE__
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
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

/* These readers deliberately do not share the transient helper's signal path. */
#define AMPLIFIER_PROCESS_LIMIT 65536
#define AMPLIFIER_ARG_LIMIT (1024 * 1024)

static int process_info(pid_t pid, struct proc_bsdinfo *info) {
    errno = 0;
    int count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info));
    if (count == sizeof(*info)) return info->pbi_status == SZOMB ? ESRCH : 0;
    return errno ? errno : EIO;
}

static int same_process(const struct proc_bsdinfo *a, const struct proc_bsdinfo *b) {
    return a->pbi_pid == b->pbi_pid && a->pbi_uid == b->pbi_uid &&
        a->pbi_start_tvsec == b->pbi_start_tvsec && a->pbi_start_tvusec == b->pbi_start_tvusec;
}

int amplifier_process_identity(int32_t pid, char *path, uint32_t capacity,
                               amplifier_software_use *result) {
    if (!result || !path || pid <= 0 || capacity < PROC_PIDPATHINFO_MAXSIZE) return EINVAL;
    memset(result, 0, sizeof(*result)); path[0] = 0;
    struct proc_bsdinfo before, after;
    int error = process_info(pid, &before);
    if (error) return error;
    char first[PROC_PIDPATHINFO_MAXSIZE], second[PROC_PIDPATHINFO_MAXSIZE];
    memset(first, 0, sizeof(first)); memset(second, 0, sizeof(second));
    errno = 0;
    int bytes = proc_pidpath(pid, first, sizeof(first));
    if (bytes <= 0) {
        error = errno ? errno : EIO;
        int observed = process_info(pid, &after);
        return observed == ESRCH ? ESRCH : error;
    }
    error = process_info(pid, &after);
    if (error) return error;
    if (!same_process(&before, &after)) return EAGAIN;
    errno = 0;
    if (proc_pidpath(pid, second, sizeof(second)) <= 0) {
        error = errno ? errno : EIO;
        int observed = process_info(pid, &after);
        return observed == ESRCH ? ESRCH : error;
    }
    if (strcmp(first, second) != 0 || first[0] != '/' ||
        strnlen(first, sizeof(first)) >= sizeof(first) - 1) return EAGAIN;
    error = process_info(pid, &after);
    if (error) return error;
    if (!same_process(&before, &after)) return EAGAIN;
    memcpy(path, first, strlen(first) + 1);
    result->pid = pid; result->uid = before.pbi_uid;
    result->start_seconds = before.pbi_start_tvsec;
    result->start_microseconds = before.pbi_start_tvusec;
    return 0;
}

static int within(const char *path, const char *root) {
    size_t length = strlen(root);
    return strncmp(path, root, length) == 0 && (path[length] == 0 || path[length] == '/');
}

static int same_identity(const amplifier_software_use *a, const amplifier_software_use *b) {
    return a->pid == b->pid && a->uid == b->uid && a->start_seconds == b->start_seconds &&
        a->start_microseconds == b->start_microseconds;
}

/* The pinned bootstrap interpreter is Python 3.13. Only its arguments need
 * inspecting; unrelated programs' private arguments are neither read nor kept. */
static int python_interpreter(const char *path) {
    const char *name = strrchr(path, '/'); name = name ? name + 1 : path;
    return strcmp(name, "python3.13") == 0 || strcmp(name, "python3") == 0 ||
        strcmp(name, "Python") == 0;
}

static int bootstrap_argument(pid_t pid, const char *bootstrap, int *matches) {
    *matches = 0;
    int query[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t capacity = AMPLIFIER_ARG_LIMIT;
    char *bytes = malloc(capacity);
    if (!bytes) return ENOMEM;
    errno = 0;
    if (sysctl(query, 3, bytes, &capacity, NULL, 0) != 0) {
        int error = errno ? errno : EIO; free(bytes); return error;
    }
    if (capacity <= sizeof(int) || capacity >= AMPLIFIER_ARG_LIMIT) { free(bytes); return EOVERFLOW; }
    int argc = 0; memcpy(&argc, bytes, sizeof(argc));
    if (argc < 1 || argc > 4096) { free(bytes); return EINVAL; }
    char *cursor = bytes + sizeof(argc), *end = bytes + capacity;
    char *terminator = memchr(cursor, 0, (size_t)(end - cursor));
    if (!terminator) { free(bytes); return EINVAL; }
    cursor = terminator + 1; /* Kernel executable path precedes argv. */
    while (cursor < end && *cursor == 0) cursor++;
    for (int index = 0; index < argc; index++) {
        if (cursor >= end || !(terminator = memchr(cursor, 0, (size_t)(end - cursor)))) {
            free(bytes); return EINVAL;
        }
        if (strcmp(cursor, bootstrap) == 0) *matches = 1;
        cursor = terminator + 1;
    }
    /* Never parse environment entries, publish args, or retain this buffer. */
    memset(bytes, 0, capacity); free(bytes); return 0;
}

int amplifier_process_software_use(int32_t pid, const char *app_bundle,
                                   const char *installer_bundle, const char *bootstrap,
                                   amplifier_software_use *result) {
    if (!result || !app_bundle || !installer_bundle || !bootstrap ||
        app_bundle[0] != '/' || installer_bundle[0] != '/' || bootstrap[0] != '/') return EINVAL;
    char path[PROC_PIDPATHINFO_MAXSIZE], after_path[PROC_PIDPATHINFO_MAXSIZE];
    int error = amplifier_process_identity(pid, path, sizeof(path), result);
    if (error) return error;
    int use = within(path, app_bundle) ? 1 : (within(path, installer_bundle) ? 2 : 0);
    if (!use && python_interpreter(path)) {
        int matches = 0;
        error = bootstrap_argument(pid, bootstrap, &matches);
        if (!error && matches) use = 3;
    }
    amplifier_software_use after;
    int observed = amplifier_process_identity(pid, after_path, sizeof(after_path), &after);
    if (observed) return observed;
    if (!same_identity(result, &after) || strcmp(path, after_path) != 0) return EAGAIN;
    if (error) return error;
    result->use = use;
    return 0;
}

int amplifier_shared_software_use(amplifier_software_use *result) {
    if (!result) return EINVAL;
    memset(result, 0, sizeof(*result));
    pid_t *pids = calloc(AMPLIFIER_PROCESS_LIMIT, sizeof(*pids));
    if (!pids) return ENOMEM;
    int capacity = AMPLIFIER_PROCESS_LIMIT * (int)sizeof(*pids);
    errno = 0;
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, capacity);
    if (bytes <= 0 || bytes >= capacity || bytes % sizeof(*pids) != 0) {
        int error = bytes >= capacity ? EOVERFLOW : (errno ? errno : EIO);
        free(pids); return error;
    }
    double deadline = now() + 5.0;
    int count = bytes / (int)sizeof(*pids), status = 0;
    for (int index = 0; index < count; index++) {
        if (pids[index] <= 0) continue;
        if (now() > deadline) { status = ETIMEDOUT; break; }
        amplifier_software_use current;
        status = amplifier_process_software_use(pids[index], "/Applications/Amplifier.app",
            "/Library/Application Support/Amplifier Installer/Amplifier Installer.app",
            "/Library/Application Support/Amplifier Installer/Amplifier Installer.app/Contents/Resources/amplifier-unified-bootstrap.pyz",
            &current);
        if (status == ESRCH) { status = 0; continue; }
        if (status) break; /* Inaccessible/changed identity is not proof of absence. */
        if (current.use) { *result = current; status = EBUSY; break; }
    }
    free(pids); return status;
}
#else
int amplifier_run_helper(const char *executable, char *const argv[], char *const env[],
                         const char *directory, const char *log, const char *pid_file,
                         double timeout, amplifier_helper_result *result) { return ENOTSUP; }
int amplifier_process_identity(int32_t pid, char *path, uint32_t capacity,
                               amplifier_software_use *result) { return ENOTSUP; }
int amplifier_process_software_use(int32_t pid, const char *app_bundle,
                                   const char *installer_bundle, const char *bootstrap,
                                   amplifier_software_use *result) { return ENOTSUP; }
int amplifier_shared_software_use(amplifier_software_use *result) { return ENOTSUP; }
#endif
