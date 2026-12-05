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
    case AMPLIFIER_SCAN_EXECUTION_READ: return "execution-read";
    case AMPLIFIER_SCAN_EXECUTION_CHANGED: return "execution-changed";
    case AMPLIFIER_SCAN_PLATFORM_READ: return "platform-read";
    case AMPLIFIER_SCAN_PLATFORM_ADMISSION: return "platform-admission";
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

const char *amplifier_software_platform_phase_name(int32_t phase) {
    switch (phase) {
    case AMPLIFIER_PLATFORM_NONE: return "none";
    case AMPLIFIER_PLATFORM_BEFORE_ARGUMENTS: return "before-arguments";
    case AMPLIFIER_PLATFORM_AFTER_ARGUMENTS: return "after-arguments";
    default: return "other";
    }
}

const char *amplifier_software_predicate_name(int32_t observed, int32_t value) {
    if (observed == 0) return "unobserved";
    if (observed != 1) return "other";
    return value == 0 ? "false" : value == 1 ? "true" : "other";
}

void amplifier_software_platform_observation(uint32_t flags, int32_t phase,
                                             amplifier_software_platform_facts *facts) {
    *facts = (amplifier_software_platform_facts) {
        .phase = phase, .observed = 1,
        .platform_binary = !!(flags & 0x04000000U), .signed_code = !!(flags & 0x20000000U),
        .valid = !!(flags & 0x00000001U), .debugged = !!(flags & 0x10000000U)
    };
}

int amplifier_software_read_status(int32_t error, int32_t identity_status) {
    if (identity_status == ESRCH) return ESRCH;
    return error == ESRCH ? EIO : error;
}

int amplifier_software_same_execution(const amplifier_software_execution *before,
                                      const amplifier_software_execution *after) {
    return before && after && before->pid > 0 && before->uniqueid && before->idversion &&
        before->start_seconds && before->start_microseconds < 1000000 &&
        before->pid == after->pid && before->uid == after->uid &&
        before->start_seconds == after->start_seconds &&
        before->start_microseconds == after->start_microseconds &&
        before->uniqueid == after->uniqueid && before->idversion == after->idversion;
}

/* XNU cs_blobs.h: CS_VALID, CS_PLATFORM_BINARY, CS_SIGNED, CS_DEBUGGED.
 * Platform-by-path alone is not platform-code authority. */
