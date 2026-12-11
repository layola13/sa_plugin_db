const std = @import("std");
const sio = @import("sio");
const plugin = @import("plugin_api");
const qmod = @import("db_stub.zig");
const schema = @import("schema.zig");
const table = @import("table.zig");
const _db_api = @import("db_saasm_api.zig");
// NOTE(Zig 0.17): force emission of the api module's `export fn` symbols
// (plain `pub const` aliases alone are pruned, breaking `sa plugin install`
// ABI verification).
comptime {
    _ = _db_api;
    _ = @import("retained_statement_abi.zig");
    _ = @import("read_owner_lease.zig");
}
// NOTE(Zig 0.17): usingnamespace removed; explicit re-exports preserve plugin.* ABI.
pub const SaDbTableInfo = _db_api.SaDbTableInfo;
pub const SaDbSnapshotInfo = _db_api.SaDbSnapshotInfo;
pub const SaDbColumnInfo = _db_api.SaDbColumnInfo;
pub const SaDbColumnLogicalInfo = _db_api.SaDbColumnLogicalInfo;
pub const SaDbPlanInfo = _db_api.SaDbPlanInfo;
pub const SaDbPlan3Info = _db_api.SaDbPlan3Info;
pub const SaDbColumnInput = _db_api.SaDbColumnInput;
pub const SaDbBytesInput = _db_api.SaDbBytesInput;
pub const sa_db_blob_put_many = _db_api.sa_db_blob_put_many;
pub const sa_db_blob_put = _db_api.sa_db_blob_put;
pub const SaDbCreateIndexRequest = _db_api.SaDbCreateIndexRequest;
pub const sa_db_decimal_from_parts = _db_api.sa_db_decimal_from_parts;
pub const sa_db_decimal_to_parts = _db_api.sa_db_decimal_to_parts;
pub const sa_db_date_from_ymd = _db_api.sa_db_date_from_ymd;
pub const sa_db_date_to_ymd = _db_api.sa_db_date_to_ymd;
pub const sa_db_timestamp_ms_from_parts = _db_api.sa_db_timestamp_ms_from_parts;
pub const sa_db_timestamp_ms_to_parts = _db_api.sa_db_timestamp_ms_to_parts;
pub const sa_db_timestamp_us_from_parts = _db_api.sa_db_timestamp_us_from_parts;
pub const sa_db_timestamp_us_to_parts = _db_api.sa_db_timestamp_us_to_parts;
pub const sa_db_bool_encode = _db_api.sa_db_bool_encode;
pub const sa_db_bool_decode = _db_api.sa_db_bool_decode;
pub const sa_db_null_bitmap_required_bytes = _db_api.sa_db_null_bitmap_required_bytes;
pub const sa_db_null_bitmap_clear = _db_api.sa_db_null_bitmap_clear;
pub const sa_db_null_bitmap_set = _db_api.sa_db_null_bitmap_set;
pub const sa_db_null_bitmap_get = _db_api.sa_db_null_bitmap_get;
pub const sa_db_init_schema = _db_api.sa_db_init_schema;
pub const sa_db_remove_table = _db_api.sa_db_remove_table;
pub const sa_db_ingest_columns = _db_api.sa_db_ingest_columns;
pub const sa_db_insert_row = _db_api.sa_db_insert_row;
pub const sa_db_upsert_row_u64_key = _db_api.sa_db_upsert_row_u64_key;
pub const sa_db_upsert_many_u64_key = _db_api.sa_db_upsert_many_u64_key;
pub const sa_db_update_row_u64_key = _db_api.sa_db_update_row_u64_key;
pub const sa_db_upsert_row_u32_key = _db_api.sa_db_upsert_row_u32_key;
pub const sa_db_update_row_u32_key = _db_api.sa_db_update_row_u32_key;
pub const sa_db_upsert_row_i32_key = _db_api.sa_db_upsert_row_i32_key;
pub const sa_db_update_row_i32_key = _db_api.sa_db_update_row_i32_key;
pub const sa_db_upsert_row_u8_key = _db_api.sa_db_upsert_row_u8_key;
pub const sa_db_update_row_u8_key = _db_api.sa_db_update_row_u8_key;
pub const sa_db_upsert_row_i8_key = _db_api.sa_db_upsert_row_i8_key;
pub const sa_db_update_row_i8_key = _db_api.sa_db_update_row_i8_key;
pub const sa_db_upsert_row_u16_key = _db_api.sa_db_upsert_row_u16_key;
pub const sa_db_update_row_u16_key = _db_api.sa_db_update_row_u16_key;
pub const sa_db_upsert_row_i16_key = _db_api.sa_db_upsert_row_i16_key;
pub const sa_db_update_row_i16_key = _db_api.sa_db_update_row_i16_key;
pub const sa_db_upsert_row_i64_key = _db_api.sa_db_upsert_row_i64_key;
pub const sa_db_update_row_i64_key = _db_api.sa_db_update_row_i64_key;
pub const sa_db_upsert_row_u64_pair_key = _db_api.sa_db_upsert_row_u64_pair_key;
pub const sa_db_update_row_u64_pair_key = _db_api.sa_db_update_row_u64_pair_key;
pub const sa_db_upsert_row_u64_i64_pair_key = _db_api.sa_db_upsert_row_u64_i64_pair_key;
pub const sa_db_update_row_u64_i64_pair_key = _db_api.sa_db_update_row_u64_i64_pair_key;
pub const sa_db_upsert_row_blob_eq_key = _db_api.sa_db_upsert_row_blob_eq_key;
pub const sa_db_update_row_blob_eq_key = _db_api.sa_db_update_row_blob_eq_key;
pub const sa_db_tx_begin = _db_api.sa_db_tx_begin;
pub const sa_db_tx_insert_row = _db_api.sa_db_tx_insert_row;
pub const sa_db_tx_insert_rows = _db_api.sa_db_tx_insert_rows;
pub const sa_db_tx_add_columns = _db_api.sa_db_tx_add_columns;
pub const sa_db_tx_dict_intern = _db_api.sa_db_tx_dict_intern;
pub const sa_db_tx_blob_put = _db_api.sa_db_tx_blob_put;
pub const sa_db_tx_upsert_row_u64_key = _db_api.sa_db_tx_upsert_row_u64_key;
pub const sa_db_tx_update_row_u64_key = _db_api.sa_db_tx_update_row_u64_key;
pub const sa_db_tx_upsert_row_u32_key = _db_api.sa_db_tx_upsert_row_u32_key;
pub const sa_db_tx_update_row_u32_key = _db_api.sa_db_tx_update_row_u32_key;
pub const sa_db_tx_upsert_row_i32_key = _db_api.sa_db_tx_upsert_row_i32_key;
pub const sa_db_tx_update_row_i32_key = _db_api.sa_db_tx_update_row_i32_key;
pub const sa_db_tx_upsert_row_u8_key = _db_api.sa_db_tx_upsert_row_u8_key;
pub const sa_db_tx_update_row_u8_key = _db_api.sa_db_tx_update_row_u8_key;
pub const sa_db_tx_upsert_row_i8_key = _db_api.sa_db_tx_upsert_row_i8_key;
pub const sa_db_tx_update_row_i8_key = _db_api.sa_db_tx_update_row_i8_key;
pub const sa_db_tx_upsert_row_u16_key = _db_api.sa_db_tx_upsert_row_u16_key;
pub const sa_db_tx_update_row_u16_key = _db_api.sa_db_tx_update_row_u16_key;
pub const sa_db_tx_upsert_row_i16_key = _db_api.sa_db_tx_upsert_row_i16_key;
pub const sa_db_tx_update_row_i16_key = _db_api.sa_db_tx_update_row_i16_key;
pub const sa_db_tx_upsert_row_i64_key = _db_api.sa_db_tx_upsert_row_i64_key;
pub const sa_db_tx_update_row_i64_key = _db_api.sa_db_tx_update_row_i64_key;
pub const sa_db_tx_upsert_row_u64_pair_key = _db_api.sa_db_tx_upsert_row_u64_pair_key;
pub const sa_db_tx_update_row_u64_pair_key = _db_api.sa_db_tx_update_row_u64_pair_key;
pub const sa_db_tx_upsert_row_u64_i64_pair_key = _db_api.sa_db_tx_upsert_row_u64_i64_pair_key;
pub const sa_db_tx_update_row_u64_i64_pair_key = _db_api.sa_db_tx_update_row_u64_i64_pair_key;
pub const sa_db_tx_upsert_row_blob_eq_key = _db_api.sa_db_tx_upsert_row_blob_eq_key;
pub const sa_db_tx_update_row_blob_eq_key = _db_api.sa_db_tx_update_row_blob_eq_key;
pub const sa_db_tx_delete_u64_key = _db_api.sa_db_tx_delete_u64_key;
pub const sa_db_tx_delete_u32_key = _db_api.sa_db_tx_delete_u32_key;
pub const sa_db_tx_delete_i32_key = _db_api.sa_db_tx_delete_i32_key;
pub const sa_db_tx_delete_u8_key = _db_api.sa_db_tx_delete_u8_key;
pub const sa_db_tx_delete_i8_key = _db_api.sa_db_tx_delete_i8_key;
pub const sa_db_tx_delete_u16_key = _db_api.sa_db_tx_delete_u16_key;
pub const sa_db_tx_delete_i16_key = _db_api.sa_db_tx_delete_i16_key;
pub const sa_db_tx_delete_i64_key = _db_api.sa_db_tx_delete_i64_key;
pub const sa_db_tx_delete_u64_pair_key = _db_api.sa_db_tx_delete_u64_pair_key;
pub const sa_db_tx_delete_u64_i64_pair_key = _db_api.sa_db_tx_delete_u64_i64_pair_key;
pub const sa_db_tx_delete_blob_eq_key = _db_api.sa_db_tx_delete_blob_eq_key;
pub const sa_db_tx_commit = _db_api.sa_db_tx_commit;
pub const sa_db_tx_rollback = _db_api.sa_db_tx_rollback;
pub const sa_db_coltx_begin = _db_api.sa_db_coltx_begin;
pub const sa_db_coltx_add_columns = _db_api.sa_db_coltx_add_columns;
pub const sa_db_coltx_commit = _db_api.sa_db_coltx_commit;
pub const sa_db_coltx_rollback = _db_api.sa_db_coltx_rollback;
pub const sa_db_create_u64_index = _db_api.sa_db_create_u64_index;
pub const sa_db_create_i64_index = _db_api.sa_db_create_i64_index;
pub const sa_db_create_u32_index = _db_api.sa_db_create_u32_index;
pub const sa_db_create_i32_index = _db_api.sa_db_create_i32_index;
pub const sa_db_create_u8_index = _db_api.sa_db_create_u8_index;
pub const sa_db_create_i8_index = _db_api.sa_db_create_i8_index;
pub const sa_db_create_u16_index = _db_api.sa_db_create_u16_index;
pub const sa_db_create_i16_index = _db_api.sa_db_create_i16_index;
pub const sa_db_create_f32_index = _db_api.sa_db_create_f32_index;
pub const sa_db_create_f64_index = _db_api.sa_db_create_f64_index;
pub const sa_db_create_u64_pair_index = _db_api.sa_db_create_u64_pair_index;
pub const sa_db_create_u64_i64_pair_index = _db_api.sa_db_create_u64_i64_pair_index;
pub const sa_db_create_blob_eq_index = _db_api.sa_db_create_blob_eq_index;
pub const sa_db_create_blob_token_index = _db_api.sa_db_create_blob_token_index;
pub const sa_db_create_blob_prefix_index = _db_api.sa_db_create_blob_prefix_index;
pub const sa_db_create_blob_contains_index = _db_api.sa_db_create_blob_contains_index;
pub const sa_db_create_indexes = _db_api.sa_db_create_indexes;
pub const sa_db_dict_intern = _db_api.sa_db_dict_intern;
pub const sa_db_dict_intern_many = _db_api.sa_db_dict_intern_many;
pub const sa_db_dict_lookup = _db_api.sa_db_dict_lookup;
pub const sa_db_dict_value_len = _db_api.sa_db_dict_value_len;
pub const sa_db_dict_value_copy = _db_api.sa_db_dict_value_copy;
pub const sa_db_blob_value_len = _db_api.sa_db_blob_value_len;
pub const sa_db_blob_value_copy = _db_api.sa_db_blob_value_copy;
pub const sa_db_delete_u64_key = _db_api.sa_db_delete_u64_key;
pub const sa_db_delete_u32_key = _db_api.sa_db_delete_u32_key;
pub const sa_db_delete_i32_key = _db_api.sa_db_delete_i32_key;
pub const sa_db_delete_u8_key = _db_api.sa_db_delete_u8_key;
pub const sa_db_delete_i8_key = _db_api.sa_db_delete_i8_key;
pub const sa_db_delete_u16_key = _db_api.sa_db_delete_u16_key;
pub const sa_db_delete_i16_key = _db_api.sa_db_delete_i16_key;
pub const sa_db_delete_i64_key = _db_api.sa_db_delete_i64_key;
pub const sa_db_delete_u64_pair_key = _db_api.sa_db_delete_u64_pair_key;
pub const sa_db_delete_u64_i64_pair_key = _db_api.sa_db_delete_u64_i64_pair_key;
pub const sa_db_delete_blob_eq_key = _db_api.sa_db_delete_blob_eq_key;
pub const sa_db_verify = _db_api.sa_db_verify;
pub const sa_db_snapshot = _db_api.sa_db_snapshot;
pub const sa_db_restore = _db_api.sa_db_restore;
pub const sa_db_recover = _db_api.sa_db_recover;
pub const sa_db_compact = _db_api.sa_db_compact;
pub const sa_db_lock = _db_api.sa_db_lock;
pub const sa_db_unlock = _db_api.sa_db_unlock;
pub const sa_db_update_u64_add = _db_api.sa_db_update_u64_add;
pub const sa_db_open_read_table = _db_api.sa_db_open_read_table;
pub const sa_db_close_read_table = _db_api.sa_db_close_read_table;
pub const sa_db_snapshot_info_handle = _db_api.sa_db_snapshot_info_handle;
pub const sa_db_column_info_handle = _db_api.sa_db_column_info_handle;
pub const sa_db_column_logical_info_handle = _db_api.sa_db_column_logical_info_handle;
pub const sa_db_export_null_bitmap_handle = _db_api.sa_db_export_null_bitmap_handle;
pub const sa_db_dict_lookup_handle = _db_api.sa_db_dict_lookup_handle;
pub const sa_db_dict_value_len_handle = _db_api.sa_db_dict_value_len_handle;
pub const sa_db_dict_value_copy_handle = _db_api.sa_db_dict_value_copy_handle;
pub const sa_db_blob_value_len_handle = _db_api.sa_db_blob_value_len_handle;
pub const sa_db_blob_value_copy_handle = _db_api.sa_db_blob_value_copy_handle;
pub const sa_db_filter_blob_eq_handle = _db_api.sa_db_filter_blob_eq_handle;
pub const sa_db_filter_blob_contains_handle = _db_api.sa_db_filter_blob_contains_handle;
pub const sa_db_filter_blob_token_handle = _db_api.sa_db_filter_blob_token_handle;
pub const sa_db_filter_blob_prefix_handle = _db_api.sa_db_filter_blob_prefix_handle;
pub const sa_db_filter_rows_blob_eq_handle = _db_api.sa_db_filter_rows_blob_eq_handle;
pub const sa_db_filter_rows_blob_contains_handle = _db_api.sa_db_filter_rows_blob_contains_handle;
pub const sa_db_filter_rows_blob_token_handle = _db_api.sa_db_filter_rows_blob_token_handle;
pub const sa_db_filter_rows_blob_prefix_handle = _db_api.sa_db_filter_rows_blob_prefix_handle;
pub const sa_db_sum_u64_handle = _db_api.sa_db_sum_u64_handle;
pub const sa_db_sum_i64_handle = _db_api.sa_db_sum_i64_handle;
pub const sa_db_stats_rows_u64_handle = _db_api.sa_db_stats_rows_u64_handle;
pub const sa_db_stats_rows_i64_handle = _db_api.sa_db_stats_rows_i64_handle;
pub const sa_db_group_sum_i64_by_u64_handle = _db_api.sa_db_group_sum_i64_by_u64_handle;
pub const sa_db_group_rows_sum_i64_by_u64_handle = _db_api.sa_db_group_rows_sum_i64_by_u64_handle;
pub const sa_db_group_sum_i64_by_u64_sorted_handle = _db_api.sa_db_group_sum_i64_by_u64_sorted_handle;
pub const sa_db_group_rows_sum_i64_by_u64_sorted_handle = _db_api.sa_db_group_rows_sum_i64_by_u64_sorted_handle;
pub const sa_db_group_stats_i64_by_u64_handle = _db_api.sa_db_group_stats_i64_by_u64_handle;
pub const sa_db_group_rows_stats_i64_by_u64_handle = _db_api.sa_db_group_rows_stats_i64_by_u64_handle;
pub const sa_db_group_stats_i64_by_u64_sorted_handle = _db_api.sa_db_group_stats_i64_by_u64_sorted_handle;
pub const sa_db_group_rows_stats_i64_by_u64_sorted_handle = _db_api.sa_db_group_rows_stats_i64_by_u64_sorted_handle;
pub const sa_db_count_u64_eq_handle = _db_api.sa_db_count_u64_eq_handle;
pub const sa_db_count_dict_eq_handle = _db_api.sa_db_count_dict_eq_handle;
pub const sa_db_count_u64_cmp_handle = _db_api.sa_db_count_u64_cmp_handle;
pub const sa_db_count_i64_cmp_handle = _db_api.sa_db_count_i64_cmp_handle;
pub const sa_db_count_u32_cmp_handle = _db_api.sa_db_count_u32_cmp_handle;
pub const sa_db_count_i32_cmp_handle = _db_api.sa_db_count_i32_cmp_handle;
pub const sa_db_count_u8_cmp_handle = _db_api.sa_db_count_u8_cmp_handle;
pub const sa_db_count_i8_cmp_handle = _db_api.sa_db_count_i8_cmp_handle;
pub const sa_db_count_u16_cmp_handle = _db_api.sa_db_count_u16_cmp_handle;
pub const sa_db_count_i16_cmp_handle = _db_api.sa_db_count_i16_cmp_handle;
pub const sa_db_count_f32_cmp_handle = _db_api.sa_db_count_f32_cmp_handle;
pub const sa_db_count_f64_cmp_handle = _db_api.sa_db_count_f64_cmp_handle;
pub const sa_db_count_bool_handle = _db_api.sa_db_count_bool_handle;
pub const sa_db_find_u64_handle = _db_api.sa_db_find_u64_handle;
pub const sa_db_find_i64_handle = _db_api.sa_db_find_i64_handle;
pub const sa_db_find_u32_handle = _db_api.sa_db_find_u32_handle;
pub const sa_db_find_i32_handle = _db_api.sa_db_find_i32_handle;
pub const sa_db_find_u8_handle = _db_api.sa_db_find_u8_handle;
pub const sa_db_find_i8_handle = _db_api.sa_db_find_i8_handle;
pub const sa_db_find_u16_handle = _db_api.sa_db_find_u16_handle;
pub const sa_db_find_i16_handle = _db_api.sa_db_find_i16_handle;
pub const sa_db_find_f32_handle = _db_api.sa_db_find_f32_handle;
pub const sa_db_find_f64_handle = _db_api.sa_db_find_f64_handle;
pub const sa_db_find_bool_handle = _db_api.sa_db_find_bool_handle;
pub const sa_db_find_u64_pair_handle = _db_api.sa_db_find_u64_pair_handle;
pub const sa_db_find_u64_i64_pair_handle = _db_api.sa_db_find_u64_i64_pair_handle;
pub const sa_db_range_u64_handle = _db_api.sa_db_range_u64_handle;
pub const sa_db_range_i64_handle = _db_api.sa_db_range_i64_handle;
pub const sa_db_range_u32_handle = _db_api.sa_db_range_u32_handle;
pub const sa_db_range_i32_handle = _db_api.sa_db_range_i32_handle;
pub const sa_db_range_u8_handle = _db_api.sa_db_range_u8_handle;
pub const sa_db_range_i8_handle = _db_api.sa_db_range_i8_handle;
pub const sa_db_range_u16_handle = _db_api.sa_db_range_u16_handle;
pub const sa_db_range_i16_handle = _db_api.sa_db_range_i16_handle;
pub const sa_db_range_f32_handle = _db_api.sa_db_range_f32_handle;
pub const sa_db_range_f64_handle = _db_api.sa_db_range_f64_handle;
pub const sa_db_range_u64_null_bitmap_handle = _db_api.sa_db_range_u64_null_bitmap_handle;
pub const sa_db_range_i64_null_bitmap_handle = _db_api.sa_db_range_i64_null_bitmap_handle;
pub const sa_db_range_decimal_i64_handle = _db_api.sa_db_range_decimal_i64_handle;
pub const sa_db_range_decimal_i64_null_bitmap_handle = _db_api.sa_db_range_decimal_i64_null_bitmap_handle;
pub const sa_db_range_date_handle = _db_api.sa_db_range_date_handle;
pub const sa_db_range_date_null_bitmap_handle = _db_api.sa_db_range_date_null_bitmap_handle;
pub const sa_db_range_timestamp_ms_handle = _db_api.sa_db_range_timestamp_ms_handle;
pub const sa_db_range_timestamp_ms_null_bitmap_handle = _db_api.sa_db_range_timestamp_ms_null_bitmap_handle;
pub const sa_db_range_timestamp_us_handle = _db_api.sa_db_range_timestamp_us_handle;
pub const sa_db_range_timestamp_us_null_bitmap_handle = _db_api.sa_db_range_timestamp_us_null_bitmap_handle;
pub const sa_db_range_u64_pair_handle = _db_api.sa_db_range_u64_pair_handle;
pub const sa_db_range_u64_i64_pair_handle = _db_api.sa_db_range_u64_i64_pair_handle;
pub const sa_db_range_u64_date_pair_handle = _db_api.sa_db_range_u64_date_pair_handle;
pub const sa_db_range_u64_timestamp_ms_pair_handle = _db_api.sa_db_range_u64_timestamp_ms_pair_handle;
pub const sa_db_range_u64_timestamp_us_pair_handle = _db_api.sa_db_range_u64_timestamp_us_pair_handle;
pub const sa_db_filter_u64_pair_key1_handle = _db_api.sa_db_filter_u64_pair_key1_handle;
pub const sa_db_filter_u64_i64_pair_key1_handle = _db_api.sa_db_filter_u64_i64_pair_key1_handle;
pub const sa_db_filter_bool_handle = _db_api.sa_db_filter_bool_handle;
pub const sa_db_filter_dict_eq_handle = _db_api.sa_db_filter_dict_eq_handle;
pub const sa_db_filter_rows_u64_range_handle = _db_api.sa_db_filter_rows_u64_range_handle;
pub const sa_db_filter_rows_i64_range_handle = _db_api.sa_db_filter_rows_i64_range_handle;
pub const sa_db_filter_rows_dict_eq_handle = _db_api.sa_db_filter_rows_dict_eq_handle;
pub const sa_db_filter_rows_u64_range_null_bitmap_handle = _db_api.sa_db_filter_rows_u64_range_null_bitmap_handle;
pub const sa_db_filter_rows_i64_range_null_bitmap_handle = _db_api.sa_db_filter_rows_i64_range_null_bitmap_handle;
pub const sa_db_plan_u64_i64_ranges_handle = _db_api.sa_db_plan_u64_i64_ranges_handle;
pub const sa_db_plan_u64_u64_ranges_handle = _db_api.sa_db_plan_u64_u64_ranges_handle;
pub const sa_db_plan_i64_i64_ranges_handle = _db_api.sa_db_plan_i64_i64_ranges_handle;
pub const sa_db_plan_u64_blob_eq_handle = _db_api.sa_db_plan_u64_blob_eq_handle;
pub const sa_db_plan_u64_dict_eq_handle = _db_api.sa_db_plan_u64_dict_eq_handle;
pub const sa_db_plan_i64_dict_eq_handle = _db_api.sa_db_plan_i64_dict_eq_handle;
pub const sa_db_plan_i64_blob_eq_handle = _db_api.sa_db_plan_i64_blob_eq_handle;
pub const sa_db_plan_u64_i64_blob_eq_handle = _db_api.sa_db_plan_u64_i64_blob_eq_handle;
pub const sa_db_plan_u64_i64_dict_eq_handle = _db_api.sa_db_plan_u64_i64_dict_eq_handle;
pub const sa_db_plan_u64_i64_bool_handle = _db_api.sa_db_plan_u64_i64_bool_handle;
pub const sa_db_plan_u64_i64_i64_ranges_handle = _db_api.sa_db_plan_u64_i64_i64_ranges_handle;
pub const sa_db_plan_u64_date_decimal_i64_handle = _db_api.sa_db_plan_u64_date_decimal_i64_handle;
pub const sa_db_filter_rows_f32_range_handle = _db_api.sa_db_filter_rows_f32_range_handle;
pub const sa_db_filter_rows_f64_range_handle = _db_api.sa_db_filter_rows_f64_range_handle;
pub const sa_db_filter_rows_u32_range_handle = _db_api.sa_db_filter_rows_u32_range_handle;
pub const sa_db_filter_rows_i32_range_handle = _db_api.sa_db_filter_rows_i32_range_handle;
pub const sa_db_filter_rows_u8_range_handle = _db_api.sa_db_filter_rows_u8_range_handle;
pub const sa_db_filter_rows_i8_range_handle = _db_api.sa_db_filter_rows_i8_range_handle;
pub const sa_db_filter_rows_u16_range_handle = _db_api.sa_db_filter_rows_u16_range_handle;
pub const sa_db_filter_rows_i16_range_handle = _db_api.sa_db_filter_rows_i16_range_handle;
pub const sa_db_filter_rows_decimal_i64_range_handle = _db_api.sa_db_filter_rows_decimal_i64_range_handle;
pub const sa_db_filter_rows_decimal_i64_range_null_bitmap_handle = _db_api.sa_db_filter_rows_decimal_i64_range_null_bitmap_handle;
pub const sa_db_filter_rows_date_range_handle = _db_api.sa_db_filter_rows_date_range_handle;
pub const sa_db_filter_rows_date_range_null_bitmap_handle = _db_api.sa_db_filter_rows_date_range_null_bitmap_handle;
pub const sa_db_filter_rows_timestamp_ms_range_handle = _db_api.sa_db_filter_rows_timestamp_ms_range_handle;
pub const sa_db_filter_rows_timestamp_ms_range_null_bitmap_handle = _db_api.sa_db_filter_rows_timestamp_ms_range_null_bitmap_handle;
pub const sa_db_filter_rows_timestamp_us_range_handle = _db_api.sa_db_filter_rows_timestamp_us_range_handle;
pub const sa_db_filter_rows_timestamp_us_range_null_bitmap_handle = _db_api.sa_db_filter_rows_timestamp_us_range_null_bitmap_handle;
pub const sa_db_filter_rows_bool_handle = _db_api.sa_db_filter_rows_bool_handle;
pub const sa_db_intersect_rows_handle = _db_api.sa_db_intersect_rows_handle;
pub const sa_db_union_rows_handle = _db_api.sa_db_union_rows_handle;
pub const sa_db_except_rows_handle = _db_api.sa_db_except_rows_handle;
pub const sa_db_sort_rows_u64_handle = _db_api.sa_db_sort_rows_u64_handle;
pub const sa_db_sort_rows_i64_handle = _db_api.sa_db_sort_rows_i64_handle;
pub const sa_db_sort_rows_f32_handle = _db_api.sa_db_sort_rows_f32_handle;
pub const sa_db_sort_rows_f64_handle = _db_api.sa_db_sort_rows_f64_handle;
pub const sa_db_sort_rows_u32_handle = _db_api.sa_db_sort_rows_u32_handle;
pub const sa_db_sort_rows_i32_handle = _db_api.sa_db_sort_rows_i32_handle;
pub const sa_db_sort_rows_u8_handle = _db_api.sa_db_sort_rows_u8_handle;
pub const sa_db_sort_rows_i8_handle = _db_api.sa_db_sort_rows_i8_handle;
pub const sa_db_sort_rows_u16_handle = _db_api.sa_db_sort_rows_u16_handle;
pub const sa_db_sort_rows_i16_handle = _db_api.sa_db_sort_rows_i16_handle;
pub const sa_db_get_u64_handle = _db_api.sa_db_get_u64_handle;
pub const sa_db_get_bool_handle = _db_api.sa_db_get_bool_handle;
pub const sa_db_get_i64_handle = _db_api.sa_db_get_i64_handle;
pub const sa_db_get_u32_handle = _db_api.sa_db_get_u32_handle;
pub const sa_db_get_i32_handle = _db_api.sa_db_get_i32_handle;
pub const sa_db_get_u8_handle = _db_api.sa_db_get_u8_handle;
pub const sa_db_get_i8_handle = _db_api.sa_db_get_i8_handle;
pub const sa_db_get_u16_handle = _db_api.sa_db_get_u16_handle;
pub const sa_db_get_i16_handle = _db_api.sa_db_get_i16_handle;
pub const sa_db_get_f32_handle = _db_api.sa_db_get_f32_handle;
pub const sa_db_get_f64_handle = _db_api.sa_db_get_f64_handle;
pub const sa_db_project_rows_handle = _db_api.sa_db_project_rows_handle;
pub const sa_db_get_row_handle = _db_api.sa_db_get_row_handle;
pub const sa_db_get_row_u64_key_handle = _db_api.sa_db_get_row_u64_key_handle;
pub const sa_db_get_row_i64_key_handle = _db_api.sa_db_get_row_i64_key_handle;
pub const sa_db_get_row_u32_key_handle = _db_api.sa_db_get_row_u32_key_handle;
pub const sa_db_get_row_i32_key_handle = _db_api.sa_db_get_row_i32_key_handle;
pub const sa_db_get_row_u8_key_handle = _db_api.sa_db_get_row_u8_key_handle;
pub const sa_db_get_row_i8_key_handle = _db_api.sa_db_get_row_i8_key_handle;
pub const sa_db_get_row_u16_key_handle = _db_api.sa_db_get_row_u16_key_handle;
pub const sa_db_get_row_i16_key_handle = _db_api.sa_db_get_row_i16_key_handle;
pub const sa_db_get_row_u64_pair_key_handle = _db_api.sa_db_get_row_u64_pair_key_handle;
pub const sa_db_get_row_u64_i64_pair_key_handle = _db_api.sa_db_get_row_u64_i64_pair_key_handle;
pub const sa_db_get_row_blob_eq_key_handle = _db_api.sa_db_get_row_blob_eq_key_handle;
pub const sa_db_min_u64_handle = _db_api.sa_db_min_u64_handle;
pub const sa_db_max_u64_handle = _db_api.sa_db_max_u64_handle;
pub const sa_db_min_i64_handle = _db_api.sa_db_min_i64_handle;
pub const sa_db_max_i64_handle = _db_api.sa_db_max_i64_handle;
pub const sa_db_min_u32_handle = _db_api.sa_db_min_u32_handle;
pub const sa_db_max_u32_handle = _db_api.sa_db_max_u32_handle;
pub const sa_db_min_i32_handle = _db_api.sa_db_min_i32_handle;
pub const sa_db_max_i32_handle = _db_api.sa_db_max_i32_handle;
pub const sa_db_min_u8_handle = _db_api.sa_db_min_u8_handle;
pub const sa_db_max_u8_handle = _db_api.sa_db_max_u8_handle;
pub const sa_db_min_i8_handle = _db_api.sa_db_min_i8_handle;
pub const sa_db_max_i8_handle = _db_api.sa_db_max_i8_handle;
pub const sa_db_min_u16_handle = _db_api.sa_db_min_u16_handle;
pub const sa_db_max_u16_handle = _db_api.sa_db_max_u16_handle;
pub const sa_db_min_i16_handle = _db_api.sa_db_min_i16_handle;
pub const sa_db_max_i16_handle = _db_api.sa_db_max_i16_handle;
pub const sa_db_min_f32_handle = _db_api.sa_db_min_f32_handle;
pub const sa_db_max_f32_handle = _db_api.sa_db_max_f32_handle;
pub const sa_db_min_f64_handle = _db_api.sa_db_min_f64_handle;
pub const sa_db_max_f64_handle = _db_api.sa_db_max_f64_handle;
pub const sa_db_set_unsafe_no_sync = _db_api.sa_db_set_unsafe_no_sync;

