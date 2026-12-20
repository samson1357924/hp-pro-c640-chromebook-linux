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

#include "fp-device-private.h"

typedef enum { PROTOCOL, INFO, MASK } Stage;
typedef enum { NONE, BACKOFF, IN_IOCTL, MASK_COMPLETE } CancelAt;
typedef enum { OK, IO, DEVICE } Outcome;

/* Positive faults are EC results, negative faults are ioctl errno values. */
enum { SHORT_REPLY = EC_RES_COUNT, INVALID_REPLY, ZERO_SIZE, MIXED };
#define LIMIT (CRFPMOC_OPEN_MAX_RETRIES + 1)

typedef struct
{
  const char *name;
  Stage stage;
  int fault;
  int attempts;
  Outcome outcome;
  int code;
  gboolean fallback;
  CancelAt cancel;
} Case;

static const Case cases[] = {
  { "fast", MASK, 0, 1 },
  { "recover", MASK, -EBUSY, 2 },
  { "eio-recover", MASK, -EIO, 2 },
  { "unsupported", MASK, -ENOTTY, 1, IO, G_IO_ERROR_NOT_SUPPORTED },
  { "denied", MASK, -EACCES, 1, IO, G_IO_ERROR_PERMISSION_DENIED },
  { "exhaust", MASK, -EBUSY, LIMIT, IO, G_IO_ERROR_BUSY },
  { "cancel", MASK, -EBUSY, 1, IO, G_IO_ERROR_CANCELLED, FALSE, BACKOFF },
  { "info-invalid-command-recover", INFO, EC_RES_INVALID_COMMAND, 2 },
  { "info-invalid-command-exhaust", INFO, EC_RES_INVALID_COMMAND, LIMIT, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "protocol-invalid-command-terminal", PROTOCOL, EC_RES_INVALID_COMMAND, 1, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "info-invalid-command-cancel", INFO, EC_RES_INVALID_COMMAND, 1, IO, G_IO_ERROR_CANCELLED, FALSE, BACKOFF },
  { "info-version-fallback", INFO, 0, 1, OK, 0, TRUE },
  { "shared-budget-exhaust", INFO, MIXED, LIMIT, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "protocol-short", PROTOCOL, SHORT_REPLY, 1, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "protocol-invalid", PROTOCOL, INVALID_REPLY, 1, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "info-short", INFO, SHORT_REPLY, 1, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "info-missing-templates", INFO, INVALID_REPLY, 1, DEVICE, FP_DEVICE_ERROR_PROTO, TRUE },
  { "info-zero-recover", INFO, ZERO_SIZE, 2 },
  { "info-zero-exhaust", INFO, ZERO_SIZE, LIMIT, DEVICE, FP_DEVICE_ERROR_BUSY },
  { "fallback-recover", INFO, EC_RES_INVALID_COMMAND, 2, OK, 0, TRUE },
  { "fallback-exhaust", INFO, EC_RES_INVALID_COMMAND, LIMIT, DEVICE, FP_DEVICE_ERROR_PROTO, TRUE },
  { "protocol-in-progress", PROTOCOL, EC_RES_IN_PROGRESS, 2 },
  { "protocol-unavailable", PROTOCOL, EC_RES_UNAVAILABLE, 2 },
  { "protocol-timeout", PROTOCOL, EC_RES_TIMEOUT, 2 },
  { "protocol-bus-error", PROTOCOL, EC_RES_BUS_ERROR, 2 },
  { "info-in-progress", INFO, EC_RES_IN_PROGRESS, 2 },
  { "info-unavailable", INFO, EC_RES_UNAVAILABLE, 2 },
  { "info-timeout", INFO, EC_RES_TIMEOUT, 2 },
  { "info-bus-error", INFO, EC_RES_BUS_ERROR, 2 },
  { "info-bus-error-exhaust", INFO, EC_RES_BUS_ERROR, LIMIT, DEVICE, FP_DEVICE_ERROR_BUSY },
  { "protocol-eio", PROTOCOL, -EIO, 2 },
  { "info-eio", INFO, -EIO, 2 },
  { "protocol-eproto", PROTOCOL, -EPROTO, 1, IO, G_IO_ERROR_INVALID_DATA },
  { "info-eacces", INFO, -EACCES, 1, IO, G_IO_ERROR_PERMISSION_DENIED },
  { "protocol-access-denied", PROTOCOL, EC_RES_ACCESS_DENIED, 1, DEVICE, FP_DEVICE_ERROR_NOT_SUPPORTED },
  { "info-invalid-param", INFO, EC_RES_INVALID_PARAM, 1, DEVICE, FP_DEVICE_ERROR_PROTO },
  { "cancel-in-ioctl", INFO, 0, 1, IO, G_IO_ERROR_CANCELLED, FALSE, IN_IOCTL },
  { "cancel-mask-complete", MASK, 0, 1, IO, G_IO_ERROR_CANCELLED, FALSE, MASK_COMPLETE },
  { "cancel-mask-busy", MASK, -EBUSY, 1, IO, G_IO_ERROR_CANCELLED, FALSE, IN_IOCTL },
  { "mask-eio-exhaust", MASK, -EIO, LIMIT, IO, G_IO_ERROR_FAILED },
  { "mask-eintr", MASK, -EINTR, 2 },
  { "mask-eintr-exhaust", MASK, -EINTR, LIMIT, IO, G_IO_ERROR_FAILED },
  { "mask-eintr-cancel", MASK, -EINTR, 1, IO, G_IO_ERROR_CANCELLED, FALSE, BACKOFF },
};

