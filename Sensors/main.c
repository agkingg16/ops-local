// Read-only one-shot Apple Silicon telemetry. See NOTICE.md for key sources.
#include "health.h"
#include <IOKit/IOKitLib.h>
#include <inttypes.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>

// AppleSMC's user-client ABI is platform dependent. Fail closed if it changes.
typedef struct {
  uint32_t key;
  uint8_t reserved[24];
  uint32_t size, type;
  uint8_t attributes, padding[3], result, status, command, unused[5];
  uint8_t value[32];
} Packet;
_Static_assert(sizeof(Packet) == 80 && offsetof(Packet, value) == 48,
               "AppleSMC packet");

static uint32_t key_id(const char key[4]) {
  return ((uint32_t)key[0] << 24) | ((uint32_t)key[1] << 16) |
         ((uint32_t)key[2] << 8) | (uint32_t)key[3];
}

static int read_packet(io_connect_t connection, const Packet *request,
                       Packet *reply) {
  size_t size = sizeof(*reply);
  return IOConnectCallStructMethod(connection, 2, request, sizeof(*request),
                                   reply, &size) == KERN_SUCCESS &&
         size == sizeof(*reply) && reply->result == 0;
}

static double decode(const Packet *info, const uint8_t *bytes) {
  if (info->type == key_id("flt ") && info->size == 4) {
    float f;
    memcpy(&f, bytes, sizeof(f));
    return isfinite(f) ? f : NAN;
  }
  if (info->type == key_id("ui8 ") && info->size == 1)
    return bytes[0];
  if (info->type == key_id("fpe2") && info->size == 2)
    return ((bytes[0] << 8) | bytes[1]) / 4.0;
  if (info->type == key_id("sp78") && info->size == 2)
    return (int8_t)bytes[0] + bytes[1] / 256.0;
  return NAN;
}

static double sensor(io_connect_t connection, const char key[4]) {
  if (!connection)
    return NAN;
  Packet req = {.key = key_id(key), .command = 9}, info = {0}, data = {0};
  if (!read_packet(connection, &req, &info) || !info.size ||
      info.size > sizeof(data.value))
    return NAN;
  req.command = 5;
  req.size = info.size;
  if (!read_packet(connection, &req, &data))
    return NAN;
  double result = decode(&info, data.value);
#ifdef OPS_SENSOR_DEBUG
  fprintf(stderr, "%.4s %08x %u %.2f\n", key, info.type, info.size, result);
#endif
  return result;
}

static double average(io_connect_t connection, const char *const *keys) {
  double sum = 0;
  unsigned count = 0;
  for (; *keys; keys++) {
    double c = sensor(connection, *keys);
    if (c > 0 && c < 125) {
      sum += c;
      count++;
    }
  }
  return count ? sum / count : NAN;
}

static double rpm(double v) { return v >= 0 && v <= 15000 ? v : NAN; }

static void field(const char *name, double value) {
  printf("\"%s\":", name);
  if (isfinite(value))
    printf("%.1f", value);
  else
    printf("null");
}

int main(void) {
  const char *cpu[] = {"Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O",
                       "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j",
                       "Tp0m", "Tp0p", "Tp0u", "Tp0y", NULL};
  const char *gpu[] = {"Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j",
                       "Tg1Y", "Tg1c", "Tg1g", NULL};
  const char *battery[] = {"TB1T", "TB2T", NULL};
  const char *ssd[] = {"TH0x", NULL};
  char model[128] = {0};
  size_t size = sizeof(model);
  int is_m5 =
      sysctlbyname("machdep.cpu.brand_string", model, &size, NULL, 0) == 0 &&
      strncmp(model, "Apple M5", 8) == 0;
  io_service_t smc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                 IOServiceMatching("AppleSMC"));
  io_connect_t conn = 0;
  if (smc) {
    if (IOServiceOpen(smc, mach_task_self(), 0, &conn) != KERN_SUCCESS)
      conn = 0;
    IOObjectRelease(smc);
  }
#ifdef OPS_SENSOR_DEBUG
  fprintf(stderr, "M5=%d, connected=%d\n", is_m5, conn != 0);
#endif
  double count = sensor(conn, "FNum");
  if (!(count >= 0 && count <= 8 && count == trunc(count)))
    count = NAN;
  putchar('{');
  field("cpu_temp_c", is_m5 ? average(conn, cpu) : NAN);
  putchar(',');
  field("gpu_temp_c", is_m5 ? average(conn, gpu) : NAN);
  putchar(',');
  field("battery_temp_c", average(conn, battery));
  putchar(',');
  field("ssd_temp_c", average(conn, ssd));
  printf(",\"fan_count\":");
  if (isfinite(count))
    printf("%d", (int)count);
  else
    printf("null");
  putchar(',');
  field("fan1_rpm", count >= 1 ? rpm(sensor(conn, "F0Ac")) : NAN);
  putchar(',');
  field("fan2_rpm", count >= 2 ? rpm(sensor(conn, "F1Ac")) : NAN);
  if (conn)
    IOServiceClose(conn);
  Health health = {NAN, -1, -1, -1};
  battery_health(&health);
  ssd_health(&health);
  putchar(',');
  field("battery_health_pct", health.battery_pct);
  printf(",\"battery_cycle_count\":");
  if (health.cycles >= 0)
    printf("%d", health.cycles);
  else
    printf("null");
  printf(",\"ssd_life_remaining_pct\":");
  if (health.ssd_life >= 0)
    printf("%d", health.ssd_life);
  else
    printf("null");
  printf(",\"ssd_media_errors\":");
  if (health.media_errors >= 0)
    printf("%" PRId64, health.media_errors);
  else
    printf("null");
  puts("}");
  return 0;
}
