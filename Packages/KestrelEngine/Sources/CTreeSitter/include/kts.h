// Kestrel C shim over the vendored tree-sitter 0.25.10 C runtime.
// Exposes only prefixed opaque handles so the KestrelSyntax Swift target
// can define clean typed wrapper names (TSLanguage, TSParser, ...).
#ifndef KESTREL_TS_SHIM_H_
#define KESTREL_TS_SHIM_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct kts_parser kts_parser;
typedef struct kts_tree kts_tree;
typedef struct kts_query kts_query;
typedef struct kts_query_cursor kts_query_cursor;

typedef struct {
  uint32_t row;
  uint32_t column;
} kts_point;

typedef struct {
  uint32_t start_byte;
  uint32_t old_end_byte;
  uint32_t new_end_byte;
  kts_point start_point;
  kts_point old_end_point;
  kts_point new_end_point;
} kts_input_edit;

typedef struct {
  uint32_t context[4];
  const void *id;
  const void *tree;
} kts_node;

typedef struct {
  uint32_t start_byte;
  uint32_t end_byte;
  kts_point start_point;
  kts_point end_point;
} kts_range;

typedef struct {
  kts_node node;
  uint32_t index;
} kts_capture;

typedef struct {
  uint32_t id;
  uint16_t pattern_index;
  uint16_t capture_count;
  const kts_capture *captures;
} kts_match;

typedef bool (*kts_progress_fn)(void *ctx);

// Grammar languages (each is a static TSLanguage pointer).
const void *kts_language_swift(void);
const void *kts_language_rust(void);
const void *kts_language_c(void);
const void *kts_language_cpp(void);
const void *kts_language_python(void);
const void *kts_language_typescript(void);
const void *kts_language_tsx(void);
const void *kts_language_java(void);

// Parser.
kts_parser *kts_parser_new(void);
void kts_parser_delete(kts_parser *parser);
bool kts_parser_set_language(kts_parser *parser, const void *language);
const void *kts_parser_language(const kts_parser *parser);
// Returns NULL when tree-sitter produces no tree (failure or cancellation).
kts_tree *kts_parser_parse(kts_parser *parser, const kts_tree *old_tree,
                           const uint8_t *source, uint32_t length,
                           kts_progress_fn progress, void *progress_ctx);

// Tree.
kts_tree *kts_tree_copy(const kts_tree *tree);
void kts_tree_delete(kts_tree *tree);
void kts_tree_edit(kts_tree *tree, const kts_input_edit *edit);
kts_node kts_tree_root_node(const kts_tree *tree);
// Changed ranges in new-tree coordinates. Returns count; *out allocated with
// malloc and released with kts_ranges_free.
uint32_t kts_tree_changed_ranges(const kts_tree *old_tree, const kts_tree *new_tree,
                                 kts_range **out);
void kts_ranges_free(kts_range *ranges);

// Nodes.
const char *kts_node_type(kts_node node);
uint32_t kts_node_start_byte(kts_node node);
uint32_t kts_node_end_byte(kts_node node);
kts_point kts_node_start_point(kts_node node);
kts_point kts_node_end_point(kts_node node);
bool kts_node_is_null(kts_node node);
bool kts_node_is_named(kts_node node);
bool kts_node_is_missing(kts_node node);
bool kts_node_has_error(kts_node node);
kts_node kts_node_parent(kts_node node);
uint32_t kts_node_child_count(kts_node node);
kts_node kts_node_child(kts_node node, uint32_t index);
bool kts_node_eq(kts_node a, kts_node b);
// S-expression; free with kts_string_free.
char *kts_node_string(kts_node node);
void kts_string_free(char *string);

// Queries.
enum {
  KTS_QUERY_ERROR_NONE = 0,
  KTS_QUERY_ERROR_SYNTAX = 1,
  KTS_QUERY_ERROR_NODE_TYPE = 2,
  KTS_QUERY_ERROR_FIELD = 3,
  KTS_QUERY_ERROR_CAPTURE = 4,
  KTS_QUERY_ERROR_STRUCTURE = 5,
  KTS_QUERY_ERROR_LANGUAGE = 6,
};
kts_query *kts_query_new(const void *language, const char *source,
                         uint32_t source_len, uint32_t *error_offset,
                         int *error_kind);
void kts_query_delete(kts_query *query);
uint32_t kts_query_capture_count(const kts_query *query);
const char *kts_query_capture_name(const kts_query *query, uint32_t index,
                                   uint32_t *length);

// Query cursor.
kts_query_cursor *kts_query_cursor_new(void);
void kts_query_cursor_delete(kts_query_cursor *cursor);
bool kts_query_cursor_set_byte_range(kts_query_cursor *cursor, uint32_t start,
                                     uint32_t end);
void kts_query_cursor_exec(kts_query_cursor *cursor, const kts_query *query,
                           kts_node node);
// Match/capture pointers are valid until the next cursor call.
bool kts_query_cursor_next_match(kts_query_cursor *cursor, kts_match *out);

#ifdef __cplusplus
}
#endif

#endif