const skills = [_]plugin.SkillSection{
    .{
        .name = "database",
        .summary = "Standalone DB schema bootstrap and table helpers",
        .items = &.{
            "db init <schema.sadb-schema>",
            "db register <query.sa>",
            "db register-aot <hash> --lib <lib.so> [--symbol <name>] [--replace]",
            "db exec <hash> [--params <file>] [--fuel <steps>]",
            "db ingest <table> <csv|jsonl>",
            "db ingest <table> <leaf.csv> --managed-csv --require-unique-u64=COLUMN",
            "db index-u64 <table> <column-index> [unique]",
            "db inspect <table|hash>",
            "db status <table>",
            "db snapshot <table>",
            "db restore <table> <epoch>",
            "db recover <table>",
            "db verify <table>",
            "db compact <table>",
            "db lock <table>",
            "db unlock <table>",
            "db create <schema.sadb-schema> [--unique-u64=COLUMN]",
            "db select <table> <--checkpointed|--current> <SQL> <--bind-i64=N|--bind-null>",
            "db insert <table> <SQL> <--bind-i64=N...> [--require-unique-u64=COLUMN]",
            "db insert-batch <table> <SQL> --rows=N <--bind-i64=V...> --require-unique-u64=COLUMN",
        },
    },
};

fn isDbCliError(err: anyerror) bool {
    return switch (err) {
        error.MissingSourcePath,
        error.UnexpectedArgument, error.ManagedCsvFields, error.ManagedCsvLimit,
        error.InvalidPath,
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.BrokerIoFailed,
        error.InterfacePublicationUnconfirmed,
        error.CatalogPublicationUnconfirmed,
        error.ScopeUnsupported,
        error.InvalidFormat,
        error.InvalidQueryHash,
        error.QueryRegistryCorrupted,
        error.QueryPayloadCorrupted,
        error.InvalidParams,
        error.SchemaMismatch,
        error.ColumnTypeMismatch,
        error.SnapshotCorrupted,
        error.Locked,
        error.CursorOverflow,
        error.SnapshotMissing,
        error.VerifyFailed,
        error.QueryHashUnknown,
        error.DuplicateRegister,
        error.DbCapabilityEscalation,
        error.RowNotCheckpointed,
        error.UnsupportedPublishedRow,
        error.UnsupportedSelect,
        error.OrderKeyConflict, error.UniqueAppendHostUnsupported, error.UniqueTableHostUnsupported,
        error.BatchHostUnsupported, error.BatchKeyConflict,
        error.BoundAppendUnsupported, error.BoundAppendStale, error.BoundAppendBusy, error.BoundAppendHostUnsupported, error.CurrentSnapshotUnavailable,
        error.SelectLimit,
        error.UnsupportedOperation,
        error.StaleMetadata,
        error.ConstraintViolation,
        error.CommitUncertain,
        error.StorageUnavailable,
        error.TableAlreadyExists,
        error.FuelExhausted,
        error.InvalidFuelLimit,
        error.AotLibraryInvalid,
        error.AotSymbolMissing,
        error.AotAbiMismatch,
        error.AotUnsupportedShape,
        error.AotAlreadyRegistered,
        error.OutOfMemory,
        => true,
        else => false,
    };
}

