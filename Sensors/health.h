#pragma once
#include <math.h>
#include <IOKit/IOKitLib.h>
// Health counters only. Never read identify data or serial numbers.
#include <CoreFoundation/CFNumber.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>

typedef struct {
  double battery_pct;
  int cycles;
  int ssd_life;
  int64_t media_errors;
} Health;

static double number_property(io_registry_entry_t service,
                              CFDictionaryRef details, CFStringRef key) {
  CFTypeRef direct = IORegistryEntryCreateCFProperty(service, key, NULL, 0);
  CFTypeRef value = direct;
  if (!value && details && CFGetTypeID(details) == CFDictionaryGetTypeID())
    value = CFDictionaryGetValue(details, key);
  double result = NAN;
  if (value && CFGetTypeID(value) == CFNumberGetTypeID())
    CFNumberGetValue(value, kCFNumberDoubleType, &result);
  if (direct)
    CFRelease(direct);
  return result;
}

static void battery_health(Health *out) {
  io_service_t service = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
  if (!service)
    return;
  CFDictionaryRef data =
      IORegistryEntryCreateCFProperty(service, CFSTR("BatteryData"), NULL, 0);
  double cycles = number_property(service, data, CFSTR("CycleCount"));
  double nominal =
      number_property(service, data, CFSTR("NominalChargeCapacity"));
  double design = number_property(service, data, CFSTR("DesignCapacity"));
  if (cycles >= 0 && cycles <= INT32_MAX)
    out->cycles = (int)cycles;
  if (design > 0 && nominal > 0 && nominal <= design * 1.3)
    out->battery_pct = fmin(100, nominal * 100 / design);
  if (data)
    CFRelease(data);
  IOObjectRelease(service);
}

static void decode_health(Health *out, const NVMeSMARTData *health) {
  if (health->AVAILABLE_SPARE == 0 && health->TEMPERATURE == 0 &&
      health->POWER_CYCLES[0] == 0)
    return; // Empty page from unsupported service.
  out->ssd_life =
      health->PERCENTAGE_USED >= 100 ? 0 : 100 - health->PERCENTAGE_USED;
  if (!health->MEDIA_ERRORS[1] && health->MEDIA_ERRORS[0] <= INT64_MAX)
    out->media_errors = (int64_t)health->MEDIA_ERRORS[0];
}

static void ssd_health(Health *out) {
  // Use only the built-in flash device, never a removable disk.
  io_service_t service = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("IOEmbeddedNVMeBlockDevice"));
  if (!service)
    return;
  IOCFPlugInInterface **plugin = NULL;
  SInt32 score = 0;
  IOReturn rc = IOCreatePlugInInterfaceForService(
      service, kIONVMeSMARTUserClientTypeID, kIOCFPlugInInterfaceID, &plugin,
      &score);
  IOObjectRelease(service);
  if (rc != kIOReturnSuccess || !plugin)
    return;
  IONVMeSMARTInterface **smart = NULL;
  HRESULT hr = (*plugin)->QueryInterface(
      plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID), (LPVOID *)&smart);
  if (hr != S_OK || !smart) {
    IODestroyPlugInInterface(plugin);
    return;
  }
  NVMeSMARTData health = {0};
  rc = (*smart)->SMARTReadData(smart, &health);
  (*smart)->Release(smart);
  IODestroyPlugInInterface(plugin);
  if (rc != kIOReturnSuccess)
    return;
  decode_health(out, &health);
}
