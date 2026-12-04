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

/* Read-only live identity. A PID is never permission to signal a process. */
typedef struct {
    int32_t pid;
    uint32_t uid;
    uint64_t start_seconds;
    uint64_t start_microseconds;
    /* 0: unrelated, 1: app bundle, 2: Installer bundle, 3: bootstrap child. */
    int32_t use;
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
