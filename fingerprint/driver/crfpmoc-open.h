/*
 * SPDX-License-Identifier: LGPL-2.1-or-later
 *
 * ChromeOS fingerprint reader open retry policy
 * Copyright (C) 2026 HP Pro c640 Linux Enablement Contributors
 */

#pragma once

#include <gio/gio.h>
#include "crfpmoc-proto-structs.h"

/* Allow the EC/FPMCU channel to settle after S3. Healthy opens incur no
 * delay. The limit bounds the time spent waiting between attempts. */
#define CRFPMOC_OPEN_MAX_RETRIES    8
#define CRFPMOC_OPEN_RETRY_DELAY_MS 500

static inline gboolean
crfpmoc_open_should_retry (const GError *error,
                          guint         retries,
                          gboolean      cancelled)
{
  if (!error || cancelled || retries >= CRFPMOC_OPEN_MAX_RETRIES)
    return FALSE;

  return g_error_matches (error, G_FILE_ERROR, G_FILE_ERROR_IO) ||
         g_error_matches (error, G_FILE_ERROR, G_FILE_ERROR_INTR) ||
         g_error_matches (error, G_IO_ERROR, G_IO_ERROR_BUSY) ||
         g_error_matches (error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT) ||
         g_error_matches (error, G_IO_ERROR, G_IO_ERROR_WOULD_BLOCK) ||
         g_error_matches (error, FP_DEVICE_ERROR, FP_DEVICE_ERROR_BUSY);
}
