/* The few POSIX names the test programs use, for MSVC. Force-included. */
#ifndef VELOX_TEST_COMPAT_H
#define VELOX_TEST_COMPAT_H

#ifndef COBJMACROS
#define COBJMACROS
#endif
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <psapi.h>
#include <fcntl.h>
#include <io.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>

#pragma comment(lib, "psapi.lib")

typedef long long ssize_t;

#define open(path, flags) _open((path), (flags) | _O_BINARY)
#define fstat _fstat64
#define stat _stat64

/* Only one thread reads through each descriptor. */
static __inline ssize_t pread(int fd, void *buffer, size_t length, long long offset)
{
    if (_lseeki64(fd, offset, SEEK_SET) < 0)
        return -1;
    return _read(fd, buffer, length > 0x40000000u ? 0x40000000u : (unsigned)length);
}

static __inline int usleep(unsigned long microseconds)
{
    Sleep(microseconds / 1000);
    return 0;
}

#define CLOCK_MONOTONIC 1
static __inline int clock_gettime(int clock, struct timespec *out)
{
    LARGE_INTEGER count, frequency;
    (void)clock;
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&count);
    out->tv_sec = count.QuadPart / frequency.QuadPart;
    out->tv_nsec = (long)((count.QuadPart % frequency.QuadPart) * 1000000000 / frequency.QuadPart);
    return 0;
}

#define RUSAGE_SELF 0
struct velox_timeval {
    long long tv_sec, tv_usec;
};
struct rusage {
    struct velox_timeval ru_utime, ru_stime;
};
static __inline struct velox_timeval velox_filetime(FILETIME time)
{
    unsigned long long us =
        (((unsigned long long)time.dwHighDateTime << 32) | time.dwLowDateTime) / 10;
    struct velox_timeval out = {(long long)(us / 1000000), (long long)(us % 1000000)};
    return out;
}
static __inline int getrusage(int who, struct rusage *usage)
{
    FILETIME created, exited, kernel, user;
    (void)who;
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user))
        return -1;
    usage->ru_utime = velox_filetime(user);
    usage->ru_stime = velox_filetime(kernel);
    return 0;
}

#endif