typedef struct
{
  GMainContext *context;
  GCancellable *cancel;
  GAsyncResult *result;
  guint callbacks;
  GAsyncQueue *release;
} OpenState;

static const Case *test;
static OpenState *active;
static gint masks, protocols, resets, emulation_checks, ioctl_fd, versions[4];

gboolean
__wrap_fpi_device_emulation_mode_enabled (FpDevice *device)
{
  (void) device;
  g_atomic_int_inc (&emulation_checks);
  return TRUE;
}

void __real_fpi_ssm_next_state (FpiSsm *ssm);

void
__wrap_fpi_ssm_next_state (FpiSsm *ssm)
{
  /* The mask worker has succeeded and its result has already propagated. */
  if (test->cancel == MASK_COMPLETE && fpi_ssm_get_cur_state (ssm) == OPEN_SET_EVENT_MASK)
    {
      g_assert_cmpint (g_atomic_int_get (&masks), ==, 1);
      g_cancellable_cancel (active->cancel);
    }
  __real_fpi_ssm_next_state (ssm);
}

static gboolean
cancel_worker (gpointer data)
{
  OpenState *state = data;

  g_cancellable_cancel (state->cancel);
  /* Dispatch cancellation while the worker still owns the fd. */
  while (g_main_context_iteration (state->context, FALSE))
    ;
  g_assert_cmpuint (state->callbacks, ==, 0);
  g_assert_cmpint (fcntl (g_atomic_int_get (&ioctl_fd), F_GETFD), >=, 0);
  g_async_queue_push (state->release, state);
  return G_SOURCE_REMOVE;
}

static int
fault_for (Stage stage)
{
  gint attempt = g_atomic_int_get (&protocols);

  if (test->fault == MIXED)
    return attempt == 1 ? (stage == MASK ? -EBUSY : 0) :
                          (stage == INFO ? EC_RES_INVALID_COMMAND : 0);
  if (test->stage != stage)
    return 0;
  if (test->cancel == IN_IOCTL)
    {
      g_main_context_invoke (active->context, cancel_worker, active);
      g_assert_true (g_async_queue_timeout_pop (active->release, 5 * G_USEC_PER_SEC) == active);
    }
  return test->outcome == OK && attempt > 1 ? 0 : test->fault;
}

