#include "HostProcess.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Required root-authority cases use this known live executable, not an assumed
 * classification of every process in the hosted runner. The separate all-PID
 * observation preserves refusal/unknown; only an installed removal can qualify
 * the real deletion boundary. No target is installed or process signalled. */
static int known_process_checks(void) {
    char path[4096], unrelated[4096];
    amplifier_software_use identity = {0};
    if (amplifier_process_identity(getpid(), path, sizeof(path), &identity) != 0 ||
        identity.pid != getpid() || identity.uid != getuid() ||
        !identity.start_seconds || identity.start_microseconds >= 1000000) return 1;
    int length = snprintf(unrelated, sizeof(unrelated), "%s-not-selected", path);
    if (length < 0 || (size_t)length >= sizeof(unrelated)) return 1;
    for (int expected = 0; expected <= 2; expected++) {
        amplifier_software_use result = {0};
        int status = amplifier_process_software_use(getpid(),
            expected == 1 ? path : unrelated, expected == 2 ? path : unrelated,
            "/nonexistent-synthetic-bootstrap", &result);
        if (status != 0 || result.use != expected || result.pid != identity.pid ||
            result.uid != identity.uid || result.start_seconds != identity.start_seconds ||
            result.start_microseconds != identity.start_microseconds) return 1;
    }
    puts("Root process classification passed: known app use, helper use and unrelated executable.");
    return 0;
}
int main(void) {
    const char *actions = getenv("GITHUB_ACTIONS");
    const char *environment = getenv("RUNNER_ENVIRONMENT");
    if (getuid() != 0 || geteuid() != 0 || !actions || strcmp(actions, "true") ||
        !environment || strcmp(environment, "github-hosted")) return 2;
    if (known_process_checks() != 0) {
        fputs("Required root process classification failed.\n", stderr);
        return 1;
    }
    amplifier_software_use result;
    int status = amplifier_shared_software_use(&result);
    if ((status == 0 && (result.pid || result.uid || result.use ||
                         result.start_seconds || result.start_microseconds)) ||
        (status == EBUSY && (result.pid <= 0 || result.use < 1 || result.use > 3 ||
                            !result.start_seconds || result.start_microseconds >= 1000000))) {
        fputs("Hosted scan returned an invalid success or consumer record.\n", stderr);
        return 1;
    }
    if (status != 0) {
        const amplifier_software_scan_refusal *facts = &result.refusal;
        const amplifier_software_platform_facts *platform = &facts->platform;
        fprintf(stderr, "Hosted process observation: absence NOT QUALIFIED "
            "(status %s; origin %s/%s; path-recheck %s/%s; final-identity %s; "
            "final-read %s/%s; final-path-recheck %s/%s; supplemental %s/%s; "
            "platform-phase %s; platform %s; signed %s; valid %s; debugged %s).\n",
            amplifier_software_errno_name(status),
            amplifier_software_site_name(facts->origin.site), amplifier_software_errno_name(facts->origin.error),
            amplifier_software_recheck_name(facts->origin.path_recheck), amplifier_software_errno_name(facts->origin.path_recheck_error),
            amplifier_software_recheck_name(facts->final_identity),
            amplifier_software_site_name(facts->final_read.site), amplifier_software_errno_name(facts->final_read.error),
            amplifier_software_recheck_name(facts->final_read.path_recheck), amplifier_software_errno_name(facts->final_read.path_recheck_error),
            amplifier_software_site_name(facts->supplemental.site), amplifier_software_errno_name(facts->supplemental.error),
            amplifier_software_platform_phase_name(platform->phase),
            amplifier_software_predicate_name(platform->observed, platform->platform_binary),
            amplifier_software_predicate_name(platform->observed, platform->signed_code),
            amplifier_software_predicate_name(platform->observed, platform->valid),
            amplifier_software_predicate_name(platform->observed, platform->debugged));
        /* Unknown is the specified safe product result. It is not absence,
         * an unrelated-process claim, or installed-removal acceptance. The
         * Swift owner tests require every such result to refuse removal. */
        return 0;
    }
    puts("Hosted process observation: no installed app/helper/bootstrap consumer at this observation; no installed removal performed.");
    return 0;
}
