#include "kts.h"
#include "tree_sitter/api.h"
#include <stdlib.h>
#include <string.h>

// Grammar entry points generated into each parser.c.
const TSLanguage *tree_sitter_swift(void);
const TSLanguage *tree_sitter_rust(void);
const TSLanguage *tree_sitter_c(void);
const TSLanguage *tree_sitter_cpp(void);
const TSLanguage *tree_sitter_python(void);
const TSLanguage *tree_sitter_typescript(void);
const TSLanguage *tree_sitter_tsx(void);
const TSLanguage *tree_sitter_java(void);

_Static_assert(sizeof(kts_node) == sizeof(TSNode), "kts_node layout");
_Static_assert(sizeof(kts_capture) == sizeof(TSQueryCapture), "kts_capture layout");
_Static_assert(sizeof(kts_match) == sizeof(TSQueryMatch), "kts_match layout");

static inline TSParser *P(kts_parser *p) { return (TSParser *)p; }
static inline const TSTree *CT(const kts_tree *t) { return (const TSTree *)t; }
static inline TSTree *T(kts_tree *t) { return (TSTree *)t; }
static inline const TSQuery *CQ(const kts_query *q) { return (const TSQuery *)q; }
static inline TSQueryCursor *QC(kts_query_cursor *c) { return (TSQueryCursor *)c; }
static inline TSNode N(kts_node n) { TSNode out; memcpy(&out, &n, sizeof(out)); return out; }
static inline kts_node K(TSNode n) { kts_node out; memcpy(&out, &n, sizeof(out)); return out; }
static inline TSPoint PPoint(kts_point p) { TSPoint out = {p.row, p.column}; return out; }
static inline kts_point KPoint(TSPoint p) { kts_point out = {p.row, p.column}; return out; }

const void *kts_language_swift(void) { return tree_sitter_swift(); }
const void *kts_language_rust(void) { return tree_sitter_rust(); }
const void *kts_language_c(void) { return tree_sitter_c(); }
const void *kts_language_cpp(void) { return tree_sitter_cpp(); }
const void *kts_language_python(void) { return tree_sitter_python(); }
const void *kts_language_typescript(void) { return tree_sitter_typescript(); }
const void *kts_language_tsx(void) { return tree_sitter_tsx(); }
const void *kts_language_java(void) { return tree_sitter_java(); }

kts_parser *kts_parser_new(void) { return (kts_parser *)ts_parser_new(); }
void kts_parser_delete(kts_parser *parser) { ts_parser_delete(P(parser)); }
bool kts_parser_set_language(kts_parser *parser, const void *language) {
  return ts_parser_set_language(P(parser), (const TSLanguage *)language);
}
const void *kts_parser_language(const kts_parser *parser) {
  return (const void *)ts_parser_language(P((kts_parser *)parser));
}

typedef struct {
  const uint8_t *source;
  uint32_t length;
  kts_progress_fn progress;
  void *progress_ctx;
} kts_parse_payload;

static const char *kts_input_read(void *payload, uint32_t byte_index,
                                  TSPoint position, uint32_t *bytes_read) {
  (void)position;
  kts_parse_payload *p = (kts_parse_payload *)payload;
  if (byte_index >= p->length) {
    *bytes_read = 0;
    return NULL;
  }
  *bytes_read = p->length - byte_index;
  return (const char *)(p->source + byte_index);
}

static bool kts_progress_cb(TSParseState *state) {
  kts_parse_payload *p = (kts_parse_payload *)state->payload;
  return p->progress(p->progress_ctx);
}

kts_tree *kts_parser_parse(kts_parser *parser, const kts_tree *old_tree,
                           const uint8_t *source, uint32_t length,
                           kts_progress_fn progress, void *progress_ctx) {
  kts_parse_payload payload = {source, length, progress, progress_ctx};
  TSInput input = {&payload, kts_input_read, TSInputEncodingUTF8, NULL};
  TSTree *tree;
  if (progress) {
    TSParseOptions options = {&payload, kts_progress_cb};
    tree = ts_parser_parse_with_options(P(parser),
                                       old_tree ? CT(old_tree) : NULL, input,
                                       options);
  } else {
    tree = ts_parser_parse(P(parser), old_tree ? CT(old_tree) : NULL, input);
  }
  return (kts_tree *)tree;
}