int
__wrap_ioctl (int fd, unsigned long request, ...)
{
  va_list args;
  struct crfpmoc_cros_ec_command_v2 *cmd;
  int fault;

  g_atomic_int_set (&ioctl_fd, fd);
  if (request == CRFPMOC_CROS_EC_DEV_IOCEVENTMASK_V2)
    {
      g_atomic_int_inc (&masks);
      fault = fault_for (MASK);
      if (!fault)
        return 0;
      errno = -fault;
      return -1;
    }

  g_assert_cmpuint (request, ==, CRFPMOC_CROS_EC_DEV_IOCXCMD_V2);
  va_start (args, request);
  cmd = va_arg (args, struct crfpmoc_cros_ec_command_v2 *);
  va_end (args);
  memset (cmd->data, 0, cmd->insize);
  cmd->result = EC_RES_SUCCESS;
  if (cmd->command == CRFPMOC_EC_CMD_FP_MODE)
    {
      g_atomic_int_inc (&resets);
      return cmd->insize;
    }

  if (cmd->command == CRFPMOC_EC_CMD_GET_PROTOCOL_INFO)
    {
      struct crfpmoc_ec_response_get_protocol_info *info = (void *) cmd->data;
      g_atomic_int_inc (&protocols);
      fault = fault_for (PROTOCOL);
      info->protocol_versions = GUINT32_TO_LE (8);
      info->max_request_packet_size = GUINT16_TO_LE (256);
      info->max_response_packet_size = GUINT16_TO_LE (fault == INVALID_REPLY ? 1 : 256);
      if (fault == SHORT_REPLY)
        return sizeof (*info) - 1;
    }
  else
    {
      struct crfpmoc_ec_response_fp_template_info *info =
        (void *) (cmd->data + sizeof (struct crfpmoc_ec_response_fp_sensor_info));
      g_assert_cmpuint (cmd->command, ==, CRFPMOC_EC_CMD_FP_INFO);
      g_assert_cmpuint (cmd->version, >=, 1);
      g_assert_cmpuint (cmd->version, <=, 3);
      g_atomic_int_inc (&versions[cmd->version]);
      if (test->fallback && (cmd->version == 3 ||
                             (cmd->version == 2 && test->fault == INVALID_REPLY)))
        {
          cmd->result = EC_RES_INVALID_VERSION;
          return 0;
        }
      fault = fault_for (INFO);
      if (fault == SHORT_REPLY)
        return sizeof (struct crfpmoc_ec_response_fp_sensor_info) + sizeof (*info) +
               sizeof (struct crfpmoc_ec_response_fp_frame_params_v3) - 1;
      info->template_size = GUINT32_TO_LE (fault == ZERO_SIZE ? 0 : 1024);
      info->template_max = GUINT16_TO_LE (5);
    }

  if (fault < 0)
    {
      errno = -fault;
      return -1;
    }
  if (fault > 0 && fault < EC_RES_COUNT)
    {
      cmd->result = fault;
      return 0;
    }
  return cmd->insize;
}

static gboolean
timeout_fail (gpointer unused)
{
  (void) unused;
  g_error ("Open test timed out");
}

static void
open_done (GObject *source, GAsyncResult *result, gpointer data)
{
  OpenState *state = data;
  (void) source;
  state->callbacks++;
  g_assert_cmpuint (state->callbacks, ==, 1);
  state->result = g_object_ref (result);
}

static void
close_done (GObject *source, GAsyncResult *result, gpointer data)
{
  gboolean *done = data;
  g_autoptr(GError) error = NULL;
  g_assert_false (*done);
  g_assert_true (fp_device_close_finish (FP_DEVICE (source), result, &error));
  g_assert_no_error (error);
  *done = TRUE;
}

