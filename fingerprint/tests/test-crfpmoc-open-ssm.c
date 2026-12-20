/* SPDX-License-Identifier: LGPL-2.1-or-later
 * SPDX-FileCopyrightText: 2026 HP Pro c640 Linux Enablement Contributors
 *
 * Link with --wrap for ioctl and the emulation check. The device path is
 * /dev/null and every ioctl is intercepted. No host fingerprint keys are used.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <sys/ioctl.h>

#include <glib.h>
#include "fpi-device.h"
#include "crfpmoc.h"
#include "crfpmoc-open.h"
#include "crfpmoc-proto-structs.h"

GType fpi_device_crfpmoc_get_type (void);

typedef enum
{
  FAST, RECOVER, EIO_RECOVER, DENIED, UNSUPPORTED, EXHAUST, CANCEL,
  INFO_RECOVER, INFO_EXHAUST, PROTO_INVALID, INFO_CANCEL, INFO_VERSION,
  MIXED_EXHAUST
} Scenario;
static Scenario scenario;
static gint masks, protocols, infos, resets, emulation_checks, ioctl_fd, info_v3, info_v2;

gboolean
__wrap_fpi_device_emulation_mode_enabled (FpDevice *device)
{
  (void) device;
  g_atomic_int_inc (&emulation_checks);
  return TRUE;
}

int
__wrap_ioctl (int fd, unsigned long request, ...)
{
  va_list args;
  struct crfpmoc_cros_ec_command_v2 *cmd;
  gint attempt;

  g_atomic_int_set (&ioctl_fd, fd);
  if (request == CRFPMOC_CROS_EC_DEV_IOCEVENTMASK_V2)
    {
      attempt = g_atomic_int_add (&masks, 1) + 1;
      if (scenario == DENIED || scenario == UNSUPPORTED || scenario == EXHAUST || scenario == CANCEL ||
          (scenario == MIXED_EXHAUST && attempt == 1) ||
          ((scenario == RECOVER || scenario == EIO_RECOVER) && attempt == 1))
        {
          errno = scenario == DENIED ? EACCES :
                  scenario == UNSUPPORTED ? ENOTTY :
                  scenario == EIO_RECOVER ? EIO : EBUSY;
          return -1;
        }
      return 0;
    }

  g_assert_cmpuint (request, ==, CRFPMOC_CROS_EC_DEV_IOCXCMD_V2);
  va_start (args, request);
  cmd = va_arg (args, struct crfpmoc_cros_ec_command_v2 *);
  va_end (args);
  memset (cmd->data, 0, cmd->insize);
  cmd->result = 0;
  if (cmd->command == CRFPMOC_EC_CMD_GET_PROTOCOL_INFO)
    {
      struct crfpmoc_ec_response_get_protocol_info *info = (void *) cmd->data;
      g_atomic_int_inc (&protocols);
      if (scenario == PROTO_INVALID)
        {
          cmd->result = EC_RES_INVALID_COMMAND;
          return 0;
        }
      info->protocol_versions = GUINT32_TO_LE (8);
      info->max_request_packet_size = GUINT16_TO_LE (256);
      info->max_response_packet_size = GUINT16_TO_LE (256);
      return sizeof (*info);
    }
  if (cmd->command == CRFPMOC_EC_CMD_FP_INFO)
    {
      struct crfpmoc_ec_response_fp_template_info *info =
        (void *) (cmd->data + sizeof (struct crfpmoc_ec_response_fp_sensor_info));
      attempt = g_atomic_int_add (&infos, 1) + 1;
      if (cmd->version == 3)
        g_atomic_int_inc (&info_v3);
      if (cmd->version == 2)
        g_atomic_int_inc (&info_v2);
      if ((scenario == INFO_RECOVER && attempt == 1) ||
          scenario == INFO_EXHAUST || scenario == INFO_CANCEL ||
          (scenario == MIXED_EXHAUST && attempt > 1))
        {
          cmd->result = EC_RES_INVALID_COMMAND;
          return 0;
        }
      if (scenario == INFO_VERSION && cmd->version == 3)
        {
          cmd->result = EC_RES_INVALID_VERSION;
          return 0;
        }
      info->template_size = GUINT32_TO_LE (1024);
      info->template_max = GUINT16_TO_LE (5);
      return cmd->insize;
    }
  if (cmd->command == CRFPMOC_EC_CMD_FP_MODE)
    {
      g_atomic_int_inc (&resets);
      return cmd->insize;
    }
  g_error ("Unexpected EC command %#x", cmd->command);
}

typedef struct
{
  GMainLoop *loop;
  GAsyncResult *result;
  GCancellable *cancellable;
  gint64 first_failure_seen;
} OpenState;

static gboolean
timeout_fail (gpointer unused)
{
  (void) unused;
  g_error ("Open test timed out");
}

static gboolean
cancel_after_backoff_started (gpointer data)
{
  OpenState *state = data;
  if (!(scenario == INFO_CANCEL ? g_atomic_int_get (&infos) : g_atomic_int_get (&masks)))
    return G_SOURCE_CONTINUE;
  if (!state->first_failure_seen)
    state->first_failure_seen = g_get_monotonic_time ();
  if (g_get_monotonic_time () - state->first_failure_seen < 100 * 1000)
    return G_SOURCE_CONTINUE;
  g_cancellable_cancel (state->cancellable);
  return G_SOURCE_REMOVE;
}

static void
open_done (GObject *source, GAsyncResult *result, gpointer data)
{
  OpenState *state = data;
  (void) source;
  state->result = g_object_ref (result);
  g_main_loop_quit (state->loop);
}

static gboolean
quit_loop (gpointer data)
{
  g_main_loop_quit (data);
  return G_SOURCE_REMOVE;
}

static GSource *
add_timer (GMainContext *context, guint milliseconds, GSourceFunc callback, gpointer data)
{
  GSource *source = g_timeout_source_new (milliseconds);
  g_source_set_callback (source, callback, data, NULL);
  g_source_attach (source, context);
  return source;
}

static void
run_case (Scenario test, guint expected_attempts, GIOErrorEnum expected_error)
{
  g_autoptr(GMainContext) context = g_main_context_new ();
  g_autoptr(GMainLoop) loop = g_main_loop_new (context, FALSE);
  g_autoptr(GCancellable) cancellable = g_cancellable_new ();
  g_autoptr(FpDevice) device = NULL;
  g_autoptr(GError) error = NULL;
  GSource *guard, *cancel_timer = NULL;
  OpenState state = { .loop = loop, .cancellable = cancellable };
  gboolean success;

  scenario = test;
  masks = protocols = infos = resets = emulation_checks = info_v3 = info_v2 = 0;
  ioctl_fd = -1;
  device = g_object_new (fpi_device_crfpmoc_get_type (),
                         "fpi-udev-data-misc", "/dev/null", NULL);
  g_main_context_push_thread_default (context);
  guard = add_timer (context, 7000, timeout_fail, NULL);
  if (test == CANCEL || test == INFO_CANCEL)
    cancel_timer = add_timer (context, 10, cancel_after_backoff_started, &state);
  fp_device_open (device, cancellable, open_done, &state);
  g_main_loop_run (loop);
  success = fp_device_open_finish (device, state.result, &error);
  g_clear_object (&state.result);
  if (test == DENIED || test == UNSUPPORTED || test == EXHAUST || test == CANCEL || test == INFO_EXHAUST ||
      test == PROTO_INVALID || test == INFO_CANCEL || test == MIXED_EXHAUST)
    {
      gint fd = g_atomic_int_get (&ioctl_fd);
      g_assert_cmpint (fd, >=, 0);
      errno = 0;
      g_assert_cmpint (fcntl (fd, F_GETFD), ==, -1);
      g_assert_cmpint (errno, ==, EBADF);
    }
  if (cancel_timer)
    {
      g_source_destroy (cancel_timer);
      g_source_unref (cancel_timer);
    }
  if (test == CANCEL || test == INFO_CANCEL)
    {
      GSource *settle = add_timer (context, 650, quit_loop, loop);
      g_main_loop_run (loop);
      g_source_destroy (settle);
      g_source_unref (settle);
    }
  g_source_destroy (guard);
  g_source_unref (guard);
  g_main_context_pop_thread_default (context);

  g_assert_cmpint (g_atomic_int_get (&emulation_checks), >, 0);
  g_assert_cmpint (g_atomic_int_get (&protocols), ==, expected_attempts);
  g_assert_cmpint (g_atomic_int_get (&infos), ==,
                   test == PROTO_INVALID ? 0 : test == INFO_VERSION ? 2 : expected_attempts);
  g_assert_cmpint (g_atomic_int_get (&masks), ==,
                   test == INFO_RECOVER || test == INFO_VERSION || test == MIXED_EXHAUST ? 1 :
                   test == INFO_EXHAUST || test == PROTO_INVALID || test == INFO_CANCEL ? 0 : expected_attempts);
  if (test == INFO_VERSION)
    {
      g_assert_cmpint (g_atomic_int_get (&info_v3), ==, 1);
      g_assert_cmpint (g_atomic_int_get (&info_v2), ==, 1);
    }
  if (test == FAST || test == RECOVER || test == EIO_RECOVER ||
      test == INFO_RECOVER || test == INFO_VERSION)
    {
      g_assert_true (success);
      g_assert_no_error (error);
      g_assert_true (fp_device_close_sync (device, NULL, &error));
      g_assert_no_error (error);
      g_assert_cmpint (g_atomic_int_get (&resets), ==, 1);
    }
  else
    {
      g_assert_false (success);
      if (test == INFO_EXHAUST || test == MIXED_EXHAUST || test == PROTO_INVALID)
        g_assert_error (error, FP_DEVICE_ERROR, FP_DEVICE_ERROR_PROTO);
      else
        g_assert_error (error, G_IO_ERROR, expected_error);
      g_assert_cmpint (g_atomic_int_get (&resets), ==, 0);
    }
}

static void
test_fast (void)
{
  run_case (FAST, 1, 0);
}

static void
test_recover (void)
{
  run_case (RECOVER, 2, 0);
}

static void
test_eio_recover (void)
{
  run_case (EIO_RECOVER, 2, 0);
}

static void
test_unsupported (void)
{
  run_case (UNSUPPORTED, 1, G_IO_ERROR_NOT_SUPPORTED);
}

static void
test_denied (void)
{
  run_case (DENIED, 1, G_IO_ERROR_PERMISSION_DENIED);
}

static void
test_exhaust (void)
{
  run_case (EXHAUST, CRFPMOC_OPEN_MAX_RETRIES + 1, G_IO_ERROR_BUSY);
}

static void
test_cancel (void)
{
  run_case (CANCEL, 1, G_IO_ERROR_CANCELLED);
}

static void
test_info_recover (void)
{
  run_case (INFO_RECOVER, 2, 0);
}
static void
test_info_exhaust (void)
{
  run_case (INFO_EXHAUST, CRFPMOC_OPEN_MAX_RETRIES + 1, 0);
}
static void
test_proto_invalid (void)
{
  run_case (PROTO_INVALID, 1, 0);
}
static void
test_info_cancel (void)
{
  run_case (INFO_CANCEL, 1, G_IO_ERROR_CANCELLED);
}
static void
test_info_version (void)
{
  run_case (INFO_VERSION, 1, 0);
}
static void
test_mixed_exhaust (void)
{
  run_case (MIXED_EXHAUST, CRFPMOC_OPEN_MAX_RETRIES + 1, 0);
}

int
main (int argc, char **argv)
{
  g_test_init (&argc, &argv, NULL);
  g_test_add_func ("/crfpmoc/open-ssm/fast", test_fast);
  g_test_add_func ("/crfpmoc/open-ssm/recover", test_recover);
  g_test_add_func ("/crfpmoc/open-ssm/eio-recover", test_eio_recover);
  g_test_add_func ("/crfpmoc/open-ssm/unsupported", test_unsupported);
  g_test_add_func ("/crfpmoc/open-ssm/denied", test_denied);
  g_test_add_func ("/crfpmoc/open-ssm/exhaust", test_exhaust);
  g_test_add_func ("/crfpmoc/open-ssm/cancel", test_cancel);
  g_test_add_func ("/crfpmoc/open-ssm/info-invalid-command-recover", test_info_recover);
  g_test_add_func ("/crfpmoc/open-ssm/info-invalid-command-exhaust", test_info_exhaust);
  g_test_add_func ("/crfpmoc/open-ssm/protocol-invalid-command-terminal", test_proto_invalid);
  g_test_add_func ("/crfpmoc/open-ssm/info-invalid-command-cancel", test_info_cancel);
  g_test_add_func ("/crfpmoc/open-ssm/info-version-fallback", test_info_version);
  g_test_add_func ("/crfpmoc/open-ssm/shared-budget-exhaust", test_mixed_exhaust);
  return g_test_run ();
}