int amplifier_software_platform_status(uint32_t flags) {
    const uint32_t required = 0x00000001U | 0x04000000U | 0x20000000U;
    return (flags & required) == required && !(flags & 0x10000000U) ? 0 : EPERM;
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

/* Read-only csops ABI (XNU bsd/sys/codesign.h, CS_OPS_STATUS = 0).
 * Neither this header nor proc_info_private.h is required in the public SDK. */
extern int csops(pid_t, unsigned int, void *, size_t);

/* XNU proc_info_private.h declares this 56-byte structure API. Keep only its
 * stable layout here and refuse any unsupported/short result.
 * p_idversion changes at exec; p_uniqueid distinguishes PID reuse. */
struct amplifier_kernel_execution {
    uint8_t uuid[16];
    uint64_t uniqueid, parent_uniqueid;
    int32_t idversion, parent_idversion;
    uint64_t reserved[2];
};
_Static_assert(sizeof(struct amplifier_kernel_execution) == 56, "kernel execution ABI");
struct amplifier_kernel_bsd_execution {
    struct proc_bsdinfo bsd;
    struct amplifier_kernel_execution execution;
};
_Static_assert(sizeof(struct amplifier_kernel_bsd_execution) == sizeof(struct proc_bsdinfo) + 56,
               "combined kernel execution ABI");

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

/* Flavor 18 reads BSD + exec identity from one kernel-held process reference.
 * A failed epoch read is never exit proof without a confirming BSD read.
 * Nothing about a pathname is inferred. */
static int execution_info(pid_t pid, amplifier_software_execution *result,
                          struct proc_bsdinfo *bsd) {
    struct amplifier_kernel_bsd_execution value;
    errno = 0;
    int count = proc_pidinfo(pid, 18, 0, &value, sizeof(value));
    if (count != sizeof(value)) {
        int error = errno ? errno : EIO;
        struct proc_bsdinfo recheck;
        return amplifier_software_read_status(error, process_info(pid, &recheck));
    }
    if (value.bsd.pbi_status == SZOMB) return ESRCH;
    if (value.bsd.pbi_pid != (uint32_t)pid) return EAGAIN;
    *result = (amplifier_software_execution) {
        .pid = pid, .uid = value.bsd.pbi_uid,
        .start_seconds = value.bsd.pbi_start_tvsec, .start_microseconds = value.bsd.pbi_start_tvusec,
        .uniqueid = value.execution.uniqueid, .idversion = value.execution.idversion
    };
    if (bsd) *bsd = value.bsd;
    return amplifier_software_same_execution(result, result) ? 0 : EIO;
}

static int process_identity(int32_t pid, char *path, uint32_t capacity,
                             amplifier_software_use *result,
                             amplifier_software_execution *execution) {
    if (!result || !path || pid <= 0 || capacity < PROC_PIDPATHINFO_MAXSIZE)
        return refusal(result, AMPLIFIER_SCAN_INPUT, EINVAL);
    memset(result, 0, sizeof(*result)); path[0] = 0;
    struct proc_bsdinfo before, after;
    int error = execution ? execution_info(pid, execution, &before) : process_info(pid, &before);
    if (error) return refusal(result, execution ? AMPLIFIER_SCAN_EXECUTION_READ : AMPLIFIER_SCAN_BSD_BEFORE, error);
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

int amplifier_process_identity(int32_t pid, char *path, uint32_t capacity,
                               amplifier_software_use *result) {
    return process_identity(pid, path, capacity, result, NULL);
}

static int within(const char *path, const char *root) {
    size_t length = strlen(root);
    return strncmp(path, root, length) == 0 && (path[length] == 0 || path[length] == '/');
}

static int same_identity(const amplifier_software_use *a, const amplifier_software_use *b) {
    return a->pid == b->pid && a->uid == b->uid && a->start_seconds == b->start_seconds &&
        a->start_microseconds == b->start_microseconds;
}

/* Readable unrelated paths need no argument read except these interpreters.
 * An opaque, positively authenticated Apple platform image additionally needs
 * exact bootstrap exclusion below. Neither route returns or retains arguments. */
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
    int error = 0;
    errno = 0;
    if (sysctl(query, 3, bytes, &capacity, NULL, 0) != 0) {
        error = refusal(result, AMPLIFIER_SCAN_BOOTSTRAP_ARGUMENTS, errno ? errno : EIO);
        goto done;
    }
    if (capacity <= sizeof(int) || capacity >= AMPLIFIER_ARG_LIMIT) {
        error = refusal(result, AMPLIFIER_SCAN_ARGUMENT_BOUND, EOVERFLOW); goto done;
    }
    int argc = 0; memcpy(&argc, bytes, sizeof(argc));
    if (argc < 1 || argc > 4096) { error = refusal(result, AMPLIFIER_SCAN_ARGUMENT_SHAPE, EINVAL); goto done; }
    char *cursor = bytes + sizeof(argc), *end = bytes + capacity;
    char *terminator = memchr(cursor, 0, (size_t)(end - cursor));
    if (!terminator) { error = refusal(result, AMPLIFIER_SCAN_ARGUMENT_SHAPE, EINVAL); goto done; }
    cursor = terminator + 1; /* Kernel executable path precedes argv. */
    while (cursor < end && *cursor == 0) cursor++;
    for (int index = 0; index < argc; index++) {
        if (cursor >= end || !(terminator = memchr(cursor, 0, (size_t)(end - cursor)))) {
            error = refusal(result, AMPLIFIER_SCAN_ARGUMENT_SHAPE, EINVAL); goto done;
        }
        if (strcmp(cursor, bootstrap) == 0) *matches = 1;
        cursor = terminator + 1;
    }
done: {
    /* Also erase a partial/error result; never parse environment entries or
     * publish arguments. The allocation and original read limit stay 1 MiB. */
    volatile char *erase = bytes;
    for (size_t index = 0; index < AMPLIFIER_ARG_LIMIT; index++) erase[index] = 0;
    free(bytes); return error;
    }
}

static int platform_status(pid_t pid, int phase, amplifier_software_use *result) {
    uint32_t flags = 0;
    errno = 0;
    if (csops(pid, 0, &flags, sizeof(flags)) != 0) {
        int error = refusal(result, AMPLIFIER_SCAN_PLATFORM_READ, errno ? errno : EIO);
        result->refusal.platform.phase = phase;
        return error;
    }
    int error = amplifier_software_platform_status(flags);
    if (error) {
        refusal(result, AMPLIFIER_SCAN_PLATFORM_ADMISSION, error);
        amplifier_software_platform_observation(flags, phase, &result->refusal.platform);
    }
    return error;
}

/* ENOENT did not classify this process. Positive kernel platform-code status
 * excludes our Developer-ID native/helper images, including old running inodes.
 * The same exec epoch must also exclude the installed bootstrap argument.
 * No signal, fallback pathname, process name or argv-based native identity. */
static int opaque_platform_use(pid_t pid, const char *bootstrap,
                               const amplifier_software_execution *original,
                               amplifier_software_use *result) {
    amplifier_software_execution before, after;
    amplifier_software_use proof = {0};
    int error = execution_info(pid, &before, NULL);
    if (error || !amplifier_software_same_execution(original, &before)) {
        result->refusal.supplemental.site = error ? AMPLIFIER_SCAN_EXECUTION_READ : AMPLIFIER_SCAN_EXECUTION_CHANGED;
        result->refusal.supplemental.error = diagnostic_errno(error ? error : EAGAIN);
        return error ? error : EAGAIN;
    }
    int matches = 0;
    error = platform_status(pid, AMPLIFIER_PLATFORM_BEFORE_ARGUMENTS, &proof);
    if (!error) error = bootstrap_argument(pid, bootstrap, &matches, &proof);
    if (!error) error = platform_status(pid, AMPLIFIER_PLATFORM_AFTER_ARGUMENTS, &proof);
    result->refusal.supplemental = proof.refusal.origin;
    result->refusal.platform = proof.refusal.platform;
    int observed = execution_info(pid, &after, NULL);
    int same = !observed && amplifier_software_same_execution(original, &after);
    result->refusal.final_identity = recheck_outcome(observed, same);
    if (observed || !same) {
        result->refusal.final_read.site = observed ? AMPLIFIER_SCAN_EXECUTION_READ : AMPLIFIER_SCAN_EXECUTION_CHANGED;
        result->refusal.final_read.error = diagnostic_errno(observed ? observed : EAGAIN);
        return observed ? observed : EAGAIN;
    }
    if (error) return amplifier_software_read_status(error, 0);
    result->pid = original->pid; result->uid = original->uid;
    result->start_seconds = original->start_seconds; result->start_microseconds = original->start_microseconds;
    result->use = matches ? 3 : 0;
    return 0;
}

int amplifier_process_software_use(int32_t pid, const char *app_bundle,
                                   const char *installer_bundle, const char *bootstrap,
                                   amplifier_software_use *result) {
    if (!result || !app_bundle || !installer_bundle || !bootstrap ||
        app_bundle[0] != '/' || installer_bundle[0] != '/' || bootstrap[0] != '/')
        return refusal(result, AMPLIFIER_SCAN_INPUT, EINVAL);
    char path[PROC_PIDPATHINFO_MAXSIZE], after_path[PROC_PIDPATHINFO_MAXSIZE];
    amplifier_software_execution original, final;
    int error = process_identity(pid, path, sizeof(path), result, &original);
    if (error) {
        if (result->refusal.origin.error == ENOENT &&
            (result->refusal.origin.site == AMPLIFIER_SCAN_FIRST_PATH || result->refusal.origin.site == AMPLIFIER_SCAN_SECOND_PATH) &&
            result->refusal.origin.path_recheck == AMPLIFIER_RECHECK_SAME_LIVE)
            return opaque_platform_use(pid, bootstrap, &original, result);
        return error;
    }
    int use = within(path, app_bundle) ? 1 : (within(path, installer_bundle) ? 2 : 0);
    if (!use && python_interpreter(path)) {
        int matches = 0;
        error = bootstrap_argument(pid, bootstrap, &matches, result);
        if (!error && matches) use = 3;
    }
    amplifier_software_use after;
    int observed = process_identity(pid, after_path, sizeof(after_path), &after, &final);
    int same = !observed && same_identity(result, &after) && strcmp(path, after_path) == 0 &&
        amplifier_software_same_execution(&original, &final);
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
