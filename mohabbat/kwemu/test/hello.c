#include <stdio.h>
#include <sys/utsname.h>
#include <time.h>

int main(int argc, char **argv) {
    struct utsname u;
    uname(&u);
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    printf("Hello from %s %s! argc=%d", u.sysname, u.machine, argc);
    for (int i = 1; i < argc; i++) {
        printf(" arg[%d]=%s", i, argv[i]);
    }
    printf(" sec=%lld\n", (long long)ts.tv_sec);
    return 42;
}