fn dbCliHint(argv: []const []const u8, err: anyerror) []const u8 {
    const sub = if (argv.len >= 3) argv[2] else "";
    return switch (err) {
        error.MissingSourcePath => if (sub.len == 0)
            "usage: sa db <init|create|register|register-aot|exec|ingest|index-u64|inspect|status|snapshot|restore|recover|verify|compact|lock|unlock> ..."
        else if (std.mem.eql(u8, sub, "init"))
            "usage: sa db init <schema.sadb-schema>"
        else if (std.mem.eql(u8, sub, "create"))
            "usage: sa db create <schema.sadb-schema> [--unique-u64=COLUMN]"
        else if (std.mem.eql(u8, sub, "register"))
            "usage: sa db register <query.sa>"
        else if (std.mem.eql(u8, sub, "register-aot"))
            "usage: sa db register-aot <hash> --lib <lib.so> [--symbol <name>] [--replace]"
        else if (std.mem.eql(u8, sub, "exec"))
            "usage: sa db exec <hash> [--params <file>] [--fuel <steps>]"
        else if (std.mem.eql(u8, sub, "ingest"))
            "usage: sa db ingest <table> <csv|jsonl>"
        else if (std.mem.eql(u8, sub, "index-u64"))
            "usage: sa db index-u64 <table> <column-index> [unique]"
        else if (std.mem.eql(u8, sub, "restore"))
            "usage: sa db restore <table> <epoch>"
        else if (std.mem.eql(u8, sub, "recover"))
            "usage: sa db recover <table>"
        else
            "usage: sa db <init|register|register-aot|exec|ingest|index-u64|inspect|status|snapshot|restore|recover|verify|compact|lock|unlock> ...",
        error.ManagedCsvFields => "use a project-owned .csv leaf, a complete identifier header, signed decimal cells and --require-unique-u64=COLUMN",
        error.ManagedCsvLimit => "import up to 64 rows and 32768 bytes as one transaction; no part was submitted",
        error.UnexpectedArgument => "remove the extra DB argument",
        error.InvalidPath => "check the DB schema or table path",
        error.FileNotFound, error.NotDir => "check that the DB schema file exists",
        error.AccessDenied => "check host and plugin grants on single files in the project root; init needs schema read and interface write (or --stdout)",
        error.BrokerIoFailed => "check the host supports scoped interface I/O on this filesystem",
        error.CatalogPublicationUnconfirmed => "keep existing files and reconcile the table catalog in this project; do not blindly retry",
        error.ScopeUnsupported => "use a host with scoped table creation; no ambient storage fallback is used",
        error.InterfacePublicationUnconfirmed => "check the interface before retrying; publication may already be visible",
        error.InvalidFormat => "check the DB schema format",
        error.InvalidQueryHash => "use a 64-character hexadecimal DB query hash",
        error.QueryRegistryCorrupted => "re-register the query or repair the corrupted DB qmod registry metadata",
        error.QueryPayloadCorrupted => "re-register the query or restore the corrupted DB qmod payload",
        error.InvalidParams => "check params.bin layout and byte length",
        error.SchemaMismatch => "refresh or restore the table schema before running this query",
        error.ColumnTypeMismatch => "use a u64 DB column for this atomic or typed DB operation",
        error.SnapshotCorrupted => "verify, restore, or rebuild the corrupted table snapshot before exec",
        error.Locked => "unlock or restore the table before writing",
        error.CursorOverflow => "reduce input rows or increase MAX_ROWS",
        error.SnapshotMissing => "check the requested snapshot epoch",
        error.VerifyFailed => "table segment or schema hash verification failed",
        error.QueryHashUnknown => "register the query hash before exec or inspect",
        error.DuplicateRegister => "keep the original source path, grants, and entrypoint for this registered hash",
        error.DbCapabilityEscalation => "add explicit db_read/db_write/db_atomic_cursor grants for the query instructions",
        error.StaleMetadata => "retry the DB operation after refreshing table metadata",
        error.ConstraintViolation => "use unique values for columns with unique DB indexes",
        error.OrderKeyConflict => "do not resubmit; read the current row by its business key and compare the bound values",
        error.BatchKeyConflict => "check the proposed keys and reconcile current rows; do not re-submit automatically",
        error.BatchHostUnsupported => "use a host with atomic batch support; do not split into individually committed rows",
        error.UniqueAppendHostUnsupported => "use a host supporting object-bound declared-key writes; do not drop the constraint",
        error.CommitUncertain => "reconcile using a fresh reader and a stable business ID; do not blindly retry",
        error.TableAlreadyExists => "open the existing table; schema creation does not reset it",
        error.StorageUnavailable => "check support for the bound table directory and regular WAL/lock objects; no pathname fallback is used",
        error.FuelExhausted => "raise the limit with --fuel <steps> or SA_DB_QMOD_FUEL, or simplify the query module",
        error.InvalidFuelLimit => "use a positive integer step budget for --fuel or SA_DB_QMOD_FUEL",
        error.AotLibraryInvalid => "check that the AOT library exists, is a valid shared library, and still matches the hash recorded at registration",
        error.AotSymbolMissing => "rebuild the AOT library with the SA AOT ABI exports (sa_db_aot_abi_version and the entry symbol)",
        error.AotAbiMismatch => "rebuild the AOT library against the current SA AOT ABI version",
        error.AotUnsupportedShape => "this module shape (atomic cursor, blob grant, or multi-table) has no AOT tier; run it interpreted",
        error.AotAlreadyRegistered => "the module already has a different AOT library; pass --replace to substitute it explicitly",
        error.UnsupportedOperation => "this DB operation is not implemented yet",
        error.OutOfMemory => "free memory and retry",
        else => "check DB command arguments",
    };
}

