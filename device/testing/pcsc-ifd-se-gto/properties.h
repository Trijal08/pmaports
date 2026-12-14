/* Android's cutils/properties.h, reduced to what libse-gto uses: it records a
 * "cold reset needed" hint in a system property, which has no Linux
 * equivalent; log it instead. */
#pragma once
#include <syslog.h>
static inline int property_set(const char *key, const char *value)
{
	syslog(LOG_NOTICE, "se-gto: %s=%s", key, value);
	return 0;
}
