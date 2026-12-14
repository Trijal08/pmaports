/* Android's log/log.h, mapped onto syslog for libse-gto's log_stderr(). */
#pragma once
#include <syslog.h>
#define ALOGD(...) syslog(LOG_DEBUG, __VA_ARGS__)
#define ALOGI(...) syslog(LOG_INFO, __VA_ARGS__)
#define ALOGW(...) syslog(LOG_WARNING, __VA_ARGS__)
#define ALOGE(...) syslog(LOG_ERR, __VA_ARGS__)
#define ALOGV(...) do { } while (0)