fn writeDbCliError(writer: anytype, argv: []const []const u8, err: anyerror) !void {
    const message = switch (err) {
        error.MissingSourcePath => "missing required DB operand",
        error.ManagedCsvFields => "unsupported managed CSV fields or options",
        error.ManagedCsvLimit => "managed CSV exceeds the atomic import limit",
        error.UnexpectedArgument => "unexpected DB argument",
        error.InvalidPath => "invalid DB path",
        error.FileNotFound => "DB path not found",
        error.NotDir => "DB path is not a directory",
        error.AccessDenied => "DB path access denied",
        error.BrokerIoFailed => "scoped DB file operation failed",
        error.InterfacePublicationUnconfirmed => "DB interface publication not confirmed",
        error.CatalogPublicationUnconfirmed => "DB catalog publication not confirmed",
        error.ScopeUnsupported => "DB host does not support scoped table creation",
        error.UniqueTableHostUnsupported => "DB host does not support object-bound unique table creation",
        error.InvalidFormat => "invalid DB schema format",
        error.InvalidQueryHash => "invalid DB query hash",
        error.QueryRegistryCorrupted => "DB query registry metadata is corrupted",
        error.QueryPayloadCorrupted => "DB query payload is corrupted",
        error.InvalidParams => "invalid DB params format",
        error.SchemaMismatch => "DB schema hash mismatch",
        error.ColumnTypeMismatch => "DB column type mismatch",
        error.SnapshotCorrupted => "DB snapshot is corrupted",
        error.Locked => "DB table is locked",
        error.CursorOverflow => "DB table cursor overflow",
        error.SnapshotMissing => "DB snapshot not found",
        error.VerifyFailed => "DB verification failed",
        error.QueryHashUnknown => "DB query hash is unknown",
        error.DuplicateRegister => "DB query hash is already registered with different metadata",
        error.DbCapabilityEscalation => "DB query capability escalation",
        error.StaleMetadata => "DB table metadata changed during exec",
        error.ConstraintViolation => "DB constraint violation",
        error.OrderKeyConflict => "managed INSERT was not published: declared unique order key already exists; reconcile the current row",
        error.BatchKeyConflict => "whole batch was not published: conflicting declared order key",
        error.BatchHostUnsupported => "DB host does not support an object-bound atomic order batch",
        error.UniqueAppendHostUnsupported => "DB host does not support object-bound unique INSERT",
        error.CommitUncertain => "DB commit result is uncertain",
        error.TableAlreadyExists => "DB table already exists or has retained storage state",
        error.StorageUnavailable => "DB durable storage object unavailable",
        error.FuelExhausted => "DB query fuel exhausted",
        error.InvalidFuelLimit => "invalid DB fuel limit",
        error.AotLibraryInvalid => "DB AOT library is invalid or changed since registration",
        error.AotSymbolMissing => "DB AOT library is missing a required export",
        error.AotAbiMismatch => "DB AOT library ABI version mismatch",
        error.AotUnsupportedShape => "DB module shape is not supported by the AOT tier",
        error.AotAlreadyRegistered => "DB query hash already has a registered AOT library",
        error.RowNotCheckpointed => "row not present in the checkpointed manifest",
        error.UnsupportedPublishedRow => "checkpointed read supports bounded, non-null plain integer columns only",
        error.UnsupportedSelect => "unsupported checkpointed SELECT statement, table or column",
        error.BoundAppendUnsupported => "unsupported managed INSERT: table, bound columns, constraints or active log shape",
        error.BoundAppendHostUnsupported => "host does not support object-bound INSERT",
        error.CurrentSnapshotUnavailable => "current managed read unavailable; a checkpointed miss is not permission to resubmit an order",
        error.BoundAppendStale => "managed INSERT was not published: refresh the current table state",
        error.BoundAppendBusy => "managed INSERT was not published: another writer holds the table",
        error.SelectLimit => "checkpointed SELECT exceeds its supported query or signed integer result limit",
        error.UnsupportedOperation => "DB operation is not implemented",
        error.OutOfMemory => "out of memory while processing DB command",
        else => @errorName(err),
    };
    try writer.print("error[SA-DB-CLI]: {s}\n", .{message});
    try writer.print("  help: {s}\n", .{dbCliHint(argv, err)});
}