static void
run_open (FpDevice *device, OpenState *state, const Case *scenario)
{
  FpDeviceClass *klass = g_type_class_peek_static (FP_TYPE_DEVICE);
  FpDevicePrivate *priv = G_STRUCT_MEMBER_P (device, g_type_class_get_instance_private_offset (klass));
  g_autoptr(GError) error = NULL;
  g_autoptr(GCancellable) cancel = g_cancellable_new ();
  gboolean success, closed = FALSE;
  int retries = 0;
  int fd;

  test = scenario;
  active = state;
  state->cancel = cancel;
  masks = protocols = resets = emulation_checks = 0;
  memset (versions, 0, sizeof (versions));
  ioctl_fd = -1;
  fp_device_open (device, cancel, open_done, state);
  while (!state->result)
    {
      g_main_context_iteration (state->context, TRUE);
      /* The only device timeout during open is the retry source. Observe
       * its actual registration, then cancel or dispatch it immediately. */
      if (priv->sources && !g_cancellable_is_cancelled (cancel))
        {
          GSource *retry = priv->sources->data;
          g_assert_null (priv->sources->next);
          g_assert_cmpint (g_source_get_ready_time (retry), >, 0);
          retries++;
          if (test->cancel == BACKOFF)
            g_cancellable_cancel (cancel);
          else
            g_source_set_ready_time (retry, 0);
        }
    }
  success = fp_device_open_finish (device, state->result, &error);
  g_clear_object (&state->result);
  fd = g_atomic_int_get (&ioctl_fd);
  g_assert_cmpint (fd, >=, 0);
  g_assert_cmpint (g_atomic_int_get (&emulation_checks), >, 0);
  g_assert_cmpint (retries, ==, test->attempts - 1 + (test->cancel == BACKOFF));
  g_assert_cmpint (g_cancellable_is_cancelled (cancel), ==, test->cancel != NONE);
  if (test->outcome == OK)
    {
      g_assert_no_error (error);
      g_assert_true (success);
      g_assert_cmpint (priv->udev_data.misc_fd, ==, fd);
      fp_device_close (device, NULL, close_done, &closed);
      while (!closed)
        g_main_context_iteration (state->context, TRUE);
    }
  else
    {
      g_assert_false (success);
      g_assert_error (error, (test->outcome == IO ? G_IO_ERROR : FP_DEVICE_ERROR), test->code);
      if (test->fallback && test->fault == EC_RES_INVALID_COMMAND)
        g_assert_nonnull (strstr (error->message, "INVALID_COMMAND"));
    }
  g_assert_false (fp_device_is_open (device));
  g_assert_cmpint (priv->udev_data.misc_fd, ==, -1);
  errno = 0;
  g_assert_cmpint (fcntl (fd, F_GETFD), ==, -1);
  g_assert_cmpint (errno, ==, EBADF);
  while (g_main_context_iteration (state->context, FALSE))
    ;
  /* A stale retry cannot dispatch after reuse if its device timeout has
   * already been finalized and removed from libfprint's source list. */
  g_assert_null (priv->sources);
  g_assert_cmpuint (state->callbacks, ==, 1);
  g_assert_cmpint (g_atomic_int_get (&resets), ==, success);
  g_assert_cmpint (g_atomic_int_get (&protocols), ==, test->attempts);
  g_assert_cmpint (g_atomic_int_get (&versions[3]), ==,
                   test->stage == PROTOCOL ? success : test->attempts);
  g_assert_cmpint (g_atomic_int_get (&versions[2]), ==, test->fallback ? test->attempts : 0);
  g_assert_cmpint (g_atomic_int_get (&versions[1]), ==, test->fallback && test->fault == INVALID_REPLY);
  g_assert_cmpint (g_atomic_int_get (&masks), ==,
                   test->stage == MASK ? test->attempts : success || test->fault == MIXED);
}

static void
run_case (gconstpointer data)
{
  const Case *scenario = data;
  g_autoptr(GMainContext) context = g_main_context_new ();
  g_autoptr(GAsyncQueue) release = g_async_queue_new ();
  g_autoptr(GSource) guard = g_timeout_source_new (7000);
  g_autoptr(FpDevice) device = g_object_new (fpi_device_crfpmoc_get_type (),
                                             "fpi-udev-data-misc", "/dev/null", NULL);
  OpenState first = { .context = context, .release = release };
  OpenState second = { .context = context };

  g_main_context_push_thread_default (context);
  g_source_set_callback (guard, timeout_fail, NULL, NULL);
  g_source_attach (guard, context);
  run_open (device, &first, scenario);
  if (scenario->outcome != OK)
    {
      run_open (device, &second, &cases[0]);
      g_assert_cmpuint (first.callbacks, ==, 1);
    }
  g_source_destroy (guard);
  g_main_context_pop_thread_default (context);
}

int
main (int argc, char **argv)
{
  g_test_init (&argc, &argv, NULL);
  g_unsetenv ("FPI_CRFPMOC_IOCTL_RECORD");
  for (guint i = 0; i < G_N_ELEMENTS (cases); i++)
    {
      g_autofree gchar *path = g_strconcat ("/crfpmoc/open-ssm/", cases[i].name, NULL);
      g_test_add_data_func (path, &cases[i], run_case);
    }
  return g_test_run ();
}
