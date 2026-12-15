// C interface of the Rust engine (src/ffi.rs). Returned strings go back to rf_string_free.
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct RfListing RfListing;

typedef struct {
  uint8_t sort;  // 0 name, 1 modified, 2 size, 3 kind, 4 created, 5 added
  bool ascending;
  bool folders_first;
  bool show_hidden;
  uint8_t group;  // 0 none, 1 kind, 2 date modified, 3 size
  const int64_t *bounds;
  uint32_t bounds_len;
  const uint32_t *kind_ranks;
  uint32_t kind_ranks_len;
} RfView;

typedef struct {
  const uint8_t *name;
  uint32_t name_len;
  const uint8_t *parent;
  uint32_t parent_len;
  uint32_t id;         // survives re-sorting
  uint32_t kind_slot;  // same extension and type, same slot; indexes kind_ranks
  uint64_t size;  // UINT64_MAX when unknown
  int64_t modified;
  int64_t created;
  int64_t added;
  uint8_t kind;   // 0 file, 1 folder, 2 symlink, 3 other
  uint8_t flags;  // 1 hidden, 2 alias, 4 custom icon, 8 cloud-only, 16 package, 32 extension hidden
  uint8_t label;
} RfEntry;

void rf_string_free(char *s);

RfListing *rf_list(const char *dir, char **error);
RfListing *rf_list_archive(const char *file, const char *inner, char **error);
RfListing *rf_list_paths(const char *paths);
RfListing *rf_list_search(const char *query, const char *scope, uint32_t limit);
void rf_listing_free(RfListing *l);
uint32_t rf_listing_arrange(RfListing *l, const RfView *view);
bool rf_listing_get(const RfListing *l, uint32_t i, RfEntry *out);
void rf_listing_set_size(RfListing *l, uint32_t id, uint64_t size);
char *rf_listing_sections(const RfListing *l);
uint64_t rf_tree_size(const char *dir, const bool *stop);

uint64_t rf_job_submit(const char *request);
char *rf_job_status(uint64_t id);
void rf_job_pause(uint64_t id, bool paused);
void rf_job_cancel(uint64_t id);
void rf_job_forget(uint64_t id);
char *rf_unique(const char *path);

uint64_t rf_index_build(const char *roots, const char *skip);
bool rf_index_save(const char *file);
bool rf_index_load(const char *file);
void rf_index_touch(const char *dir);

char *rf_rules_plan(const char *folder, const char *rules, int64_t settle);
char *rf_rename_plan(const char *names, const char *mode);
char *rf_rename_apply(const char *pairs, bool dry_run);
char *rf_trash_origins(const char *store);