/// A host project grant, not the plugin process's cwd, chooses both objects.
fn runDbInit(ctx: *const plugin.Context, allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    var stream_only = false;
    for (argv[4..]) |flag| {
        if (std.mem.eql(u8, flag, "--stdout") and !stream_only) {
            stream_only = true;
        } else if (std.mem.eql(u8, flag, "--allow-read") or std.mem.startsWith(u8, flag, "--allow-read=") or
            std.mem.eql(u8, flag, "--allow-write") or std.mem.startsWith(u8, flag, "--allow-write=")) {
            // The real SCI host has already interpreted these options. The
            // plugin never derives rights from their presence or value.
            continue;
        } else return error.UnexpectedArgument;
    }
    const source_path = argv[3];
    const source = try plugin.projectSchemaBytes(ctx, allocator, source_path);
    defer allocator.free(source);
    var parsed = schema.compile(allocator, source, source_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidFormat,
    };
    defer parsed.deinit();
    if (stream_only) {
        try schema.writeIface(stdout, parsed);
        return 0;
    }
    const iface = try schema.ifaceFilePath(allocator, source_path);
    defer allocator.free(iface);
    var generated: std.Io.Writer.Allocating = .init(allocator);
    defer generated.deinit();
    try schema.writeIface(&generated.writer, parsed);
    try plugin.publishInterface(ctx, iface, generated.written());
    try stdout.print("{s}\n", .{iface});
    return 0;
}

fn runDbCreate(ctx: *const plugin.Context, allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    const key_option="--unique-u64=";var unique:?[]const u8=null;
    for (argv[4..]) |flag| {
        if(std.mem.startsWith(u8,flag,key_option)){
            if(unique!=null)return error.InvalidParams;
            unique=try cliTableIdentifier(flag[key_option.len..]);
            continue;
        }
        if (!std.mem.eql(u8, flag, "--allow-read") and !std.mem.startsWith(u8, flag, "--allow-read=") and
            !std.mem.eql(u8, flag, "--allow-write") and !std.mem.startsWith(u8, flag, "--allow-write=")) return error.UnexpectedArgument;
    }
    const leaf = argv[3];
    if (!table.isInitialSchemaLeaf(leaf)) return error.InvalidPath;
    const source = try plugin.projectSchemaBytes(ctx, allocator, leaf);
    defer allocator.free(source);
    if(unique)|key|{
        var image=try table.prepareFirstUniqueImage(allocator,leaf,source,key);defer image.deinit();
        const b=image.initial;
        const req=plugin.TableCreateRequest{.table_ptr=b.table_name.ptr,.table_len=b.table_name.len,.schema_sha=b.schema_sha,
            .iface_ptr=b.iface.ptr,.iface_len=b.iface.len,.meta_ptr=b.meta.ptr,.meta_len=b.meta.len,
            .manifest_ptr=b.manifest.ptr,.manifest_len=b.manifest.len};
        try plugin.publishFirstUnique(ctx,req,key,image.column,image.meta,image.manifest);
        try stdout.print("table: {s}\nrows: 0\nepoch: 1\nunique-u64: {s}\npublication: confirmed\n",.{b.table_name,key});
        return 0;
    }
    var fresh = try table.prepareInitialTableImage(allocator, leaf, source);
    defer fresh.deinit();
    try plugin.publishInitialTable(ctx, fresh.table_name, fresh.schema_sha, fresh.iface, fresh.meta, fresh.manifest);
    try stdout.print("table: {s}\nrows: 0\nepoch: 0\npublication: confirmed\n", .{fresh.table_name});
    return 0;
}

fn mapTableError(err: table.TableError) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidFormat => error.InvalidFormat,
        error.InvalidPath => error.InvalidPath,
        error.NotFound => error.FileNotFound,
        error.Locked => error.Locked,
        error.CursorOverflow => error.CursorOverflow,
        error.SnapshotMissing => error.SnapshotMissing,
        error.VerifyFailed => error.VerifyFailed,
        error.ConstraintViolation => error.ConstraintViolation,
        error.CommitUncertain => error.CommitUncertain,
        error.StorageUnavailable => error.StorageUnavailable,
        error.TableAlreadyExists => error.TableAlreadyExists,
    };
}

fn mapQmodError(err: qmod.ExecError) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidFormat => error.InvalidFormat,
        error.InvalidQueryHash => error.InvalidQueryHash,
        error.QueryRegistryCorrupted => error.QueryRegistryCorrupted,
        error.QueryPayloadCorrupted => error.QueryPayloadCorrupted,
        error.InvalidParams => error.InvalidParams,
        error.SchemaMismatch => error.SchemaMismatch,
        error.ColumnTypeMismatch => error.ColumnTypeMismatch,
        error.SnapshotCorrupted => error.SnapshotCorrupted,
        error.InvalidPath => error.InvalidPath,
        error.FileNotFound => error.FileNotFound,
        error.QueryHashUnknown => error.QueryHashUnknown,
        error.DuplicateRegister => error.DuplicateRegister,
        error.DbCapabilityEscalation => error.DbCapabilityEscalation,
        error.Locked => error.Locked,
        error.StaleMetadata => error.StaleMetadata,
        error.UnsupportedOperation => error.UnsupportedOperation,
        error.ConstraintViolation => error.ConstraintViolation,
        error.CommitUncertain => error.CommitUncertain,
        error.StorageUnavailable => error.StorageUnavailable,
        error.TableAlreadyExists => error.TableAlreadyExists,
        error.FuelExhausted => error.FuelExhausted,
        error.InvalidFuelLimit => error.InvalidFuelLimit,
        error.AotLibraryInvalid => error.AotLibraryInvalid,
        error.AotSymbolMissing => error.AotSymbolMissing,
        error.AotAbiMismatch => error.AotAbiMismatch,
        error.AotUnsupportedShape => error.AotUnsupportedShape,
        error.AotAlreadyRegistered => error.AotAlreadyRegistered,
    };
}

