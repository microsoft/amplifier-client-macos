#include "HostProcess.h"
#include <errno.h>

const char *amplifier_software_site_name(int32_t site) {
    switch (site) {
    case AMPLIFIER_SCAN_NONE: return "none";
    case AMPLIFIER_SCAN_INPUT: return "input";
    case AMPLIFIER_SCAN_PROCESS_LIST: return "process-list";
    case AMPLIFIER_SCAN_LIST_BOUND: return "process-list-bound";
    case AMPLIFIER_SCAN_ALLOCATION: return "allocation";
    case AMPLIFIER_SCAN_DEADLINE: return "deadline";
    case AMPLIFIER_SCAN_BSD_BEFORE: return "bsd-before";
    case AMPLIFIER_SCAN_FIRST_PATH: return "first-path";
    case AMPLIFIER_SCAN_BSD_AFTER_FIRST: return "bsd-after-first-path";
    case AMPLIFIER_SCAN_IDENTITY_AFTER_FIRST: return "identity-after-first-path";
    case AMPLIFIER_SCAN_SECOND_PATH: return "second-path";
    case AMPLIFIER_SCAN_PATH_CONSISTENCY: return "path-consistency";
    case AMPLIFIER_SCAN_BSD_FINAL: return "bsd-final";
    case AMPLIFIER_SCAN_IDENTITY_FINAL: return "identity-final";
    case AMPLIFIER_SCAN_BOOTSTRAP_ARGUMENTS: return "bootstrap-arguments";
    case AMPLIFIER_SCAN_ARGUMENT_BOUND: return "argument-bound";
    case AMPLIFIER_SCAN_ARGUMENT_SHAPE: return "argument-shape";
    case AMPLIFIER_SCAN_IDENTITY_RECHECK: return "identity-recheck";
    case AMPLIFIER_SCAN_CONSUMER: return "consumer";
    default: return "other";
    }
}

const char *amplifier_software_errno_name(int32_t error) {
    switch (error) {
    case 0: return "none";
    case EACCES: return "EACCES";
    case EAGAIN: return "EAGAIN";
    case EBUSY: return "EBUSY";
    case EINVAL: return "EINVAL";
    case EIO: return "EIO";
    case ENOENT: return "ENOENT";
    case ENOMEM: return "ENOMEM";
    case ENOTSUP: return "ENOTSUP";
    case EOVERFLOW: return "EOVERFLOW";
    case EPERM: return "EPERM";
    case ESRCH: return "ESRCH";
    case ETIMEDOUT: return "ETIMEDOUT";
    default: return "other";
    }
}

const char *amplifier_software_recheck_name(int32_t recheck) {
    switch (recheck) {
    case AMPLIFIER_RECHECK_NONE: return "none";
    case AMPLIFIER_RECHECK_SAME_LIVE: return "same-live";
    case AMPLIFIER_RECHECK_GONE: return "gone";
    case AMPLIFIER_RECHECK_CHANGED: return "changed";
    case AMPLIFIER_RECHECK_REFUSED: return "read-refused";
    default: return "other";
    }
}

int amplifier_software_read_status(int32_t error, int32_t identity_status) {
    if (identity_status == ESRCH) return ESRCH;
    return error == ESRCH ? EIO : error;
}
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

static int diagnostic_errno(int error) {
    return strcmp(amplifier_software_errno_name(error), "other") ? error : -1;
}

static int refusal(amplifier_software_use *result, int site, int error) {
    if (result) {
        memset(&result->refusal, 0, sizeof(result->refusal));
        result->refusal.origin.site = site;
        result->refusal.origin.error = diagnostic_errno(error);
    }
    return error;
}

