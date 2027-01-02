/*
 * The Metal shader cache of libplacebo-10, against the static libplacebo of a
 * macOS build: a hit keeps the entry, and a device with other capabilities
 * does not get it.
 *
 * usage: mtl_cache
 * Exits non-zero on any unexpected result.
 */
#include <libplacebo/cache.h>
#include <libplacebo/log.h>
#include <libplacebo/metal.h>
#include <stdio.h>
#include <stdlib.h>

static int failures;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    failures += !ok;
}

static void make_pass(pl_gpu gpu)
{
    pl_pass pass = pl_pass_create(gpu, pl_pass_params(
        .type = PL_PASS_COMPUTE,
        .glsl_shader =
            "#version 450\n"
            "layout(local_size_x = 8) in;\n"
            "void main() {}\n",
    ));
    check(pass != NULL, "compute pass");
    pl_pass_destroy(gpu, &pass);
}

// The subgroup size of the device is returned, it differs with the capabilities
static int run(pl_log log, pl_cache cache, int baseline)
{
    if (baseline)
        setenv("PL_MTL_BASELINE_GPU", "1", 1);
    else
        unsetenv("PL_MTL_BASELINE_GPU");
    pl_mtl mtl = pl_mtl_create(log, NULL);
    if (!mtl) {
        fprintf(stderr, "no Metal device\n");
        exit(2);
    }
    const int subgroup_size = (int) mtl->gpu->glsl.subgroup_size;
    pl_gpu_set_cache(mtl->gpu, cache);
    make_pass(mtl->gpu);
    pl_mtl_destroy(&mtl);
    return subgroup_size;
}

int main(void)
{
    pl_log log = pl_log_create(PL_API_VER, pl_log_params(
        .log_cb = pl_log_color,
        .log_level = PL_LOG_ERR,
    ));
    pl_cache cache = pl_cache_create(pl_cache_params(.log = log));

    const int full = run(log, cache, 0);
    check(pl_cache_objects(cache) == 1, "a translated shader is cached");
    run(log, cache, 0);
    check(pl_cache_objects(cache) == 1, "a hit keeps the cached shader");

    const int baseline = run(log, cache, 1);
    if (full != baseline) {
        check(pl_cache_objects(cache) == 2, "other device capabilities use another entry");
    } else {
        printf("skip the device has no optional capabilities\n");
    }

    pl_cache_destroy(&cache);
    pl_log_destroy(&log);
    printf("mtl_cache: %s\n", failures ? "FAILED" : "all checks passed");
    return failures != 0;
}
