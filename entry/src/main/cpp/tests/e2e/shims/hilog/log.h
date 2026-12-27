#pragma once

// Minimal host shim for OpenHarmony <hilog/log.h> used when compiling native
// PrismPlayer C++ subsystems on macOS with Apple Clang (-std=c++17 -Wall -Wextra).

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    LOG_TYPE_MIN = 0,
    LOG_APP = 0,
    LOG_INIT = 1,
    LOG_CORE = 3,
    LOG_KMSG = 4,
    LOG_TYPE_MAX
} LogType;

typedef enum {
    LOG_LEVEL_MIN = 0,
    LOG_DEBUG = 3,
    LOG_INFO = 4,
    LOG_WARN = 5,
    LOG_ERROR = 6,
    LOG_FATAL = 7,
    LOG_LEVEL_MAX
} LogLevel;

#ifndef LOG_DOMAIN
#define LOG_DOMAIN 0x0000
#endif

#ifndef LOG_TAG
#define LOG_TAG "Prism"
#endif

static inline int OH_LOG_Print(LogType type, LogLevel level, unsigned int domain,
                               const char* tag, const char* fmt, ...) {
    (void)type;
    (void)level;
    (void)domain;
    (void)tag;
    (void)fmt;
    return 0;
}

#define OH_LOG_DEBUG(type, ...) ((void)OH_LOG_Print((type), LOG_DEBUG, LOG_DOMAIN, LOG_TAG, __VA_ARGS__))
#define OH_LOG_INFO(type, ...)  ((void)OH_LOG_Print((type), LOG_INFO,  LOG_DOMAIN, LOG_TAG, __VA_ARGS__))
#define OH_LOG_WARN(type, ...)  ((void)OH_LOG_Print((type), LOG_WARN,  LOG_DOMAIN, LOG_TAG, __VA_ARGS__))
#define OH_LOG_ERROR(type, ...) ((void)OH_LOG_Print((type), LOG_ERROR, LOG_DOMAIN, LOG_TAG, __VA_ARGS__))
#define OH_LOG_FATAL(type, ...) ((void)OH_LOG_Print((type), LOG_FATAL, LOG_DOMAIN, LOG_TAG, __VA_ARGS__))

#ifdef __cplusplus
}
#endif
