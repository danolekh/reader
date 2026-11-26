#include "reader.h"
#include <stdio.h>

int main(int argc, char **argv) {
  if (argc < 2) {
    printf("usage: %s <book.epub>\n", argv[0]);
    return 1;
  }

  reader_book *b = reader_open(argv[1], 80, 24);
  if (!b) {
    printf("open failed\n");
    return 1;
  }

  printf("title: %s\n", reader_title(b));
  printf("author: %s\n", reader_author(b));
  printf("chapters: %zu\n", reader_chapter_count(b));
  printf("ch0 pages: %zu\n", reader_page_count(b, 0));

  char *name = reader_chapter_name(b, 0);
  if (name) {
    printf("ch0 name: %s\n", name);
    reader_free_string(name);
  }

  char *page = reader_render_page(b, 0, 0);
  if (page) {
    printf("--- chapter 0, page 0 ---\n%s\n", page);
    reader_free_string(page);
  }

  reader_close(b);
  return 0;
}