fn writeHash(writer: *std.Io.Writer, hash: [32]u8) !void {
    const hex = std.fmt.bytesToHex(hash, .lower);
    try writer.writeAll(hex[0..]);
}

fn isHashText(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn isHashLength(text: []const u8) bool {
    return text.len == 64;
}

fn printInfo(stdout: anytype, info: table.TableInfo) !void {
    try stdout.print("row_count: {d}\nsegment_count: {d}\nepoch: {d}\nlocked: {s}\n", .{
        info.row_count,
        info.segment_count,
        info.epoch,
        if (info.locked) "true" else "false",
    });
}

fn loadInfo(allocator: std.mem.Allocator, table_name: []const u8) anyerror!table.TableInfo {
    return table.verifyTable(allocator, ".", table_name) catch |err| return mapTableError(err);
}

fn runDbRegister(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    var result = qmod.registerQuery(allocator, argv[3]) catch |err| return mapQmodError(err);
    defer result.deinit(allocator);
    try stdout.print("Compiled: {s}\nHash: ", .{result.source_path});
    try writeHash(stdout, result.hash);
    try stdout.print("\nRegistered: {s}\nimports: {d}\ngrants: {d}\nkind: {s}\nwrite_capability: {s}\n", .{ result.qmod_path, result.imports, result.grants, result.kind, if (result.write_capability) "true" else "false" });
    return 0;
}

fn runDbRegisterAot(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    var lib_path: ?[]const u8 = null;
    var symbol: ?[]const u8 = null;
    var replace = false;
    var idx: usize = 4;
    while (idx < argv.len) {
        if (std.mem.eql(u8, argv[idx], "--lib")) {
            if (idx + 1 >= argv.len) return error.UnexpectedArgument;
            lib_path = argv[idx + 1];
            idx += 2;
        } else if (std.mem.eql(u8, argv[idx], "--symbol")) {
            if (idx + 1 >= argv.len) return error.UnexpectedArgument;
            symbol = argv[idx + 1];
            idx += 2;
        } else if (std.mem.eql(u8, argv[idx], "--replace")) {
            replace = true;
            idx += 1;
        } else return error.UnexpectedArgument;
    }
    const lib = lib_path orelse return error.MissingSourcePath;
    var result = qmod.registerAot(allocator, argv[3], lib, symbol, replace) catch |err| return mapQmodError(err);
    defer result.deinit(allocator);
    try stdout.print("AOT registered: ", .{});
    try writeHash(stdout, result.hash);
    try stdout.print("\nlibrary: {s}\nlib_sha256: {s}\nsymbol: {s}\nabi_version: {d}\n", .{ result.lib_path, result.lib_sha256, result.symbol, result.abi_version });
    return 0;
}

fn runDbExec(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    var params_path: ?[]const u8 = null;
    var fuel_limit: ?u64 = null;
    var idx: usize = 4;
    while (idx < argv.len) {
        if (std.mem.eql(u8, argv[idx], "--params")) {
            if (idx + 1 >= argv.len) return error.UnexpectedArgument;
            params_path = argv[idx + 1];
            idx += 2;
        } else if (std.mem.eql(u8, argv[idx], "--fuel")) {
            if (idx + 1 >= argv.len) return error.UnexpectedArgument;
            const parsed = std.fmt.parseInt(u64, argv[idx + 1], 10) catch return error.InvalidFuelLimit;
            if (parsed == 0) return error.InvalidFuelLimit;
            fuel_limit = parsed;
            idx += 2;
        } else return error.UnexpectedArgument;
    }
    var result = qmod.execQueryWithFuel(allocator, argv[3], params_path, fuel_limit) catch |err| return mapQmodError(err);
    defer result.deinit(allocator);
    switch (result) {
        .ok => |ok| {
            if (ok.code == 0) {
                try stdout.print("Executed: {s}\n", .{ok.function_name});
                if (ok.aot) try stdout.print("engine: aot\n", .{});
                if (ok.result_u64) |value| try stdout.print("result_u64: {d}\n", .{value});
                try stdout.print("fuel_used: {d}\n", .{ok.fuel_used});
                try stdout.print("fuel_limit: {d}\n", .{ok.fuel_limit});
            }
            return ok.code;
        },
    }
}

fn cliTableIdentifier(name: []const u8) error{InvalidPath}![]const u8 {
    return if (schema.isTableIdentifier(name)) name else error.InvalidPath;
}

fn runDbIngest(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 5) return error.MissingSourcePath;
    if (argv.len > 5) return error.UnexpectedArgument;
    const info = table.ingestTable(allocator, ".", try cliTableIdentifier(argv[3]), argv[4]) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbIndexU64(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 5) return error.MissingSourcePath;
    if (argv.len > 6) return error.UnexpectedArgument;
    const column_index = std.fmt.parseInt(usize, argv[4], 10) catch return error.InvalidFormat;
    const unique = if (argv.len == 6) blk: {
        if (!std.mem.eql(u8, argv[5], "unique")) return error.UnexpectedArgument;
        break :blk true;
    } else false;
    const info = table.createU64Index(allocator, ".", try cliTableIdentifier(argv[3]), column_index, unique) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbInspect(allocator: std.mem.Allocator, argv: []const []const u8, stdout: anytype) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    if (isHashText(argv[3])) {
        const text = qmod.inspectRegistry(allocator, argv[3]) catch |err| return mapQmodError(err);
        defer allocator.free(text);
        try stdout.writeAll(text);
        return 0;
    }
    if (isHashLength(argv[3])) return error.InvalidQueryHash;
    const info = try loadInfo(allocator, try cliTableIdentifier(argv[3]));
    try printInfo(stdout, info);
    return 0;
}

