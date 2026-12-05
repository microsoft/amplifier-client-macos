#include "HostProcess.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* The ordinary hosted native check runs the production, read-only all-PID
 * scanner with its intended root authority. No signal, account inventory,
 * argument or PID is printed and no installed target is created. */
int main(void) {
    const char *actions = getenv("GITHUB_ACTIONS");
    const char *environment = getenv("RUNNER_ENVIRONMENT");
    if (getuid() != 0 || geteuid() != 0 || !actions || strcmp(actions, "true") ||
        !environment || strcmp(environment, "github-hosted")) return 2;
    amplifier_software_use result;
    int status = amplifier_shared_software_use(&result);
    if (status != 0 || result.pid || result.uid || result.use ||
        result.start_seconds || result.start_microseconds) {
        const amplifier_software_scan_refusal *facts = &result.refusal;
        const amplifier_software_platform_facts *platform = &facts->platform;
        fprintf(stderr, "Shared-software root scan did not establish absence "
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
        return 1;
    }
    puts("Shared-software root scan passed; no installed app/helper/bootstrap consumer.");
    return 0;
}
