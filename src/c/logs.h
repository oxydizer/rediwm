#include <regex.h>

// glibc's regex_t contains bit fields, so translate-c leaves it opaque.
enum { logs_regex_size = sizeof(regex_t), logs_regex_alignment = _Alignof(regex_t) };