static int recheck_outcome(int status, int same) {
    return status == ESRCH ? AMPLIFIER_RECHECK_GONE : status ? AMPLIFIER_RECHECK_REFUSED :
        same ? AMPLIFIER_RECHECK_SAME_LIVE : AMPLIFIER_RECHECK_CHANGED;
}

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
    if (!result || !path || pid <= 0 || capacity < PROC_PIDPATHINFO_MAXSIZE)
        return refusal(result, AMPLIFIER_SCAN_INPUT, EINVAL);
    memset(result, 0, sizeof(*result)); path[0] = 0;
    struct proc_bsdinfo before, after;
    int error = process_info(pid, &before);
    if (error) return refusal(result, AMPLIFIER_SCAN_BSD_BEFORE, error);
    char first[PROC_PIDPATHINFO_MAXSIZE], second[PROC_PIDPATHINFO_MAXSIZE];
    memset(first, 0, sizeof(first)); memset(second, 0, sizeof(second));
    errno = 0;
    int bytes = proc_pidpath(pid, first, sizeof(first));
    if (bytes <= 0) {
        error = errno ? errno : EIO;
        int observed = process_info(pid, &after);
        refusal(result, AMPLIFIER_SCAN_FIRST_PATH, error);
        result->refusal.origin.path_recheck = recheck_outcome(observed, !observed && same_process(&before, &after));
        result->refusal.origin.path_recheck_error = diagnostic_errno(observed);
        return amplifier_software_read_status(error, observed);
    }
    error = process_info(pid, &after);
    if (error) return refusal(result, AMPLIFIER_SCAN_BSD_AFTER_FIRST, error);
    if (!same_process(&before, &after)) return refusal(result, AMPLIFIER_SCAN_IDENTITY_AFTER_FIRST, EAGAIN);
    errno = 0;
    if (proc_pidpath(pid, second, sizeof(second)) <= 0) {
        error = errno ? errno : EIO;
        int observed = process_info(pid, &after);
        refusal(result, AMPLIFIER_SCAN_SECOND_PATH, error);
        result->refusal.origin.path_recheck = recheck_outcome(observed, !observed && same_process(&before, &after));
        result->refusal.origin.path_recheck_error = diagnostic_errno(observed);
        return amplifier_software_read_status(error, observed);
    }
    if (strcmp(first, second) != 0 || first[0] != '/' ||
        strnlen(first, sizeof(first)) >= sizeof(first) - 1)
        return refusal(result, AMPLIFIER_SCAN_PATH_CONSISTENCY, EAGAIN);
    error = process_info(pid, &after);
    if (error) return refusal(result, AMPLIFIER_SCAN_BSD_FINAL, error);
    if (!same_process(&before, &after)) return refusal(result, AMPLIFIER_SCAN_IDENTITY_FINAL, EAGAIN);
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

