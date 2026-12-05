#include <stddef.h>
int swiftium_inflate(const unsigned char *input, size_t input_size, unsigned char *output, size_t *output_size);
int swiftium_deflate(const unsigned char *input, size_t input_size, unsigned char *output, size_t *output_size);
int swiftium_inflate_raw(const unsigned char *input, size_t input_size, unsigned char *output, size_t output_size);
unsigned long swiftium_crc32(const unsigned char *input, size_t input_size);
