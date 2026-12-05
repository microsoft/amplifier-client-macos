#ifndef AMPLIFIER_HOST_PROCESS_H
#define AMPLIFIER_HOST_PROCESS_H
#include <stdint.h>
typedef struct {
    int32_t pid;
    int32_t status;
    int32_t timed_out;
    int32_t settled;
} amplifier_helper_result;
/* Only for transient helpers. Never use for host/service registration. */
int amplifier_run_helper(const char *executable, char *const argv[], char *const env[],
                         const char *directory, const char *log, const char *pid_file,
                         double timeout, amplifier_helper_result *result);

/* Fixed, per-call refusal facts. They carry no process identity or raw text. */
enum amplifier_software_site {
    AMPLIFIER_SCAN_NONE, AMPLIFIER_SCAN_INPUT, AMPLIFIER_SCAN_PROCESS_LIST,
    AMPLIFIER_SCAN_LIST_BOUND, AMPLIFIER_SCAN_ALLOCATION, AMPLIFIER_SCAN_DEADLINE,
    AMPLIFIER_SCAN_BSD_BEFORE, AMPLIFIER_SCAN_FIRST_PATH, AMPLIFIER_SCAN_BSD_AFTER_FIRST,
    AMPLIFIER_SCAN_IDENTITY_AFTER_FIRST, AMPLIFIER_SCAN_SECOND_PATH,
    AMPLIFIER_SCAN_PATH_CONSISTENCY, AMPLIFIER_SCAN_BSD_FINAL, AMPLIFIER_SCAN_IDENTITY_FINAL,
    AMPLIFIER_SCAN_BOOTSTRAP_ARGUMENTS, AMPLIFIER_SCAN_ARGUMENT_BOUND,
    AMPLIFIER_SCAN_ARGUMENT_SHAPE, AMPLIFIER_SCAN_IDENTITY_RECHECK, AMPLIFIER_SCAN_CONSUMER,
    AMPLIFIER_SCAN_EXECUTION_READ, AMPLIFIER_SCAN_EXECUTION_CHANGED,
    AMPLIFIER_SCAN_PLATFORM_READ, AMPLIFIER_SCAN_PLATFORM_ADMISSION
};
enum amplifier_software_recheck {
    AMPLIFIER_RECHECK_NONE, AMPLIFIER_RECHECK_SAME_LIVE, AMPLIFIER_RECHECK_GONE,
    AMPLIFIER_RECHECK_CHANGED, AMPLIFIER_RECHECK_REFUSED
};
enum amplifier_software_platform_phase {
    AMPLIFIER_PLATFORM_NONE, AMPLIFIER_PLATFORM_BEFORE_ARGUMENTS, AMPLIFIER_PLATFORM_AFTER_ARGUMENTS
};
typedef struct {
    int32_t phase, observed;
    int32_t platform_binary, signed_code, valid, debugged;
} amplifier_software_platform_facts;
typedef struct {
    /* Error is an allowlisted errno, 0 for none or -1 for other. */
    int32_t site, error;
    /* Only an already-performed BSD identity read after a path refusal. */
    int32_t path_recheck, path_recheck_error;
} amplifier_software_read_refusal;
typedef struct {
    /* Observation only: neither fact changes the operation's returned errno. */
    amplifier_software_read_refusal origin, final_read;
    int32_t final_identity;
    /* Exceptional opaque-platform proof; the original path refusal remains. */
    amplifier_software_read_refusal supplemental;
    amplifier_software_platform_facts platform;
} amplifier_software_scan_refusal;
const char *amplifier_software_site_name(int32_t site);
const char *amplifier_software_errno_name(int32_t error);
const char *amplifier_software_recheck_name(int32_t recheck);
const char *amplifier_software_platform_phase_name(int32_t phase);
const char *amplifier_software_predicate_name(int32_t observed, int32_t value);
/* Fixed projection of an already-read status; no read or admission decision. */
void amplifier_software_platform_observation(uint32_t flags, int32_t phase,
                                             amplifier_software_platform_facts *facts);
/* A path/argument ESRCH is not exit proof. Use only an already-read BSD
 * identity status; callers retain precedence for other final-read failures. */
int amplifier_software_read_status(int32_t error, int32_t identity_status);

/* Kernel witnesses, never printed or persisted. These pure decisions are also
 * exercised by native tests; they perform no reads and grant no authority alone. */
typedef struct {
    int32_t pid;
    uint32_t uid;
    uint64_t start_seconds, start_microseconds, uniqueid;
    int32_t idversion;
} amplifier_software_execution;
int amplifier_software_same_execution(const amplifier_software_execution *before,
                                      const amplifier_software_execution *after);
int amplifier_software_platform_status(uint32_t flags);

/* Read-only live identity. A PID is never permission to signal a process. */
typedef struct {
    int32_t pid;
    uint32_t uid;
    uint64_t start_seconds;
    uint64_t start_microseconds;
    /* 0: unrelated, 1: app bundle, 2: Installer bundle, 3: bootstrap child. */
    int32_t use;
    amplifier_software_scan_refusal refusal;
} amplifier_software_use;
/* Returns errno; ESRCH means the original process has exited. */
int amplifier_process_identity(int32_t pid, char *path, uint32_t capacity,
                               amplifier_software_use *result);
/* Read-only single-process seam, also used by native tests. No args leave it. */
int amplifier_process_software_use(int32_t pid, const char *app_bundle,
                                   const char *installer_bundle, const char *bootstrap,
                                   amplifier_software_use *result);
/* Exact installed bundles and bootstrap only. 0 is clear; EBUSY names live use. */
int amplifier_shared_software_use(amplifier_software_use *result);
#endif
