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
#endif