kts_tree *kts_tree_copy(const kts_tree *tree) {
  return (kts_tree *)ts_tree_copy(CT(tree));
}
void kts_tree_delete(kts_tree *tree) { ts_tree_delete(T(tree)); }
void kts_tree_edit(kts_tree *tree, const kts_input_edit *edit) {
  TSInputEdit e;
  e.start_byte = edit->start_byte;
  e.old_end_byte = edit->old_end_byte;
  e.new_end_byte = edit->new_end_byte;
  e.start_point = PPoint(edit->start_point);
  e.old_end_point = PPoint(edit->old_end_point);
  e.new_end_point = PPoint(edit->new_end_point);
  ts_tree_edit(T(tree), &e);
}
kts_node kts_tree_root_node(const kts_tree *tree) {
  return K(ts_tree_root_node(CT(tree)));
}
uint32_t kts_tree_changed_ranges(const kts_tree *old_tree, const kts_tree *new_tree,
                                 kts_range **out) {
  uint32_t count = 0;
  TSRange *ranges = ts_tree_get_changed_ranges(CT(old_tree), CT(new_tree), &count);
  if (!ranges || count == 0) {
    if (ranges) free(ranges);
    *out = NULL;
    return 0;
  }
  kts_range *copy = (kts_range *)malloc(sizeof(kts_range) * (size_t)count);
  if (!copy) {
    free(ranges);
    *out = NULL;
    return 0;
  }
  for (uint32_t i = 0; i < count; i++) {
    copy[i].start_byte = ranges[i].start_byte;
    copy[i].end_byte = ranges[i].end_byte;
    copy[i].start_point = KPoint(ranges[i].start_point);
    copy[i].end_point = KPoint(ranges[i].end_point);
  }
  free(ranges);
  *out = copy;
  return count;
}
void kts_ranges_free(kts_range *ranges) { free(ranges); }

const char *kts_node_type(kts_node node) { return ts_node_type(N(node)); }
uint32_t kts_node_start_byte(kts_node node) { return ts_node_start_byte(N(node)); }
uint32_t kts_node_end_byte(kts_node node) { return ts_node_end_byte(N(node)); }
kts_point kts_node_start_point(kts_node node) { return KPoint(ts_node_start_point(N(node))); }
kts_point kts_node_end_point(kts_node node) { return KPoint(ts_node_end_point(N(node))); }
bool kts_node_is_null(kts_node node) { return ts_node_is_null(N(node)); }
bool kts_node_is_named(kts_node node) { return ts_node_is_named(N(node)); }
bool kts_node_is_missing(kts_node node) { return ts_node_is_missing(N(node)); }
bool kts_node_has_error(kts_node node) { return ts_node_has_error(N(node)); }
kts_node kts_node_parent(kts_node node) { return K(ts_node_parent(N(node))); }
uint32_t kts_node_child_count(kts_node node) { return ts_node_child_count(N(node)); }
kts_node kts_node_child(kts_node node, uint32_t index) {
  return K(ts_node_child(N(node), index));
}
bool kts_node_eq(kts_node a, kts_node b) { return ts_node_eq(N(a), N(b)); }
char *kts_node_string(kts_node node) { return ts_node_string(N(node)); }
void kts_string_free(char *string) { free(string); }

kts_query *kts_query_new(const void *language, const char *source,
                         uint32_t source_len, uint32_t *error_offset,
                         int *error_kind) {
  TSQueryError error = TSQueryErrorNone;
  uint32_t offset = 0;
  TSQuery *query =
      ts_query_new((const TSLanguage *)language, source, source_len, &offset, &error);
  if (!query) {
    *error_offset = offset;
    *error_kind = (int)error;
    return NULL;
  }
  return (kts_query *)query;
}
void kts_query_delete(kts_query *query) { ts_query_delete((TSQuery *)query); }
uint32_t kts_query_capture_count(const kts_query *query) {
  return ts_query_capture_count(CQ(query));
}
const char *kts_query_capture_name(const kts_query *query, uint32_t index,
                                   uint32_t *length) {
  return ts_query_capture_name_for_id(CQ(query), index, length);
}

kts_query_cursor *kts_query_cursor_new(void) {
  return (kts_query_cursor *)ts_query_cursor_new();
}
void kts_query_cursor_delete(kts_query_cursor *cursor) {
  ts_query_cursor_delete(QC(cursor));
}
bool kts_query_cursor_set_byte_range(kts_query_cursor *cursor, uint32_t start,
                                     uint32_t end) {
  return ts_query_cursor_set_byte_range(QC(cursor), start, end);
}
void kts_query_cursor_exec(kts_query_cursor *cursor, const kts_query *query,
                           kts_node node) {
  ts_query_cursor_exec(QC(cursor), CQ(query), N(node));
}
bool kts_query_cursor_next_match(kts_query_cursor *cursor, kts_match *out) {
  TSQueryMatch match;
  if (!ts_query_cursor_next_match(QC(cursor), &match)) return false;
  memcpy(out, &match, sizeof(*out));
  return true;
}
