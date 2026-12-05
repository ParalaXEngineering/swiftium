#include "SwiftiumZlib.h"
#include <zlib.h>
#include <limits.h>
#include <string.h>
// One complete RFC1950 stream: reject dictionaries, truncation and trailing data.
int swiftium_inflate(const unsigned char *input, size_t input_size, unsigned char *output, size_t *output_size) {
    if (input_size > UINT_MAX || *output_size > UINT_MAX) return Z_MEM_ERROR;
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)input; stream.avail_in = (uInt)input_size;
    stream.next_out = output; stream.avail_out = (uInt)*output_size;
    int result = inflateInit(&stream);
    if (result != Z_OK) return result;
    result = inflate(&stream, Z_FINISH);
    *output_size = stream.total_out;
    if (result == Z_STREAM_END && stream.avail_in != 0) result = Z_DATA_ERROR;
    if (result == Z_BUF_ERROR && stream.avail_out != 0) result = Z_DATA_ERROR;
    inflateEnd(&stream);
    return result;
}
int swiftium_deflate(const unsigned char *input, size_t input_size, unsigned char *output, size_t *output_size) {
    if (input_size > UINT_MAX || *output_size > UINT_MAX) return Z_MEM_ERROR;
    uLongf count = (uLongf)*output_size;
    int result = compress2(output, &count, input, (uLong)input_size, Z_DEFAULT_COMPRESSION);
    *output_size = (size_t)count;
    return result;
}
int swiftium_inflate_raw(const unsigned char *input, size_t input_size, unsigned char *output, size_t output_size) {
    if (input_size > UINT_MAX || output_size > UINT_MAX) return Z_MEM_ERROR;
    z_stream s; memset(&s, 0, sizeof(s));
    s.next_in = (Bytef *)input; s.avail_in = (uInt)input_size;
    s.next_out = output; s.avail_out = (uInt)output_size;
    int result = inflateInit2(&s, -MAX_WBITS);
    if (result != Z_OK) return result;
    result = inflate(&s, Z_FINISH);
    int valid = result == Z_STREAM_END && s.total_in == input_size && s.total_out == output_size;
    inflateEnd(&s);
    return valid ? Z_OK : Z_DATA_ERROR;
}
unsigned long swiftium_crc32(const unsigned char *input, size_t input_size) {
    return crc32(0, input, (uInt)input_size);
}
