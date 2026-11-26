#ifndef READER_H
#define READER_H
#include <stddef.h>
#include <stdint.h>

typedef struct reader_book reader_book;

reader_book *reader_open(const char *path, uint32_t cols, uint32_t rows);
void reader_close(reader_book *book);
const char *reader_title(reader_book *book);
const char *reader_author(reader_book *book);
/* owned: free with reader_free_string; spine idref, not a display title */
char *reader_chapter_name(reader_book *book, size_t chapter);
size_t reader_chapter_count(reader_book *book);
size_t reader_page_count(reader_book *book, size_t chapter);
char *reader_render_page(reader_book *book, size_t chapter, size_t page);
void reader_free_string(char *s);
void reader_set_viewport(reader_book *book, uint32_t cols, uint32_t rows);
/* owned: free with reader_free_string; NULL unless READER_TIMING was set at open */
char *reader_timing_report(reader_book *book);

#endif