static int bootstrap_argument(pid_t pid, const char *bootstrap, int *matches,
                              amplifier_software_use *result) {
    *matches = 0;
    int query[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t capacity = AMPLIFIER_ARG_LIMIT;
    char *bytes = malloc(capacity);
    if (!bytes) return refusal(result, AMPLIFIER_SCAN_ALLOCATION, ENOMEM);
    errno = 0;
    if (sysctl(query, 3, bytes, &capacity, NULL, 0) != 0) {
        int error = errno ? errno : EIO; free(bytes);
        return refusal(result, AMPLIFIER_SCAN_BOOTSTRAP_ARGUMENTS, error);
    }
    if (capacity <= sizeof(int) || capacity >= AMPLIFIER_ARG_LIMIT) {
        free(bytes); return refusal(result, AMPLIFIER_SCAN_ARGUMENT_BOUND, EOVERFLOW);
    }
    int argc = 0; memcpy(&argc, bytes, sizeof(argc));
    if (argc < 1 || argc > 4096) { free(bytes); return refusal(result, AMPLIFIER_SCAN_ARGUMENT_SHAPE, EINVAL); }
    char *cursor = bytes + sizeof(argc), *end = bytes + capacity;
    char *terminator = memchr(cursor, 0, (size_t)(end - cursor));
    if (!terminator) { free(bytes); return refusal(result, AMPLIFIER_SCAN_ARGUMENT_SHAPE, EINVAL); }
    cursor = terminator + 1; /* Kernel executable path precedes argv. */
    while (cursor < end && *cursor == 0) cursor++;
    for (int index = 0; index < argc; index++) {
        if (cursor >= end || !(terminator = memchr(cursor, 0, (size_t)(end - cursor)))) {
            free(bytes); return refusal(result, AMPLIFIER_SCAN_ARGUMENT_SHAPE, EINVAL);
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
        app_bundle[0] != '/' || installer_bundle[0] != '/' || bootstrap[0] != '/')
        return refusal(result, AMPLIFIER_SCAN_INPUT, EINVAL);
    char path[PROC_PIDPATHINFO_MAXSIZE], after_path[PROC_PIDPATHINFO_MAXSIZE];
    int error = amplifier_process_identity(pid, path, sizeof(path), result);
    if (error) return error;
    int use = within(path, app_bundle) ? 1 : (within(path, installer_bundle) ? 2 : 0);
    if (!use && python_interpreter(path)) {
        int matches = 0;
        error = bootstrap_argument(pid, bootstrap, &matches, result);
        if (!error && matches) use = 3;
    }
    amplifier_software_use after;
    int observed = amplifier_process_identity(pid, after_path, sizeof(after_path), &after);
    int same = !observed && same_identity(result, &after) && strcmp(path, after_path) == 0;
    if (error) {
        /* Retain the original argument refusal even when this existing final
         * identity read succeeds or determines a different returned status. */
        result->refusal.final_read = after.refusal.origin;
        result->refusal.final_identity = recheck_outcome(observed, same);
    }
    if (observed) {
        if (!error) {
            result->refusal = after.refusal;
            result->refusal.final_identity = recheck_outcome(observed, 0);
        }
        return observed;
    }
    if (!same) {
        if (!error) refusal(result, AMPLIFIER_SCAN_IDENTITY_RECHECK, EAGAIN);
        result->refusal.final_identity = AMPLIFIER_RECHECK_CHANGED;
        return EAGAIN;
    }
    if (error) return amplifier_software_read_status(error, 0);
    result->use = use;
    return 0;
}

int amplifier_shared_software_use(amplifier_software_use *result) {
    if (!result) return EINVAL;
    memset(result, 0, sizeof(*result));
    pid_t *pids = calloc(AMPLIFIER_PROCESS_LIMIT, sizeof(*pids));
    if (!pids) return refusal(result, AMPLIFIER_SCAN_ALLOCATION, ENOMEM);
    int capacity = AMPLIFIER_PROCESS_LIMIT * (int)sizeof(*pids);
    errno = 0;
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, capacity);
    if (bytes <= 0 || bytes >= capacity || bytes % sizeof(*pids) != 0) {
        int error = bytes >= capacity ? EOVERFLOW : (errno ? errno : EIO);
        free(pids);
        return refusal(result, bytes <= 0 ? AMPLIFIER_SCAN_PROCESS_LIST : AMPLIFIER_SCAN_LIST_BOUND, error);
    }
    double deadline = now() + 5.0;
    int count = bytes / (int)sizeof(*pids), status = 0;
    for (int index = 0; index < count; index++) {
        if (pids[index] <= 0) continue;
        if (now() > deadline) { status = refusal(result, AMPLIFIER_SCAN_DEADLINE, ETIMEDOUT); break; }
        amplifier_software_use current;
        status = amplifier_process_software_use(pids[index], "/Applications/Amplifier.app",
            "/Library/Application Support/Amplifier Installer/Amplifier Installer.app",
            "/Library/Application Support/Amplifier Installer/Amplifier Installer.app/Contents/Resources/amplifier-unified-bootstrap.pyz",
            &current);
        if (status == ESRCH) { status = 0; continue; }
        if (status) {
            result->refusal = current.refusal;
            break; /* Inaccessible/changed identity is not proof of absence. */
        }
        if (current.use) { *result = current; status = refusal(result, AMPLIFIER_SCAN_CONSUMER, EBUSY); break; }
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
