#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef void (*EntryHandler)(void *, const char *, uint64_t, uint64_t);
int indexPackage(const char *path, void *context, EntryHandler handler);
#ifdef __cplusplus
}
#endif
