#pragma once
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Caller owns both nonoverlapping buffers. No NUL required. Positive = byte length. */
int32_t padesk_account_run(const uint8_t* input,size_t len,uint8_t* output,size_t cap);
#ifdef __cplusplus
}
#endif
