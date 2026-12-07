/* Benchmark-only native resource usage accessor. */
#include <stdint.h>
#include <sys/resource.h>

int rediwm_bench_usage_read(uint64_t *user_us, uint64_t *system_us,
                           uint64_t *peak_kib)
{
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0)
        return -1;
    if (usage.ru_utime.tv_sec < 0 || usage.ru_stime.tv_sec < 0 ||
        usage.ru_utime.tv_usec < 0 || usage.ru_utime.tv_usec >= 1000000 ||
        usage.ru_stime.tv_usec < 0 || usage.ru_stime.tv_usec >= 1000000 ||
        usage.ru_maxrss < 0)
        return -1;
    if ((uint64_t)usage.ru_utime.tv_sec > (UINT64_MAX - (uint64_t)usage.ru_utime.tv_usec) / 1000000 ||
        (uint64_t)usage.ru_stime.tv_sec > (UINT64_MAX - (uint64_t)usage.ru_stime.tv_usec) / 1000000)
        return -1;
    *user_us = (uint64_t)usage.ru_utime.tv_sec * 1000000 + (uint64_t)usage.ru_utime.tv_usec;
    *system_us = (uint64_t)usage.ru_stime.tv_sec * 1000000 + (uint64_t)usage.ru_stime.tv_usec;
    /* Linux and FreeBSD report ru_maxrss in KiB. */
    *peak_kib = (uint64_t)usage.ru_maxrss;
    return 0;
}
