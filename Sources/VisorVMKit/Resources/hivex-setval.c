// hivex-setval: set REG_SZ values in an offline Windows registry hive.
//
//   hivex-setval HIVE KEY NAME VALUE [KEY NAME VALUE ...]
//
// KEY is relative to the hive root and uses backslashes, for example
// 'Microsoft\Windows NT\CurrentVersion'. Other values in KEY are kept.
// VisorVM uses it in place of chntpw when it builds a Windows ISO.

#include <hivex.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static hive_node_h find_key(hive_h *h, const char *path) {
  hive_node_h node = hivex_root(h);
  char *copy = strdup(path);
  for (char *part = strtok(copy, "\\"); part && node; part = strtok(NULL, "\\"))
    node = hivex_node_get_child(h, node, part);
  free(copy);
  return node;
}

// REG_SZ data is UTF-16LE with a terminating NUL. Values here are ASCII.
static char *utf16le(const char *s, size_t *len) {
  size_t n = strlen(s);
  char *out = calloc(n + 1, 2);
  for (size_t i = 0; i < n; i++) out[2 * i] = s[i];
  *len = (n + 1) * 2;
  return out;
}

int main(int argc, char **argv) {
  if (argc < 5 || (argc - 2) % 3 != 0) {
    fprintf(stderr, "usage: %s HIVE KEY NAME VALUE [KEY NAME VALUE ...]\n", argv[0]);
    return 2;
  }
  hive_h *h = hivex_open(argv[1], HIVEX_OPEN_WRITE);
  if (!h) { perror(argv[1]); return 1; }

  for (int i = 2; i + 2 < argc; i += 3) {
    hive_node_h node = find_key(h, argv[i]);
    if (!node) { fprintf(stderr, "no key %s\n", argv[i]); return 1; }
    size_t len;
    char *data = utf16le(argv[i + 2], &len);
    hive_set_value value = { .key = argv[i + 1], .t = hive_t_REG_SZ, .len = len, .value = data };
    if (hivex_node_set_value(h, node, &value, 0) != 0) { perror(argv[i + 1]); return 1; }
    free(data);
  }

  if (hivex_commit(h, NULL, 0) != 0) { perror("commit"); return 1; }
  hivex_close(h);
  return 0;
}