fn runDbSnapshot(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    const info = table.snapshotTable(allocator, ".", try cliTableIdentifier(argv[3])) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbRestore(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 5) return error.MissingSourcePath;
    if (argv.len > 5) return error.UnexpectedArgument;
    const epoch = std.fmt.parseInt(u64, argv[4], 10) catch return error.InvalidFormat;
    const info = table.restoreTable(allocator, ".", try cliTableIdentifier(argv[3]), epoch) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbRecover(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    const info = table.recoverTable(allocator, ".", try cliTableIdentifier(argv[3])) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbVerify(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    const info = table.verifyTable(allocator, ".", try cliTableIdentifier(argv[3])) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbCompact(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    const info = table.compactTable(allocator, ".", try cliTableIdentifier(argv[3])) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbLock(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    const info = table.lockTable(allocator, ".", try cliTableIdentifier(argv[3])) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbUnlock(allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) anyerror!?u8 {
    if (argv.len < 4) return error.MissingSourcePath;
    if (argv.len > 4) return error.UnexpectedArgument;
    const info = table.unlockTable(allocator, ".", try cliTableIdentifier(argv[3])) catch |err| return mapTableError(err);
    try printInfo(stdout, info);
    return 0;
}

fn runDbCommandImpl(ctx: *const plugin.Context, allocator: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) anyerror!?u8 {
    _ = stderr;
    if (argv.len < 2) return null;
    if (!std.mem.eql(u8, argv[1], "db")) return null;
    if (argv.len < 3) return error.MissingSourcePath;

    const sub = argv[2];
    if (std.mem.eql(u8, sub, "init")) {
        return try runDbInit(ctx, allocator, argv, stdout);
    }
    if (std.mem.eql(u8, sub, "create")) return try runDbCreate(ctx, allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "register")) return try runDbRegister(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "register-aot")) return try runDbRegisterAot(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "exec")) return try runDbExec(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "ingest")) {
        if (argv.len >= 6 and std.mem.eql(u8, argv[5], "--managed-csv"))
            return try @import("managed_csv.zig").ingest(ctx, allocator, argv, stdout);
        return try runDbIngest(allocator, argv, stdout);
    }
    if (std.mem.eql(u8, sub, "index-u64")) return try runDbIndexU64(allocator, argv, stdout);
    const is_batch=std.mem.eql(u8,sub,"insert-batch");
    if (is_batch or std.mem.eql(u8, sub, "insert")) {
        if (argv.len < 6) return error.UnexpectedArgument;
        const q=@import("read_select.zig");
        const name=try cliTableIdentifier(argv[3]);
        const plan=q.prepareInsert(argv[4]) catch return error.BoundAppendUnsupported;
        var count:u32=1;var start:usize=5;
        if(is_batch){
            const n="--rows=";
            if(!std.mem.startsWith(u8,argv[5],n))return error.InvalidParams;
            count=std.fmt.parseUnsigned(u32,argv[5][n.len..],10) catch return error.InvalidParams;
            if(count<2 or count>table.max_managed_batch_rows)return error.InvalidParams;
            start=6;
        }
        const len=plan.len*count;
        if (argv.len < start+len) return error.InvalidParams;
        var single:[q.max_columns]i64=undefined;
        const bound=if(is_batch)try allocator.alloc(i64,len) else single[0..len];
        defer if(is_batch)allocator.free(bound);
        const prefix="--bind-i64=";
        for(argv[start..][0..len],0..) |flag,i| {
            if(!std.mem.startsWith(u8,flag,prefix))return error.InvalidParams;
            bound[i]=std.fmt.parseInt(i64,flag[prefix.len..],10) catch return error.InvalidParams;
        }
        var required:?[]const u8=null;
        const key_option="--require-unique-u64=";
        for(argv[start+len..])|flag|{
            if(std.mem.startsWith(u8,flag,key_option)){
                if(required!=null)return error.InvalidParams;
                required=try cliTableIdentifier(flag[key_option.len..]);
                continue;
            }
            if(!std.mem.eql(u8,flag,"--allow-read") and !std.mem.startsWith(u8,flag,"--allow-read=") and
                !std.mem.eql(u8,flag,"--allow-write") and !std.mem.startsWith(u8,flag,"--allow-write=")) return error.UnexpectedArgument;
        }
        if(is_batch and required==null)return error.InvalidParams;
        const receipt=try @import("published_status.zig").insert(ctx,allocator,name,plan,bound[0..len],required,count);
        if(is_batch)try stdout.print("publication: confirmed\ninserted: {d}\nrows: {d}\nepoch: {d}\n",.{count,receipt.rows,receipt.epoch})
        else try stdout.print("publication: confirmed\nrows: {d}\nepoch: {d}\n",.{receipt.rows,receipt.epoch});
        return 0;
    }
    if (std.mem.eql(u8, sub, "select")) {
        if (argv.len < 7) return error.UnexpectedArgument;
        const current=std.mem.eql(u8,argv[4],"--current");
        if (!current and !std.mem.eql(u8, argv[4], "--checkpointed")) return error.UnexpectedArgument;
        const query = @import("read_select.zig");
        const name = try cliTableIdentifier(argv[3]);
        var statement = try @import("prepared_select.zig").Statement.init(allocator, argv[5]);
        defer statement.deinit();
        const prefix = "--bind-i64=";
        const binding: query.Binding = if (std.mem.eql(u8, argv[6], "--bind-null"))
            .sql_null
        else if (std.mem.startsWith(u8, argv[6], prefix))
            .{ .integer = std.fmt.parseInt(i64, argv[6][prefix.len..], 10) catch return error.InvalidParams }
        else return error.InvalidParams;
        for (argv[7..]) |flag| {
            if (!std.mem.eql(u8, flag, "--allow-read") and !std.mem.startsWith(u8, flag, "--allow-read=")) return error.UnexpectedArgument;
        }
        const view=@import("published_status.zig");
        try statement.bind(1, binding);
        const reader: view.StatementReader = .{ .ctx = ctx, .table_name = name, .current = current };
        const result = try statement.json(&reader);
        defer allocator.free(result);
        try stdout.writeAll(result);
        return 0;
    }
    if (std.mem.eql(u8, sub, "row")) {
        if (argv.len < 6 or !std.mem.eql(u8, argv[5], "--checkpointed")) return error.UnexpectedArgument;
        for (argv[6..]) |flag| {
            if (!std.mem.eql(u8, flag, "--allow-read") and !std.mem.startsWith(u8, flag, "--allow-read="))
                return error.UnexpectedArgument;
        }
        const at = std.fmt.parseUnsigned(u64, argv[4], 10) catch return error.InvalidFormat;
        const record = try @import("published_status.zig").readRow(ctx, allocator, try cliTableIdentifier(argv[3]), at);
        defer allocator.free(record.bytes);
        // No partial output if any projected field was not authorized/verified.
        try stdout.print("view: checkpointed-manifest\nwal_tip: not-read\nepoch: {d}\nrow_index: {d}\nrow_hex: {x}\n", .{ record.epoch, at, record.bytes });
        return 0;
    }
    if (std.mem.eql(u8, sub, "status") and argv.len >= 5 and std.mem.eql(u8, argv[4], "--checkpointed")) {
        for (argv[5..]) |flag| {
            if (!std.mem.eql(u8, flag, "--allow-read") and !std.mem.startsWith(u8, flag, "--allow-read="))
                return error.UnexpectedArgument;
        }
        const view = try @import("published_status.zig").load(ctx, allocator, try cliTableIdentifier(argv[3]));
        try stdout.writeAll("view: checkpointed-manifest\nwal_tip: not-read\n");
        try printInfo(stdout, .{ .row_count = view.rows, .segment_count = view.segments, .epoch = view.epoch, .locked = view.locked });
        return 0;
    }
    if (std.mem.eql(u8, sub, "inspect") or std.mem.eql(u8, sub, "status")) return try runDbInspect(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "snapshot")) return try runDbSnapshot(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "restore")) return try runDbRestore(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "recover")) return try runDbRecover(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "verify")) return try runDbVerify(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "compact")) return try runDbCompact(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "lock")) return try runDbLock(allocator, argv, stdout);
    if (std.mem.eql(u8, sub, "unlock")) return try runDbUnlock(allocator, argv, stdout);
    return error.UnexpectedArgument;
}

fn cArgvToSlice(argv: [*]const [*:0]const u8, argv_len: usize, allocator: std.mem.Allocator) ![]const []const u8 {
    const slice = argv[0..argv_len];
    var out = try allocator.alloc([]const u8, slice.len);
    errdefer allocator.free(out);
    for (slice, 0..) |arg, idx| out[idx] = std.mem.span(arg);
    return out;
}

const StreamWriterCtx = struct {
    stream: plugin.HostStream,
    io_writer: std.Io.Writer = .{ .buffer = &.{}, .end = 0, .vtable = &vtable },
    storage: [8192]u8 = std.mem.zeroes([8192]u8),

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *StreamWriterCtx = @fieldParentPtr("io_writer", w);
        const write_all = self.stream.write_all orelse return error.WriteFailed;
        const ctx = self.stream.ctx;
        if (w.end != 0) {
            if (write_all(ctx, w.buffer[0..w.end].ptr, w.end) != @intFromEnum(plugin.AbiStatus.ok)) return error.WriteFailed;
            w.end = 0;
        }
        var total: usize = 0;
        for (data, 0..) |slice, i| {
            const reps: usize = if (i == data.len - 1) splat else 1;
            var r: usize = 0;
            while (r < reps) : (r += 1) {
                if (slice.len == 0) continue;
                if (write_all(ctx, slice.ptr, slice.len) != @intFromEnum(plugin.AbiStatus.ok)) return error.WriteFailed;
                total += slice.len;
            }
        }
        return total;
    }
};

fn makeAnyWriter(stream: plugin.HostStream, storage: *StreamWriterCtx) ?*std.Io.Writer {
    if (stream.write_all == null or stream.ctx == null) return null;
    storage.* = .{ .stream = stream };
    storage.io_writer.buffer = &storage.storage;
    storage.io_writer.end = 0;
    return &storage.io_writer;
}

fn runDbCommandAbi(ctx: *const plugin.Context, argv: [*]const [*:0]const u8, argv_len: usize, stdout: plugin.HostStream, stderr: plugin.HostStream, out_code: *u8) callconv(.c) u32 {
    out_code.* = 0;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const args = cArgvToSlice(argv, argv_len, allocator) catch return @intFromEnum(plugin.AbiStatus.failed);
    defer allocator.free(args);

    var stdout_storage: StreamWriterCtx = undefined;
    var stderr_storage: StreamWriterCtx = undefined;
    const stdout_writer = makeAnyWriter(stdout, &stdout_storage) orelse return @intFromEnum(plugin.AbiStatus.failed);
    const stderr_writer = makeAnyWriter(stderr, &stderr_storage) orelse return @intFromEnum(plugin.AbiStatus.failed);

    const result = runDbCommandImpl(ctx, allocator, args, stdout_writer, stderr_writer) catch |err| {
        if (!isDbCliError(err)) return @intFromEnum(plugin.AbiStatus.failed);
        writeDbCliError(stderr_writer, args, err) catch return @intFromEnum(plugin.AbiStatus.failed);
        stdout_writer.flush() catch return @intFromEnum(plugin.AbiStatus.failed);
        stderr_writer.flush() catch return @intFromEnum(plugin.AbiStatus.failed);
        out_code.* = 1;
        return @intFromEnum(plugin.AbiStatus.ok);
    };
    stdout_writer.flush() catch return @intFromEnum(plugin.AbiStatus.failed);
    stderr_writer.flush() catch return @intFromEnum(plugin.AbiStatus.failed);
    if (result) |code| {
        out_code.* = code;
        return @intFromEnum(plugin.AbiStatus.ok);
    }
    return @intFromEnum(plugin.AbiStatus.unknown_command);
}

const CaptureStream = struct {
    buffer: *std.array_list.Managed(u8),
};

fn captureWriteAll(ctx: ?*anyopaque, bytes: [*]const u8, len: usize) callconv(.c) u32 {
    const stream = @as(*CaptureStream, @ptrCast(@alignCast(ctx orelse return @intFromEnum(plugin.AbiStatus.failed))));
    stream.buffer.appendSlice(bytes[0..len]) catch return @intFromEnum(plugin.AbiStatus.failed);
    return @intFromEnum(plugin.AbiStatus.ok);
}

fn captureHostStream(ctx: *CaptureStream) plugin.HostStream {
    return .{ .ctx = ctx, .write_all = captureWriteAll };
}

const descriptor: plugin.PluginDescriptor = .{
    .abi_version = plugin.abi_version,
    .descriptor_size = @as(u32, @intCast(@sizeOf(plugin.PluginDescriptor))),
    .name = "db",
    .init = null,
    .prebuild = null,
    .postbuild = null,
    .handle_command = runDbCommandAbi,
    .skills_ptr = skills[0..].ptr,
    .skills_len = skills.len,
};

pub export const saasm_plugin_descriptor_v1: plugin.PluginDescriptor = descriptor;
pub export fn saasm_plugin_descriptor_v1_fn(out: *plugin.PluginDescriptor) callconv(.c) void {
    out.* = descriptor;
}

test "db plugin wrapper exports runtime descriptor" {
    var exported: plugin.PluginDescriptor = undefined;
    saasm_plugin_descriptor_v1_fn(&exported);
    try std.testing.expectEqualStrings("db", std.mem.span(exported.name));
    try std.testing.expectEqual(@as(usize, 1), exported.skills_len);
    const items = exported.skills_ptr[0].items;
    try std.testing.expectEqual(@as(usize, 19), items.len);
    try std.testing.expectEqualStrings("db insert-batch <table> <SQL> --rows=N <--bind-i64=V...> --require-unique-u64=COLUMN", items[18]);
    try std.testing.expectEqualStrings("db insert <table> <SQL> <--bind-i64=N...> [--require-unique-u64=COLUMN]", items[17]);
    try std.testing.expectEqualStrings("db select <table> <--checkpointed|--current> <SQL> <--bind-i64=N|--bind-null>", items[16]);
    try std.testing.expectEqualStrings("db create <schema.sadb-schema> [--unique-u64=COLUMN]", items[15]);
    try std.testing.expectEqualStrings("db init <schema.sadb-schema>", items[0]);
    try std.testing.expectEqualStrings("db register-aot <hash> --lib <lib.so> [--symbol <name>] [--replace]", items[2]);
    try std.testing.expectEqualStrings("db index-u64 <table> <column-index> [unique]", items[5]);
    try std.testing.expectEqualStrings("db recover <table>", items[10]);
    try std.testing.expectEqualStrings("db unlock <table>", items[14]);
}

test "db plugin wrapper abi maps missing init schema to cli diagnostic" {
    var ctx = plugin.Context{ .allocator = std.testing.allocator };
    var stdout_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stdout_buffer.deinit();
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();
    var stdout_ctx = CaptureStream{ .buffer = &stdout_buffer };
    var stderr_ctx = CaptureStream{ .buffer = &stderr_buffer };

    const argv = try std.testing.allocator.alloc([*:0]const u8, 3);
    defer {
        for (argv) |arg| std.testing.allocator.free(std.mem.sliceTo(arg, 0));
        std.testing.allocator.free(argv);
    }
    argv[0] = try std.testing.allocator.dupeSentinel(u8, "sa", 0);
    argv[1] = try std.testing.allocator.dupeSentinel(u8, "db", 0);
    argv[2] = try std.testing.allocator.dupeSentinel(u8, "init", 0);

    var out_code: u8 = 255;
    const status = runDbCommandAbi(&ctx, argv.ptr, argv.len, captureHostStream(&stdout_ctx), captureHostStream(&stderr_ctx), &out_code);

    try std.testing.expectEqual(@intFromEnum(plugin.AbiStatus.ok), status);
    try std.testing.expectEqual(@as(u8, 1), out_code);
    try std.testing.expectEqual(@as(usize, 0), stdout_buffer.items.len);
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: missing required DB operand"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "usage: sa db init <schema.sadb-schema>"));
}

test "db plugin wrapper renders invalid exec params diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>", "--params", "params.bin" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.InvalidParams);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: invalid DB params format"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "check params.bin layout and byte length"));
}

test "db plugin wrapper renders fuel exhausted diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.FuelExhausted);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB query fuel exhausted"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "raise the limit with --fuel <steps> or SA_DB_QMOD_FUEL, or simplify the query module"));
}

test "db plugin wrapper renders invalid fuel limit diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>", "--fuel", "0" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.InvalidFuelLimit);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: invalid DB fuel limit"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "use a positive integer step budget for --fuel or SA_DB_QMOD_FUEL"));
}

test "db plugin wrapper classifies fuel errors as CLI diagnostics" {
    try std.testing.expect(isDbCliError(error.FuelExhausted));
    try std.testing.expect(isDbCliError(error.InvalidFuelLimit));
}

test "db plugin wrapper renders invalid query hash diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "not-a-hash" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.InvalidQueryHash);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: invalid DB query hash"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "use a 64-character hexadecimal DB query hash"));
}

test "db plugin wrapper renders corrupted registry metadata diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.QueryRegistryCorrupted);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB query registry metadata is corrupted"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "re-register the query or repair the corrupted DB qmod registry metadata"));
}

test "db plugin wrapper renders corrupted query payload diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.QueryPayloadCorrupted);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB query payload is corrupted"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "re-register the query or restore the corrupted DB qmod payload"));
}

test "db plugin wrapper renders duplicate register diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "register", "query.sa" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.DuplicateRegister);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB query hash is already registered with different metadata"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "keep the original source path, grants, and entrypoint for this registered hash"));
}

test "db plugin wrapper renders schema mismatch diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.SchemaMismatch);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB schema hash mismatch"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "refresh or restore the table schema before running this query"));
}

test "db plugin wrapper renders column type mismatch diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "register", "query.sa" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.ColumnTypeMismatch);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB column type mismatch"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "use a u64 DB column for this atomic or typed DB operation"));
}

test "db plugin wrapper renders snapshot corrupted diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "exec", "<hash>" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.SnapshotCorrupted);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB snapshot is corrupted"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "verify, restore, or rebuild the corrupted table snapshot before exec"));
}

test "db plugin wrapper renders aot library invalid diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "register-aot", "<hash>", "--lib", "libx.so" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.AotLibraryInvalid);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB AOT library is invalid or changed since registration"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "still matches the hash recorded at registration"));
}

test "db plugin wrapper renders aot already registered diagnostic" {
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();

    const argv = [_][]const u8{ "sa", "db", "register-aot", "<hash>", "--lib", "libx.so" };
    try writeDbCliError(sio.managedWriter(&stderr_buffer), &argv, error.AotAlreadyRegistered);

    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "error[SA-DB-CLI]: DB query hash already has a registered AOT library"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "pass --replace to substitute it explicitly"));
}

test "db inspect rejects malformed 64-byte hash text before table lookup" {
    var stdout_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stdout_buffer.deinit();

    const bad_hash = "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg";
    const argv = [_][]const u8{ "sa", "db", "inspect", bad_hash };
    try std.testing.expectError(error.InvalidQueryHash, runDbInspect(std.testing.allocator, &argv, sio.managedWriter(&stdout_buffer)));
}

test "db plugin wrapper runs init command through ABI" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var file = try (sio.Dir{ .inner = tmp.dir }).createFile("flash_sale.sadb-schema", .{ .truncate = true });
    defer file.close();
    try file.writeAll(
        \\#def MAX_ROWS = 10
        \\#def COL_ID_STRIDE = 8 // u64
        \\#def COL_PRICE_STRIDE = 4 // f32
    );

    // The ABI fixture owns one directory. The positive case passes a real
    // broker callback; an empty Context is a separate, explicit refusal.
    const Project = struct {
        dir: sio.Dir,
        fn call(raw: ?*anyopaque, op: u32, req: ?*const anyopaque, resp: ?*anyopaque) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return @intFromEnum(plugin.BrokerStatus.denied)));
            if (op == @intFromEnum(plugin.BrokerOp.project_read_leaf)) {
                const r: *const plugin.BrokerFsReadRequest = @ptrCast(@alignCast(req.?));
                const o: *plugin.BrokerFsReadResponse = @ptrCast(@alignCast(resp.?));
                o.value_len = 0;
                if (!std.mem.eql(u8, r.path_ptr[0..r.path_len], "flash_sale.sadb-schema")) return @intFromEnum(plugin.BrokerStatus.denied);
                const value = self.dir.readFileAlloc(std.testing.allocator, "flash_sale.sadb-schema", 1024) catch return @intFromEnum(plugin.BrokerStatus.failed);
                defer std.testing.allocator.free(value);
                o.value_len = value.len;
                if (r.value_cap < value.len) return @intFromEnum(plugin.BrokerStatus.insufficient_buffer);
                @memcpy(r.value_ptr.?[0..value.len], value);
            } else if (op == @intFromEnum(plugin.BrokerOp.project_publish_interface)) {
                const r: *const plugin.BrokerProjectPublishRequest = @ptrCast(@alignCast(req.?));
                const o: *plugin.BrokerProjectPublishResponse = @ptrCast(@alignCast(resp.?));
                o.publication = 0;
                if (!std.mem.eql(u8, r.name_ptr[0..r.name_len], "flash_sale.sai")) return @intFromEnum(plugin.BrokerStatus.denied);
                self.dir.writeFile(.{ .sub_path = "flash_sale.sai", .data = r.data_ptr[0..r.data_len] }) catch return @intFromEnum(plugin.BrokerStatus.failed);
                o.publication = 1;
            } else return @intFromEnum(plugin.BrokerStatus.unsupported);
            return @intFromEnum(plugin.BrokerStatus.ok);
        }
    };
    var owned = Project{ .dir = .{ .inner = tmp.dir } };
    var ctx = plugin.Context{ .allocator = std.testing.allocator, .broker_abi_version = 1, .broker_call = Project.call, .broker_ctx = &owned };
    var stdout_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stdout_buffer.deinit();
    var stderr_buffer = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stderr_buffer.deinit();
    var stdout_ctx = CaptureStream{ .buffer = &stdout_buffer };
    var stderr_ctx = CaptureStream{ .buffer = &stderr_buffer };

    const argv = try std.testing.allocator.alloc([*:0]const u8, 4);
    defer {
        for (argv) |arg| std.testing.allocator.free(std.mem.sliceTo(arg, 0));
        std.testing.allocator.free(argv);
    }
    argv[0] = try std.testing.allocator.dupeSentinel(u8, "sa", 0);
    argv[1] = try std.testing.allocator.dupeSentinel(u8, "db", 0);
    argv[2] = try std.testing.allocator.dupeSentinel(u8, "init", 0);
    argv[3] = try std.testing.allocator.dupeSentinel(u8, "flash_sale.sadb-schema", 0);

    var out_code: u8 = 255;
    var empty = plugin.Context{ .allocator = std.testing.allocator };
    const refusal = runDbCommandAbi(&empty, argv.ptr, argv.len, captureHostStream(&stdout_ctx), captureHostStream(&stderr_ctx), &out_code);
    try std.testing.expectEqual(@intFromEnum(plugin.AbiStatus.ok), refusal);
    try std.testing.expectEqual(@as(u8, 1), out_code);
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr_buffer.items, 1, "access denied"));
    try std.testing.expectEqual(@as(usize, 0), stdout_buffer.items.len);
    try std.testing.expectError(error.FileNotFound, owned.dir.access("flash_sale.sai", .{}));
    stderr_buffer.clearRetainingCapacity();
    const status = runDbCommandAbi(&ctx, argv.ptr, argv.len, captureHostStream(&stdout_ctx), captureHostStream(&stderr_ctx), &out_code);

    try std.testing.expectEqual(@intFromEnum(plugin.AbiStatus.ok), status);
    try std.testing.expectEqual(@as(u8, 0), out_code);
    try std.testing.expectEqual(@as(usize, 0), stderr_buffer.items.len);
    try std.testing.expect(std.mem.containsAtLeast(u8, stdout_buffer.items, 1, "flash_sale.sai"));

    const iface = try (sio.Dir{ .inner = tmp.dir }).readFileAlloc(std.testing.allocator, "flash_sale.sai", 1 << 20);
    defer std.testing.allocator.free(iface);
    try std.testing.expect(std.mem.containsAtLeast(u8, iface, 1, "#def TABLE_ROW_BYTES = 12"));
}
